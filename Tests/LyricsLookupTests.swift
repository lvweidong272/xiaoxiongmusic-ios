import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class LyricsLookupTests: XCTestCase {
    private let recordingHash = String(repeating: "A", count: 32)
    private let sources = ["kg", "wy", "tx"]

    private func song(source: String? = nil, title: String = "纸飞机",
                      artist: String = "元月", album: String = "云朵", duration: Double = 210) -> Track {
        var track = Track(title: title, artist: artist, album: album, filename: "private-name.mp3", duration: duration)
        if let source { track.online = OnlineSong(source: source, songID: source == "kg" ? recordingHash : "1234") }
        track.genre = "民谣"
        return track
    }

    func testSimplificationOnlyChangesTheSearchTerm() async {
        for title in ["纸飞机 (Live) 【演唱会】", "纸飞机 - DJ 版", "纸飞机（电影版） feat. 元月",
                      "纸飞机Live版", "纸飞机 [Remix]", "纸飞机 ft. A"] {
            XCTAssertEqual(LyricsLookup.simplifiedTitle(title), "纸飞机", title)
        }
        for title in ["Alive", "DJ Shadow", "Live Forever", "（序曲）", "纸飞机"] {
            XCTAssertEqual(LyricsLookup.simplifiedTitle(title), title)
        }
    }

    func testFailuresKeepNetworkAndNoMatchSeparate() async {
        let track = song()
        for code in [408, 429, 503] {
            let result = await LyricsLookup.outcome(track, title: track.title, artist: track.artist,
                                                    activeSources: [], manual: true, fetch: { _, _ in
                if code == 408 { throw URLError(.timedOut) }
                if code == 429 { throw CatalogSearch.Failure.rateLimited }
                return Data(#"{"code":503}"#.utf8)
            })
            XCTAssertEqual(result.issue, .unavailable)
        }
        let empty = await MetadataRepair.repair(track, needsLyrics: true, needsCover: false,
                                                allowLookup: true) { _, _ in Data("[]".utf8) }
        XCTAssertEqual(empty.lyricIssue, .noMatch)
        let timeout = await MetadataRepair.repair(track, needsLyrics: true, needsCover: false,
                                                  allowLookup: true) { _, _ in throw URLError(.timedOut) }
        XCTAssertEqual(timeout.lyricIssue, .unavailable)
        XCTAssertEqual(timeout.track, track)
        XCTAssertNil(timeout.lyrics)
    }

    func testTraditionalChineseMultipleArtistsAndEditionChecks() async {
        let original = song(artist: "元月 / 阿禾")
        XCTAssertTrue(LyricsLookup.sameRecording(original, song(title: "紙飛機", artist: "阿禾、元月", duration: 211)))
        XCTAssertFalse(LyricsLookup.sameRecording(original, song(artist: "阿禾")))
        for title in ["纸飞机 (Live)", "纸飞机 Remix", "纸飞机伴奏", "纸飞机翻唱版"] {
            XCTAssertFalse(LyricsLookup.sameRecording(original, song(title: title, artist: original.artist)))
        }
        XCTAssertFalse(LyricsLookup.sameRecording(original, song(artist: original.artist, album: "重录版")))
        XCTAssertFalse(LyricsLookup.sameRecording(original, song(artist: original.artist, duration: 221)))
        XCTAssertFalse(LyricsLookup.sameRecording(song(artist: "未知歌手"), song(artist: "未知歌手")))
    }

    func testDirectKGUsesPublicHashAndMillisecondsWithoutSendingLocalPath() async {
        let expectedHash = recordingHash
        let response = await LyricsLookup.automatic(song(source: "kg"), activeSources: sources) { url, _ in
            XCTAssertEqual(url.host, "m.kugou.com")
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(items.first(where: { $0.name == "hash" })?.value, expectedHash)
            XCTAssertEqual(items.first(where: { $0.name == "timelength" })?.value, "210000")
            XCTAssertFalse(url.absoluteString.contains("private-name"))
            return Data("[00:00.75]模拟歌词".utf8)
        }
        XCTAssertEqual(response?.timeline.lines.first?.time, 0.75)
        XCTAssertEqual(response?.match, .original)
    }

    func testFailedOriginFindsExactRecordingOnAnotherEnabledLine() async {
        let original = song(source: "tx")
        let response = await MetadataRepair.repair(original, needsLyrics: true, needsCover: false,
                                                   allowLookup: true, activeSources: ["tx", "wy"]) { url, _ in
            switch url.host {
            case "c.y.qq.com":
                return Data(#"{"code":-1310}"#.utf8)
            case "music.163.com":
                if url.path.contains("search") {
                    return Data("""
                    {"code":200,"result":{"songs":[
                      {"id":1,"name":"纸飞机 (Live)","duration":210000,"artists":[{"name":"元月"}]},
                      {"id":2,"name":"紙飛機","duration":210500,"artists":[{"name":"元月"}],"album":{"name":"云朵"}}
                    ]}}
                    """.utf8)
                }
                XCTAssertTrue(url.absoluteString.contains("id=2"))
                return Data(#"{"lrc":{"lyric":"[00:01.25]示例"}} "#.utf8)
            case "lrclib.net": return nil
            default:
                XCTFail("查询了未启用的来源")
                return nil
            }
        }
        XCTAssertEqual(response.track, original)
        XCTAssertEqual(response.lyrics, "[00:01.25]示例")
    }

    func testDisabledSourceAndInstrumentalAreNeverSilentlyApplied() async {
        let result = await LyricsLookup.automatic(song(source: "wy"), activeSources: []) { url, _ in
            XCTAssertEqual(url.host, "lrclib.net")
            return Data(#"[{"trackName":"纸飞机","artistName":"元月","duration":210,"instrumental":true,"syncedLyrics":"[00:00]示例"}]"#.utf8)
        }
        XCTAssertNil(result)
        for invalid in ["", "纯文本", "[00:01]暂无歌词", "[00:00]纯音乐，请欣赏", "[00:04]No lyrics"] {
            XCTAssertNil(LyricsLookup.validLyrics(invalid))
        }
    }

    func testSearchRanksAndDeduplicatesTimedRowsAndFlagsAlternateVersions() async {
        let results = await LyricsLookup.search(song(), title: "纸飞机", artist: "元月", activeSources: [], fetch: { url, _ in
            XCTAssertEqual(url.host, "lrclib.net")
            return Data("""
            [
              {"trackName":"纸飞机","artistName":"别的歌手","duration":210,"syncedLyrics":"[00:04]需核对"},
              {"trackName":"纸飞机","artistName":"元月","duration":211,"syncedLyrics":"[00:03]示例"},
              {"trackName":"纸飞机","artistName":"元月","duration":210,"syncedLyrics":"[00:03.00]示例"},
              {"trackName":"纸飞机","artistName":"元月","duration":210,"plainLyrics":"不含时间标记"},
              {"trackName":"另一首","artistName":"元月","duration":210,"syncedLyrics":"[00:00]无关"}
            ]
            """.utf8)
        })
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results.first?.match, .recording)
        XCTAssertEqual(results.first?.duration, 210)
        XCTAssertEqual(results.last?.match, .alternative)
    }

    func testEditedSearchDoesNotReuseOriginalIDOrSilentlyReplaceTheTitle() async {
        let source = song(source: "wy")
        let results = await LyricsLookup.search(source, title: "星光 + 海", artist: "新歌手",
                                               activeSources: ["wy"], fetch: { url, _ in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if url.host == "music.163.com" {
                XCTAssertTrue(url.path.contains("search"))
                XCTAssertEqual(items.first(where: { $0.name == "s" })?.value, "星光 + 海 新歌手")
                return nil
            }
            XCTAssertEqual(items.first(where: { $0.name == "track_name" })?.value, "星光 + 海")
            return Data(#"[{"trackName":"星光 + 海","artistName":"新歌手","duration":210,"syncedLyrics":"[00:01]演示"}]"#.utf8)
        })
        XCTAssertEqual(results.first?.title, "星光 + 海")
        XCTAssertEqual(results.first?.match, .alternative)
        XCTAssertEqual(source.title, "纸飞机")
    }

    func testEditingTitleAllowsManualMatchingOfUnknownDurationOnly() async {
        let source = song(artist: "未知歌手", duration: 0)
        let automatic = await LyricsLookup.automatic(source, activeSources: sources) { _, _ in
            XCTFail("缺少歌手和时长时不能自动匹配")
            return nil
        }
        XCTAssertNil(automatic)
        let results = await LyricsLookup.search(source, title: "纸飞机", artist: "", activeSources: [], fetch: { _, _ in
            Data(#"[{"trackName":"纸飞机","artistName":"元月","duration":210,"syncedLyrics":"[00:01]测试"}]"#.utf8)
        })
        XCTAssertEqual(results.first?.match, .alternative)
    }

    func testDirectEmbeddedLyricsAndCancelledLookupAreNetworkFree() async {
        var original = song(source: "tx")
        original.online?.lyric = "[00:01]示例"
        let embedded = await LyricsLookup.automatic(original, activeSources: sources) { _, _ in
            XCTFail("已有歌词时不应联网")
            return nil
        }
        XCTAssertEqual(embedded?.match, .original)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await LyricsLookup.search(original, title: "纸飞机", artist: "元月", activeSources: [], fetch: { _, _ in
                XCTFail("取消后不应联网")
                return nil
            })
        }.value
        XCTAssertTrue(cancelled.isEmpty)
    }

    func testAvailableLyricsArePublishedBeforeFallbackAndRemainAfterFailure() async {
        let event = XCTestExpectation(description: "显示已完成的来源")
        var original = song(source: "tx")
        original.online?.lyric = "[00:04]本机示例"
        let result = await LyricsLookup.search(original, title: original.title, artist: original.artist,
                                               activeSources: ["tx"], update: { rows in
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows.first?.match, .original)
            XCTAssertEqual(rows.first?.timeline.lines.first?.time, 4)
            event.fulfill()
        }, fetch: { _, _ in nil })
        await fulfillment(of: [event], timeout: 0.5)
        XCTAssertEqual(result.first?.text, original.online?.lyric)
    }
}
