import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class MusicLibraryTests: XCTestCase {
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
}
