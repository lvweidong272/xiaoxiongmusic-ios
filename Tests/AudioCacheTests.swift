import XCTest
@testable import BearMusic

/// Serve a small, deterministic PCM song entirely inside URLSession. Each test
/// uses a private URL namespace, so parallel tests do not share counters.
private final class CacheFixture: URLProtocol, @unchecked Sendable {
    private final class Counts: @unchecked Sendable {
        private let lock = NSLock()
        private var values = [URL: Int]()

        func increment(_ url: URL) {
            lock.lock()
            defer { lock.unlock() }
            values[url, default: 0] += 1
        }

        func read(_ url: URL) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return values[url, default: 0]
        }
    }

    private static let started = Counts()
    private static let stopped = Counts()
    static func starts(_ url: URL) -> Int { started.read(url) }
    static func stops(_ url: URL) -> Int { stopped.read(url) }

    static let song: Data = {
        var data = Data()
        func word(_ number: UInt16) {
            withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) }
        }
        func size(_ number: UInt32) {
            withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        size(400_036)
        data.append(contentsOf: "WAVEfmt ".utf8)
        size(16)
        word(1)
        word(1)
        size(16_000)
        size(32_000)
        word(2)
        word(16)
        data.append(contentsOf: "data".utf8)
        size(400_000)
        data.append(Data(repeating: 0, count: 400_000))
        return data
    }()

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "cache.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.started.increment(url)
        let name = url.lastPathComponent
        if name == "stall" { return }
        let type = name == "video" ? "video/mp4" : "application/octet-stream"
        var headers = ["Content-Type": type]
        if name == "large" { headers["Content-Length"] = "50000000" }
        if name == "truncated" { headers["Content-Length"] = "500000" }
        let response = HTTPURLResponse(url: url, statusCode: name == "missing" ? 404 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if name == "manifest" {
            client?.urlProtocol(self, didLoad: Data("#EXTM3U\n#EXTINF:5,\npart.ts".utf8))
        } else {
            for _ in 0..<(name == "chunked" ? 3 : 1) {
                client?.urlProtocol(self, didLoad: Self.song)
            }
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if let url = request.url { Self.stopped.increment(url) }
    }
}

