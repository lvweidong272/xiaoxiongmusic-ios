import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class MusicLibraryTests: XCTestCase {
    func testNewQueuesKeepTheSongsIUsedAndDropUnplayedSuggestions() throws {
        var library = MusicLibrary()
        let local = track("local")
        var suggested = (0...3).map { track("online-\($0)") }
        for i in suggested.indices {
            suggested[i].queueOnly = true
            suggested[i].online = OnlineSong(source: "wy", songID: String(i + 1))
        }
        library.add([local] + suggested)
        library.select(local, in: [local] + suggested)
        XCTAssertEqual(library.collection, [local])
        library.advance()
        XCTAssertEqual(library.current?.id, suggested[0].id)
        library.toggleFavorite(suggested[1])
        let playlist = try XCTUnwrap(library.createPlaylist("Keep"))
        library.add(suggested[2], to: playlist.id)
        library.select(local, in: [local])
        XCTAssertEqual(library.collection.map(\.id), [local.id] + suggested.prefix(3).map(\.id))
        XCTAssertNil(library.track(suggested[3].id))
        XCTAssertEqual(library.tracks(in: playlist).map(\.id), [suggested[2].id])
        XCTAssertTrue(library.isFavorite(suggested[1]))
    }

    private func track(_ name: String) -> Track {
        Track(title: name, artist: "小熊", album: "", filename: name, duration: 180)
    }

    func testIndexRoundTripRestoresShuffleFavoritesAndPosition() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(try LibraryFiles.load(at: root))
        let tracks = ["one.m4a", "two.mp3", "three.wav"].map(track)
        var library = MusicLibrary()
        library.add(tracks + [tracks[0]])
        library.toggleFavorite(tracks[0])
        library.setMode(.shuffle)
        library.advance()
        let current = try XCTUnwrap(library.current)
        library.markPlayed(current.id)
        library.remember(36.75, for: current.id)
        try LibraryFiles.save(library, at: root)
        let restored = try XCTUnwrap(LibraryFiles.load(at: root))
        XCTAssertEqual(restored, library)
        XCTAssertEqual(restored.tracks.count, 3)
        XCTAssertTrue(restored.isFavorite(tracks[0]))
        XCTAssertEqual(restored.position, 36.75)
        XCTAssertEqual(restored.queue.nextID(), library.queue.nextID())
    }

    func testEmptySavedLibraryStaysEmptyAndBadIndexIsNotReplaced() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try LibraryFiles.save(MusicLibrary(), at: root)
        XCTAssertEqual(try LibraryFiles.load(at: root), MusicLibrary())
        let url = root.appendingPathComponent("library.json")
        let invalid = Data("{".utf8)
        try invalid.write(to: url)
        XCTAssertThrowsError(try LibraryFiles.load(at: root))
        XCTAssertEqual(try Data(contentsOf: url), invalid)
    }

    func testQueueSubsetAndDeletingCurrentOrLastItem() {
        let a = track("A.mp3"), b = track("B.mp3"), c = track("C.mp3")
        var library = MusicLibrary()
        library.add([a, b])
        library.select(b, in: [b])
        library.add([c])
        XCTAssertEqual(library.queue.ids, [b.id])
        library.remember(40, for: b.id)
        library.toggleFavorite(b)
        library.remove(b)
        XCTAssertEqual(library.queue.ids, [a.id, c.id])
        XCTAssertEqual(library.current, a)
        XCTAssertEqual(library.position, 0)
        XCTAssertNil(library.stats[b.id])
        library.remember(25, for: a.id)
        library.remove(c)
        XCTAssertEqual(library.position, 25)
        library.remove(a)
        XCTAssertNil(library.current)
        XCTAssertTrue(library.queue.ids.isEmpty)
        XCTAssertEqual(library.position, 0)
    }

    func testStaleProgressAndRapidDoubleTapDoNotAffectNextTrack() {
        let a = track("one"), b = track("two")
        var library = MusicLibrary()
        library.add([a, b])
        library.recordExit(a.id, completed: false, listened: 0.1)
        library.advance()
        library.remember(7, for: b.id)
        library.remember(.nan, for: b.id)
        library.remember(62, for: a.id)
        XCTAssertEqual(library.position, 7)
        XCTAssertNil(library.stats[a.id])
        library.recordExit(b.id, completed: false, listened: 10)
        library.recordExit(b.id, completed: false, listened: 55)
        library.recordExit(b.id, completed: true, listened: 180)
        XCTAssertEqual(library.stats[b.id]?.skips, 1)
        XCTAssertEqual(library.stats[b.id]?.completions, 1)
    }

    func testFileNamesAreNotUsedAsPathsAndAmbiguousLyricsAreRejected() {
        let a = track("歌手 - 曲名.mp3"), b = track("歌手 - 曲名.M4A")
        XCTAssertEqual(LibraryFiles.matchLyrics(named: "歌手 - 曲名.LRC", in: [a]), a)
        XCTAssertNil(LibraryFiles.matchLyrics(named: "歌手 - 曲名.lrc", in: [a, b]))
        XCTAssertNil(LibraryFiles.matchLyrics(named: "other.lrc", in: [a]))
        let unsafe = track("../../sensitive.mp3")
        let root = FileManager.default.temporaryDirectory
        let url = LibraryFiles.audioURL(for: unsafe, at: root)
        XCTAssertEqual(url.lastPathComponent, "audio.mp3")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, unsafe.id.uuidString)
        XCTAssertNotEqual(LibraryFiles.artworkURL(for: a, at: root), LibraryFiles.artworkURL(for: b, at: root))
    }

    func testOriginalIndexMigratesWithoutInferringListeningFromPosition() throws {
        // Match the actual 0.1.0 dictionary encoding (non-string keys form alternating pairs).
        let id = UUID()
        let old = """
        {
          "tracks":[{"id":"\(id)","title":"原曲","artist":"小熊","album":"","filename":"01.mp3",
                     "duration":180,"addedAt":0}],
          "stats":["\(id)", {"isFavorite":true,"completions":4,"skips":1,"lastPlayedAt":123.5}],
          "queue":{"ids":["\(id)"],"originalIDs":["\(id)"],"currentID":"\(id)","mode":"shuffle"},
          "position":58.5
        }
        """
        let decoder = JSONDecoder()
        let library = try decoder.decode(MusicLibrary.self, from: Data(old.utf8))
        XCTAssertEqual(library.current?.id, id)
        XCTAssertEqual(library.queue.mode, .shuffle)
        XCTAssertEqual(library.position, 58.5)
        XCTAssertEqual(library.history.map(\.id), [id])
        XCTAssertEqual(library.stats[id]?.isFavorite, true)
        XCTAssertEqual(library.stats[id]?.completions, 4)
        XCTAssertEqual(library.stats[id]?.skips, 1)
        XCTAssertEqual(library.stats[id]?.isDisliked, false)
        XCTAssertEqual(library.stats[id]?.listeningSeconds, 0)
        XCTAssertEqual(library.totalListeningSeconds, 0)
        XCTAssertTrue(library.playlists.isEmpty)
        XCTAssertEqual(try decoder.decode(MusicLibrary.self, from: JSONEncoder().encode(library)), library)
    }

    func testHistoryDeduplicatesAndActualTimeSurvivesRemoval() throws {
        let a = track("a"), b = track("b"), c = track("c")
        var library = MusicLibrary()
        library.add([a, b, c])
        let date = Date(timeIntervalSinceReferenceDate: 100)
        library.markPlayed(a.id, now: date)
        library.recordListening(8.25, for: a.id)
        library.remember(177, for: a.id)
        library.recordExit(a.id, completed: true, listened: 8.25)
        library.markPlayed(b.id, now: date.addingTimeInterval(10))
        library.recordListening(15, for: b.id)
        library.markPlayed(a.id, now: date.addingTimeInterval(20))
        library.recordListening(2.5, for: a.id)
        for invalid in [Double.nan, .infinity, -.infinity, -18, 0] {
            library.recordListening(invalid, for: c.id)
        }
        let unknown = UUID()
        library.recordListening(40, for: unknown)
        XCTAssertEqual(library.history.map(\.id), [a.id, b.id])
        XCTAssertNil(library.stats[unknown])
        XCTAssertNil(library.stats[c.id])
        XCTAssertEqual(library.stats[a.id]?.listeningSeconds, 10.75)
        XCTAssertEqual(library.totalListeningSeconds, 25.75)
        library.remove(a)
        library.recordListening(40, for: a.id)
        XCTAssertEqual(library.history, [b])
        XCTAssertNil(library.stats[a.id])
        XCTAssertEqual(library.totalListeningSeconds, 25.75)
        let data = try JSONEncoder().encode(library)
        XCTAssertEqual(try JSONDecoder().decode(MusicLibrary.self, from: data), library)
    }

    func testPlaylistEditsPreserveOrderRejectDuplicatesAndCleanUpMissingTracks() throws {
        let a = track("a"), b = track("b"), c = track("c")
        var library = MusicLibrary()
        library.add([a, b])
        let playlist = try XCTUnwrap(library.createPlaylist("  Road Trip\n"))
        XCTAssertEqual(playlist.name, "Road Trip")
        XCTAssertNil(library.createPlaylist("road trip"))
        XCTAssertNil(library.createPlaylist(" \n "))
        let second = try XCTUnwrap(library.createPlaylist("晨跑"))
        library.add(b, to: playlist.id)
        library.add(a, to: playlist.id)
        library.add(a, to: playlist.id)
        library.add(c, to: playlist.id)
        library.add(b, to: second.id)
        XCTAssertEqual(library.tracks(in: playlist), [b, a])
        XCTAssertEqual(library.tracks(in: second), [b])
        let data = try JSONEncoder().encode(library)
        library = try JSONDecoder().decode(MusicLibrary.self, from: data)
        XCTAssertEqual(library.playlists.first?.trackIDs, [b.id, a.id])
        library.remove(a, from: playlist.id)
        XCTAssertEqual(library.tracks(in: playlist), [b])
        XCTAssertNotNil(library.track(a.id))
        library.remove(b)
        XCTAssertTrue(library.playlists.allSatisfy { $0.trackIDs.isEmpty })
        library.deletePlaylist(playlist.id)
        XCTAssertEqual(library.playlists.map(\.id), [second.id])
        XCTAssertTrue(library.tracks(in: playlist).isEmpty)
        XCTAssertEqual(library.current, a)
    }

    func testMetadataUpdatePreservesListeningQueueAndPlaylistIdentity() throws {
        let a = track("a"), b = track("b")
        var library = MusicLibrary()
        library.add([a, b])
        library.toggleFavorite(a)
        library.markPlayed(a.id)
        library.remember(92, for: a.id)
        let playlist = try XCTUnwrap(library.createPlaylist("收藏"))
        library.add(a, to: playlist.id)
        var updated = a
        updated.title = "新曲名"
        updated.genre = "Funk"
        updated.duration = 80
        library.update(updated)
        library.update(track("missing"))
        XCTAssertEqual(library.current, updated)
        XCTAssertEqual(library.position, 80)
        XCTAssertEqual(library.queue.ids, [a.id, b.id])
        XCTAssertTrue(library.isFavorite(updated))
        XCTAssertEqual(library.history, [updated])
        XCTAssertEqual(library.tracks(in: playlist), [updated])
    }

    func testFavoriteAndDislikeAreMutuallyExclusiveAndPersist() throws {
        let a = track("a")
        var library = MusicLibrary()
        library.add([a])
        library.toggleFavorite(a)
        library.toggleDislike(a)
        library.toggleDislike(track("missing"))
        XCTAssertFalse(library.isFavorite(a))
        XCTAssertTrue(library.isDisliked(a))
        XCTAssertEqual(library.stats.count, 1)
        let bytes = try JSONEncoder().encode(library)
        library = try JSONDecoder().decode(MusicLibrary.self, from: bytes)
        XCTAssertTrue(library.isDisliked(a))
        library.toggleFavorite(a)
        XCTAssertTrue(library.isFavorite(a))
        XCTAssertFalse(library.isDisliked(a))
        library.toggleDislike(a)
        library.toggleDislike(a)
        XCTAssertFalse(library.isDisliked(a))
        XCTAssertFalse(library.isFavorite(a))
    }
}
