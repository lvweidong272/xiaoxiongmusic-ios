import AVFoundation
import XCTest
@testable import BearMusic

final class OnlineIntegrationTests: XCTestCase {
    @MainActor
    func testAuthorizedEndpointUsesSelectedQualityOnEachOfFiveSources() async throws {
        let endpoint = "https://service.example.org/v1/music/resolve-url"
        let transport = LXTransport(isPublicHost: { $0.hasSuffix(".example.org") }, send: { request in
            XCTAssertEqual(request.url?.absoluteString, endpoint)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let fields = try JSONDecoder().decode(AudioEndpoint.Request.self, from: XCTUnwrap(request.httpBody))
            XCTAssertEqual(fields.rid, "42")
            XCTAssertEqual(fields.level, "lossless")
            return LXResponse(statusCode: 200, headers: [:],
                body: "{\"code\":0,\"data\":{\"url\":\"https://media.example.org/\(fields.source).flac\",\"level\":\"lossless\"}}")
        })
        let lx = LXSource(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        var config = SourceConfig()
        config.audioEndpoint = endpoint
        config.cacheMB = 0
        config.quality = .lossless
        for source in config.active {
            let item = try await PlaybackResolver.find(song(source.id), config: config, lx: lx, constrained: false,
                offline: false, endpointTransport: transport) { $0 }
            XCTAssertEqual(item.source, source.id)
            XCTAssertEqual(item.quality, "lossless")
            XCTAssertEqual(item.url.lastPathComponent, source.id + ".flac")
        }
    }

    @MainActor
    func testAutomaticQualityRespectsConstrainedNetworksAndProviderDowngrade() async throws {
        var config = SourceConfig()
        config.audioEndpoint = "https://service.example.org/v1/music/resolve-url"
        config.cacheMB = 0
        config.lines = config.lines.filter { $0.id == "kw" }
        let lx = LXSource(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        for limited in [false, true] {
            let transport = LXTransport(isPublicHost: { $0.hasSuffix(".example.org") }, send: { request in
                let fields = try JSONDecoder().decode(AudioEndpoint.Request.self, from: XCTUnwrap(request.httpBody))
                XCTAssertEqual(fields.level, limited ? "standard" : "exhigh")
                return LXResponse(statusCode: 200, headers: [:],
                    body: #"{"code":0,"data":{"url":"https://media.example.org/song.mp3","level":"standard","duration":48}}"#)
            })
            let actual = try await PlaybackResolver.find(song("kw"), config: config, lx: lx, constrained: limited,
                offline: false, endpointTransport: transport) { $0 }
            XCTAssertEqual(actual.quality, "standard")
            XCTAssertEqual(actual.label, "标准")
        }
    }

    private func song(_ source: String, id: String = "42") -> Track {
        var item = Track(title: "星海来信", artist: "小熊音乐", album: "", filename: "", duration: 48)
        item.online = OnlineSong(source: source, songID: id)
        return item
    }

    @MainActor
    func testAllPriorityCatalogsCanUseTheSameVerifiedRecordingButNotAnotherEdition() async throws {
        var config = SourceConfig()
        config.cacheMB = 0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lx = LXSource(directory: dir)
        let alternate = song("wy", id: "321")
        let audio = try XCTUnwrap(URL(string: "https://cdn.example.org/song.mp3"))
        for id in ["kw", "kg", "wy", "tx", "qs"] {
            let result = try await PlaybackResolver.find(song(id), config: config, lx: lx,
                constrained: false, offline: false, pool: [alternate], limitLookup: true) { url in
                    XCTAssertEqual(url.scheme, "https")
                    XCTAssertEqual(url.host, "music.163.com")
                    XCTAssertEqual(url.query, id == "wy" ? "id=42.mp3" : "id=321.mp3")
                    return audio
                }
            XCTAssertEqual(result.url, audio)
            XCTAssertEqual(result.source, "wy")
            XCTAssertEqual(result.quality, "native")
            XCTAssertFalse(result.cached)
        }
        var unrelated = alternate
        unrelated.artist = "另一位歌手"
        do {
            _ = try await PlaybackResolver.find(song("qs"), config: config, lx: lx,
                constrained: false, offline: false, pool: [unrelated], limitLookup: true) { _ in
                    XCTFail("Never request a different recording")
                    return audio
                }
            XCTFail("No exact recording should be available")
        } catch PlaybackResolver.Failure.access { }
    }

    @MainActor
    func testOfflineAndDisabledSourcesMakeNoNetworkRequests() async throws {
        var config = SourceConfig()
        config.cacheMB = 0
        config.lines = []
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lx = LXSource(directory: dir)
        for offline in [false, true] {
            do {
                _ = try await PlaybackResolver.find(song("wy"), config: config, lx: lx, constrained: true,
                    offline: offline) { _ in XCTFail("Do not probe"); return nil }
                XCTFail("No cache, offline or disabled")
            } catch PlaybackResolver.Failure.offline { XCTAssertTrue(offline) }
            catch PlaybackResolver.Failure.noSource { XCTAssertFalse(offline) }
        }
    }

    @MainActor
    func testLXQualitySelectionAndFallbackAfterInvalidAudio() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let transport = LXTransport(isPublicHost: { $0 == "audio.example.org" }, send: { _ in
            XCTFail("This fixture only returns an address")
            throw LXError.failed
        })
        let lx = LXSource(directory: dir, transport: transport)
        let code = #"""
        /**
         * @name Quality fixture
         */
        const { on, send, EVENT_NAMES } = lx;
        on(EVENT_NAMES.request, async ({source, info}) => {
          return 'https://audio.example.org/' + source + '/' + info.type + '/song.mp3';
        });
        send(EVENT_NAMES.inited, { sources: {
          kw: {type:'music',actions:['musicUrl'],qualitys:['128k','320k','flac']}
        }});
        """#
        try await lx.install(code)
        var config = SourceConfig()
        config.lines = config.lines.filter { $0.id == "kw" }
        config.cacheMB = 0
        let item = song("kw")
        for limited in [false, true] {
            let result = try await PlaybackResolver.find(item, config: config, lx: lx,
                constrained: limited, offline: false) { $0 }
            XCTAssertEqual(result.url.path, limited ? "/kw/128k/song.mp3" : "/kw/320k/song.mp3")
            XCTAssertEqual(result.quality, limited ? "standard" : "exhigh")
        }
        config.quality = .lossless
        var tried = [String]()
        let result = try await PlaybackResolver.find(item, config: config, lx: lx, constrained: false, offline: false) {
            tried.append($0.path)
            return $0.path.contains("128k") ? $0 : nil
        }
        XCTAssertEqual(tried, ["/kw/flac/song.mp3", "/kw/320k/song.mp3", "/kw/128k/song.mp3"])
        XCTAssertEqual(result.quality, "standard")
    }

    /// This tiny public fixture is our own bundled recording. External availability
    /// is reported separately from the repeatable offline contract tests above.
    @MainActor
    func testPublicFixtureStreamAndCache() async throws {
        let path = "https://raw.githubusercontent.com/lvweidong272/xiaoxiongmusic-ios/" +
            "e34f9c0a4cf1b55075da567af71a9a8391a33f33/BearMusic/Resources/Starlight.m4a"
        let url = try XCTUnwrap(URL(string: path))
        guard let checked = await PlaybackResolver.probe(url) else {
            print("Fixture check unavailable: public media host could not be reached")
            throw XCTSkip("Public media host unavailable")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = AudioCache(directory: dir)
        // Use an actual script, recording ID and requested level on the way
        // to AVPlayer. The fixture and the audio are both owned by this app.
        let selected = song("kw")
        let lx = LXSource(directory: dir.appendingPathComponent("fixture-source"))
        let fixture = """
        /** @name Original recording */
        const { EVENT_NAMES, on, send } = lx;
        on(EVENT_NAMES.request, async ({ source, action, info }) => {
            if (source !== 'kw' || action !== 'musicUrl' || info.musicInfo.songmid !== '42' || info.type !== '320k')
                throw Error('Unexpected request');
            return '\(path)';
        });
        send(EVENT_NAMES.inited, {sources: {
            kw: {type: 'music', actions: ['musicUrl'], qualitys: ['320k']}
        }});
        """
        try await lx.install(fixture)
        var config = SourceConfig()
        config.lines = config.lines.filter { $0.id == "kw" }
        config.cacheMB = 0
        let resolved = try await PlaybackResolver.find(selected, config: config, lx: lx,
                                                       constrained: false, offline: false)
        XCTAssertEqual(resolved.url, checked)
        XCTAssertEqual(resolved.source, "kw")
        XCTAssertEqual(resolved.quality, "exhigh")
        let engine = PlayerEngine()
        defer { engine.stop(); engine.removeWaveformCache(for: selected) }
        engine.preload(selected, url: resolved.url)
        engine.play(selected, url: resolved.url)
        let deadline = ContinuousClock.now + .seconds(25)
        while engine.elapsed < 0.12, engine.errorMessage == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(engine.elapsed, 0, engine.errorMessage ?? "Stream did not advance")
        engine.pause()
        XCTAssertFalse(engine.isPlaying)
        engine.seek(to: 10)
        XCTAssertEqual(engine.elapsed, 10, accuracy: 0.2)
        let copy = try await cache.fetch(resolved.url, id: selected.id, level: resolved.quality, limitMB: 32)
        let hit = await cache.cached(selected.id, level: resolved.quality)
        XCTAssertEqual(hit, copy)
        let file = try AVAudioFile(forReading: copy)
        XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, 48, accuracy: 0.1)
        engine.play(selected, url: copy, startAt: 10, autoplay: false)
        let limit = ContinuousClock.now + .seconds(12)
        while engine.waveform.isEmpty, engine.errorMessage == nil, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(60))
        }
        XCTAssertEqual(engine.waveform.count, WaveformEnvelope.resolution)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.elapsed, 10, accuracy: 0.2)
        print("Fixture check passed: LX install, auto quality, HTTPS playback, pause, seek, offline cache and waveform")
    }
}
