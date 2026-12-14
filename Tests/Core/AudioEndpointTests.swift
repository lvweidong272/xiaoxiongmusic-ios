import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class AudioEndpointTests: XCTestCase {
    func testWindowsContractOnlyIncludesRouteQualityAndID() throws {
        for id in ["kw", "kg", "wy", "tx", "qs"] {
            let song = OnlineSong(source: id, songID: "9876543210123456789", cover: "private-cover",
                                  lyric: "private-text", extra: ["note": "private-note"])
            let body = try AudioEndpoint.body(song, quality: .exhigh)
            let fields = try JSONDecoder().decode([String: String].self, from: Data(body.utf8))
            XCTAssertEqual(fields, ["source": id, "rid": song.songID, "level": "exhigh"])
            XCTAssertThrowsError(try AudioEndpoint.body(song, quality: .auto))
        }
    }

    func testAddressMustBeExplicitAndCannotBeReplacedBySubscription() throws {
        let subscription = #"{"audioEndpoint":"https://other.example/music","lines":[{"id":"wy"}]}"#
        let unconfigured = try SourceConfig().importing(subscription, from: nil, keepSwitches: false)
        XCTAssertNil(unconfigured.audioEndpoint)
        var existing = SourceConfig()
        existing.audioEndpoint = "https://example.org/music/resolve-url"
        let refreshed = try existing.importing(subscription, from: nil, keepSwitches: true)
        XCTAssertEqual(existing.audioEndpoint, refreshed.audioEndpoint)
        for url in ["https://example.org/", "http://example.org/play", "https://user:password@example.org/api",
                    "file:///a", "https://example.org/api?secret=x", "https://example.org/api#extra"] {
            XCTAssertThrowsError(try AudioEndpoint.endpoint(url))
        }
    }

    func testResponseUsesReportedQualityAndRejectsTruncatedRecordings() throws {
        let valid = #"{"code":0,"data":{"url":"https://cdn.example.org/media","level":"standard","duration":180000}}"#
        let audio = try AudioEndpoint.decode(status: 200, body: valid, duration: 181)
        XCTAssertEqual(audio.quality, "standard")
        XCTAssertEqual(audio.url.absoluteString, "https://cdn.example.org/media")
        let unknown = #"{"code":"0","data":{"url":"https://cdn.example.org/media"}}"#
        XCTAssertEqual(try AudioEndpoint.decode(status: 200, body: unknown, duration: 181).quality, "native")
        XCTAssertThrowsError(try AudioEndpoint.decode(status: 200, body: valid, duration: 300)) {
            XCTAssertEqual($0 as? AudioEndpoint.Failure, .version)
        }
        XCTAssertThrowsError(try AudioEndpoint.decode(status: 200, body: valid.replacingOccurrences(of: "180000", with: "30"), duration: 181))
    }

    func testRejectsAuthorizationErrorsAndMalformedSuccess() {
        for response in [(401, ""), (403, "{}"), (200, #"{"code":"APP_UPGRADE_REQUIRED"}"#)] {
            XCTAssertThrowsError(try AudioEndpoint.decode(status: response.0, body: response.1, duration: 180)) {
                XCTAssertEqual($0 as? AudioEndpoint.Failure, .denied)
            }
        }
        for text in [#"{"code":0,"data":{"url":"file:///a"}}"#, #"{"code":0,"data":{"url":"http://example.org/a"}}"#,
                     #"{"code":0,"data":{}}"#, "<html>Unavailable</html>"] {
            XCTAssertThrowsError(try AudioEndpoint.decode(status: 200, body: text, duration: 0))
        }
    }
}
