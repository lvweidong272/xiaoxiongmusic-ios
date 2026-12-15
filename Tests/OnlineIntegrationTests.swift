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
    func testRememberedRecordingSkipsRepeatCatalogSearchButRequiresNewStreamPermission() async throws {
        var config = SourceConfig()
        config.cacheMB = 0
        let lx = LXSource(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let media = try XCTUnwrap(URL(string: "https://cdn.example.org/fresh.mp3"))
        var selected = song("kg", id: "source-id")
        let first = try await PlaybackResolver.find(selected, config: config, lx: lx, constrained: false,
            offline: false, pool: [song("wy", id: "9537")], cloud: { id, _ in
                XCTAssertEqual(id, "9537")
                return .available(media, .exhigh)
            }) { $0 }
        selected.alternateCloudID = try XCTUnwrap(first.cloudID)
        let data = try JSONEncoder().encode(selected)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fresh.mp3"))
        let restored = try JSONDecoder().decode(Track.self, from: data)
        var unrelated = song("wy", id: "9538")
        unrelated.title = "Another recording"
        do {
            _ = try await PlaybackResolver.find(restored, config: config, lx: lx, constrained: true,
                offline: false, pool: [unrelated], limitLookup: true,
                cloud: { id, standard in
                    XCTAssertEqual(id, "9537")
                    XCTAssertTrue(standard)
                    return .restricted
                }) { url in XCTFail("A restricted recording must stop before probing"); return url }
            XCTFail("Access to an earlier stream is not transferable")
        } catch PlaybackResolver.Failure.restricted {}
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
                constrained: false, offline: false, pool: [alternate], limitLookup: true,
                cloud: { _, _ in .unknown }) { url in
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
    func testGatewayFailoverUsesTheMatchingRecordingAndKeepsOriginalQuality() async throws {
        var config = SourceConfig()
        config.lines = config.lines.filter { ["kw", "tx", "kg"].contains($0.id) }
        config.cacheMB = 0
        config.audioEndpoint = "https://service.example.org/resolve"
        let transport = LXTransport(isPublicHost: { $0.hasSuffix(".example.org") }, send: { request in
            let fields = try JSONDecoder().decode(AudioEndpoint.Request.self, from: XCTUnwrap(request.httpBody))
            if fields.source == "kw" {
                return LXResponse(statusCode: 200, headers: [:], body: #"{"code":"UNAVAILABLE"}"#)
            }
            XCTAssertEqual(fields.source, "tx")
            XCTAssertEqual(fields.rid, "321")
            XCTAssertEqual(fields.level, "exhigh")
            return LXResponse(statusCode: 200, headers: [:],
                              body: #"{"code":0,"data":{"url":"https://media.example.org/321.mp3","level":"exhigh"}}"#)
        })
        let lx = LXSource(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        var wrong = song("kg")
        wrong.duration = 60
        let result = try await PlaybackResolver.find(song("kw"), config: config, lx: lx,
            constrained: false, offline: false, pool: [wrong, song("tx", id: "321")], limitLookup: true,
            endpointTransport: transport) { $0 }
        XCTAssertEqual(result.source, "tx")
        XCTAssertEqual(result.quality, "exhigh")
    }

    @MainActor
    func testFailedStreamPrefersAnotherLineWithoutReopeningTheBadURL() async throws {
        let old = try XCTUnwrap(URL(string: "https://m801.music.126.net/old.mp3"))
        let fresh = try XCTUnwrap(URL(string: "https://m701.music.126.net/new.mp3"))
        var recovery = PlaybackRecovery()
        XCTAssertTrue(recovery.reject(url: old, source: "kw"))
        var config = SourceConfig()
        config.cacheMB = 0
        config.audioEndpoint = "https://service.example.org/resolve"
        let transport = LXTransport(isPublicHost: { _ in true }, send: { request in
            let fields = try JSONDecoder().decode(AudioEndpoint.Request.self, from: XCTUnwrap(request.httpBody))
            XCTAssertEqual(fields.source, "wy")
            return LXResponse(statusCode: 200, headers: [:], body: #"{"code":"UNAVAILABLE"}"#)
        })
        let lx = LXSource(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let result = try await PlaybackResolver.find(song("kw"), config: config, lx: lx, constrained: true,
            offline: false, pool: [song("wy", id: "123")], failures: recovery,
            endpointTransport: transport, cloud: { id, standard in
                XCTAssertTrue(standard)
                XCTAssertEqual(id, "123")
                return .available(fresh, .standard)
            }) { url in XCTAssertNotEqual(url, old); return url }
        XCTAssertEqual(result.url, fresh)
    }

    @MainActor
    func testExplicitRestrictionDoesNotProbeLegacyLink() async throws {
        var config = SourceConfig()
        config.cacheMB = 0
        let lx = LXSource(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        do {
            _ = try await PlaybackResolver.find(song("wy"), config: config, lx: lx, constrained: false,
                offline: false, cloud: { _, _ in .restricted }) { _ in XCTFail("Restricted recording"); return nil }
            XCTFail("Preview-only tracks should be rejected")
        } catch PlaybackResolver.Failure.restricted { }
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
    func testDownloadReusesMatchingStreamButHonorsExplicitHigherQuality() async throws {
        let track = song("wy", id: "42")
        let lx = LXSource(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let playing = ResolvedAudio(url: URL(string: "https://audio.example.org/live.mp3")!,
                                    quality: "exhigh", source: "wy", cached: false)
        var config = SourceConfig()
        config.quality = .standard
        let reused = try await PlaybackResolver.find(track, config: config, lx: lx, constrained: false,
            offline: false, downloadQuality: .exhigh, playing: playing, cloud: { _, _ in
                XCTFail("Should reuse the verified final URL")
                return .unknown
            }) { url in XCTFail("No new probe needed"); return url }
        XCTAssertEqual(reused.url, playing.url)
        let better = try XCTUnwrap(URL(string: "https://audio.example.org/lossless.flac"))
        let fresh = try await PlaybackResolver.find(track, config: config, lx: lx, constrained: false,
            offline: false, downloadQuality: .lossless, playing: playing, cloud: { _, low in
                XCTAssertFalse(low)
                return .available(better, .lossless)
            }) { $0 }
        XCTAssertEqual(fresh.url, better)
        XCTAssertEqual(fresh.quality, "lossless")
        XCTAssertEqual(config.quality, .standard)
    }

    @MainActor
    func testDownloadDNSFailureDoesNotBecomeARestrictedSong() async throws {
        let transport = LXTransport(isPublicHost: { _ in throw LXError.dns }, send: { _ in
            XCTFail("Do not send before successful resolution")
            throw LXError.failed
        })
        let lx = LXSource(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        var config = SourceConfig()
        config.lines = config.lines.filter { $0.id == "kw" }
        config.audioEndpoint = "https://service.example.org/v1/music/resolve-url"
        do {
            _ = try await PlaybackResolver.find(song("kw"), config: config, lx: lx, constrained: false,
                offline: false, downloadQuality: .lossless, endpointTransport: transport)
            XCTFail("DNS failed")
        } catch LXError.dns {}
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
