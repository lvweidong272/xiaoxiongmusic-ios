import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class StreamTests: XCTestCase {
    func testPreloadRespectsPathChangesAndOfflineQueues() {
        for offline in [true, false] {
            for limited in [true, false] {
                for cachedOnly in [true, false] {
                    XCTAssertTrue(StreamPolicy.permitsPreload(cached: true, offline: offline,
                                                               limited: limited, cachedOnly: cachedOnly))
                    XCTAssertEqual(StreamPolicy.permitsPreload(cached: false, offline: offline,
                                                                limited: limited, cachedOnly: cachedOnly),
                                   !offline && !limited && !cachedOnly)
                }
            }
        }
    }

    func testCredentialsAreRejectedBeforeReusingOrUpgradingStreamAddresses() throws {
        let url = try XCTUnwrap(URL(string: "https://name:secret@cdn.example.org/song"))
        XCTAssertFalse(StreamPolicy.accepts(url))
        XCTAssertNil(StreamPolicy.secureRedirect("http://media.example.org/a.mp3", from: url))
    }

    func testCDNRedirectPreservesEscapesAndUpgradesBeforeNetworkRequest() throws {
        let base = try XCTUnwrap(URL(string: "https://music.example.org/play?id=88"))
        XCTAssertEqual(StreamPolicy.secureRedirect("http://media.example.org:80/a%2Fb.mp3?p=1%2B2", from: base)?.absoluteString,
                       "https://media.example.org/a%2Fb.mp3?p=1%2B2")
        XCTAssertEqual(StreamPolicy.secureRedirect("/song", from: base)?.absoluteString, "https://music.example.org/song")
        for bad in ["", "http://media.example.org:123/a", "file:///a", "https://u:p@example.org/a", base.absoluteString] {
            XCTAssertNil(StreamPolicy.secureRedirect(bad, from: base))
        }
    }

    func testDirectLinksRequireHTTPSAndAHost() throws {
        for url in ["https://example.test/music.mp3?expires=42", "HTTPS://example.test:8443/t"] {
            XCTAssertTrue(StreamPolicy.accepts(try XCTUnwrap(URL(string: url))))
        }
        for url in ["file:///a.mp3", "http://example.test/song", "https:/nohost", "relative.mp3"] {
            XCTAssertFalse(StreamPolicy.accepts(try XCTUnwrap(URL(string: url))))
        }
    }

    func testQueuedSeekWinsOverOldProgressAndReconnects() {
        var policy = StreamPolicy(startAt: 10, duration: 170)
        policy.record(0)
        XCTAssertEqual(policy.position, 10)
        policy.didSeek()
        policy.record(21.25)
        policy.seek(to: 92)
        policy.seek(to: 43)
        policy.record(21.35)
        XCTAssertEqual(policy.retryDelay(), .seconds(1))
        XCTAssertEqual(policy.pendingSeek, 43)
        policy.didSeek()
        policy.record(44.5)
        XCTAssertEqual(policy.retryDelay(), .seconds(3))
        XCTAssertEqual(policy.pendingSeek, 44.5)
        policy.didSeek()
        policy.record(46)
        XCTAssertNil(policy.retryDelay())
        XCTAssertNil(policy.retryDelay())
        XCTAssertEqual(policy.position, 46)
    }

    func testDurationCanArriveLateOrBeIndefinite() {
        var policy = StreamPolicy(startAt: .nan, duration: .infinity)
        XCTAssertEqual(policy.duration, 0)
        policy.seek(to: 88)
        policy.updateDuration(.nan)
        XCTAssertEqual(policy.position, 88)
        policy.updateDuration(80)
        XCTAssertEqual(policy.pendingSeek, 80)
        policy.seek(to: -3)
        XCTAssertEqual(policy.pendingSeek, 0)
        policy.didSeek()
        policy.record(23)
        policy.record(.nan)
        policy.record(-1)
        policy.seek(to: .infinity)
        XCTAssertEqual(policy.position, 23)
        policy.updateDuration(0)
        XCTAssertEqual(policy.duration, 80)
    }

    func testReplayingAtEndStartsAtZeroAndResetsRetryBudget() {
        var policy = StreamPolicy(startAt: 73, duration: 73)
        XCTAssertNil(policy.pendingSeek)
        XCTAssertEqual(policy.position, 0)
        XCTAssertEqual(policy.retryDelay(), .seconds(1))
        XCTAssertNil(policy.pendingSeek)
    }
}
