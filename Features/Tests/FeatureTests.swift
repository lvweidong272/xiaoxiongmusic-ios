import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class RemoteCatalogTests: XCTestCase {
    func testMenuCollapsesAndNeverUsesADisabledSource() {
        var selection = CatalogSelection()
        XCTAssertFalse(selection.expanded)
        XCTAssertEqual(selection.targets(in: ["kw", "wy"]), ["kw", "wy"])
        selection.expanded = true
        selection.select(.line("kw"))
        XCTAssertFalse(selection.expanded)
        XCTAssertEqual(selection.targets(in: ["kw", "wy"]), ["kw"])
        for scope in [SearchScope.albums, .playlists, .artists] {
            selection.scope = scope
            XCTAssertEqual(selection.targets(in: ["kw", "wy"]), [])
            selection.select(.line("wy"))
            XCTAssertEqual(selection.targets(in: ["kw", "wy"]), ["wy"])
            XCTAssertEqual(selection.targets(in: ["kw"]), [])
            selection.select(.line("kw"))
        }
        selection.select(.all)
        XCTAssertEqual(selection.targets(in: ["kw", "wy"]), ["wy"])
    }

    func testRequestScopeEncodingAndUnsupportedRoute() throws {
        for (scope, kind) in zip(SearchScope.allCases, ["1", "1000", "10", "100"]) {
            let request = try CatalogSearch.makeRequest("A+B & 新", source: "wy", page: 1, scope: scope)
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "music.163.com")
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.queryItems?.first { $0.name == "type" }?.value, kind)
            XCTAssertTrue(url.absoluteString.contains("A%2BB"))
        }
        XCTAssertThrowsError(try CatalogSearch.makeRequest("a", source: "kw", page: 1, scope: .artists))
    }

    func testPlaylistSearchAndOrderedCompletion() async throws {
        let lists = try await CatalogSearch.searchPlaylists("歌单", source: "wy") { _ in
            Data(#"{"code":200,"result":{"playlists":[{"id":47,"name":"<em>微风</em>","creator":{"nickname":"听众"},"trackCount":3,"playCount":3300000000,"coverImgUrl":"http://p1.music.126.net/c.jpg"},{"id":47,"name":"重复"},{"id":"../","name":"无效"}]}}"#.utf8)
        }
        XCTAssertEqual(lists.count, 1)
        let list = try XCTUnwrap(lists.first)
        XCTAssertEqual(list.creator, "听众")
        XCTAssertEqual(list.title, "微风")
        XCTAssertEqual(list.trackCount, 3)
        XCTAssertEqual(list.playCount, 3_300_000_000)
        XCTAssertEqual(list.cover, "https://p1.music.126.net/c.jpg")
        let result = try await CatalogSearch.fetchPlaylistTracks(list) { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, "music.163.com")
            if url.path.contains("playlist") {
                return Data(#"{"code":200,"playlist":{"tracks":[{"id":1,"name":"风","dt":172500,"ar":[{"name":"甲"}],"al":{"name":"夏天","id":31}}],"trackIds":[{"id":2},{"id":1},{"id":3},{"id":1}]}}"#.utf8)
            }
            XCTAssertTrue(url.path.contains("song/detail"))
            return Data(#"{"code":200,"songs":[{"id":3,"name":"雪"},{"id":2,"name":"雨"},{"id":10,"name":"多余"}]}"#.utf8)
        }
        XCTAssertEqual(result.tracks.map(\.title), ["雨", "风", "雪"])
        XCTAssertEqual(result.tracks[1].artist, "甲")
        XCTAssertEqual(result.tracks[1].duration, 172.5)
        XCTAssertEqual(result.tracks[1].online?.extra["albumID"], "31")
    }

    func testAlbumMetadataArtworkAndTracks() async throws {
        let albums = try await CatalogSearch.searchAlbums("Album", source: "wy") { _ in
            Data(#"{"code":200,"result":{"albums":[{"id":"8","name":"A","artist":{"name":"甲"},"size":2,"publishTime":1700000000000,"picUrl":"https://music.163.com.evil.example/a"}]}}"#.utf8)
        }
        let album = try XCTUnwrap(albums.first)
        XCTAssertEqual(album.artist, "甲")
        XCTAssertEqual(album.released?.timeIntervalSince1970, 1700000000)
        XCTAssertEqual(album.trackCount, 2)
        XCTAssertNil(album.cover)
        let result = try await CatalogSearch.fetchAlbumTracks(album) { request in
            XCTAssertEqual(request.url?.path, "/api/album/8")
            return Data(#"{"code":200,"album":{"songs":[{"id":1,"name":"B","artists":[{"name":"甲"}],"duration":180000},{"id":2,"name":"C"}]}}"#.utf8)
        }
        XCTAssertEqual(result.tracks.map(\.album), ["A", "A"])
        XCTAssertEqual(result.tracks.first?.online?.key, "wy:1")
        XCTAssertEqual(result.tracks.first?.duration, 180)
    }

    func testArtistHotSongsAndDiscography() async throws {
        let artists = try await CatalogSearch.searchArtists("歌手", source: "wy") { _ in
            Data(#"{"code":200,"result":{"artists":[{"id":36,"name":"乙","img1v1Url":"//p1.music.126.net/1","musicSize":50,"albumSize":3}]}}"#.utf8)
        }
        let artist = try XCTUnwrap(artists.first)
        XCTAssertEqual(artist.avatar, "https://p1.music.126.net/1")
        XCTAssertEqual(artist.songCount, 50)
        XCTAssertEqual(artist.albumCount, 3)
        let result = try await CatalogSearch.fetchArtistDetail(artist) { request in
            if request.url?.path == "/api/artists/36" {
                return Data(#"{"code":200,"hotSongs":[{"id":"2","name":"晨光","ar":[{"name":"乙"}]}]}"#.utf8)
            }
            XCTAssertEqual(request.url?.path, "/api/artist/albums/36")
            return Data(#"{"code":200,"hotAlbums":[{"id":11,"name":"秋","artists":[{"name":"乙"}]}]}"#.utf8)
        }
        XCTAssertEqual(result.tracks.first?.artist, "乙")
        XCTAssertEqual(result.albums.first?.title, "秋")
        XCTAssertNil(result.albumError)
        let partial = try await CatalogSearch.fetchArtistDetail(artist) { request in
            if request.url?.path == "/api/artists/36" {
                return Data(#"{"code":200,"hotSongs":[{"id":"2","name":"晨光"}]}"#.utf8)
            }
            throw URLError(.timedOut)
        }
        XCTAssertEqual(partial.tracks.first?.title, "晨光")
        XCTAssertNotNil(partial.albumError)
    }

    func testBlockedIdentifierRateLimitAndEmptySearch() async throws {
        let unsafe = RemoteArtistSummary(id: "../me", name: "A", avatar: nil, songCount: nil, albumCount: nil, source: "wy")
        do {
            _ = try await CatalogSearch.fetchArtistDetail(unsafe) { _ in
                XCTFail("Unsafe identifier reached transport")
                throw URLError(.badURL)
            }
            XCTFail("Unsafe identifier accepted")
        } catch CatalogSearch.Failure.invalidQuery {}
        do {
            _ = try await CatalogSearch.searchAlbums("a", source: "wy") { _ in Data(#"{"code":405}"#.utf8) }
            XCTFail("Expected cooldown")
        } catch CatalogSearch.Failure.rateLimited {}
        let empty = try await CatalogSearch.searchArtists("a", source: "wy") { _ in
            Data(#"{"code":200,"result":{"artistCount":0}}"#.utf8)
        }
        XCTAssertTrue(empty.isEmpty)
    }

    func testWholePlaylistSurvivesQueueChanges() {
        var library = MusicLibrary()
        let tracks: [Track] = (1...25).map { index in
            var track = Track(title: String(index), artist: "A", album: "B", filename: "", duration: 180)
            track.queueOnly = true
            return track
        }
        library.add(tracks)
        XCTAssertTrue(library.savePlaylist("全部", tracks: tracks + tracks))
        XCTAssertFalse(library.savePlaylist("全部", tracks: tracks))
        library.select(tracks[0], in: [tracks[0]])
        XCTAssertEqual(library.collection.count, 25)
        XCTAssertEqual(library.playlists.first?.trackIDs, tracks.map(\.id))
    }
}

final class DownloadJournalTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func sample() -> DownloadJob {
        var track = Track(title: "A", artist: "B", album: "", filename: "", duration: 120)
        track.online = OnlineSong(source: "wy", songID: "77", url: "https://example.org/temporary")
        var job = DownloadJob(track: track, requested: .lossless)
        job.quality = "exhigh"
        job.source = "wy"
        job.phase = .transferring
        job.progress(512, total: 1024)
        return job
    }

    private func blob(_ url: String = "https://cdn.example.org/a") throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: [
            "NSURLSessionDownloadURL": url,
            "NSURLSessionResumeCurrentRequest": Data([1, 2, 3])
        ], format: .binary, options: 0)
    }

    func testPauseAndRelaunchPreserveActualQualityAndProgress() throws {
        var job = sample()
        let journal = DownloadJournal(root: folder)
        let data = try blob()
        try journal.checkpoint(&job, data: data, status: 200, paused: true, error: nil)
        let reopened = DownloadJournal(root: folder)
        var restored = try XCTUnwrap(reopened.jobs().first)
        XCTAssertNil(restored.track.online?.url)
        XCTAssertEqual(restored.phase, .paused)
        XCTAssertEqual(restored.quality, "exhigh")
        restored.progress(990, total: 1024)
        XCTAssertEqual(restored.fraction, 0.5)
        XCTAssertEqual(reopened.resumeData(for: restored, quality: .lossless), data)
        reopened.remove(job.id)
        XCTAssertTrue(reopened.jobs().isEmpty)
        XCTAssertNil(reopened.resumeData(for: restored, quality: .lossless))
    }

    func testInterruptionStaleBlobAndQualityChange() throws {
        let journal = DownloadJournal(root: folder)
        var job = sample()
        try journal.checkpoint(&job, data: blob(), status: nil, paused: false, error: "网络中断")
        XCTAssertEqual(job.phase, .failed)
        XCTAssertEqual(job.error, "网络中断")
        XCTAssertNotNil(journal.resumeData(for: job, quality: .lossless))
        XCTAssertNil(journal.resumeData(for: job, quality: .exhigh))
        XCTAssertNil(journal.resumeData(for: job, quality: .lossless))
        try journal.checkpoint(&job, data: blob(), status: nil, paused: true, error: nil)
        let later = DownloadJournal(root: folder, now: { Date().addingTimeInterval(8 * 86400) })
        XCTAssertNil(later.resumeData(for: job, quality: .lossless))
        XCTAssertNil(journal.resumeData(for: job, quality: .lossless))
    }

    func testExpiredResponseDiscardsEvenNewResumeDataAndRefreshesOnce() throws {
        for code in [403, 410] {
            var job = sample()
            let journal = DownloadJournal(root: folder)
            XCTAssertTrue(job.shouldRefresh(status: code, producedResumeData: true))
            job.refreshed = true
            XCTAssertFalse(job.shouldRefresh(status: code, producedResumeData: false))
            try journal.checkpoint(&job, data: blob(), status: nil, paused: true, error: nil)
            let old = job
            try journal.checkpoint(&job, data: blob(), status: code, paused: false, error: "过期")
            XCTAssertFalse(job.hasResumeData)
            XCTAssertNil(journal.resumeData(for: old, quality: .lossless))
            XCTAssertEqual(job.bytes, 0)
        }
    }

    func testInvalidDataUnsafeURLAndMissingTemporaryFile() throws {
        let journal = DownloadJournal(root: folder)
        var job = sample()
        job.resuming = true
        XCTAssertFalse(job.shouldRefresh(status: nil, producedResumeData: false))
        XCTAssertTrue(job.shouldRefresh(status: nil, producedResumeData: false, invalidResume: true))
        XCTAssertFalse(job.shouldRefresh(status: nil, producedResumeData: true))
        for data in [Data(), Data([8, 9]), try blob("http://example.org/audio"), try blob("https://u:p@cdn.example.org/")] {
            try journal.checkpoint(&job, data: data, status: nil, paused: true, error: nil)
            XCTAssertFalse(job.hasResumeData)
            XCTAssertNil(journal.resumeData(for: job, quality: .lossless))
        }
    }

    func testPreflightFailureKeepsCheckpointWithoutResettingExpiry() throws {
        let journal = DownloadJournal(root: folder)
        var job = sample()
        let data = try blob()
        try journal.checkpoint(&job, data: data, status: nil, paused: true, error: nil)
        let file = folder.appendingPathComponent("Downloads/ResumeData/\(job.id.uuidString).resume")
        let before = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        job.phase = .resolving
        job.resuming = true
        try journal.checkpoint(&job, data: nil, status: nil, paused: false, error: "DNS")
        XCTAssertEqual(journal.resumeData(for: job, quality: .lossless), data)
        XCTAssertEqual(job.bytes, 512)
        XCTAssertEqual(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, before)
        try journal.checkpoint(&job, data: nil, status: nil, paused: false, error: "invalid", invalidResume: true)
        XCTAssertFalse(job.hasResumeData)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testBackgroundHostIsRestrictedToDirectHTTPSCloudAssets() throws {
        let direct = try XCTUnwrap(URL(string: "https://m1.music.126.net/track.mp3"))
        XCTAssertEqual(DownloadJob.directHost(direct), "m1.music.126.net")
        for value in ["https://music.163.com/song/media/outer/url", "https://cdn.example.com/file",
                      "https://m1.music.126.net.example.org/file", "http://m1.music.126.net/file",
                      "https://m1.music.126.net:8080/file", "https://user@m1.music.126.net/file"] {
            XCTAssertNil(DownloadJob.directHost(try XCTUnwrap(URL(string: value))))
        }
    }

    func testProgressResetAndResumeRequiresACompleteFile() {
        var job = sample()
        job.progress(128, total: 1024)
        XCTAssertEqual(job.bytes, 512)
        job.progress(0, total: 2048, reset: true)
        XCTAssertEqual(job.bytes, 0)
        XCTAssertTrue(DownloadResponse.accepts(status: 206, mime: "audio/mpeg", range: "bytes 512-1023/1024",
                                               resumed: true, expected: 512, bytes: 1024, encoded: false))
        for range in ["bytes 512-1023/2048", "bytes 512-999/1024", "bytes */1024"] {
            XCTAssertFalse(DownloadResponse.accepts(status: 206, mime: "audio/mpeg", range: range,
                                                    resumed: true, expected: 512, bytes: 1024, encoded: false))
        }
        XCTAssertFalse(DownloadResponse.accepts(status: 206, mime: "audio/mpeg", range: "bytes 512-1023/1024",
                                                resumed: false, expected: 512, bytes: 1024, encoded: false))
        XCTAssertFalse(DownloadResponse.accepts(status: 200, mime: "audio/mpegurl", range: nil,
                                                resumed: true, expected: 512, bytes: 512, encoded: false))
    }
}

final class ListeningExperienceTests: XCTestCase {
    func testLaunchDefaultsAndPreviewOverride() throws {
        var preferences = SourceConfig()
        XCTAssertFalse(preferences.autoplay)
        XCTAssertFalse(preferences.showWaveform)
        preferences.autoplay = true
        preferences.showWaveform = true
        let saved = try JSONDecoder().decode(SourceConfig.self, from: JSONEncoder().encode(preferences))
        XCTAssertTrue(saved.showWaveform)
        XCTAssertTrue(saved.resumeOnLaunch(arguments: []))
        XCTAssertFalse(saved.resumeOnLaunch(arguments: ["BearMusic", "-preview", "lyrics"]))
    }

    func testPinyinOrderedGapsAndCompletionPriority() {
        let song = Track(title: "朋友的酒", artist: "周杰伦", album: "夜曲", filename: "", duration: 180)
        for term in ["pydj", "PENGyouDEjiu", "ZJL", "zhoujielun", "朋的酒", "朋酒"] {
            XCTAssertEqual(MusicSearch.Query(term).ranked([song]) { [$0.title, $0.artist] }.count, 1, term)
        }
        XCTAssertEqual(MusicSearch.Query("酒朋").score(song.title), 0)
        XCTAssertGreaterThan(MusicSearch.Query("夜").score("夜曲"), MusicSearch.Query("夜").score("深夜"))
        let history = ["夜晚", "夜曲"]
        let list = MusicSearch.suggestions("夜", history: history, library: [song], remote: ["夜晚", "夜空"])
        XCTAssertEqual(list.map(\.text), ["夜晚", "夜曲", "夜空"])
        XCTAssertEqual(list.first?.origin, .history)
        XCTAssertEqual(MusicSearch.suggestions("zjl", history: [], library: [song]).first?.origin, .library)
        XCTAssertEqual(MusicSearch.alternative("夜曲（原版） - 周杰伦"), "夜曲 周杰伦")
        XCTAssertEqual(MusicSearch.alternative("夜曲 周杰伦"), "周杰伦")
        XCTAssertNil(MusicSearch.alternative("夜曲"))
    }

    func testSingleRomanInputStaysLocalAndNeverUsesSuggestionPool() async throws {
        for term in ["n", "N", "7", " n ", "！"] {
            let candidates = try await CatalogSearch.suggestionCandidates(term, using: CatalogRequests()) { _ in
                XCTFail("Unexpected suggestion request for \(term)")
                return Data()
            }
            XCTAssertTrue(candidates.isEmpty)
        }
        XCTAssertEqual(MusicSearch.suggestions("n", history: ["Night"], library: [], remote: ["Noise"]).map(\.text), ["Night"])
    }

    func testRelevantDuplicateBeyondFirstEightSuggestionsSurvives() async throws {
        let json = #"{"code":200,"result":{"songs":[{"name":"同名","ar":[{"name":"甲"}]},{"name":"一"},{"name":"二"},{"name":"三"},{"name":"四"},{"name":"五"},{"name":"六"},{"name":"七"},{"name":"同名","ar":[{"name":"周杰伦"}]}],"artists":[{"name":"周杰伦"}]}}"#
        let remote = try await CatalogSearch.suggestionCandidates("周杰", using: CatalogRequests()) { _ in Data(json.utf8) }
        let results = MusicSearch.completions("周杰", local: [], remote: remote)
        XCTAssertEqual(results.map(\.text), ["同名", "周杰伦"])
        XCTAssertEqual(results.first?.detail, "周杰伦")
    }

    func testOnlyRelevantSongsAndArtistsReachCompletions() async throws {
        let json = #"""
        {"code":200,"result":{
          "songs":[{"name":"难得有情人","artists":[{"name":"关淑怡"}]},{"name":"无关歌曲","ar":[{"name":"配角"}]}],
          "artists":[{"name":"关淑怡"},{"name":"陌生歌手"}],
          "albums":[{"name":"关淑怡精选"}],"playlists":[{"name":"关淑怡写作业必备歌单"}],
          "allMatch":[{"keyword":"关淑怡打游戏bgm"}]
        }}
        """#
        for term in ["淑", "gsY", "guanshu"] {
            let remote = try await CatalogSearch.suggestionCandidates(term, using: CatalogRequests()) { _ in Data(json.utf8) }
            XCTAssertEqual(remote.count, 4)
            let items = MusicSearch.completions(term, local: [], remote: remote)
            XCTAssertEqual(items.map(\.text), ["难得有情人", "关淑怡"])
            XCTAssertEqual(items.map(\.origin), [.song, .artist])
            XCTAssertEqual(items.compactMap(\.detail), ["关淑怡", "歌手"])
        }
        let songs = (0..<12).map { MusicSearch.Suggestion(text: "问候\($0)", origin: .song) }
        let history = MusicSearch.suggestions("问", history: ["问候0"], library: [])
        let result = MusicSearch.completions("问", local: history, remote: songs)
        XCTAssertEqual(result.count, 8)
        XCTAssertEqual(Set(result.map(\.id)).count, 8)
        XCTAssertEqual(result.first?.origin, .history)
    }

    func testRemoteCompletionUsesOnlyHTTPSAndDeduplicates() async throws {
        let suggestions = try await CatalogSearch.suggestions("夜&雨") { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "music.163.com")
            XCTAssertEqual(url.path, "/api/search/suggest/web")
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "夜&雨")
            XCTAssertFalse(request.httpShouldHandleCookies)
            return Data(#"{"code":200,"result":{"songs":[{"name":"夜曲"}],"artists":[{"name":"周杰伦"}],"albums":[{"name":"夜曲"}]}}"#.utf8)
        }
        XCTAssertEqual(suggestions, ["夜曲", "周杰伦"])
    }

    func testOffsetsPersistPerRecordingAndReset() throws {
        var library = MusicLibrary()
        let song = Track(title: "夜曲", artist: "周杰伦", album: "", filename: "", duration: 200)
        var other = Track(title: "夜曲（完整版）", artist: "周杰伦", album: "", filename: "", duration: 202)
        XCTAssertEqual(library.lyricOffsetSeconds(for: song), 0)
        library.setLyricOffset(1.6, for: song)
        library = try JSONDecoder().decode(MusicLibrary.self, from: JSONEncoder().encode(library))
        XCTAssertEqual(library.lyricOffsetSeconds(for: song), 1.5)
        XCTAssertEqual(library.lyricOffsetSeconds(for: other), 1.5)
        other.duration = 244
        XCTAssertEqual(library.lyricOffsetSeconds(for: other), 0)
        library.setLyricOffset(-31, for: song)
        XCTAssertEqual(library.lyricOffsetSeconds(for: song), -30)
        library.setLyricOffset(45, for: song)
        XCTAssertEqual(library.lyricOffsetSeconds(for: song), 30)
        library.setLyricOffset(0, for: song)
        XCTAssertEqual(library.lyricOffsetSeconds(for: song), 0)
        XCTAssertEqual(Lyrics.adjustedTime(0.1, offset: -0.5), 0)
        XCTAssertEqual(Lyrics("[00:02]夜曲").index(at: Lyrics.adjustedTime(1.5, offset: 0.5)), 0)
    }

    func testTimingPriorityAndExplicitPlainReading() throws {
        let song = Track(title: "夜曲", artist: "周杰伦", album: "", filename: "", duration: 200)
        let good = try XCTUnwrap(LyricCandidate(title: "歌", artist: "甲", album: "", duration: 203, source: "kw",
                                               text: "[00:02]甲", match: .alternative))
        let other = try XCTUnwrap(LyricCandidate(title: "歌", artist: "甲", album: "", duration: 196, source: "wy",
                                                text: "[00:02]乙", match: .recording))
        XCTAssertEqual(LyricsLookup.sorted([other, good], original: song, sources: ["wy", "kw"]).first?.id, good.id)
        XCTAssertEqual(good.timingLabel(200), "时长吻合")
        XCTAssertTrue(other.timingLabel(200).hasPrefix("时长差"))
        let plain = try XCTUnwrap(LyricsLookup.timeline("第一句\n第二句", allowPlain: true))
        XCTAssertEqual(plain.plainLines, ["第一句", "第二句"])
        XCTAssertNil(plain.index(at: 10))
        XCTAssertNil(LyricsLookup.timeline("纯文本"))
    }
}
