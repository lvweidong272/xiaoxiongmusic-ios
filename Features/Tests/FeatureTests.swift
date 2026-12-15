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
