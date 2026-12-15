// Only this fixed host runs in the web page. Source code is passed as structured data
// to a disposable worker, which has no DOM, app bridge, storage or ambient HTTP access.
enum LXJavaScript {
    static let parallelLimit = 8
    static let requestLimit = 24

    static let html = """
        <!doctype html><html><head>
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-eval'; worker-src blob:; child-src blob:; connect-src 'none'; base-uri 'none'; form-action 'none'">
        </head><body></body></html>
        """

    static let host = #"""
        const channel = window.webkit.messageHandlers.lxEvent;
        const url = URL.createObjectURL(new Blob([workerCode], { type: 'text/javascript' }));
        const worker = new Worker(url);
        let count = 0;
        window.stopLX = () => { worker.terminate(); URL.revokeObjectURL(url); };
        window.replyLX = (message) => worker.postMessage(message);
        const fail = () => { window.stopLX(); channel.postMessage('{"kind":"error"}'); };
        worker.onerror = worker.onmessageerror = fail;
        worker.onmessage = ({ data }) => {
            if (typeof data !== 'string' || data.length > 1100000 || ++count > \#(2 * requestLimit + 2)) return fail();
            channel.postMessage(data);
        };
        worker.postMessage(payload);
        return true;
        """#

    static let reply = "window.replyLX(message); return true;"

    static let worker = #"""
        (() => {
            const post = self.postMessage.bind(self);
            const random = self.crypto.getRandomValues.bind(self.crypto);
            const sendMessage = (message) => post(JSON.stringify(message));
            // Worker networking is disabled by the inherited CSP. Keep common browser APIs
            // unavailable as well, so scripts consistently use the limited lx.request API.
            for (const key of ['fetch','XMLHttpRequest','WebSocket','WebTransport','EventSource',
                             'importScripts','Worker','SharedWorker','BroadcastChannel','indexedDB',
                             'caches','navigator','postMessage','RTCPeerConnection']) {
                try { Object.defineProperty(self, key, { value: undefined, configurable: false }); } catch {}
            }
            for (const key of ['window', 'global']) {
                Object.defineProperty(self, key, { value: self, writable: false, configurable: false });
            }
            const EVENT_NAMES = Object.freeze({ inited: 'inited', request: 'request', updateAlert: 'updateAlert' });
            let handler, started = false, initialized = false, done = false, nextID = 0;
            const requests = new Map();
            const finish = (message) => {
                if (done) return;
                done = true;
                sendMessage(message);
            };
            const fail = () => finish({ kind: 'error' });
            self.addEventListener('error', fail);
            self.addEventListener('unhandledrejection', fail);

            function request(url, options, callback) {
                if (typeof options === 'function') { callback = options; options = {}; }
                if (typeof callback !== 'function') throw new Error('Missing callback');
                if (done || nextID >= \#(requestLimit) || requests.size >= \#(parallelLimit)) {
                    queueMicrotask(() => callback(new Error('Request limit')));
                    return () => {};
                }
                const id = ++nextID;
                options = options || {};
                const headers = Object.fromEntries(Object.entries(options.headers || {}).map(
                    ([key, value]) => [key.toLowerCase(), String(value)]
                ));
                const method = String(options.method || 'GET').toUpperCase();
                const timeout = Math.trunc(Number(options.timeout)) || 10000;
                let body = options.body;
                if (options.form) {
                    body = new URLSearchParams(options.form).toString();
                    headers['content-type'] = 'application/x-www-form-urlencoded';
                } else if (options.formData) {
                    const boundary = '----LX' + random(new Uint32Array(3)).join('');
                    body = '';
                    for (const [name, value] of Object.entries(options.formData)) {
                        if (/[\r\n"]/.test(name) || typeof value === 'object') throw new Error('Invalid field');
                        body += '--' + boundary + '\r\nContent-Disposition: form-data; name="' + name + '"\r\n\r\n' + String(value) + '\r\n';
                    }
                    body += '--' + boundary + '--\r\n';
                    headers['content-type'] = 'multipart/form-data; boundary=' + boundary;
                } else if (body != null && typeof body !== 'string') {
                    body = JSON.stringify(body);
                    headers['content-type'] ||= 'application/json';
                }
                requests.set(id, callback);
                sendMessage({ kind: 'http', id, request: { url: String(url), method, headers, body, timeout } });
                return () => {
                    if (!requests.delete(id)) return;
                    sendMessage({ kind: 'cancel', id });
                    queueMicrotask(() => callback(new Error('Cancelled')));
                };
            }

            const buffer = Object.freeze({
                from(value, encoding = 'utf8') {
                    if (typeof value !== 'string') return new Uint8Array(value);
                    encoding = String(encoding).toLowerCase().replace('utf-8', 'utf8');
                    if (encoding === 'base64') return Uint8Array.from(atob(value), c => c.charCodeAt(0));
                    if (encoding === 'hex') return Uint8Array.from(value.match(/../g) || [], pair => parseInt(pair, 16));
                    return new TextEncoder().encode(value);
                },
                bufToString(bytes, encoding = 'utf8') {
                    const data = new Uint8Array(bytes);
                    encoding = String(encoding).toLowerCase().replace('utf-8', 'utf8');
                    if (encoding === 'hex') return Array.from(data, n => n.toString(16).padStart(2, '0')).join('');
                    if (encoding === 'base64') return btoa(Array.from(data, n => String.fromCharCode(n)).join(''));
                    return new TextDecoder().decode(data);
                }
            });
            let inflating = false;
            async function inflate(input) {
                const limit = 1048576;
                if (inflating || !(input instanceof ArrayBuffer || ArrayBuffer.isView(input)) ||
                    input.byteLength > limit) throw new Error('Invalid inflate input');
                inflating = true;
                try {
                    const reader = new Blob([input]).stream().pipeThrough(new DecompressionStream('deflate')).getReader();
                    const output = new Uint8Array(limit);
                    let length = 0;
                    while (true) {
                        const chunk = await reader.read();
                        if (chunk.done) return output.slice(0, length);
                        if (chunk.value.byteLength > limit - length) {
                            await reader.cancel();
                            throw new Error('Inflate limit exceeded');
                        }
                        output.set(chunk.value, length);
                        length += chunk.value.byteLength;
                    }
                } finally {
                    inflating = false;
                }
            }
            const zlib = typeof DecompressionStream === 'function' ? Object.freeze({ inflate }) : undefined;
            // RFC 1321, for LX metadata compatibility only. The worker has no
            // network or native crypto bridge. Both words and length are little-endian.
            const shifts = [7,12,17,22, 5,9,14,20, 4,11,16,23, 6,10,15,21];
            const constants = Int32Array.from({length: 64}, (_, i) =>
                Math.floor(Math.abs(Math.sin(i + 1)) * 0x100000000));
            function md5(str) {
                const bytes = new TextEncoder().encode(String(str));
                const size = Math.ceil((bytes.length + 9) / 64) * 64;
                const data = new Uint8Array(size);
                data.set(bytes);
                data[bytes.length] = 0x80;
                const words = new DataView(data.buffer);
                words.setUint32(size - 8, bytes.length * 8, true);
                words.setUint32(size - 4, Math.floor(bytes.length / 0x20000000), true);
                const state = new Int32Array([0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476]);
                for (let block = 0; block < size; block += 64) {
                    let [a, b, c, d] = state;
                    for (let i = 0; i < 64; i++) {
                        let f, index;
                        if (i < 16) { f = (b & c) | (~b & d); index = i; }
                        else if (i < 32) { f = (d & b) | (~d & c); index = (5 * i + 1) % 16; }
                        else if (i < 48) { f = b ^ c ^ d; index = (3 * i + 5) % 16; }
                        else { f = c ^ (b | ~d); index = (7 * i) % 16; }
                        const x = (a + f + constants[i] + words.getInt32(block + index * 4, true)) | 0;
                        const shift = shifts[(i >>> 4) * 4 + i % 4];
                        const next = (b + ((x << shift) | (x >>> (32 - shift)))) | 0;
                        a = d; d = c; c = b; b = next;
                    }
                    state[0] += a; state[1] += b; state[2] += c; state[3] += d;
                }
                const digest = new DataView(new ArrayBuffer(16));
                state.forEach((word, i) => digest.setInt32(i * 4, word, true));
                return buffer.bufToString(digest.buffer, 'hex');
            }

            // FIPS 197. Expand the key once per message, then encrypt column-major
            // blocks with PKCS#7 padding. S-box computed in GF(2^8) at startup.
            const xtime = x => ((x << 1) ^ ((x & 128) ? 0x11b : 0)) & 255;
            const sbox = new Uint8Array(256);
            sbox[0] = 0x63;
            for (let i = 0, x = 1, inverse = 1; i < 255; i++) {
                let r = inverse, value = r ^ 0x63;
                for (let n = 0; n < 4; n++) {
                    r = ((r << 1) | (r >>> 7)) & 255;
                    value ^= r;
                }
                sbox[x] = value;
                x ^= xtime(x);
                // Divide by 3 via multiplication by 0xf6.
                let product = 0;
                for (let k = 0xf6; k; k >>= 1) {
                    if (k & 1) product ^= inverse;
                    inverse = xtime(inverse);
                }
                inverse = product;
            }
            function aesEncrypt(input, mode, rawKey, iv) {
                mode = String(mode).toLowerCase();
                const wide = mode === 'aes-256-cbc', cbc = mode !== 'aes-128-ecb';
                if (!wide && cbc && mode !== 'aes-128-cbc') throw Error('AES mode');
                const data = buffer.from(input), key = buffer.from(rawKey), prev = buffer.from(iv || []).slice();
                if (key.length !== (wide ? 32 : 16) || (cbc && prev.length !== 16)) throw Error('AES key or IV');
                const rounds = wide ? 14 : 10, keys = new Uint8Array(16 * (rounds + 1));
                keys.set(key);
                for (let i = key.length, rc = 1; i < keys.length; i += 4) {
                    const t = keys.slice(i - 4, i);
                    if (i % key.length === 0) {
                        t.set([sbox[t[1]] ^ rc, sbox[t[2]], sbox[t[3]], sbox[t[0]]]);
                        rc = xtime(rc);
                    } else if (wide && i % key.length === 16) {
                        for (let j = 0; j < 4; j++) t[j] = sbox[t[j]];
                    }
                    for (let j = 0; j < 4; j++) keys[i+j] = keys[i+j-key.length] ^ t[j];
                }
                const pad = 16 - data.length % 16, out = new Uint8Array(data.length + pad);
                out.set(data);
                out.fill(pad, data.length);
                const shifted = new Uint8Array(16);
                for (let offset = 0; offset < out.length; offset += 16) {
                    const block = out.subarray(offset, offset + 16);
                    for (let j = 0; j < 16; j++) block[j] ^= keys[j] ^ (cbc ? prev[j] : 0);
                    for (let round = 1; round <= rounds; round++) {
                        for (let j = 0; j < 16; j++) shifted[j] = sbox[block[(j + 4 * (j % 4)) % 16]];
                        block.set(shifted);
                        if (round !== rounds) {
                            for (let col = 0; col < 16; col += 4) {
                                const all = shifted[col] ^ shifted[col+1] ^ shifted[col+2] ^ shifted[col+3];
                                for (let j = 0; j < 4; j++) {
                                    block[col+j] ^= all ^ xtime(shifted[col+j] ^ shifted[col+(j+1)%4]);
                                }
                            }
                        }
                        for (let j = 0; j < 16; j++) block[j] ^= keys[round*16+j];
                    }
                    if (cbc) prev.set(block);
                }
                return out;
            }

            function start({ script, metadata, request: action }) {
                const on = (event, callback) => {
                    if (event === EVENT_NAMES.request && typeof callback === 'function') handler = callback;
                };
                const send = (event, data) => {
                    if (event !== EVENT_NAMES.inited || initialized) return Promise.resolve();
                    initialized = true;
                    // Defer success until the whole synchronous script has completed.
                    return Promise.resolve().then(async () => {
                        if (done) return;
                        if (typeof handler !== 'function') return finish({ kind: 'incompatible' });
                        const sources = {};
                        for (const [key, source] of Object.entries(data?.sources || {})) {
                            const levels = source?.qualitys ?? source?.qualities;
                            if (source?.type !== 'music' || !Array.isArray(source.actions) ||
                                !source.actions.includes('musicUrl') || !Array.isArray(levels)) continue;
                            sources[key] = levels.filter(q => typeof q === 'string');
                        }
                        if (!action) return finish({ kind: 'ready', sources });
                        if (!sources[action.source]) return finish({ kind: 'incompatible' });
                        const result = await handler(action);
                        if (action.action === 'musicUrl') {
                            const text = typeof result === 'string' ? result : result?.url;
                            return finish({ kind: 'audio', text: typeof text === 'string' ? text : '' });
                        }
                        const text = typeof result === 'string' ? result : result?.lyric || result?.lxlyric;
                        finish({ kind: 'lyrics', text: typeof text === 'string' ? text : '' });
                    }).catch(fail);
                };
                const utils = Object.freeze({ buffer, zlib, crypto: Object.freeze({
                    md5, aesEncrypt,
                    randomBytes: size => random(new Uint8Array(Math.min(65536, size)))
                }) });
                const currentScriptInfo = Object.freeze({ ...metadata, rawScript: script });
                const lx = Object.freeze({ EVENT_NAMES, version: '2.0.0', env: 'mobile',
                                           currentScriptInfo, request, on, send, utils });
                Object.defineProperty(globalThis, 'lx', { value: lx, writable: false, configurable: false });
                const result = new Function(script).call(self);
                Promise.resolve(result).catch(fail);
            }

            self.addEventListener('message', ({ data }) => {
                try {
                    if (!started) { started = true; start(data); return; }
                    const callback = requests.get(data.id);
                    if (!callback || !requests.delete(data.id)) return;
                    if (!data.response) { callback(new Error('Request failed')); return; }
                    const response = data.response;
                    response.statusCode = Number(response.statusCode);
                    response.body ??= '';
                    if (typeof response.body === 'string' &&
                        (/^\s*[\[{]/.test(response.body) || /json/i.test(response.headers['content-type'] || ''))) {
                        try { response.body = JSON.parse(response.body); } catch {}
                    }
                    callback(null, response, response.body);
                } catch { fail(); }
            });
        })();
        """#
}
