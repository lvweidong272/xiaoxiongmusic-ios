import Foundation
import XCTest
@testable import BearMusic

/// No provider credentials, media services or public network are used in these tests.
private final class DownloadFixture: URLProtocol, @unchecked Sendable {
    static let song: Data = {
        // One second of mono 16-bit PCM at 8 kHz.
        var file = Data()
        func append<T: FixedWidthInteger>(_ word: T) {
            withUnsafeBytes(of: word.littleEndian) { file.append(contentsOf: $0) }
        }
        file.append(contentsOf: "RIFF".utf8)
        append(UInt32(16_036))
        file.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(8_000))
        append(UInt32(16_000))
        append(UInt16(2))
        append(UInt16(16))
        file.append(contentsOf: "data".utf8)
        append(UInt32(16_000))
        file.append(Data(repeating: 0, count: 16_000))
        return file
    }()

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "download.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let path = url.lastPathComponent
        var headers = ["Content-Type": "audio/wav"]
        if path != "chunked" { headers["Content-Length"] = String(Self.song.count) }
        if path == "partial" { headers["Content-Range"] = "bytes 0-500/140000" }
        if path == "video" { headers["Content-Type"] = "video/mp4" }
        if path == "too-large" { headers["Content-Length"] = "4294967296" }
        if path == "truncated" { headers["Content-Length"] = String(Self.song.count + 1) }
        let response = HTTPURLResponse(url: url, statusCode: path == "missing" ? 403 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if path == "stall" {
            client?.urlProtocol(self, didLoad: Data(Self.song.prefix(2_000)))
            return
        }
        if path == "bogus" {
            client?.urlProtocol(self, didLoad: Data(repeating: 0, count: Self.song.count))
        } else {
            client?.urlProtocol(self, didLoad: Self.song)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

private actor FixtureDNS {
    var offline = false
    func setOffline(_ offline: Bool) { self.offline = offline }
    func allows(_ host: String) throws -> Bool {
        if offline { throw LXError.dns }
        return host == "download.invalid" || host == "m1.music.126.net"
    }
}

@MainActor
private final class FixtureScheduler: DownloadScheduling {
    var restored = Set<UUID>()
    var transfers: [(token: UUID, url: URL, data: Data?, managed: Bool)] = []
    var preflights = [URL]()
    var status = 200
    var length = 1
    var cancelled = Set<UUID>()
    var pausing = Set<UUID>()
    var processing = 0

    func reconnect(_ tokens: Set<UUID>) { restored = tokens }
    func preflight(_ origin: URL) async throws -> HTTPURLResponse {
        preflights.append(origin)
        return HTTPURLResponse(url: origin, statusCode: status, httpVersion: nil,
                               headerFields: ["Content-Length": String(length)])!
    }
    func start(_ token: UUID, url: URL, resume: Data?, managed: Bool) {
        transfers.append((token, url, resume, managed))
    }
    func pause(_ token: UUID) -> Bool { pausing.insert(token).inserted }
    func cancel(_ token: UUID) { cancelled.insert(token) }
    func handle(_ handler: @escaping () -> Void) { handler() }
    func beginProcessing() { processing += 1 }
    func endProcessing() { processing -= 1 }
}

final class DownloadTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private var configuration: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DownloadFixture.self]
        return config
    }

    @MainActor
    private func makeStore(cache: AudioCache = .shared, limit: Int = 1_048_576,
                           scheduler: DownloadScheduling? = nil, dns: FixtureDNS = FixtureDNS()) -> DownloadStore {
        let transport = LXTransport(isPublicHost: { try await dns.allows($0) }, send: { _ in
            throw URLError(.unsupportedURL)
        })
        return DownloadStore(directory: root, cache: cache, configuration: configuration,
                             transport: transport, byteLimit: limit, scheduler: scheduler)
    }

    private func song(duration: Double = 1) -> Track {
        var track = Track(title: "../自建 / 音乐", artist: "小熊", album: "样例", filename: "", duration: duration)
        track.online = OnlineSong(source: "wy", songID: UUID().uuidString, cover: "private-marker",
                                  lyric: "private-marker", url: "private-marker", extra: ["unused": "private-marker"])
        return track
    }

    private func remote(_ path: String = "audio") -> ResolvedAudio {
        ResolvedAudio(url: URL(string: "https://download.invalid/\(path)?name=private-marker")!,
                      quality: "exhigh", source: "wy", cached: false)
    }

    @MainActor
    private func waitFor(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("The download did not reach its expected state")
        throw URLError(.timedOut)
    }

    @MainActor
    func testReceiptSurvivesRelaunchAndFileIsExcludedFromBackup() async throws {
        let store = makeStore()
        let track = song()
        store.start(track) { _ in self.remote() }
        store.start(track) { _ in XCTFail("A duplicate must not resolve again"); return self.remote() }
        try await waitFor { store.jobs.isEmpty }
        XCTAssertEqual(store.trackIDs, [track.id])
        XCTAssertEqual(store.bytesUsed, DownloadFixture.song.count)
        let url = try XCTUnwrap(store.url(for: track.id))
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, track.id.uuidString)
        XCTAssertEqual(url.lastPathComponent, "Audio.wav")
        XCTAssertEqual(try Data(contentsOf: url), DownloadFixture.song)
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let receipt = url.deletingLastPathComponent().appendingPathComponent("Receipt.json")
        let text = try String(contentsOf: receipt, encoding: .utf8)
        XCTAssertFalse(text.contains("private-marker"))
        XCTAssertFalse(text.contains("https://"))
        let restored = makeStore()
        XCTAssertEqual(restored.audio(for: track.id)?.quality, "exhigh")
        XCTAssertEqual(restored.audio(for: track.id)?.cached, true)
        var anotherResult = song()
        anotherResult.online = track.online
        XCTAssertEqual(restored.audio(for: anotherResult)?.url, url)
        restored.remove(track.id)
        XCTAssertTrue(restored.trackIDs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(makeStore().audio(for: track))
    }

    @MainActor
    func testReceiptIndexRestoresLegacyMatchesAndDropsDeletedFiles() async throws {
        let store = makeStore()
        let track = song()
        store.start(track) { _ in self.remote() }
        try await waitFor { store.jobs.isEmpty }
        let file = try XCTUnwrap(store.url(for: track.id))
        let receipt = file.deletingLastPathComponent().appendingPathComponent("Receipt.json")
        var legacy = try XCTUnwrap(store.item(for: track))
        legacy.duration = nil
        try JSONEncoder().encode(legacy).write(to: receipt)
        let restored = makeStore()
        var sameSource = song()
        sameSource.online = track.online
        sameSource.title = "编辑后的标题"
        XCTAssertEqual(restored.audio(for: sameSource)?.url, file)
        let alternate = song()
        XCTAssertNil(restored.audio(for: alternate))
        var library = MusicLibrary()
        library.add([track])
        restored.restoreDurations(from: library)
        XCTAssertEqual(restored.audio(for: alternate)?.url, file)
        XCTAssertNil(restored.audio(for: song(duration: 12)))
        var otherArtist = alternate
        otherArtist.artist = "不同歌手"
        XCTAssertNil(restored.audio(for: otherArtist))
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(restored.audio(for: alternate))
        XCTAssertNil(restored.audio(for: sameSource))
        restored.remove(track.id)
        XCTAssertTrue(restored.trackIDs.isEmpty)
    }

    @MainActor
    func testFailedGETRetrySkipsExpiredPlayingURLAndDownloadsFreshOffer() async throws {
        var track = song()
        track.online = OnlineSong(source: "wy", songID: "42")
        let store = makeStore()
        let lx = LXSource(directory: root)
        let expired = remote("missing") // The fixture returns HTTP 403 for this path.
        let fresh = remote("audio")
        var config = SourceConfig()
        config.lines = config.lines.filter { $0.id == "wy" }
        store.start(track) { song in
            try await PlaybackResolver.find(song, config: config, lx: lx, constrained: false, offline: false,
                downloadQuality: .exhigh, playing: expired, cloud: { _, _ in
                    XCTFail("The initial request should reuse the playing URL")
                    return .unknown
                })
        }
        try await waitFor { store.job(for: track)?.error != nil }
        XCTAssertTrue(store.items.isEmpty)
        let retry = store.job(for: track)?.error != nil
        store.start(track) { song in
            try await PlaybackResolver.find(song, config: config, lx: lx, constrained: false, offline: false,
                downloadQuality: .exhigh, playing: expired, forceRefresh: retry, cloud: { id, _ in
                    XCTAssertEqual(id, "42")
                    return .available(fresh.url, .exhigh)
                }, verify: { url in
                    XCTAssertEqual(url, fresh.url)
                    return url
                })
        }
        try await waitFor { store.jobs.isEmpty }
        let saved = try XCTUnwrap(store.url(for: track.id))
        XCTAssertEqual(try Data(contentsOf: saved), DownloadFixture.song)
    }

    @MainActor
    func testLosslessDownloadWinsAcrossCatalogIDsAndOnlineQualityChanges() async throws {
        let store = makeStore()
        let track = song()
        store.start(track, quality: .hires) { _ in
            ResolvedAudio(url: self.remote().url, quality: "lossless", source: "wy", cached: false)
        }
        try await waitFor { store.jobs.isEmpty }
        let remoteMatch = song()
        let local = try XCTUnwrap(store.audio(for: remoteMatch))
        XCTAssertEqual(local.url, store.url(for: track.id))
        XCTAssertEqual(local.label, "本地 · 无损")
        XCTAssertNil(store.audio(for: song(duration: 2)))
        let lx = LXSource(directory: root)
        var config = SourceConfig()
        for level in [SoundQuality.exhigh, .hires, .standard, .auto] {
            config.quality = level
            let result = try await PlaybackResolver.find(remoteMatch, config: config, lx: lx,
                constrained: false, offline: false, downloaded: local, cloud: { _, _ in
                    XCTFail("The saved recording must win before network resolution")
                    return .unknown
                }) { url in XCTFail("Must not probe the network"); return url }
            XCTAssertEqual(result.url, local.url)
            XCTAssertEqual(result.quality, "lossless")
            XCTAssertTrue(result.downloaded)
        }
    }

    @MainActor
    func testDownloadedCacheCopySurvivesCacheClearAndRemovalIsScoped() async throws {
        let cache = AudioCache(directory: root, configuration: configuration)
        let store = makeStore(cache: cache)
        let track = song()
        let cached = try await cache.fetch(remote().url, id: track.id, level: "exhigh", limitMB: 1)
        store.start(track) { _ in ResolvedAudio(url: cached, quality: "exhigh", source: "wy", cached: true) }
        try await waitFor { store.jobs.isEmpty }
        let url = try XCTUnwrap(store.url(for: track.id))
        XCTAssertNotEqual(url, cached)
        await cache.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cached.path))
        XCTAssertEqual(try Data(contentsOf: url), DownloadFixture.song)
        XCTAssertTrue(makeStore().contains(track.id))
        let sibling = root.appendingPathComponent("untouched.txt")
        try Data("untouched".utf8).write(to: sibling)
        store.remove(track.id)
        XCTAssertEqual(try String(contentsOf: sibling, encoding: .utf8), "untouched")
    }

    @MainActor
    func testProgressCancellationAndRetryCannotPublishAnOldJob() async throws {
        let store = makeStore()
        let track = song()
        store.start(track) { _ in self.remote("stall") }
        try await waitFor { store.job(for: track)?.bytes == 2_000 }
        let fraction = try XCTUnwrap(store.job(for: track)?.fraction)
        XCTAssertGreaterThan(fraction, 0)
        XCTAssertLessThan(fraction, 1)
        XCTAssertFalse(store.contains(track.id))
        store.cancel(track.id)
        XCTAssertTrue(store.jobs.isEmpty)
        store.start(track) { _ in self.remote("missing") }
        try await waitFor { store.job(for: track)?.error != nil }
        XCTAssertFalse(store.contains(track.id))
        store.start(track) { _ in self.remote("chunked") }
        try await waitFor { store.jobs.isEmpty }
        XCTAssertTrue(store.contains(track.id))
        XCTAssertEqual(store.items.count, 1)
        let parent = try XCTUnwrap(store.url(for: track.id)).deletingLastPathComponent().deletingLastPathComponent()
        try await waitFor {
            let files = try? FileManager.default.contentsOfDirectory(atPath: parent.path)
            return files == [track.id.uuidString]
        }
    }

    @MainActor
    func testRejectsPreviewsPartialFilesOverrunsAndArbitraryLocalFiles() async throws {
        let store = makeStore()
        let track = song()
        for path in ["partial", "video", "bogus", "too-large", "truncated"] {
            store.start(track) { _ in self.remote(path) }
            try await waitFor { store.job(for: track)?.error != nil }
            XCTAssertFalse(store.contains(track.id), path)
            store.cancel(track.id)
        }
        let preview = song(duration: 180)
        store.start(preview) { _ in self.remote() }
        try await waitFor { store.job(for: preview)?.error != nil }
        XCTAssertTrue(store.items.isEmpty)
        let tooSmall = makeStore(limit: 10_000)
        tooSmall.start(track) { _ in self.remote("chunked") }
        try await waitFor { tooSmall.job(for: track)?.error != nil }
        XCTAssertTrue(tooSmall.items.isEmpty)
        let other = root.appendingPathComponent("other.wav")
        try DownloadFixture.song.write(to: other)
        store.start(track) { _ in ResolvedAudio(url: other, quality: "exhigh", source: "wy", cached: true) }
        try await waitFor { store.job(for: track)?.error != nil }
        XCTAssertTrue(makeStore().items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: other), DownloadFixture.song)
    }

    @MainActor
    func testMissingOrCorruptFilesDoNotMasqueradeAsAvailable() async throws {
        let store = makeStore()
        let track = song()
        store.start(track) { _ in self.remote() }
        try await waitFor { store.jobs.isEmpty }
        let url = try XCTUnwrap(store.url(for: track.id))
        try Data([1, 2]).write(to: url)
        XCTAssertNil(store.audio(for: track))
        XCTAssertTrue(makeStore().items.isEmpty)
        store.start(track) { _ in self.remote() }
        try await waitFor { store.jobs.isEmpty }
        XCTAssertEqual(try Data(contentsOf: url), DownloadFixture.song)
        try FileManager.default.removeItem(at: url)
        XCTAssertFalse(store.contains(track.id))
        XCTAssertTrue(makeStore().items.isEmpty)
    }

    @MainActor
    func testCancelledResolutionAndLocalSongsCannotTriggerDownloads() async throws {
        let store = makeStore()
        let track = song()
        store.start(track) { _ in
            try? await Task.sleep(for: .milliseconds(150))
            return self.remote()
        }
        await Task.yield()
        store.remove(track.id)
        var local = song()
        local.online = nil
        store.start(local) { _ in XCTFail("Local music never needs network resolution"); return self.remote() }
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertTrue(store.jobs.isEmpty)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(makeStore().trackIDs.isEmpty)
        XCTAssertNotNil(store.message)
    }

    private func resumeFixture(_ url: String = "https://download.invalid/audio") throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: [
            "NSURLSessionDownloadURL": url,
            "NSURLSessionResumeCurrentRequest": Data([1, 2, 3])
        ], format: .binary, options: 0)
    }

    @MainActor
    func testBackgroundPauseRelaunchResumeAndPublish() async throws {
        let driver = FixtureScheduler()
        let store = makeStore(scheduler: driver)
        let track = song()
        store.start(track, quality: .lossless) { _ in self.remote() }
        try await waitFor { driver.transfers.count == 1 }
        let first = driver.transfers[0].token
        store.progress(first, bytes: 2000, total: DownloadFixture.song.count)
        store.pause(track.id)
        XCTAssertEqual(store.jobs.first?.phase, .pausing)
        XCTAssertTrue(driver.pausing.contains(first))
        let resume = try resumeFixture()
        store.interrupted(first, status: 200, data: resume, error: CancellationError(), paused: true)
        let next = FixtureScheduler()
        let restored = makeStore(scheduler: next)
        XCTAssertEqual(restored.jobs.first?.phase, .paused)
        XCTAssertEqual(restored.jobs.first?.bytes, 2000)
        restored.start(track, quality: .lossless) { _ in
            XCTFail("A usable checkpoint must bypass resolution")
            return self.remote()
        }
        try await waitFor { next.transfers.count == 1 }
        let transfer = next.transfers[0]
        XCTAssertNotEqual(first, transfer.token)
        XCTAssertEqual(transfer.data, resume)
        restored.interrupted(first, status: 403, data: nil, error: URLError(.cancelled))
        XCTAssertEqual(restored.jobs.first?.token, transfer.token)
        let file = root.appendingPathComponent("download.tmp")
        try DownloadFixture.song.write(to: file)
        let count = DownloadFixture.song.count
        let response = try XCTUnwrap(HTTPURLResponse(url: transfer.url, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Type":"audio/wav", "Content-Range":"bytes 2000-\(count - 1)/\(count)"]))
        restored.received(transfer.token, file: file, response: response)
        try await waitFor { restored.jobs.isEmpty }
        XCTAssertEqual(restored.audio(for: track)?.quality, "exhigh")
        XCTAssertEqual(next.processing, 0)
        XCTAssertTrue(DownloadJournal(root: root).jobs().isEmpty)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.url(for: track.id))), DownloadFixture.song)
    }

    @MainActor
    func testInterruptedResumeExpiresAndRefreshIsBounded() async throws {
        let driver = FixtureScheduler()
        let store = makeStore(scheduler: driver)
        let track = song()
        var refreshes = 0
        store.freshAudio = { _, quality, rejected in
            XCTAssertEqual(rejected?.lastPathComponent, "audio")
            XCTAssertEqual(quality, .hires)
            refreshes += 1
            return self.remote("fresh")
        }
        store.start(track, quality: .hires) { _ in self.remote() }
        try await waitFor { driver.transfers.count == 1 }
        let data = try resumeFixture()
        store.interrupted(driver.transfers[0].token, status: nil, data: data, error: URLError(.networkConnectionLost))
        XCTAssertEqual(store.jobs.first?.hasResumeData, true)
        store.start(track, quality: .hires) { _ in XCTFail("Resume expected"); return self.remote() }
        try await waitFor { driver.transfers.count == 2 }
        XCTAssertEqual(driver.transfers.last?.data, data)
        store.interrupted(driver.transfers[1].token, status: 403, data: data, error: URLError(.badServerResponse))
        try await waitFor { driver.transfers.count == 3 }
        XCTAssertEqual(driver.transfers.last?.url.lastPathComponent, "fresh")
        XCTAssertNil(driver.transfers.last?.data)
        store.interrupted(driver.transfers[2].token, status: 410, data: data, error: URLError(.badServerResponse))
        XCTAssertEqual(store.jobs.first?.phase, .failed)
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(driver.processing, 0)
    }

    @MainActor
    func testReconnectOrphanedTaskAndCancelDoNotPublish() async throws {
        let driver = FixtureScheduler()
        let original = makeStore(scheduler: driver)
        let track = song()
        original.start(track) { _ in self.remote() }
        try await waitFor { !driver.transfers.isEmpty }
        let token = driver.transfers[0].token
        let next = FixtureScheduler()
        let restored = makeStore(scheduler: next)
        XCTAssertEqual(next.restored, [token])
        restored.restoreMissing([token])
        XCTAssertEqual(restored.jobs.first?.phase, .paused)
        restored.start(track) { _ in self.remote("retry") }
        try await waitFor { !next.transfers.isEmpty }
        restored.cancel(track.id)
        XCTAssertTrue(next.cancelled.contains(next.transfers[0].token))
        restored.interrupted(next.transfers[0].token, status: nil, data: try resumeFixture(), error: CancellationError())
        XCTAssertTrue(restored.jobs.isEmpty)
        XCTAssertTrue(DownloadJournal(root: root).jobs().isEmpty)
    }

    @MainActor
    func testRejectedResumeWithoutNewCheckpointRestartsWithFreshURL() async throws {
        let driver = FixtureScheduler()
        let store = makeStore(scheduler: driver)
        let track = song()
        store.freshAudio = { _, _, _ in self.remote("new") }
        store.start(track) { _ in self.remote() }
        try await waitFor { driver.transfers.count == 1 }
        store.interrupted(driver.transfers[0].token, status: nil, data: try resumeFixture(), error: URLError(.timedOut))
        store.start(track) { _ in XCTFail("Resume expected"); return self.remote() }
        try await waitFor { driver.transfers.count == 2 }
        store.interrupted(driver.transfers[1].token, status: nil, data: nil, error: URLError(.cannotOpenFile))
        try await waitFor { driver.transfers.count == 3 }
        XCTAssertNil(driver.transfers[2].data)
        XCTAssertEqual(driver.transfers[2].url.lastPathComponent, "new")
        XCTAssertEqual(store.jobs.first?.bytes, 0)
        store.cancel(track.id)
    }

    @MainActor
    func testRelaunchAcceptsCompletionAfterEmptySystemTaskSnapshot() async throws {
        let driver = FixtureScheduler()
        let store = makeStore(scheduler: driver)
        let track = song()
        store.start(track) { _ in self.remote() }
        try await waitFor { !driver.transfers.isEmpty }
        let transfer = driver.transfers[0]
        let restored = makeStore(scheduler: FixtureScheduler())
        restored.restoreMissing([transfer.token])
        let file = root.appendingPathComponent("late.tmp")
        try DownloadFixture.song.write(to: file)
        let response = try XCTUnwrap(HTTPURLResponse(url: transfer.url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type":"audio/wav"]))
        restored.received(transfer.token, file: file, response: response)
        try await waitFor { restored.jobs.isEmpty }
        XCTAssertEqual(restored.audio(for: track)?.quality, "exhigh")
    }

    @MainActor
    func testDNSBeforeResumePreservesCheckpointAndDoesNotRefresh() async throws {
        let driver = FixtureScheduler()
        let dns = FixtureDNS()
        let store = makeStore(scheduler: driver, dns: dns)
        let track = song()
        store.freshAudio = { _, _, _ in XCTFail("DNS is not an expired offer"); return self.remote() }
        store.start(track) { _ in self.remote() }
        try await waitFor { driver.transfers.count == 1 }
        let token = driver.transfers[0].token
        let data = try resumeFixture()
        store.progress(token, bytes: 2048, total: DownloadFixture.song.count)
        store.interrupted(token, status: nil, data: data, error: CancellationError(), paused: true)
        await dns.setOffline(true)
        store.start(track) { _ in XCTFail("Must reuse checkpoint"); return self.remote() }
        try await waitFor { store.jobs.first?.phase == .failed }
        XCTAssertEqual(driver.transfers.count, 1)
        XCTAssertTrue(try XCTUnwrap(store.jobs.first).hasResumeData)
        let restored = makeStore(scheduler: driver, dns: dns)
        XCTAssertEqual(restored.jobs.first?.bytes, 2048)
        await dns.setOffline(false)
        restored.start(track) { _ in XCTFail("Must reuse checkpoint"); return self.remote() }
        try await waitFor { driver.transfers.count == 2 }
        XCTAssertEqual(driver.transfers.last?.data, data)
        restored.interrupted(driver.transfers[1].token, status: nil, data: nil, error: URLError(.notConnectedToInternet))
        XCTAssertEqual(DownloadJournal(root: root).resumeData(for: try XCTUnwrap(restored.jobs.first), quality: .exhigh), data)
        restored.cancel(track.id)
    }

    @MainActor
    func testOfflineCompletionRetainsBodyAndRetriesOnlyVerificationAfterRelaunch() async throws {
        let driver = FixtureScheduler()
        let dns = FixtureDNS()
        let store = makeStore(scheduler: driver, dns: dns)
        let track = song()
        store.start(track) { _ in self.remote() }
        try await waitFor { driver.transfers.count == 1 }
        let transfer = driver.transfers[0]
        let file = root.appendingPathComponent("offline.tmp")
        try DownloadFixture.song.write(to: file)
        let response = try XCTUnwrap(HTTPURLResponse(url: transfer.url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type":"audio/wav"]))
        await dns.setOffline(true)
        store.received(transfer.token, file: file, response: response)
        try await waitFor { store.jobs.first?.phase == .failed }
        XCTAssertEqual(driver.processing, 0)
        XCTAssertNil(store.audio(for: track))
        let journal = DownloadJournal(root: root)
        XCTAssertEqual(try Data(contentsOf: journal.pending(track.id)), DownloadFixture.song)
        XCTAssertEqual(journal.jobs().first?.pendingHost, "download.invalid")
        let restored = makeStore(scheduler: driver, dns: dns)
        XCTAssertEqual(restored.jobs.first?.fraction, 1)
        await dns.setOffline(false)
        restored.start(track) { _ in XCTFail("No need for a new URL"); return self.remote() }
        try await waitFor { restored.jobs.isEmpty }
        XCTAssertEqual(driver.transfers.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.url(for: track.id))), DownloadFixture.song)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.pending(track.id).path))
        XCTAssertTrue(journal.jobs().isEmpty)
    }

    @MainActor
    func testExpiredGETExcludesRepeatedOfferBeforeProbeAndPublishesBackup() async throws {
        for status in [403, 410] {
            let driver = FixtureScheduler()
            let store = makeStore(scheduler: driver)
            var track = song()
            track.online = OnlineSong(source: "wy", songID: "42")
            let old = remote("expired")
            let fresh = remote("backup")
            let lx = LXSource(directory: root)
            var config = SourceConfig()
            config.lines = config.lines.filter { $0.id == "wy" }
            store.freshAudio = { song, quality, rejected in
                XCTAssertEqual(rejected, old.url)
                return try await PlaybackResolver.find(song, config: config, lx: lx, constrained: false,
                    offline: false, ignoring: rejected, downloadQuality: quality, forceRefresh: true,
                    cloud: { _, standard in
                        standard ? .available(fresh.url, .standard) : .available(old.url, .exhigh)
                    }, verify: { url in
                        // Even a successful Range probe may not revive the failed GET.
                        XCTAssertEqual(url, fresh.url)
                        return url
                    })
            }
            store.start(track) { _ in old }
            try await waitFor { driver.transfers.count == 1 }
            let file = root.appendingPathComponent("response.tmp")
            try Data().write(to: file)
            let error = try XCTUnwrap(HTTPURLResponse(url: old.url, statusCode: status, httpVersion: nil, headerFields: nil))
            store.received(driver.transfers[0].token, file: file, response: error)
            try await waitFor { driver.transfers.count == 2 }
            let backup = driver.transfers[1]
            XCTAssertEqual(backup.url, fresh.url)
            try DownloadFixture.song.write(to: file)
            let success = try XCTUnwrap(HTTPURLResponse(url: backup.url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type":"audio/wav"]))
            store.received(backup.token, file: file, response: success)
            try await waitFor { store.jobs.isEmpty }
            XCTAssertEqual(store.audio(for: track)?.quality, "standard")
            store.remove(track.id)
        }
    }

    @MainActor
    func testOnlyDirectCloudUsesSystemAndRedirectRemainsControlledOnResume() async throws {
        let driver = FixtureScheduler()
        let store = makeStore(limit: 512 * 1024 * 1024, scheduler: driver)
        let track = song()
        let url = URL(string: "https://m1.music.126.net/song.mp3")!
        let scripted = ResolvedAudio(url: url, quality: "exhigh", source: "wy", cached: false)
        var direct = scripted
        direct.directCloudOffer = true
        store.start(track) { _ in scripted }
        try await waitFor { driver.transfers.count == 1 }
        XCTAssertFalse(driver.transfers[0].managed)
        XCTAssertTrue(driver.preflights.isEmpty)
        store.cancel(track.id)
        driver.length = 512 * 1024 * 1024 + 1
        store.start(track) { _ in direct }
        try await waitFor { store.jobs.first?.phase == .failed }
        XCTAssertTrue(store.jobs.first?.error?.contains("512 MB") == true)
        XCTAssertEqual(driver.transfers.count, 1)
        driver.length = 512 * 1024 * 1024
        store.start(track) { _ in direct }
        try await waitFor { driver.transfers.count == 2 }
        XCTAssertTrue(driver.transfers[1].managed)
        XCTAssertTrue(store.acceptsSystemTask(driver.transfers[1].token, url: url))
        XCTAssertFalse(store.acceptsSystemTask(driver.transfers[1].token, url: remote().url))
        store.cancel(track.id)
        driver.status = 302
        store.start(track) { _ in direct }
        try await waitFor { driver.transfers.count == 3 }
        XCTAssertFalse(driver.transfers[2].managed)
        let data = try resumeFixture(url.absoluteString)
        store.interrupted(driver.transfers[2].token, status: nil, data: data, error: CancellationError(), paused: true)
        driver.status = 200
        store.start(track) { _ in XCTFail("Resume expected"); return scripted }
        try await waitFor { driver.transfers.count == 4 }
        XCTAssertEqual(driver.transfers.last?.data, data)
        XCTAssertFalse(driver.transfers[3].managed)
        XCTAssertEqual(driver.preflights.count, 3)
        store.cancel(track.id)
    }

    @MainActor
    func testControlledRedirectValidatesActualHopAndKeepsOnlyResumeHeaders() async throws {
        let dns = FixtureDNS()
        let transport = LXTransport(isPublicHost: { try await dns.allows($0) }, send: { _ in throw LXError.network })
        let origin = remote().url
        func redirect(_ target: String) -> HTTPURLResponse {
            HTTPURLResponse(url: origin, statusCode: 302, httpVersion: nil, headerFields: ["Location":target])!
        }
        var request = URLRequest(url: origin)
        request.setValue("bytes=2048-", forHTTPHeaderField: "Range")
        request.setValue("opaque", forHTTPHeaderField: "Authorization")
        let response = redirect("http://download.invalid/music")
        let next = try await DownloadRedirect.request(response, hop: 0, transport: transport, original: request)
        XCTAssertEqual(next.url?.absoluteString, "https://download.invalid/music")
        XCTAssertEqual(next.value(forHTTPHeaderField: "Range"), "bytes=2048-")
        XCTAssertNil(next.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(next.httpShouldHandleCookies)
        for (hop, bad) in [(1, redirect("https://127.0.0.1/private")), (2, redirect("https://denied.invalid/")), (3, response)] {
            do {
                _ = try await DownloadRedirect.request(bad, hop: hop, transport: transport)
                XCTFail("Unsafe redirect or excessive hop")
            } catch LXError.blocked {}
        }
        await dns.setOffline(true)
        do {
            _ = try await DownloadRedirect.request(response, hop: 0, transport: transport)
            XCTFail("DNS unavailable")
        } catch LXError.dns {}
    }
}
