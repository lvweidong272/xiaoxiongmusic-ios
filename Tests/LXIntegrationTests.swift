import Foundation
import WebKit
import XCTest
#if canImport(UIKit)
import UIKit
#endif
@testable import BearMusic

final class LXIntegrationTests: XCTestCase {
    // Entirely synthetic. Both DNS and HTTP are injected so these tests never contact a music service.
    private static let sample = #"""
        /**
         * @name 小熊测试
         * @version 1.2
         */
        const { on, send, request, env, EVENT_NAMES, currentScriptInfo, utils } = globalThis.lx;
        if (env !== 'mobile' || currentScriptInfo.name !== '小熊测试' || currentScriptInfo.version !== '1.2')
            throw Error('metadata');
        if (typeof document !== 'undefined' || typeof fetch !== 'undefined' || typeof webkit !== 'undefined')
            throw Error('unexpected host access');
        if (utils.buffer.bufToString(utils.buffer.from('e4b8ad', 'hex')) !== '中') throw Error('buffer');
        on(EVENT_NAMES.request, async ({ source, action, info }) => {
            const song = info.musicInfo;
            if (song.songmid !== '42' || song.name !== '下雨天' || song.albumId !== '88' ||
                song.singer !== '小熊' || song.interval !== '03:07' || source !== 'kw') throw Error('metadata');
            if (JSON.stringify(song).includes('private-marker')) throw Error('private data');
            if (action === 'lyric') return { lyric: '[00:01.20]下雨天' };
            return new Promise((resolve, reject) => {
                request('https://api.example.test/resolve', {
                    method: 'POST', form: { id: song.songmid, type: info.type }
                }, (error, response, body) => {
                    if (error || response.statusCode !== 200 || response.body !== body ||
                        response.headers['set-cookie']) return reject(Error('request'));
                    resolve(body.url);
                });
            });
        });
        setTimeout(() => send(EVENT_NAMES.inited, { sources: {
            kw: { type: 'music', actions: ['musicUrl'], qualitys: ['320k', '128k', '320k', 'bad'] },
            tx: { type: 'music', actions: ['musicUrl'], qualitys: ['flac24bit'] },
            local: { type: 'music', actions: ['musicUrl'], qualitys: [] }
        }}), 5);
        """#

    private static let transport = LXTransport(isPublicHost: { $0.hasSuffix(".example.test") }, send: { request in
        XCTAssertEqual(request.url?.absoluteString, "https://api.example.test/resolve")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.httpBody, Data("id=42&type=320k".utf8))
        XCTAssertFalse(request.httpShouldHandleCookies)
        return LXResponse(statusCode: 200, headers: ["content-type": "application/json", "set-cookie": "ignored"],
                          body: #"{"url":"https://audio.example.test/42.mp3"}"#)
    })

    private var track: Track {
        var item = Track(title: "下雨天", artist: "小熊", album: "样例", filename: "private-marker", duration: 187.3)
        item.online = OnlineSong(source: "kw", songID: "42", url: "private-marker",
                                 extra: ["albumID": "88", "other": "private-marker"])
        return item
    }

    func testJavaScriptLineCommentTerminators() async throws {
        for separator in ["\n", "\r", "\r\n", "\u{2028}", "\u{2029}"] {
            let definition = try LXDefinition(script: "// comment\(separator)/* @name real */")
            XCTAssertEqual(definition.metadata["name"], "real")
        }
        for separator in ["\u{b}", "\u{c}", "\u{85}"] {
            XCTAssertThrowsError(try LXDefinition(script: "// comment\(separator)/* @name fake */"))
        }
    }

    @MainActor
    func testInflateRejectsOversizedInputOutputAndConcurrentCallsThenRecovers() async throws {
        let code = #"""
        /* @name inflate */
        const {buffer, zlib} = lx.utils;
        lx.on('request', async () => {
            if (!zlib) return 'https://unsupported.example.test/test';
            async function expectError(promise, message) {
                try { await promise; } catch (error) {
                    if (error.message === message) return;
                    throw error;
                }
                throw Error('expected ' + message);
            }
            const small = buffer.from('789ccb48cdc9c90700062c0215', 'hex');
            await expectError(zlib.inflate(new ArrayBuffer(1048577)), 'Invalid inflate input');
            // zlib.compress(bytes(1048577))
            const large = buffer.from('789cedc13101000000c2a0f54f6d085fa0' + '00'.repeat(1016) + '4e0300f10001', 'hex');
            await expectError(zlib.inflate(large), 'Inflate limit exceeded');
            const first = zlib.inflate(small);
            await expectError(zlib.inflate(small), 'Invalid inflate input');
            if (buffer.bufToString(await first) !== 'hello' ||
                buffer.bufToString(await zlib.inflate(small)) !== 'hello') throw Error('recovery');
            return 'https://audio.example.test/test';
        });
        lx.send('inited', {sources: {kw: {type:'music',actions:['musicUrl'],qualitys:['320k']}}});
        """#
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = LXSource(directory: folder, transport: Self.transport)
        try await source.install([source.preview(code, from: nil)], subscription: nil)
        let result = try await source.resolve(track, quality: "320k")
        XCTAssertEqual(result.host, "audio.example.test")
    }

    func testBoundedMetadataAfterBOMLineCommentsAndLicense() async throws {
        for opener in ["/*", "/**", "/*!"] {
            let text = "\u{feff}\n// /* @name 假标题 */\r\n\n/* license */\n// v2\n\(opener) @name 真实标题\n * @version 2 */"
            let definition = try LXDefinition(script: text)
            XCTAssertEqual(definition.metadata["name"], "真实标题")
            XCTAssertEqual(definition.metadata["version"], "2")
            XCTAssertEqual(definition.script, text)
        }
        for invalid in ["// /* @name fake */", String(repeating: "/**/", count: 2_048) + "/* @name too late */",
                        "/* @name unclosed", "const s = '/* @name fake */';"] {
            XCTAssertThrowsError(try LXDefinition(script: invalid))
        }
    }

    @MainActor
    func testV2WorkerAliasesResponsesAndDiagnosticsWithoutExecutionAtPreview() async throws {
        let code = #"""
        // fixture
        /*! @name v2 */
        const { buffer, zlib } = lx.utils;
        if (lx.version !== '2.0.0' || globalThis.lx !== self.lx || lx !== global.lx || window.lx !== lx ||
            self.fetch || self.XMLHttpRequest || self.document || self.indexedDB || self.caches ||
            buffer.bufToString(buffer.from('雪', 'utf-8'), 'UTF-8') !== '雪') throw Error('worker');
        lx.on('request', async () => {
            if (typeof DecompressionStream === 'function') {
                const data = await zlib.inflate(buffer.from('789ccb48cdc9c90700062c0215', 'hex'));
                if (buffer.bufToString(data) !== 'hello') throw Error('inflate');
                let refused = false;
                try { await zlib.inflate(new Uint8Array(1048577)); } catch { refused = true; }
                if (!refused) throw Error('inflate boundary');
            }
            return new Promise((resolve, reject) => {
                lx.request('https://api.example.test/v2', {headers: {token: 'fixture'}}, (error, res, body) => {
                    if (error || res.statusCode !== 200 || res.headers['content-type'] !== 'application/json' ||
                        body !== res.body || body.ok !== true || res.headers['set-cookie']) return reject(Error('JSON'));
                    lx.request('https://api.example.test/text', (error, res, text) => {
                        if (error || res.body !== text || text !== 'ok') return reject(Error('text'));
                        resolve('https://audio.example.test/test');
                    });
                });
            });
        });
        lx.send('inited', {sources: {kw: {type:'music',actions:['musicUrl'],qualitys:['320k']}}});
        """#
        let transport = LXTransport(isPublicHost: { $0.hasSuffix(".example.test") }, send: { request in
            if request.url?.lastPathComponent == "text" { return LXResponse(statusCode: 200, headers: [:], body: "ok") }
            XCTAssertEqual(request.value(forHTTPHeaderField: "token"), "fixture")
            return LXResponse(statusCode: 200, headers: ["Content-Type": "application/json", "Set-Cookie": "ignored"],
                              body: #"{"ok":true}"#)
        })
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = LXSource(directory: folder, transport: transport)
        let preview = try source.preview(code, from: nil)
        let before = try await source.diagnose("kw")
        XCTAssertEqual(before, "未安装脚本")
        XCTAssertTrue(source.scripts.isEmpty)
        try await source.install([preview], subscription: nil)
        let missing = try await source.diagnose("qs")
        XCTAssertEqual(missing, "脚本未声明该平台")
        let result = try await source.resolve(track, quality: "320k")
        XCTAssertEqual(result.host, "audio.example.test")
    }

    @MainActor
    func testWorkerFailuresDistinguishBlockedRequestEmptyAudioAndScriptError() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = LXSource(directory: folder, transport: Self.transport)
        try await source.install(#"""
        /** @name 诊断测试 */
        lx.on('request', ({info}) => {
            if (info.type === '128k') return null;
            if (info.type === 'flac') throw Error('fixture');
            return new Promise((resolve, reject) => {
                lx.request('https://api.example.test/', {headers: {Host:'invalid'}},
                           error => error ? reject(error) : resolve(''));
            });
        });
        lx.send('inited', {sources:{kw:{type:'music',actions:['musicUrl'],qualitys:['320k','128k','flac']}}});
        """#)
        let cases: [(String, LXError)] = [("320k", .blocked), ("128k", .noAudio), ("flac", .failed)]
        for (quality, expected) in cases {
            do { _ = try await source.resolve(track, quality: quality); XCTFail("Unexpected audio") }
            catch let problem as LXError { XCTAssertEqual(problem, expected) }
        }
    }

    func testWorkerCustomHeaderBoundariesAndCleanRedirect() async throws {
        let fields = ["token", "sign", "key", "apikey", "api-key", "timestamp", "nonce", "client", "device",
                      "version", "appid", "secret", "uid", "source", "platform", "Cookie", "Authorization",
                      "x-custom", "app_key", String(repeating: "a", count: 96)]
        let values = Dictionary(uniqueKeysWithValues: fields.map { ($0, "fixture") })
        let transport = LXTransport(isPublicHost: { $0.hasSuffix(".example.test") }, send: { request in
            XCTAssertFalse(request.httpShouldHandleCookies)
            if request.url?.host == "api.example.test" {
                for field in fields { XCTAssertEqual(request.value(forHTTPHeaderField: field), "fixture") }
                return LXResponse(statusCode: 302, headers: ["Location": "https://next.example.test/"], body: "")
            }
            XCTAssertEqual(request.url?.host, "next.example.test")
            for field in fields { XCTAssertNil(request.value(forHTTPHeaderField: field)) }
            return LXResponse(statusCode: 200, headers: [:], body: "ok")
        })
        func input(_ headers: [String: String], url: String = "https://api.example.test/") -> LXRequest {
            LXRequest(url: url, method: "GET", headers: headers, body: nil, timeout: 1000)
        }
        let response = try await transport.perform(input(values), fromWorker: true)
        XCTAssertEqual(response.body, "ok")
        let denied = ["HOST", "Content-Length", "connection", "Keep-Alive", "Transfer-Encoding", "te", "trailer",
                      "upgrade", "Via", "forwarded", "X-Forwarded-Host", "x_forwarded_for", "proxy-authorization",
                      "Sec-Fetch-Site", "expect", "", "x:bad", "中文", String(repeating: "x", count: 97)]
        var bad = denied.map { input([$0: "fixture"]) }
        bad += [input(["token": "a\tb"]), input(["key": String(repeating: "a", count: 2_049)]),
                input(values.merging(["other": "value"]) { a, _ in a }), input(["token": "a", "Token": "b"])]
        for address in ["https://127.0.0.1/", "https://localhost/", "https://10.1.2.3/", "https://user@api.example.test/"] {
            bad.append(input(["token": "fixture"], url: address))
        }
        for request in bad {
            do { _ = try await transport.perform(request, fromWorker: true); XCTFail("Unexpected header or URL") }
            catch LXError.blocked {}
        }
        do { _ = try await transport.perform(input(["token": "fixture"])); XCTFail("Non-worker custom header") }
        catch LXError.blocked {}
    }

    @MainActor
    func testManifestReviewMigrationPriorityAndRollback() async throws {
        let links = ["https://api.example.test/a.js", "https://api.example.test/b.js"]
        for json in [
            #"{"scripts":[{"name":"A","url":"https://api.example.test/a.js"},{"url":"https://api.example.test/b.js"}]}"#,
            #"{"sources":["https://api.example.test/a.js","https://api.example.test/b.js"]}"#,
            #"["https://api.example.test/a.js","https://api.example.test/b.js","https://api.example.test/a.js"]"#
        ] { XCTAssertEqual(try LXManifest.links(json), links) }
        XCTAssertNil(try LXManifest.links(#"{"lines":[{"id":"kw"}]}"#))
        XCTAssertThrowsError(try LXManifest.links(#"["http://api.example.test/a.js"]"#))
        XCTAssertThrowsError(try LXManifest.links(#"["https://user@api.example.test/a.js"]"#))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var legacy = try LXDefinition(script: Self.sample + "\nlx.on('request', () => { throw Error('failed') })")
        legacy.sources = ["kw": ["320k"]]
        try JSONEncoder().encode(legacy).write(to: folder.appendingPathComponent("source.json"))
        let lx = LXSource(directory: folder, transport: Self.transport)
        XCTAssertEqual(lx.name, "小熊测试")
        XCTAssertEqual(LXScript.digest("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let valid = try lx.preview(Self.sample, from: links[0])
        XCTAssertTrue(valid.changed)
        XCTAssertEqual(lx.scripts.count, 1)
        try await lx.install([valid], subscription: "https://api.example.test/list.json")
        XCTAssertFalse(try lx.preview(Self.sample, from: links[0]).changed)
        let update = try lx.preview(Self.sample + "\n// same version, new bytes", from: links[0])
        XCTAssertTrue(update.changed)
        XCTAssertEqual(update.id, valid.id)
        let url = try await lx.resolve(track, quality: "320k")
        XCTAssertEqual(url.lastPathComponent, "42.mp3")
        let lyric = try await lx.lyrics(track)
        XCTAssertEqual(lyric, "[00:01.20]下雨天")
        let bad = try lx.preview("/** @name Bad */\nthrow Error('broken')", from: links[1])
        do {
            try await lx.install([update, bad], subscription: nil)
            XCTFail("A failed batch must roll back")
        } catch LXError.failed {}
        try lx.edit(valid.id, move: -1)
        try lx.edit(valid.id, enabled: false)
        let restored = LXSource(directory: folder, transport: Self.transport)
        XCTAssertEqual(restored.manifest.subscription, "https://api.example.test/list.json")
        XCTAssertEqual(restored.scripts.first?.sha256, valid.script.sha256)
        XCTAssertEqual(restored.scripts.first?.enabled, false)
        XCTAssertNil(restored.sources["tx"])
        try restored.edit(valid.id, enabled: true)
        XCTAssertEqual(restored.sources["tx"], ["flac24bit"])
        try restored.edit(valid.id, remove: true)
        XCTAssertEqual(LXSource(directory: folder, transport: Self.transport).scripts.count, 1)
    }

    @MainActor
    func testChainRetriesTimedOutRequestsInvalidAudioAndPlaceholderLyrics() async throws {
        let transport = LXTransport(isPublicHost: { $0.hasSuffix(".example.test") }, send: { request in
            guard request.url?.lastPathComponent == "timeout" else { return try await Self.transport.send(request) }
            throw URLError(.timedOut)
        })
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = LXSource(directory: folder, transport: transport)
        let first = #"""
        /** @name 首选 */
        lx.on('request', ({action,info}) => {
            if (action === 'lyric') return '[00:00]暂无歌词';
            if (info.type === '128k') return 'https://audio.example.test/stale';
            return new Promise((resolve,reject) =>
                lx.request('https://api.example.test/timeout', () => reject(Error('timeout'))));
        });
        lx.send('inited', {sources:{kw:{type:'music',actions:['musicUrl','lyric'],qualitys:['320k','128k']}}});
        """#
        try await source.install(first)
        try await source.install(Self.sample.replacingOccurrences(of: "['320k', '128k', '320k', 'bad']", with: "['320k']"))
        let recovered = try await source.resolve(track, quality: "320k")
        XCTAssertEqual(recovered.lastPathComponent, "42.mp3")
        let valid = try await source.resolveVerified(track, qualities: ["128k", "320k"], verify: {
            $0.lastPathComponent == "stale" ? nil : $0
        })
        XCTAssertEqual(valid.name, "小熊测试")
        let text = try await source.lyrics(track)
        XCTAssertEqual(text, "[00:01.20]下雨天")
        let status = try await source.diagnose("qs")
        XCTAssertEqual(status, "脚本未声明该平台")
    }

    @MainActor
    func testChainRetainsNetworkFailureAfterBadAudioAndPlaceholderLyrics() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let transport = LXTransport(isPublicHost: { $0.hasSuffix(".example.test") }, send: { request in
            if request.url?.lastPathComponent == "lyric" { throw URLError(.dnsLookupFailed) }
            throw URLError(.timedOut)
        })
        let source = LXSource(directory: folder, transport: transport)
        try await source.install(#"""
        /** @name 不可达 */
        lx.on('request', ({action}) => new Promise((resolve, reject) =>
            lx.request('https://api.example.test/' + action, () => reject(Error('offline')))));
        lx.send('inited',{sources:{kw:{type:'music',actions:['musicUrl','lyric'],qualitys:['320k']}}});
        """#)
        try await source.install(#"""
        /** @name 无有效结果 */
        lx.on('request', ({action}) => action === 'lyric' ? '[00:00]暂无歌词' : 'https://audio.example.test/unusable');
        lx.send('inited',{sources:{kw:{type:'music',actions:['musicUrl','lyric'],qualitys:['320k']}}});
        """#)
        var config = SourceConfig()
        config.lines = config.lines.filter { $0.id == "kw" }
        config.cacheMB = 0
        var item = track
        item.online?.url = nil
        var checked = [String]()
        do {
            _ = try await PlaybackResolver.find(item, config: config, lx: source, constrained: false,
                                                offline: false, verify: { url in
                checked.append(url.lastPathComponent)
                return nil
            })
            XCTFail("All scripts failed")
        } catch LXError.timeout {}
        XCTAssertEqual(checked, ["unusable"])
        do {
            _ = try await source.lyrics(item)
            XCTFail("Placeholder lyrics are not a successful fallback")
        } catch LXError.dns {}
        XCTAssertEqual(LXError.failed.retaining(URLError(.notConnectedToInternet)), .network)
        XCTAssertEqual(LXError.incompatible.retaining(LXError.unavailableLyrics), .incompatible)
        XCTAssertEqual(LXError.unavailableLyrics.retaining(LXError.failed), .failed)
    }

    @MainActor
    func testScriptChainHonorsOneAbsoluteDeadline() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = LXSource(directory: folder, transport: Self.transport)
        for name in ["甲", "乙", "丙"] {
            let script = """
            /** @name \(name) */
            lx.on('request', () => new Promise(() => {}));
            lx.send('inited',{sources:{kw:{type:'music',actions:['musicUrl'],qualitys:['320k']}}});
            """
            try await source.install(script)
        }
        let start = ContinuousClock.now
        do {
            _ = try await source.resolveVerified(track, qualities: ["320k"],
                deadline: start.advanced(by: .milliseconds(400)), verify: { _ in
                    XCTFail("A stalled worker has no audio to probe")
                    return nil
                })
            XCTFail("Expected a shared timeout")
        } catch LXError.timeout {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
    }

    @MainActor
    func testRestoringOneBadManifestEntryPreservesValidNeighborsAndSubscription() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("source.json")
        func entry(_ name: String) throws -> LXScript {
            var definition = try LXDefinition(script: "/** @name \(name) */")
            definition.sources = ["kw": ["320k"]]
            return LXScript(definition, sourceURL: nil)
        }
        let first = try entry("甲")
        var last = try entry("丙")
        last.enabled = false
        let subscription = "https://api.example.test/list.json"
        let manifest = LXManifest(scripts: [first, try entry("乙"), last], subscription: subscription)
        let data = try JSONEncoder().encode(manifest)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(object["scripts"] as? [[String: Any]])
        var wrongHash = rows[1]
        wrongHash["sha256"] = "corrupt"
        for bad in [wrongHash, ["id": 42], rows[0]] {
            object["scripts"] = [rows[0], bad, rows[2]]
            let damaged = try JSONSerialization.data(withJSONObject: object)
            try damaged.write(to: file)
            let restored = LXSource(directory: folder, transport: Self.transport)
            XCTAssertEqual(restored.scripts.map(\.id), [first.id, last.id])
            XCTAssertEqual(restored.scripts.map(\.enabled), [true, false])
            XCTAssertEqual(restored.manifest.subscription, subscription)
            XCTAssertEqual(try Data(contentsOf: file), damaged)
            try restored.edit(last.id, enabled: true)
            let saved = LXSource(directory: folder, transport: Self.transport)
            XCTAssertEqual(saved.scripts.map(\.id), [first.id, last.id])
            XCTAssertEqual(saved.scripts.map(\.enabled), [true, true])
        }
    }

    func testBadgeUsesResolvedTierIncludingFallbackAndDownload() async throws {
        let url = try XCTUnwrap(URL(string: "https://audio.example.test/test"))
        func badge(_ quality: String, cached: Bool = false, downloaded: Bool = false) -> String {
            ResolvedAudio(url: url, quality: quality, source: "kw", cached: cached, downloaded: downloaded)
                .badge(preference: .lossless)
        }
        XCTAssertEqual(badge("exhigh"), "高品质")
        XCTAssertEqual(badge("standard", cached: true), "标准")
        XCTAssertEqual(badge("lossless", cached: true, downloaded: true), "本地·无损")
        XCTAssertEqual(badge("native"), "无损")
    }

    @MainActor
    func testWorkerAESAndAliases() async throws {
        let check = #"""
        if (window !== self || global !== self || self.fetch || self.XMLHttpRequest || self.document ||
            Object.getOwnPropertyDescriptor(self, 'window').writable) throw Error('worker boundary')
        const aes = lx.utils.crypto.aesEncrypt, buf = lx.utils.buffer;
        const data = buf.from('小熊音乐-12345678'), iv = new Uint8Array(16).fill(2);
        for (const [mode, expected] of [
            ['aes-128-ecb','a4b278777255353fb3b69a1463a8d93b5a2b875fafaa9526641570d5596b8982'],
            ['aes-128-cbc','e11b9682fa77cebfe66034520a09833a35f81455318bd8e3cb44d5337904c108'],
            ['aes-256-cbc','4e75f742f09ecd65f6301902d2905f91635c02fe40b71de3356e67b642c1a9be']
        ]) {
            const key = new Uint8Array(mode.includes('256') ? 32 : 16).fill(1)
            if (buf.bufToString(aes(data, mode, key, iv), 'hex') !== expected) throw Error(mode)
        }
        """#
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = LXSource(directory: folder, transport: Self.transport)
        try await source.install(Self.sample + "\n" + check)
    }

    func testIsolatedHeadersAndUpgrade() async throws {
        let transport = LXTransport(isPublicHost: { $0 == "api.example.test" }, send: { request in
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.url?.absoluteString, "https://api.example.test/song")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "synthetic=1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "synthetic")
            return LXResponse(statusCode: 200, headers: ["set-cookie": "ignored"], body: "")
        })
        func input(_ address: String, _ headers: [String: String]) -> LXRequest {
            LXRequest(url: address, method: "GET", headers: headers, body: nil, timeout: 1000)
        }
        let address = "http://api.example.test:80/song"
        let response = try await transport.perform(input(address, ["cookie": "synthetic=1", "authorization": "synthetic",
            "accept-encoding": "gzip", "cache-control": "no-cache", "x-sample": "ok"]), fromWorker: true)
        XCTAssertNil(response.headers["set-cookie"])
        for bad in [input(address, ["x-unsafe": "x\r\ny"]), input(address, ["x-bad:": "bad"]),
                    input(address, ["Host": "bad"]), input(address, ["cookie": String(repeating: "x", count: 2049)]),
                    input("http://user@api.example.test/", [:]), input("http://127.0.0.1/", [:]),
                    input("http://localhost/", [:]), input("http://private.example.test/", [:])] {
            do { _ = try await transport.perform(bad, fromWorker: true); XCTFail("Unsafe request") }
            catch LXError.blocked {}
        }
    }

    @MainActor
    func testHostThatNeverStartsCannotWaitForTheScriptDeadline() async throws {
        var launches = 0
        let job = LXInvocation(timeout: .seconds(15), transport: Self.transport,
                               hostTimeout: .milliseconds(600)) { _, _ in launches += 1 }
        do {
            _ = try await job.run(LXDefinition(script: Self.sample), request: nil)
            XCTFail("A blank host cannot execute a source")
        } catch LXError.timeout {}
        XCTAssertTrue((1...2).contains(launches))
    }

    @MainActor
    func testStalledEmptyHostRestartsBeforeSendingTheSameQualityRequest() async throws {
        var launches = 0
        #if canImport(UIKit)
        weak var lastPage: WKWebView?
        #endif
        let invocation = LXInvocation(timeout: .seconds(15), transport: Self.transport) { page, origin in
            launches += 1
            #if canImport(UIKit)
            XCTAssertNil(lastPage?.superview, "Detach the stalled page before replacing it")
            lastPage = page
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .filter { $0.activationState == .foregroundActive && $0.session.role == .windowApplication }
                .compactMap(\.keyWindow)
            if windows.isEmpty {
                XCTAssertNil(page.superview)
            } else {
                XCTAssertTrue(windows.contains { $0 === page.window })
                XCTAssertEqual(page.bounds.size, CGSize(width: 1, height: 1))
                XCTAssertFalse(page.isHidden)
                XCTAssertGreaterThan(page.alpha, 0)
                XCTAssertLessThanOrEqual(page.alpha, 0.01)
                XCTAssertFalse(page.isUserInteractionEnabled)
                XCTAssertTrue(page.accessibilityElementsHidden)
            }
            #endif
            if launches == 2 { page.loadHTMLString(LXJavaScript.html, baseURL: origin) }
        }
        var definition = try LXDefinition(script: Self.sample)
        definition.sources = ["kw": ["320k", "128k"]]
        let input = try definition.request(for: track, quality: "320k")
        let output = try await invocation.run(definition, request: input)
        guard case .audio(let url) = output else { return XCTFail("Quality request was dropped") }
        XCTAssertEqual(url.absoluteString, "https://audio.example.test/42.mp3")
        XCTAssertEqual(launches, 2)
        #if canImport(UIKit)
        XCTAssertNil(lastPage?.superview, "Detach the successful replacement as well")
        #endif
    }

    @MainActor
    func testInstallResolveLyricsRollbackAndRemove() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = LXSource(directory: directory, transport: Self.transport)
        try await source.install(Self.sample)
        XCTAssertEqual(source.name, "小熊测试")
        XCTAssertEqual(source.sources, ["kw": ["320k", "128k"], "tx": ["flac24bit"]])
        do {
            try await source.install("/** @name Broken */\nthrow Error('script error')")
            XCTFail("A failed script must not replace the installed source")
        } catch LXError.failed {}
        XCTAssertEqual(source.name, "小熊测试")
        let restored = LXSource(directory: directory, transport: Self.transport)
        XCTAssertEqual(restored.sources, source.sources)
        let url = try await restored.resolve(track, quality: "320k")
        XCTAssertEqual(url.absoluteString, "https://audio.example.test/42.mp3")
        let lyrics = try await restored.lyrics(track)
        XCTAssertEqual(lyrics, "[00:01.20]下雨天")
        do {
            _ = try await restored.resolve(track, quality: "flac")
            XCTFail("Unsupported quality was accepted")
        } catch LXError.quality {}
        restored.remove()
        XCTAssertNil(LXSource(directory: directory, transport: Self.transport).name)
    }

    @MainActor
    func testUnsafePlaybackResultAndInvalidManifest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = LXSource(directory: directory, transport: Self.transport)
        try await source.install(Self.sample + "\nlx.on(lx.EVENT_NAMES.request, async () => 'file:///local.mp3')")
        do {
            _ = try await source.resolve(track, quality: "320k")
            XCTFail("The script must never choose a local file")
        } catch LXError.blocked {}
        do {
            try await source.install("/** @name Empty */\nlx.send(lx.EVENT_NAMES.inited, {sources:{}})")
            XCTFail("An empty source must not replace the existing source")
        } catch LXError.incompatible {}
        XCTAssertEqual(source.name, "小熊测试")
    }

    @MainActor
    func testUnresponsiveScriptAndCancellationAreBounded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = LXSource(directory: directory, timeout: .seconds(2), transport: Self.transport)
        do {
            try await source.install("/** @name Busy */\nwhile (true) {}")
            XCTFail("A script must initialize before the deadline")
        } catch LXError.timeout {}
        let pending = Task { try await source.install("/** @name Pending */\nsetTimeout(() => {}, 9000)") }
        try await Task.sleep(for: .milliseconds(80))
        pending.cancel()
        do {
            try await pending.value
            XCTFail("Cancelled installation succeeded")
        } catch is CancellationError {}
        XCTAssertNil(source.name)
    }

    @MainActor
    func testScriptRequestsPreserveNetworkErrorsAndAllowFallback() async throws {
        let script = #"""
        /** @name LX 请求错误分类 */
        const { on, send, request, EVENT_NAMES } = lx;
        on(EVENT_NAMES.request, ({ action, info }) => new Promise((resolve, reject) => {
            const id = info.musicInfo.songmid;
            request('https://api.example.test/' + id, (error, response, body) => {
                if (id === 'fallback' && error) return resolve('[00:01]备用歌词');
                if (action === 'lyric') return resolve(error || response.statusCode !== 200 ? '' : body);
                if (id === 'offline' && error) return resolve('');
                if (error) return reject(error);
                resolve(body);
            });
        }));
        send(EVENT_NAMES.inited, { sources: {
            kw: { type: 'music', actions: ['musicUrl', 'lyric'], qualitys: ['320k'] }
        }});
        """#
        let transport = LXTransport(isPublicHost: { _ in true }, send: { request in
            switch request.url?.lastPathComponent {
            case "dns": throw LXError.dns
            case "timeout": throw URLError(.timedOut)
            case "offline", "fallback": throw URLError(.notConnectedToInternet)
            case "busy": return LXResponse(statusCode: 429, headers: [:], body: "")
            default: return LXResponse(statusCode: 200, headers: [:], body: "")
            }
        })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = LXSource(directory: directory, transport: transport)
        try await source.install(script)
        var item = track
        item.online?.url = nil
        let cases: [(String, LXError)] = [("dns", .dns), ("timeout", .timeout), ("offline", .network),
                                         ("busy", .network), ("empty", .unavailableLyrics)]
        for (id, expected) in cases {
            item.online?.songID = id
            do {
                _ = try await source.lyrics(item)
                XCTFail("Expected a specific lyric failure for \(id)")
            } catch let error as LXError { XCTAssertEqual(error, expected, id) }
        }
        item.online?.songID = "fallback"
        let recovered = try await source.lyrics(item)
        XCTAssertEqual(recovered, "[00:01]备用歌词")
        var config = SourceConfig()
        config.lines = config.lines.filter { $0.id == "kw" }
        for (id, expected) in cases.prefix(3) {
            item.online?.songID = id
            do {
                _ = try await PlaybackResolver.find(item, config: config, lx: source, constrained: false,
                    offline: false, downloadQuality: .exhigh)
                XCTFail("Expected a specific playback failure for \(id)")
            } catch let error as LXError { XCTAssertEqual(error, expected, id) }
        }
    }

    func testProxyDNSAndTransientLookupFailure() async throws {
        actor Lookup {
            var attempts = 0
            func next() -> Bool? {
                attempts += 1
                return attempts == 1 ? nil : LXTransport.acceptsDNSAnswer([198, 18, 10, 4])
            }
        }
        let lookup = Lookup()
        let transport = LXTransport(isPublicHost: { host in
            try await LXTransport.resolveHost(host) { _ in await lookup.next() }
        }, send: { _ in throw URLError(.unsupportedURL) })
        let url = try await transport.checkedURL("https://audio.example.test/song")
        XCTAssertEqual(url.host, "audio.example.test")
        let count = await lookup.attempts
        XCTAssertEqual(count, 2)
        XCTAssertTrue(LXTransport.acceptsDNSAnswer([198, 19, 255, 255]))
        XCTAssertFalse(LXTransport.publicAddress([198, 18, 1, 1]))
        for bytes: [UInt8] in [[10, 1, 2, 3], [127, 255, 0, 1], [172, 16, 0, 1], [192, 168, 0, 1],
                               [169, 254, 1, 1], [0xfc] + Array(repeating: 0, count: 15),
                               [0xfd] + Array(repeating: 0, count: 15)] {
            XCTAssertFalse(LXTransport.acceptsDNSAnswer(bytes))
        }
        do {
            _ = try await LXTransport.resolveHost("audio.example.test") { _ in nil }
            XCTFail("DNS failure must not be accepted or described as a malformed address")
        } catch LXError.dns {
            XCTAssertNotEqual(LXError.dns.localizedDescription, LXError.blocked.localizedDescription)
        }
    }

    func testDownloadRedirectUpgradesHTTPThenRechecksHost() async throws {
        let origin = try XCTUnwrap(URL(string: "https://audio.example.test/song"))
        func redirect(_ location: String) throws -> HTTPURLResponse {
            try XCTUnwrap(HTTPURLResponse(url: origin, statusCode: 302, httpVersion: "HTTP/1.1",
                                          headerFields: ["Location": location]))
        }
        let upgraded = try await Self.transport.checkedRedirect(redirect("http://cdn.example.test:80/a%2Fb?key=a%2Bb"))
        XCTAssertEqual(upgraded.absoluteString, "https://cdn.example.test/a%2Fb?key=a%2Bb")
        let publicDNS = LXTransport(isPublicHost: { _ in true }, send: { _ in throw URLError(.unsupportedURL) })
        for bad in ["http://a:b@cdn.example.test/song", "https://user@cdn.example.test/",
                    "http://10.0.0.1/song", "https://192.168.1.1/", "http://[fc00::1]/",
                    "http://localhost/song", "https://music.local/", "https://198.18.1.2/",
                    "http://172.31.1.1/", "http://169.254.0.1/", "https://[::1]/", "http://127.0.0.2/"] {
            do {
                _ = try await publicDNS.checkedRedirect(redirect(bad))
                XCTFail("Unsafe redirect accepted: \(bad)")
            } catch LXError.blocked {}
        }
    }

    func testRestrictedDestinationsAndRedirects() async throws {
        let transport = LXTransport(isPublicHost: { $0 != "private.example.test" }, send: { _ in
            LXResponse(statusCode: 302, headers: ["location": "https://private.example.test/"], body: "")
        })
        for text in ["file:///private/file", "http://audio.example.test/", "https://user@audio.example.test/",
                     "https://localhost/", "https://test.local/", "https://127.0.0.1/", "https://[::1]/",
                     "https://2130706433/", "https://private.example.test/", "https://bad.test./"] {
            do {
                _ = try await transport.checkedURL(text)
                XCTFail("Accepted \(text)")
            } catch LXError.blocked {}
        }
        for headers in [[:], ["Cookie": "test"], ["Authorization": "test"], ["Host": "test"]] {
            do {
                _ = try await transport.perform(LXRequest(url: "https://api.example.test/", method: "GET",
                                                         headers: headers, body: nil, timeout: 500))
                XCTFail("The request should have been blocked")
            } catch LXError.blocked {}
        }
        for bytes: [UInt8] in [[127, 0, 0, 1], [10, 1, 2, 3], [172, 31, 0, 1], [192, 168, 1, 2],
                               [169, 254, 1, 1], [100, 64, 0, 1], Array(repeating: 0, count: 15) + [1],
                               [0, 100, 255, 155] + Array(repeating: 0, count: 8) + [10, 0, 0, 1]] {
            XCTAssertFalse(LXTransport.publicAddress(bytes))
        }
        XCTAssertTrue(LXTransport.publicAddress([8, 8, 8, 8]))
    }

    @MainActor
    func testWorkerMD5AndBoundedParallelRequests() async throws {
        let script = #"""
        /** @name LX utility fixture */
        const { md5 } = lx.utils.crypto;
        const vectors = [
            ['', 'd41d8cd98f00b204e9800998ecf8427e'],
            ['abc', '900150983cd24fb0d6963f7d28e17f72'],
            ['1234567890'.repeat(8), '57edf4a22be3c955ac49da2e2107b67a'],
            ['小熊音乐🎵', '56a49e1adbe40d349c0d618c82247a7c']
        ];
        if (vectors.some(([text, expected]) => md5(text) !== expected)) throw Error('md5');
        function fetchOne(index) {
            return new Promise(resolve => lx.request('https://api.example.test/' + index,
                (error, _, body) => resolve(error ? error.message : body)));
        }
        lx.on(lx.EVENT_NAMES.request, async () => {
            for (let batch = 0; batch < 3; batch++) {
                const ids = Array.from({length: 8}, (_, i) => batch * 8 + i);
                const active = ids.map(fetchOne);
                if (batch === 0 && await fetchOne(100) !== 'Request limit') throw Error('parallel cap');
                const replies = await Promise.all(active);
                if (replies.some((body, i) => body !== String(ids[i]))) throw Error('request lost');
            }
            if (await fetchOne(101) !== 'Request limit') throw Error('total cap');
            return '[00:01]ok';
        });
        lx.send(lx.EVENT_NAMES.inited, { sources: {
            kw: {type:'music', actions:['musicUrl','lyric'], qualitys:['320k']}
        }});
        """#
        let transport = LXTransport(isPublicHost: { $0 == "api.example.test" }, send: { request in
            let index = try XCTUnwrap(request.url?.lastPathComponent)
            XCTAssertTrue((0..<24).contains(Int(index) ?? -1))
            try await Task.sleep(for: .milliseconds(25))
            return LXResponse(statusCode: 200, headers: [:], body: index)
        })
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = LXSource(directory: dir, transport: transport)
        try await source.install(script)
        let lyrics = try await source.lyrics(track)
        XCTAssertEqual(lyrics, "[00:01]ok")
    }

    @MainActor
    func testCatalogDeclarationsAndHiResScriptQuality() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = LXSource(directory: folder, transport: Self.transport)
        let script = #"""
            /** @name Catalog fixture */
            const { send, on, EVENT_NAMES } = globalThis.lx;
            const sources = {};
            for (const key of ['qs', 'kw', 'kg', 'tx', 'wy']) {
                sources[key] = {type:'music', actions:['musicUrl'],
                    qualities:['128k','320k','flac','flac24bit']};
            }
            on(EVENT_NAMES.request, async ({info}) => {
                if (info.type !== 'flac24bit') throw Error('tier');
                return 'https://audio.example.test/song.flac';
            });
            send(EVENT_NAMES.inited, {sources});
            """#
        try await source.install(script)
        var definition = try LXDefinition(script: script)
        definition.sources = source.sources
        for (id, key) in [("qs","item_id"), ("kw","rid"), ("kg","hash"), ("tx","songmid"), ("wy","id")] {
            var item = track
            item.online = OnlineSong(source: id, songID: "42")
            for tier in [SoundQuality.standard, .exhigh, .lossless, .hires] {
                let request = try definition.request(for: item, quality: tier.lx)
                let info = try XCTUnwrap(request["info"] as? [String: Any])
                let metadata = try XCTUnwrap(info["musicInfo"] as? [String: Any])
                XCTAssertEqual(metadata[key] as? String, "42")
                XCTAssertEqual(info["type"] as? String, tier.lx)
            }
        }
        var settings = SourceConfig()
        settings.lines = settings.lines.filter { $0.id == "tx" }
        var tx = track
        tx.online = OnlineSong(source: "tx", songID: "42")
        let audio = try await PlaybackResolver.find(tx, config: settings, lx: source, constrained: false,
            offline: false, downloadQuality: .hires, verify: { $0 })
        XCTAssertEqual(audio.quality, "hires")
    }

    @MainActor
    func testPublicCatalogFallbackPreservesGuestsAndEdition() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = LXSource(directory: dir)
        var other = track
        other.online = OnlineSong(source: "wy", songID: "123")
        other.artist = "乙、甲"
        other.title = "春风 (Live)"
        var config = SourceConfig()
        config.cacheMB = 0
        for id in ["kw", "kg", "qs", "tx"] {
            var item = track
            item.title = "春风（现场版）（feat. 乙）"
            item.artist = "甲"
            item.online = OnlineSong(source: id, songID: "4")
            let audio = try await PlaybackResolver.find(item, config: config, lx: source, constrained: false,
                offline: false, pool: [other], limitLookup: true, cloud: { key, _ in
                    XCTAssertEqual(key, "123")
                    return .available(URL(string: "https://audio.example.test/song.mp3")!, .exhigh)
                }, verify: { $0 })
            XCTAssertEqual(audio.source, "wy")
            item.duration += 8
            do {
                _ = try await PlaybackResolver.find(item, config: config, lx: source, constrained: false,
                    offline: false, pool: [other], limitLookup: true, cloud: { _, _ in
                        XCTFail("Duration mismatch reached audio lookup")
                        return .unknown
                    })
                XCTFail("Unrelated recording matched")
            } catch PlaybackResolver.Failure.access {}
        }
    }

    func testRejectsInvalidScriptsAndBuildsPlatformMetadata() throws {
        XCTAssertThrowsError(try LXDefinition(script: "/* no name */"))
        XCTAssertThrowsError(try LXDefinition(script: "/** @name large */" + String(repeating: " ", count: 1_048_576)))
        var definition = try LXDefinition(script: Self.sample)
        for (source, key) in [("tx", "strMediaMid"), ("mg", "copyrightId"), ("kg", "hash"), ("wy", "songmid")] {
            definition.sources[source] = ["128k"]
            var item = track
            item.online = OnlineSong(source: source, songID: "42", extra: ["mediaMID": "42"])
            let request = try definition.request(for: item, quality: "128k")
            let info = try XCTUnwrap(request["info"] as? [String: Any])
            let song = try XCTUnwrap(info["musicInfo"] as? [String: Any])
            XCTAssertEqual(song[key] as? String, "42")
            XCTAssertEqual(info["type"] as? String, "128k")
        }
    }
}
