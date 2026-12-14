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
