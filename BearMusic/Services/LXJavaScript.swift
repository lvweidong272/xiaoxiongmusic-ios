// Only this fixed host runs in the web page. Source code is passed as structured data
// to a disposable worker, which has no DOM, app bridge, storage or ambient HTTP access.
enum LXJavaScript {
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
            if (typeof data !== 'string' || data.length > 1100000 || ++count > 40) return fail();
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
                const id = ++nextID;
                if (done || id > 12 || requests.size >= 4) {
                    queueMicrotask(() => callback(new Error('Request limit')));
                    return () => {};
                }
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
                    if (encoding === 'base64') return Uint8Array.from(atob(value), c => c.charCodeAt(0));
                    if (encoding === 'hex') return Uint8Array.from(value.match(/../g) || [], pair => parseInt(pair, 16));
                    return new TextEncoder().encode(value);
                },
                bufToString(bytes, encoding = 'utf8') {
                    const data = new Uint8Array(bytes);
                    if (encoding === 'hex') return Array.from(data, n => n.toString(16).padStart(2, '0')).join('');
                    if (encoding === 'base64') return btoa(Array.from(data, n => String.fromCharCode(n)).join(''));
                    return new TextDecoder().decode(data);
                }
            });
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
                            return typeof text === 'string' ? finish({ kind: 'audio', text }) : fail();
                        }
                        const text = typeof result === 'string' ? result : result?.lyric || result?.lxlyric;
                        finish({ kind: 'lyrics', text: typeof text === 'string' ? text : '' });
                    }).catch(fail);
                };
                const utils = Object.freeze({ buffer, crypto: Object.freeze({
                    randomBytes: size => random(new Uint8Array(Math.min(65536, size)))
                }) });
                const currentScriptInfo = Object.freeze({ ...metadata, rawScript: script });
                const lx = Object.freeze({ EVENT_NAMES, version: '1.0.0', env: 'mobile',
                                           currentScriptInfo, request, on, send, utils });
                Object.defineProperty(self, 'lx', { value: lx, configurable: false });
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
                    if (/^\s*[\[{]/.test(response.body) || /json/i.test(response.headers['content-type'] || '')) {
                        try { response.body = JSON.parse(response.body); } catch {}
                    }
                    callback(null, response, response.body);
                } catch { fail(); }
            });
        })();
        """#
}
