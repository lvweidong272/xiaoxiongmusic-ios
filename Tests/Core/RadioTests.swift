import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

private struct RadioTestRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}

final class RadioTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 500_000)

    private func song(_ title: String, artist: String = "", genre: String? = nil) -> Track {
        var track = Track(title: title, artist: artist, album: "", filename: title + ".m4a",
                          duration: 240, addedAt: now)
        track.genre = genre
        return track
    }

    func testAllModesRespectLimitsDislikesAndUniqueIDs() {
        let songs = (1...12).map { song("Track \($0)") }
        var library = MusicLibrary()
        XCTAssertTrue(library.radio(.personal, count: 20).isEmpty)
        library.add(songs)
        XCTAssertTrue(library.radio(.favorites, count: 20).isEmpty)
        songs.prefix(5).forEach { library.toggleFavorite($0) }
        library.toggleDislike(songs[0])
        library.toggleDislike(songs[11])
        for mode in RadioMode.allCases {
            XCTAssertTrue(library.radio(mode, count: 0).isEmpty)
            XCTAssertTrue(library.radio(mode, count: -1).isEmpty)
            let session = library.radio(mode, count: 100)
            XCTAssertEqual(session.count, mode == .favorites ? 4 : 10)
            XCTAssertEqual(Set(session.map(\.id)).count, session.count)
            XCTAssertFalse(session.contains(where: library.isDisliked))
            if mode == .favorites { XCTAssertTrue(session.allSatisfy(library.isFavorite)) }
            XCTAssertEqual(library.radio(mode, count: 3).count, 3)
        }
        XCTAssertEqual(RecommendationEngine.rank(library.tracks, stats: library.stats).count, 10)
        XCTAssertEqual(Set(RadioMode.allCases.map(\.title)).count, 4)
    }

    func testOfflineRadioFiltersBeforeTakingTheLimitAndIgnoresTemporarySuggestions() {
        var library = MusicLibrary()
        let local = song("Local")
        var cached = song("Cached")
        cached.online = OnlineSong(source: "wy", songID: "10")
        var remote = song("Online")
        remote.online = OnlineSong(source: "kw", songID: "11")
        var temporary = song("Not yet played")
        temporary.queueOnly = true
        library.add([local, cached, remote, temporary])
        library.toggleFavorite(remote)
        library.toggleFavorite(cached)
        XCTAssertEqual(library.radio(.favorites, count: 1, offlineCache: [cached.id]).map(\.id), [cached.id])
        XCTAssertEqual(library.radio(.personal, offlineCache: []).map(\.id), [local.id])
        XCTAssertEqual(Set(library.radio(.dj, offlineCache: [cached.id]).map(\.id)), [local.id, cached.id])
        XCTAssertEqual(Set(library.radio(.discovery).map(\.id)), [local.id, cached.id, remote.id])
    }

    func testPreloadAndAdvanceAgreeWhenSignalDropsOrFavoritesChange() {
        var library = MusicLibrary()
        let playing = song("Playing"), local = song("Local")
        var remote = song("Remote")
        remote.online = OnlineSong(source: "kw", songID: "1")
        remote.queueOnly = true
        var cached = song("Cached")
        cached.online = OnlineSong(source: "wy", songID: "2")
        let queue = [playing, remote, cached, local]
        library.add(queue)
        library.select(playing, in: queue)
        XCTAssertEqual(library.nextPlayable(in: .personal, automatic: true, offlineCache: nil)?.id, remote.id)
        XCTAssertEqual(library.nextPlayable(in: .personal, automatic: true, offlineCache: [cached.id])?.id, cached.id)
        XCTAssertEqual(library.nextPlayable(in: nil, automatic: true, offlineCache: [])?.id, local.id)
        XCTAssertEqual(library.current?.id, playing.id)
        XCTAssertFalse(library.collection.contains { $0.id == remote.id })
        library.toggleFavorite(cached)
        library.toggleFavorite(local)
        XCTAssertEqual(library.nextPlayable(in: .favorites, automatic: false, offlineCache: nil)?.id, cached.id)
        library.toggleFavorite(cached)
        XCTAssertEqual(library.nextPlayable(in: .favorites, automatic: false, offlineCache: nil)?.id, local.id)
        library.toggleDislike(local)
        XCTAssertNil(library.nextPlayable(in: .favorites, automatic: false, offlineCache: nil))
        XCTAssertNil(library.nextPlayable(in: .dj, automatic: false, offlineCache: []))
    }

    func testSingleRepeatDoesNotOverrideRadioDislikesOnManualSkip() {
        let a = song("Playing"), b = song("Skipped"), c = song("Allowed")
        var library = MusicLibrary()
        library.add([a,b,c])
        library.setMode(.single)
        library.toggleDislike(b)
        XCTAssertEqual(library.nextPlayable(in: .dj, automatic: true, offlineCache: nil)?.id, a.id)
        XCTAssertEqual(library.nextPlayable(in: .dj, automatic: false, offlineCache: nil)?.id, c.id)
        XCTAssertEqual(library.nextPlayable(in: nil, automatic: false, offlineCache: nil)?.id, b.id)
        library.toggleDislike(a)
        XCTAssertNil(library.nextPlayable(in: .dj, automatic: true, offlineCache: nil))
    }

    func testSeededMixIsReproducibleAndFreshForDifferentDraws() {
        var library = MusicLibrary()
        library.add((1...20).map { song("Title \($0)") })
        for mode in [RadioMode.personal, .discovery, .dj] {
            var first = RadioTestRandom(state: 100), second = RadioTestRandom(state: 100)
            let initial = library.radio(mode, count: 12, now: now, using: &first)
            XCTAssertEqual(initial, library.radio(mode, count: 12, now: now, using: &second))
            XCTAssertNotEqual(initial, library.radio(mode, count: 12, now: now, using: &first))
        }
    }

    func testPersonalRespectsTasteAndRecentAndQuickSkips() {
        let fresh = song("Fresh"), skipped = song("Skip"), recent = song("Recent"), liked = song("Liked")
        var library = MusicLibrary()
        library.add([fresh, recent, skipped, liked])
        library.toggleFavorite(liked)
        library.toggleFavorite(recent)
        library.markPlayed(recent.id, now: now)
        for _ in 1...5 { library.recordExit(skipped.id, completed: false, listened: 6) }
        for seed in 1...10 {
            var random = RadioTestRandom(state: UInt64(seed))
            XCTAssertEqual(library.radio(.personal, count: 4, now: now, using: &random),
                           [liked, fresh, skipped, recent])
        }
    }

    func testDiscoveryPrioritizesUnheardMusicAndDeprioritizesCurrentPlayback() {
        let active = song("Now"), heard = song("Heard"), new = song("New")
        var library = MusicLibrary()
        library.add([active, heard, new])
        library.toggleFavorite(heard)
        library.markPlayed(heard.id, now: now.addingTimeInterval(-90_000))
        library.markPlayed(active.id, now: now)
        var random = RadioTestRandom(state: 12)
        XCTAssertEqual(library.radio(.discovery, count: 3, now: now, using: &random), [new, heard, active])
        XCTAssertEqual(library.radio(.personal, count: 1, now: now, using: &random), [heard])
        XCTAssertEqual(library.current, active)
    }

    func testGenreAndListeningTimeInfluenceColdTracksWithoutTreatingUnknownAsGenre() {
        let longPlay = song("Played", genre: " City Pop "), related = song("Related", genre: "city pop")
        let unknown = song("A", genre: "Unknown"), other = song("B", genre: "unknown")
        var library = MusicLibrary()
        library.add([longPlay, unknown, other, related])
        library.recordListening(1_800, for: longPlay.id)
        library.toggleFavorite(unknown)
        let ranked = RecommendationEngine.rank(library.tracks, stats: library.stats, now: now)
        XCTAssertEqual(ranked.map(\.track), [unknown, longPlay, related, other])
        XCTAssertEqual(ranked[2].reason, "与你喜欢的曲风相近")
    }

    func testDJUsesEnergyThenCarriesStyleAcrossArtistsAndAvoidsImmediateReplays() {
        let anchor = song("Anchor", artist: "Artist A", genre: "House")
        let related = song("Related", artist: "Artist B", genre: "house")
        let remix = song("Song (DJ Remix)", artist: "Artist C")
        let slow = song("Slow", artist: "Artist D", genre: "Acoustic")
        var library = MusicLibrary()
        library.add([slow, remix, related, anchor])
        library.toggleFavorite(anchor)
        for seed in 1...12 {
            var random = RadioTestRandom(state: UInt64(seed))
            XCTAssertEqual(library.radio(.dj, count: 4, now: now, using: &random), [anchor, related, remix, slow])
        }
        library.select(anchor)
        library.markPlayed(anchor.id, now: now)
        var random = RadioTestRandom(state: 1)
        XCTAssertFalse(library.radio(.dj, count: 3, now: now, using: &random).contains(anchor))
    }

    func testDJRecognizesChineseEditsWithoutMatchingLettersInsideEnglishWords() {
        let chill = song("Adjacent"), original = song("夜风"), edit = song("夜风DJ版")
        var library = MusicLibrary()
        library.add([chill, original, edit])
        var random = RadioTestRandom(state: 0)
        XCTAssertEqual(library.radio(.dj, count: 1, now: now, using: &random), [edit])
    }
}
