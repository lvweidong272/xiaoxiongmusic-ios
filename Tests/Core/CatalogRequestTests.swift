import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

private actor LoadCounter {
    var count = 0
    func load() async throws -> CatalogRequests.Page {
        count += 1
        try await Task.sleep(for: .milliseconds(30))
        let track = Track(title: "Example", artist: "", album: "", filename: "", duration: 5)
        return CatalogRequests.Page(data: Data(), tracks: [track], cursor: "")
    }
}

final class CatalogRequestTests: XCTestCase {
    func testFiveCancelledSuggestionsNeverReserveFormalSearchSlots() async throws {
        let service = CatalogRequests()
        let url = try XCTUnwrap(CatalogSearch.makeRequest("星海来信", source: "wy", page: 1).url)
        for index in 1...5 {
            let (started, signal) = AsyncStream<Void>.makeStream()
            let typing = Task {
                defer { signal.finish() }
                return try await CatalogSearch.suggestions("星海\(index)", using: service) { _ in
                    signal.yield()
                    try await Task.sleep(for: .seconds(4))
                    return Data(#"{"code":200,"result":{}}"#.utf8)
                }
            }
            var events = started.makeAsyncIterator()
            let didStart = await events.next() != nil
            XCTAssertTrue(didStart, "A cancelled suggestion must leave no reservation")
            if index < 5 {
                typing.cancel()
            } else {
                // A submitted request preempts even the last in-flight suggestion.
                let start = ContinuousClock.now
                let result = try await service.load(url, source: "wy") {
                    CatalogRequests.Page(data: Data(), tracks: [], cursor: "submitted")
                }
                XCTAssertEqual(result.cursor, "submitted")
                XCTAssertLessThan(start.duration(to: .now), .seconds(1))
            }
            do { _ = try await typing.value; XCTFail("Stale suggestions should be cancelled") }
            catch is CancellationError {}
        }
    }

    func testSuggestionsYieldToBusySearchAndIsolateRateLimits() async throws {
        let service = CatalogRequests()
        let url = try XCTUnwrap(CatalogSearch.makeRequest("小熊", source: "wy", page: 1).url)
        let throttled = try await CatalogSearch.suggestions("小", using: service) { _ in
            Data(#"{"code":429}"#.utf8)
        }
        XCTAssertTrue(throttled.isEmpty)
        let limited = await service.limited("wy")
        XCTAssertFalse(limited)
        _ = try await service.load(url, source: "wy") {
            CatalogRequests.Page(data: Data(), tracks: [], cursor: "")
        }
        let busy = CatalogRequests()
        _ = try await busy.load(url, source: "wy") {
            let terms = try await CatalogSearch.suggestions("小熊音", using: busy) { _ in
                XCTFail("An active search must skip the suggestion endpoint")
                return Data()
            }
            XCTAssertTrue(terms.isEmpty)
            return CatalogRequests.Page(data: Data(), tracks: [], cursor: "")
        }
    }

    func testIdenticalSearchesShareResponseAndDoNotWaitForCooldown() async throws {
        let service = CatalogRequests()
        let counter = LoadCounter()
        let url = try XCTUnwrap(CatalogSearch.makeRequest("夜跑", source: "wy", page: 1).url)
        async let first = service.load(url, source: "wy") { try await counter.load() }
        async let second = service.load(url, source: "wy") { try await counter.load() }
        let pages = try await (first, second)
        XCTAssertEqual(pages.0.tracks, pages.1.tracks)
        let cached = try await service.load(url, source: "wy") { try await counter.load() }
        XCTAssertEqual(cached.tracks, pages.0.tracks)
        let calls = await counter.count
        XCTAssertEqual(calls, 1)
    }

    func testThrottledSearchDoesNotBlockAnotherLineOrRetryImmediately() async throws {
        let service = CatalogRequests()
        let counter = LoadCounter()
        let url = try XCTUnwrap(CatalogSearch.makeRequest("歌", source: "wy", page: 1).url)
        do {
            _ = try await service.load(url, source: "wy") {
                _ = try CatalogSearch.decode(Data(#"{"code":405,"message":"操作频繁"}"#.utf8), source: "wy")
                return try await counter.load()
            }
            XCTFail("Expected rate limit")
        } catch CatalogSearch.Failure.rateLimited {}
        let another = try XCTUnwrap(CatalogSearch.makeRequest("歌二", source: "wy", page: 1).url)
        do {
            _ = try await service.load(another, source: "wy") { try await counter.load() }
            XCTFail("Expected cooldown")
        } catch CatalogSearch.Failure.rateLimited {}
        let other = try XCTUnwrap(CatalogSearch.makeRequest("歌", source: "kg", page: 1).url)
        _ = try await service.load(other, source: "kg") { try await counter.load() }
        let calls = await counter.count
        XCTAssertEqual(calls, 1)
    }
}
