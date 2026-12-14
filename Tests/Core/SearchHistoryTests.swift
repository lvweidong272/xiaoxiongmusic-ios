import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class SearchHistoryTests: XCTestCase {
    func testHistoryUsesNewestSpellingDeduplicatesAndLimitsSize() {
        var history = SearchHistory()
        history.record("  夜曲  \n ")
        history.record("DJ  mix")
        history.record("平凡之路")
        history.record("ＤＪ Mix")
        history.record(" \t ")
        history.record(String(repeating: "歌", count: 200))
        XCTAssertEqual(history.terms, ["ＤＪ Mix", "平凡之路", "夜曲"])
        for number in 1...40 { history.record("音乐 \(number)") }
        XCTAssertEqual(history.terms.count, 30)
        XCTAssertEqual(history.terms.first, "音乐 40")
        XCTAssertEqual(history.terms.last, "音乐 11")
    }

    func testReopenRemoveAndClearLeaveNoSyntheticHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var history = SearchHistory.load(at: root)
        XCTAssertTrue(history.terms.isEmpty)
        history.record("告白气球")
        history.record("爵士")
        try history.save(at: root)
        history = SearchHistory.load(at: root)
        XCTAssertEqual(history.terms, ["爵士", "告白气球"])
        history.remove("爵士")
        try history.save(at: root)
        XCTAssertEqual(SearchHistory.load(at: root).terms, ["告白气球"])
        history.clear()
        try history.save(at: root)
        XCTAssertTrue(SearchHistory.load(at: root).terms.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