final class AudioCacheTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let base = URL(string: "https://cache.invalid/")!.appendingPathComponent(UUID().uuidString)

    private func makeCache() -> AudioCache {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CacheFixture.self]
        return AudioCache(directory: directory, configuration: configuration)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testResizingAndRemovingOnlyOneSong() async throws {
        let cache = makeCache()
        let first = UUID(), second = UUID()
        let link = base.appendingPathComponent("song")
        for level in ["native", "standard"] {
            _ = try await cache.fetch(link, id: first, level: level, limitMB: 2)
        }
        _ = try await cache.fetch(link, id: second, level: "native", limitMB: 2)
        let before = await cache.trackIDs()
        XCTAssertEqual(before, [first, second])
        try await cache.adjustLimit(1)
        let size = await cache.sizeMB()
        XCTAssertLessThanOrEqual(size, 1)
        await cache.remove(first)
        let after = await cache.trackIDs()
        XCTAssertEqual(after, [second])
        let file = await cache.cached(second, level: "native")
        XCTAssertNotNil(file)
    }

    func testDeduplicationOfflineLookupAndClear() async throws {
        let cache = makeCache()
        let id = UUID()
        let url = base.appendingPathComponent("song")
        let level = "../无损"
        async let a = cache.fetch(url, id: id, level: level, limitMB: 1)
        async let b = cache.fetch(url, id: id, level: level, limitMB: 1)
        let (first, second) = try await (a, b)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.pathExtension, "wav")
        XCTAssertEqual(try Data(contentsOf: first), CacheFixture.song)
        XCTAssertEqual(CacheFixture.starts(url), 1)
        let other = makeCache()
        let reused = await other.cached(id, level: level)
        XCTAssertEqual(reused, first)
        let size = await other.sizeMB()
        let ids = await other.trackIDs()
        XCTAssertEqual(ids, [id])
        XCTAssertEqual(size, Double(CacheFixture.song.count) / 1_048_576, accuracy: 0.000001)
        let unrelated = directory.appendingPathComponent("imported-file")
        try Data([7]).write(to: unrelated)
        await other.clear()
        let gone = await cache.cached(id, level: level)
        XCTAssertNil(gone)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }

    func testQualityKeysAndLeastRecentlyUsedEviction() async throws {
        let cache = makeCache()
        let id = UUID()
        let url = base.appendingPathComponent("song")
        let low = try await cache.fetch(url, id: id, level: "low", limitMB: 1)
        let high = try await cache.fetch(url, id: id, level: "high", limitMB: 1)
        XCTAssertNotEqual(low, high)
        _ = await cache.cached(id, level: "low")
        _ = try await cache.fetch(url, id: UUID(), level: "low", limitMB: 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: low.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: high.path))
        let size = await cache.sizeMB()
        XCTAssertLessThanOrEqual(size, 1)
    }

    func testRejectsPlaylistsVideoIncompleteAndOversizedResponses() async throws {
        let cache = makeCache()
        let names = ["list.m3u8", "video", "manifest", "missing", "large", "chunked", "truncated"]
        var urls = names.map { base.appendingPathComponent($0) }
        urls.append(try XCTUnwrap(URL(string: "http://cache.invalid/song")))
        for url in urls {
            do {
                _ = try await cache.fetch(url, id: UUID(), level: "high", limitMB: 1)
                XCTFail("Unexpected cache entry for \(url.lastPathComponent)")
            } catch {}
        }
        let size = await cache.sizeMB()
        XCTAssertEqual(size, 0)
        XCTAssertEqual(CacheFixture.starts(urls[0]), 0)
    }

    func testDisabledAndInvalidQualityDoNotStartTransfers() async throws {
        let cache = makeCache()
        let url = base.appendingPathComponent("song")
        for (level, limit) in [("standard", 0), ("standard", -1), ("", 1), (String(repeating: "a", count: 100), 1)] {
            do {
                _ = try await cache.fetch(url, id: UUID(), level: level, limitMB: limit)
                XCTFail("Invalid cache request succeeded")
            } catch {}
        }
        XCTAssertEqual(CacheFixture.starts(url), 0)
    }

    func testLastCancellationStopsNetworkAndClearAllowsImmediateReplacement() async throws {
        let cache = makeCache()
        let id = UUID()
        let url = base.appendingPathComponent("stall")
        let first = Task { try await cache.fetch(url, id: id, level: "high", limitMB: 1) }
        try await waitUntil { CacheFixture.starts(url) == 1 }
        let joined = Task { try await cache.fetch(url, id: id, level: "high", limitMB: 1) }
        try await Task.sleep(for: .milliseconds(50))
        joined.cancel()
        do {
            _ = try await joined.value
            XCTFail("Cancelled waiter completed")
        } catch is CancellationError {}
        XCTAssertEqual(CacheFixture.starts(url), 1)
        XCTAssertEqual(CacheFixture.stops(url), 0)
        first.cancel()
        do {
            _ = try await first.value
            XCTFail("Cancelled request completed")
        } catch is CancellationError {}
        try await waitUntil { CacheFixture.stops(url) == 1 }
        let second = Task { try await cache.fetch(url, id: id, level: "high", limitMB: 1) }
        try await waitUntil { CacheFixture.starts(url) == 2 }
        await cache.clear()
        let fresh = try await cache.fetch(base.appendingPathComponent("song"), id: id, level: "high", limitMB: 1)
        do {
            _ = try await second.value
            XCTFail("Cleared request completed")
        } catch is CancellationError {}
        let reused = await cache.cached(id, level: "high")
        XCTAssertEqual(reused, fresh)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }
}
