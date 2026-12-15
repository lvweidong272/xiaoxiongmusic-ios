import Foundation
import XCTest
#if canImport(UIKit)
import UIKit
#endif
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class MetadataTests: XCTestCase {
    private func song(_ source: String? = nil) -> Track {
        var track = Track(title: "纸飞机", artist: "元月", album: "云朵",
                          filename: "不应上传.mp3", duration: 210)
        track.genre = "民谣"
        if let source { track.online = OnlineSong(source: source, songID: "12345") }
        return track
    }

    func testDisabledLookupKeepsEmbeddedLyricsAndMakesNoRequests() async {
        var online = song("kw")
        online.online?.cover = "https://img4.kuwo.cn/sample.jpg"
        online.online?.lyric = "[00:21.50]示例"
        for original in [song(), online] {
            let result = await MetadataRepair.repair(original, needsLyrics: true, needsCover: true,
                                                     allowLookup: false) { _, _ in
                XCTFail("网络查询已关闭")
                return nil
            }
            XCTAssertEqual(result.track, original)
            XCTAssertNil(result.artwork)
            XCTAssertEqual(result.lyrics, original.online?.lyric)
        }
    }

    func testNeteaseIDIsCheckedAndUserMetadataIsPreserved() async {
        var original = song("wy")
        original.album = ""
        let result = await MetadataRepair.repair(original, needsLyrics: true, needsCover: false,
                                                 allowLookup: true) { url, _ in
            XCTAssertEqual(url.host, "music.163.com")
            switch url.path {
            case "/api/song/detail", "/api/song/detail/":
                return Data(#"{"songs":[{"id":12345,"artists":[{"name":"不同歌手"}],"album":{"name":"云朵"}}]}"#.utf8)
            case "/api/song/lyric":
                return Data(#"{"lrc":{"lyric":"[00:01.55]示例"}}"#.utf8)
            default:
                XCTFail("意外请求")
                return nil
            }
        }
        XCTAssertEqual(result.track.artist, "元月")
        XCTAssertEqual(result.track.album, "云朵")
        XCTAssertEqual(result.track.genre, original.genre)
        XCTAssertEqual(result.track.online, original.online)
        XCTAssertEqual(result.track.id, original.id)
        XCTAssertEqual(result.lyrics, "[00:01.55]示例")
    }

    func testProviderTimestampsAndPublicFallback() async {
        let kw = await MetadataRepair.repair(song("kw"), needsLyrics: true, needsCover: false,
                                             allowLookup: true) { url, _ in
            XCTAssertEqual(url.host, "m.kuwo.cn")
            return Data(#"{"data":{"lrclist":[{"time":"62.75","lineLyric":"示例"},{"time":"NaN","lineLyric":"错误"}]}}"#.utf8)
        }
        XCTAssertEqual(kw.lyrics, "[01:02.750]示例")
        let qq = await MetadataRepair.repair(song("tx"), needsLyrics: true, needsCover: false,
                                             allowLookup: true) { url, _ in
            switch url.host {
            case "c.y.qq.com":
                return Data(#"{"code":-1310}"#.utf8)
            case "lrclib.net":
                return Data(#"[{"trackName":"纸飞机","artistName":"元月","albumName":"云朵","duration":210,"syncedLyrics":"[00:00.50]示例"}]"#.utf8)
            default:
                XCTFail("意外请求")
                return nil
            }
        }
        XCTAssertEqual(qq.lyrics, "[00:00.50]示例")
    }

    func testOnlyTextIsSentAndExactMetadataCanFillMissingTags() async {
        var original = song()
        original.artist = "未知歌手"
        original.album = ""
        original.genre = nil
        let result = await MetadataRepair.repair(original, needsLyrics: false, needsCover: false,
                                                 allowLookup: true) { url, _ in
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(url.host, "itunes.apple.com")
            XCTAssertEqual(Set(query.map(\.name)), ["term", "country", "entity", "limit"])
            XCTAssertEqual(query.first { $0.name == "term" }?.value, "纸飞机")
            return Data(#"{"results":[{"trackName":"紙飛機","artistName":"元月","collectionName":"云朵","primaryGenreName":"民谣","trackTimeMillis":210500}]}"#.utf8)
        }
        XCTAssertEqual(result.track.artist, "元月")
        XCTAssertEqual(result.track.album, "云朵")
        XCTAssertEqual(result.track.genre, "民谣")
        XCTAssertNil(result.track.online)
        XCTAssertEqual(result.track.filename, original.filename)
        XCTAssertNil(result.artwork)
        XCTAssertNil(result.lyrics)
    }

    func testAmbiguousArtistOrDifferentEditionCannotSupplyTagsOrLyrics() async {
        var unknown = song()
        unknown.artist = ""
        let ambiguous = await MetadataRepair.repair(unknown, needsLyrics: false, needsCover: false,
                                                    allowLookup: true) { _, _ in
            Data("""
            {"results":[
              {"trackName":"纸飞机","artistName":"甲","collectionName":"云朵","trackTimeMillis":210010},
              {"trackName":"纸飞机","artistName":"乙","collectionName":"云朵","trackTimeMillis":210020}
            ]}
            """.utf8)
        }
        XCTAssertEqual(ambiguous.track, unknown)
        let unmatched = await MetadataRepair.repair(song(), needsLyrics: true, needsCover: false,
                                                    allowLookup: true) { _, _ in
            Data("""
            [
              {"trackName":"纸飞机 (Live)","artistName":"元月","duration":210,"syncedLyrics":"[00:01]现场"},
              {"trackName":"纸飞机","artistName":"元月","duration":250,"syncedLyrics":"[00:01]加长"},
              {"trackName":"纸飞机","artistName":"元月","albumName":"海边","duration":210,"syncedLyrics":"[00:01]另一版"},
              {"trackName":"纸飞机","artistName":"另一人","duration":210,"syncedLyrics":"[00:01]翻唱"}
            ]
            """.utf8)
        }
        XCTAssertNil(unmatched.lyrics)
    }

    func testPreciseLyricsLookupUsesAlbumAndDurationAndSkipsSearchWhenMatched() async {
        let result = await MetadataRepair.repair(song(), needsLyrics: true, needsCover: false,
                                                 allowLookup: true) { url, _ in
            XCTAssertEqual(url.host, "lrclib.net")
            XCTAssertEqual(url.path, "/api/get")
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(items.first(where: { $0.name == "duration" })?.value, "210")
            XCTAssertEqual(items.first(where: { $0.name == "album_name" })?.value, "云朵")
            return Data(#"{"trackName":"纸飞机","artistName":"元月","albumName":"云朵","duration":210,"syncedLyrics":"[00:01]测试"}"#.utf8)
        }
        XCTAssertEqual(result.lyrics, "[00:01]测试")
    }

    func testNoInventedLyricsAndNoUntrustedDownloads() async {
        var track = song("wy")
        track.online?.cover = "https://img4.kuwo.cn.example.invalid/cover.jpg"
        track.online?.lyric = "file:///private/data.txt"
        let result = await MetadataRepair.repair(track, needsLyrics: true, needsCover: true,
                                                 allowLookup: true) { url, _ in
            switch url.host {
            case "music.163.com":
                return Data(#"{"lrc":{"lyric":"[00:00]纯音乐，请欣赏"}}"#.utf8)
            case "itunes.apple.com":
                return nil
            case "lrclib.net":
                return Data(#"[{"trackName":"纸飞机","artistName":"元月","duration":210,"plainLyrics":"无时间标签","syncedLyrics":null}]"#.utf8)
            default:
                XCTFail("不可信的下载地址")
                return nil
            }
        }
        XCTAssertNil(result.lyrics)
        XCTAssertNil(result.artwork)
    }

    func testCancellationSkipsSubsequentRequests() async {
        let original = song()
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await MetadataRepair.repair(original, needsLyrics: true, needsCover: true,
                                               allowLookup: true) { _, _ in
                XCTFail("取消后不应联网")
                return nil
            }
        }.value
        XCTAssertEqual(result.track, original)
        XCTAssertNil(result.artwork)
        XCTAssertNil(result.lyrics)
    }

    #if canImport(UIKit)
    @MainActor
    func testOriginalArtworkResizesToJPEGAndDoesNotTriggerSearch() async throws {
        var track = song("tx")
        track.online?.cover = "https://y.gtimg.cn/synthetic.jpg"
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 600)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 600))
        }
        let input = try XCTUnwrap(image.pngData())
        let result = await MetadataRepair.repair(track, needsLyrics: false, needsCover: true,
                                                 allowLookup: true) { url, _ in
            XCTAssertEqual(url.host, "y.gtimg.cn")
            return input
        }
        let output = try XCTUnwrap(result.artwork)
        XCTAssertTrue(output.starts(with: [0xff, 0xd8]))
        let cover = try XCTUnwrap(UIImage(data: output)?.cgImage)
        XCTAssertEqual(cover.width, 1_024)
        XCTAssertEqual(cover.height, 512)
    }
    #endif
}
