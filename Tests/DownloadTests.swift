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
    private func makeStore(cache: AudioCache = .shared, limit: Int = 1_048_576) -> DownloadStore {
        let transport = LXTransport(isPublicHost: { $0 == "download.invalid" }, send: { _ in
            throw URLError(.unsupportedURL)
        })
        return DownloadStore(directory: root, cache: cache, configuration: configuration,
                             transport: transport, byteLimit: limit)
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
}
