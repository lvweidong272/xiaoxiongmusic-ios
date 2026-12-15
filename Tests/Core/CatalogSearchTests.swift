import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class CatalogSearchTests: XCTestCase {
    private func searchHit(_ source: String, _ id: Int) -> Track {
        var track = Track(title: "Song \(id)", artist: "Artist", album: "", filename: "", duration: 160)
        track.online = OnlineSong(source: source, songID: String(id))
        return track
    }

    func testRankingWaitsForDragDecelerationAndRestingTop() {
        var ranking = SearchRanking()
        let verified = ["kw:1": "kw"]
        ranking.submit(verified)
        ranking.applyIfIdle(dragging: true, atTop: true, settled: true)
        XCTAssertTrue(ranking.applied.isEmpty)
        ranking.applyIfIdle(dragging: false, atTop: true, settled: false)
        XCTAssertTrue(ranking.applied.isEmpty)
        ranking.applyIfIdle(dragging: false, atTop: false, settled: true)
        XCTAssertTrue(ranking.applied.isEmpty)
        ranking.applyIfIdle(dragging: false, atTop: true, settled: true)
        XCTAssertEqual(ranking.applied, verified)
    }

    func testAutomaticChecksRespectNetworkBudgetAndStableVerifiedRanking() {
        let songs = (1...20).map { searchHit("wy", $0) }
        for (limited, limit) in [(true, 8), (false, 16)] {
            let batch = PlaybackCheckBatch.automatic(in: [songs[0]] + songs, limited: limited)
            XCTAssertEqual(batch.map(\.id), songs.prefix(limit).map(\.id))
        }
        let playable = ["wy:4": "wy", "wy:2": "kw"]
        let result = PlaybackCheckBatch.ranked(Array(songs.prefix(5)), playable: playable)
        XCTAssertEqual(result.compactMap { $0.online?.key }, ["wy:2", "wy:4", "wy:1", "wy:3", "wy:5"])
        XCTAssertEqual(result.map { PlaybackCheckBatch.isVerified($0, playable: playable) }, [true, true, false, false, false])
        XCTAssertEqual(PlaybackCheckBatch.ranked(songs, playable: [:]).map(\.id), songs.map(\.id))
    }

    func testPlayableBatchesReachEveryCatalogWithoutRepeatingTheDirectOne() {
        let ids = ["wy", "kw", "kg", "tx", "qs"]
        let results = (0..<5).flatMap { index in ids.map { searchHit($0, index) } }
        var checked = Set<String>()
        for iteration in 0..<5 {
            let round = PlaybackCheckBatch.next(in: results, direct: ["wy"], checked: checked, limited: false)
            let keys = round.compactMap { $0.online?.key }
            if iteration == 0 {
                XCTAssertEqual(round.count, 8)
                XCTAssertEqual(Set(round.compactMap { $0.online?.source }), Set(ids))
            }
            XCTAssertTrue(checked.isDisjoint(with: keys))
            checked.formUnion(keys)
        }
        XCTAssertEqual(checked.count, 25)
        XCTAssertTrue(PlaybackCheckBatch.next(in: results, direct: ["wy"], checked: checked, limited: false).isEmpty)
    }

    func testPlayableChecksRespectLimitedNetworksAndDuplicateResults() {
        let matches = (0..<10).map { searchHit("kw", $0) }
        let direct = (0..<10).map { searchHit("wy", $0) }
        let entries = [searchHit("kw", 0)] + matches + direct
        let small = PlaybackCheckBatch.next(in: entries, direct: ["wy"], checked: [], limited: true)
        XCTAssertEqual(small.compactMap { $0.online?.key }, ["kw:0", "kw:1", "wy:0", "wy:1"])
        XCTAssertEqual(PlaybackCheckBatch.next(in: matches, direct: ["wy"], checked: [], limited: true).count, 2)
        XCTAssertEqual(PlaybackCheckBatch.next(in: direct, direct: ["wy"], checked: [], limited: false).count, 8)
    }

    func testFirstSearchChecksDistinctFullOffersInsteadOfRestrictedHits() throws {
        let url = try XCTUnwrap(URL(string: "https://m801.music.126.net/sample.mp3"))
        let offers: [String: CloudAudio] = ["1": .restricted, "2": .available(url, .exhigh),
                                           "3": .available(url, .standard)]
        let hits = [searchHit("wy", 1), searchHit("kg", 2), searchHit("wy", 2), searchHit("wy", 3)]
        let first = PlaybackCheckBatch.suggested(in: hits, offers: offers, direct: ["wy"], checked: [], limited: true)
        XCTAssertEqual(first.compactMap { $0.online?.key }, ["kg:2", "wy:3"])
        let next = PlaybackCheckBatch.suggested(in: hits, offers: offers, direct: ["wy"],
                                                checked: ["kg:2", "wy:3"], limited: true)
        XCTAssertEqual(next.compactMap { $0.online?.key }, ["wy:2"])
    }

    private func parse(_ json: String, source: String) throws -> [Track] {
        try CatalogSearch.decode(Data(json.utf8), source: source).tracks
    }

    func testQueriesUseOnlyHTTPSAndPreserveLiteralKeywords() throws {
        let term = "风 + 雨 & A/B?#"
        let cases = [("kw", "all", "pn", "1"), ("kg", "keyword", "page", "2"),
                     ("wy", "s", "offset", "20"), ("tx", "w", "p", "2"),
                     ("qs", "keyword", "search_params", "游标+2"), ("bili", "keyword", "page", "2"),
                     ("mg", "text", "pageNo", "2")]
        for (source, key, page, expected) in cases {
            let request = try CatalogSearch.makeRequest(term, source: source, page: 2,
                                                        cursor: source == "qs" ? expected : nil)
            let url = try XCTUnwrap(request.url)
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.scheme, "https")
            XCTAssertNil(parts.fragment)
            XCTAssertTrue(url.absoluteString.contains("%2B"))
            XCTAssertEqual(parts.queryItems?.first(where: { $0.name == key })?.value, term)
            XCTAssertEqual(parts.queryItems?.first(where: { $0.name == page })?.value, expected)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertLessThanOrEqual(request.timeoutInterval, 12)
        }
        XCTAssertThrowsError(try CatalogSearch.makeRequest(term, source: "other", page: 1))
        XCTAssertThrowsError(try CatalogSearch.makeRequest(term, source: "kw", page: 0))
        XCTAssertThrowsError(try CatalogSearch.makeRequest(term, source: "wy", page: .max))
    }

    func testKuwoAndKugouIDsAndMalformedRowFiltering() throws {
        let kw = """
        {"abslist":[{"MUSICRID":"MUSIC_51","SONGNAME":"晴天","DURATION":"269","ARTIST":"歌手"},
                    {"MUSICRID":"MUSIC_51","NAME":"重复曲目"},{"NAME":"没有 ID"},null]}
        """
        let tracks = try parse(kw, source: "kw")
        XCTAssertEqual(tracks.count, 1)
        XCTAssertEqual(tracks.first?.online?.key, "kw:51")
        XCTAssertEqual(tracks.first?.duration, 269)
        let kg = """
        {"status":1,"data":{"lists":[{"SongName":"海风","SingerName":"夏日","AlbumName":"海边",
        "Image":"http://imge.kugou.com/stdmusic/{size}/song.jpg",
        "FileHash":"ABCD","Audioid":501,"MixSongID":9001,"AlbumID":"104","SongID":2,"Duration":205}]}}
        """
        let song = try XCTUnwrap(parse(kg, source: "kg").first)
        XCTAssertEqual(song.online?.songID, "ABCD")
        XCTAssertEqual(song.online?.extra["mixSongID"], "9001")
        XCTAssertEqual(song.online?.extra["audioID"], "501")
        XCTAssertEqual(song.online?.extra["albumID"], "104")
        XCTAssertEqual(song.online?.cover, "https://imge.kugou.com/stdmusic/400/song.jpg")
    }

    func testBatchArtworkOnlyReturnsRequestedIDsAndKnownImageHosts() {
        let rows = """
        {"songs":[{"id":32,"album":{"picUrl":"http://p2.music.126.net/right.jpg"}},
                  {"id":12,"album":{"picUrl":"https://unrelated.example.org/other.jpg"}},
                  {"id":11,"album":{"picUrl":"https://p2.music.126.net/unrequested.jpg"}}]}
        """
        let images = CatalogSearch.decodeCovers(Data(rows.utf8), requested: ["12", "32"])
        XCTAssertEqual(images, ["32": "https://p2.music.126.net/right.jpg"])
    }

    func testNeteaseMillisecondsAndQQMidAndCollaborators() throws {
        let wy = """
        {"code":200,"result":{"songs":[{"id":1234567,"name":"海","duration":225750,
         "artists":[{"name":"A"},{"name":"B"}],"album":{"id":1,"name":"远航"}}]}}
        """
        let song = try XCTUnwrap(parse(wy, source: "wy").first)
        XCTAssertEqual(song.online?.key, "wy:1234567")
        XCTAssertEqual(song.artist, "A / B")
        XCTAssertEqual(song.album, "远航")
        XCTAssertEqual(song.duration, 225.75)
        let qq = """
        {"code":0,"data":{"song":{"list":[{"songmid":"00abc","songid":777,"albumname":"回声",
         "albummid":"abc123","interval":270,"songname":"夜晚","singer":[{"name":"云"}]}]}}}
        """
        let qqSong = try XCTUnwrap(parse(qq, source: "tx").first)
        XCTAssertEqual(qqSong.online?.key, "tx:00abc")
        XCTAssertEqual(qqSong.online?.extra["songID"], "777")
        XCTAssertTrue(qqSong.online?.cover?.hasPrefix("https://y.gtimg.cn/") == true)
    }

    func testQishuiKeepsFullIDAndNeverPersistsPlaybackOrPaginationData() throws {
        let json = """
        {"errno":0,"data":{"has_more":true,"search_params":"page-2","list":[
          {"item_id":"7676337516358617115","title":"海浪","duration":237,"author_info":{"name":"小浪"},
           "play_url":"https://example.invalid/play","cover_url":"https://example.invalid/cover.jpg"}]}}
        """
        let result = try CatalogSearch.decode(Data(json.utf8), source: "qs")
        let song = try XCTUnwrap(result.tracks.first)
        XCTAssertEqual(result.next, "page-2")
        XCTAssertEqual(song.artist, "小浪")
        XCTAssertEqual(song.duration, 237)
        XCTAssertEqual(song.online?.key, "qs:7676337516358617115")
        XCTAssertNil(song.online?.url)
        XCTAssertTrue(song.online?.extra.isEmpty == true)
    }

    func testBiliHighlightsDurationAndMiguIdentifiers() throws {
        let bili = """
        {"code":0,"data":{"result":[{"bvid":"BV1sample","aid":1357,"title":"<em class='keyword'>风</em>&amp;雪",
          "author":"音乐台","duration":"1:02:03","pic":"//i0.hdslb.com/a.jpg"}]}}
        """
        let video = try XCTUnwrap(parse(bili, source: "bili").first)
        XCTAssertEqual(video.online?.key, "bili:BV1sample")
        XCTAssertEqual(video.online?.extra["aid"], "1357")
        XCTAssertEqual(video.online?.cover, "https://i0.hdslb.com/a.jpg")
        XCTAssertEqual(video.title, "风&雪")
        XCTAssertEqual(video.duration, 3723)
        let mg = """
        {"songResultData":{"result":[{"copyrightId":"6A123","songId":"5090","contentId":"801",
          "songName":"城南","singerName":"北风","duration":"04:09","cover":"file:///cover"}]}}
        """
        let song = try XCTUnwrap(parse(mg, source: "mg").first)
        XCTAssertEqual(song.online?.key, "mg:6A123")
        XCTAssertEqual(song.online?.extra["contentID"], "801")
        XCTAssertEqual(song.duration, 249)
        XCTAssertNil(song.online?.cover)
    }

    func testEmptyResultsAreDifferentFromInvalidOrUnavailableResponses() throws {
        XCTAssertTrue(try parse(#"{"code":200,"result":{"songCount":0}}"#, source: "wy").isEmpty)
        XCTAssertTrue(try parse(#"{"code":0,"data":{"result":[]}}"#, source: "bili").isEmpty)
        XCTAssertThrowsError(try parse("not json", source: "kg"))
        XCTAssertThrowsError(try parse(#"{"code":-1}"#, source: "bili"))
        XCTAssertThrowsError(try parse(#"{"code":"403"}"#, source: "mg"))
        XCTAssertThrowsError(try parse(#"{"abslist":[{"NAME":"missing ID"}]}"#, source: "kw"))
        XCTAssertThrowsError(try parse(#"{"code":0,"data":{}}"#, source: "tx"))
    }
}
