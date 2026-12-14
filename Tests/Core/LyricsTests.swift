import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class LyricsTests: XCTestCase {
    func testBOMMultipleTagsCRLFAndFractionPrecision() {
        let source = "\u{FEFF}[01:02.12][00:03.003]  副歌  \r\n[ar:歌手]\r\n[00:01.2] 开头\r[00:06]下一句"
        let lyrics = Lyrics(source)
        XCTAssertEqual(lyrics.lines.map(\.time), [1.2, 3.003, 6, 62.12])
        XCTAssertEqual(lyrics.lines.map(\.text), ["开头", "副歌", "下一句", "副歌"])
    }

    func testGlobalOffsetAppliesToWholeFileAndClampsAtZero() {
        let lyrics = Lyrics("[00:00.10]第一句\n[00:01.50]第二句\n[OFFSET:+250]")
        XCTAssertEqual(lyrics.lines.map(\.time), [0, 1.25])
        XCTAssertEqual(lyrics.index(at: 0), 0)
        let delayed = Lyrics("[offset: -500]\n[00:00.75]延后")
        XCTAssertEqual(delayed.lines.first?.time, 1.25)
        XCTAssertNil(delayed.index(at: 1.249))
    }

    func testBilingualTextSharesOneStableTimestamp() {
        let lyrics = Lyrics("[00:04]Moonlight\n[00:04.00]月光\n[00:05][00:05]尾声")
        XCTAssertEqual(lyrics.lines.map(\.text), ["Moonlight\n月光", "尾声"])
        XCTAssertEqual(Set(lyrics.lines.map(\.id)).count, lyrics.lines.count)
    }

    func testLookupBeforeDuringAndAfterLinesAndBackwardSeek() {
        let lyrics = Lyrics("[00:02]A\n[00:04.01]B\n[00:05:75]C")
        XCTAssertNil(lyrics.index(at: -1))
        XCTAssertNil(lyrics.index(at: 1.999))
        XCTAssertEqual(lyrics.index(at: 2), 0)
        XCTAssertEqual(lyrics.index(at: 4.009), 0)
        XCTAssertEqual(lyrics.index(at: 4.01), 1)
        XCTAssertEqual(lyrics.index(at: 5.75), 2)
        XCTAssertEqual(lyrics.index(at: 999), 2)
        XCTAssertEqual(lyrics.index(at: 2.5), 0)
        XCTAssertNil(lyrics.index(at: .nan))
        XCTAssertNil(lyrics.index(at: .infinity))
    }

    func testMalformedTagsAndMetadataAreNotLyrics() {
        let source = """
        [ti:Title]
        [offset:not-a-number]
        [00:01]
        [xx:40]noise
        [00:60]noise
        [00:01.]noise
        [00.01]noise
        [00:02:03:04]noise
        [99999999999999999999999:44]noise
        [00:34 unclosed
        plain text
        [01:00.500] [副歌]仍保留
        """
        XCTAssertEqual(Lyrics(source).lines, [LyricLine(time: 60.5, text: "[副歌]仍保留")])
        XCTAssertNil(Lyrics().index(at: 0))
    }
}
