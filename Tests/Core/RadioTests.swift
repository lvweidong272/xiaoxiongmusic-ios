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

    func testDJFiltersCalmFavoritesAndCatalogBeforeRankingAndPreload() {
        let styles = ["轻音乐", "纯音乐", "助眠", "冥想", "白噪音", "轻钢琴", "古筝", "舒缓", "民谣", "Ambient",
                      "Easy Listening", "new AGE", "Instrumental", "Lo-Fi", "lofi", "Lo‑Fi", "Lo Fi"]
        let calm = styles.map { song("常听 \($0)", genre: $0) }
        let taste = RadioTaste(genres: styles, freshness: 0)
        let beat = song("夜跑节奏", genre: "House")
        var library = MusicLibrary()
        library.add(calm + [beat])
        for track in calm { library.toggleFavorite(track) }
        XCTAssertTrue(library.radio(.personal, taste: taste).contains(calm[0]))
        for scene in ["", "电子舞曲", "复古迪斯科", "夜跑", "律动爵士", "松弛爵士", "轻音乐"] {
            let seeds = library.radioSeeds(.dj, mood: scene, taste: taste)
            XCTAssertFalse(seeds.isEmpty)
            XCTAssertTrue(seeds.allSatisfy { term in !styles.contains(where: term.contains) })
            let hits = styles.map { song("\(scene) DJ · \($0)") }
            XCTAssertEqual(library.radioMix(.dj, local: calm + [beat], online: hits, taste: taste), [beat])
        }
        library.select(beat, in: [beat] + calm)
        XCTAssertNil(library.nextPlayable(in: .dj, automatic: false, offlineCache: nil))
    }

    func testDJIgnoresNonDanceTasteButPreservesFreshnessAndDancePreferences() {
        let taste = RadioTaste(genres: ["轻音乐", "古典", "New Age", "电子"], freshness: 0.7)
        let dance = RadioTaste(genres: ["电子"], freshness: 0.7)
        XCTAssertEqual(DJSelection.rankingTaste(taste), dance)
        let tracks = [song("古典舞曲"), song("Party Dance"), song("EDM"), song("电子舞曲")]
        var library = MusicLibrary()
        library.add(tracks)
        for seed in 0..<12 {
            var a = RadioTestRandom(state: UInt64(seed)), b = a
            let mixed = library.radio(.dj, count: 4, now: now, using: &a, taste: taste)
            XCTAssertEqual(mixed, library.radio(.dj, count: 4, now: now, using: &b, taste: dance))
        }
    }

    func testColdStartSeedsRespectSelectedGenresMoodAndFavorites() throws {
        let library = MusicLibrary()
        let taste = RadioTaste(genres: ["电子", "爵士", "电子", "   "], freshness: 0.65)
        XCTAssertEqual(taste.choices, ["电子", "爵士"])
        XCTAssertEqual(Set(library.radioSeeds(.personal, taste: taste)), Set(taste.choices))
        XCTAssertEqual(Set(library.radioSeeds(.dj, taste: taste)), ["电子 DJ", "爵士 DJ"])
        XCTAssertEqual(library.radioSeeds(.discovery, mood: "  露营  ", taste: taste), ["露营"])
        XCTAssertTrue(library.radioSeeds(.favorites, taste: taste).isEmpty)
        XCTAssertTrue(library.radioSeeds(.personal, taste: taste, limit: 0).isEmpty)
        XCTAssertFalse(library.radioSeeds(.personal).isEmpty)
        let data = try JSONEncoder().encode(taste)
        XCTAssertEqual(try JSONDecoder().decode(RadioTaste.self, from: data), taste)
        XCTAssertEqual(RadioTaste(freshness: -3).ratio, 0)
        XCTAssertEqual(RadioTaste(freshness: 50).ratio, 1)
        XCTAssertEqual(RadioTaste(freshness: .nan).ratio, 0.5)
    }

    func testPositiveHistoryCreatesSearchTermsButSkipsAndDislikesDoNot() {
        let liked = song("A", artist: "禾", genre: "爵士")
        let skipped = song("B", artist: "风", genre: "民谣")
        let blocked = song("C", artist: "雪", genre: "摇滚")
        let demo = song("D", artist: "小熊音乐", genre: "钢琴")
        var library = MusicLibrary()
        library.add([liked, skipped, blocked, demo])
        library.toggleFavorite(liked)
        library.recordExit(skipped.id, completed: false, listened: 3)
        library.toggleDislike(blocked)
        library.toggleFavorite(demo)
        XCTAssertEqual(library.radioSeeds(.personal), ["禾", "爵士"])
        XCTAssertEqual(library.radioSeeds(.discovery, limit: 1), ["爵士"])
        XCTAssertEqual(library.radioSeeds(.personal, taste: RadioTaste(genres: ["古典"], freshness: 1),
                                          limit: 1), ["古典"])
    }

    func testMixControlsActualFreshRatioAndSkipsReplaysBeforeUsingFallback() {
        let known = (1...12).map { song("Known \($0)") }
        let unheard = (1...12).map { song("New \($0)") }
        var library = MusicLibrary()
        library.add(known + Array(unheard.prefix(2)))
        for track in known { library.toggleFavorite(track) }
        library.markPlayed(known[0].id, now: now)
        let knownIDs = Set(known.map(\.id))
        var random = RadioTestRandom(state: 11)
        for expected in [0, 2, 5, 8, 10] {
            let taste = RadioTaste(freshness: Double(expected) / 10)
            let mix = library.radioMix(.personal, local: library.collection, online: unheard, taste: taste,
                                       count: 10, now: now, using: &random)
            XCTAssertEqual(mix.count, 10)
            XCTAssertEqual(mix.filter { !knownIDs.contains($0.id) }.count, expected)
            XCTAssertEqual(Set(mix.map(\.id)).count, 10)
            XCTAssertFalse(mix.contains(known[0]))
        }
        let fallback = library.radioMix(.personal, local: known, online: [],
                                        taste: RadioTaste(freshness: 1), count: 12, now: now, using: &random)
        XCTAssertEqual(fallback.count, 12)
        XCTAssertEqual(fallback.last, known[0])
        XCTAssertEqual(library.tracks.count, known.count + 2)
    }

    func testMixDeduplicatesAcrossProvidersAndDoesNotReintroduceDislikes() {
        let local = song("一个夏天", artist: "海")
        let blocked = song("黑夜", artist: "夜")
        var hidden = song("黑夜", artist: "夜")
        hidden.online = OnlineSong(source: "wy", songID: "2")
        var duplicate = song("一个夏天", artist: "海")
        duplicate.online = OnlineSong(source: "tx", songID: "3")
        let other = song("一个夏天", artist: "风")
        var library = MusicLibrary()
        library.add([local, blocked])
        library.toggleDislike(blocked)
        library.toggleFavorite(local)
        let mixed = library.radioMix(.personal, local: [local], online: [duplicate, other, hidden])
        XCTAssertEqual(Set(mixed.map(\.id)), [local.id, other.id])
        XCTAssertEqual(library.radioMix(.favorites, local: [local], online: [other]), [local])
    }

    func testTasteOfflineMixAndExplanationAreBasedOnSavedFeedback() {
        let jazz = song("Evening", artist: "Trio", genre: "Jazz")
        var remote = song("Waltz", artist: "Other", genre: "Jazz")
        remote.online = OnlineSong(source: "wy", songID: "47")
        let singer = song("Violet", artist: "Trio", genre: "Blues")
        var library = MusicLibrary()
        library.add([jazz, remote, singer])
        library.toggleFavorite(jazz)
        let taste = RadioTaste(genres: ["爵士"])
        XCTAssertEqual(Set(library.radio(.personal, offlineCache: [], taste: taste).map(\.id)), [jazz.id, singer.id])
        XCTAssertEqual(library.radioReason(for: jazz, taste: taste, mode: .personal), "你喜欢的歌")
        XCTAssertEqual(library.radioReason(for: remote, taste: taste, mode: .personal), "符合你选的「爵士」")
        XCTAssertNotNil(library.radioReason(for: singer, taste: taste, mode: .personal))
        library.toggleDislike(jazz)
        XCTAssertNil(library.radioReason(for: singer, taste: taste, mode: .personal))
        XCTAssertEqual(library.radioReason(for: jazz, taste: taste, mode: .personal), "不再推荐这首歌")
    }

    func testOfflineLocalRecordingNeverTurnsIntoUncachedOnlineEdition() {
        var remote = song("回家", artist: "一月")
        remote.online = OnlineSong(source: "wy", songID: "100")
        let local = song("回家", artist: "一月")
        var library = MusicLibrary()
        library.add([remote, local])
        XCTAssertEqual(library.radio(.personal, offlineCache: []), [local])
        XCTAssertEqual(library.radio(.personal, offlineCache: [], taste: RadioTaste(genres: ["民谣"])), [local])
    }

    func testRecentAndSkippedCandidatesAreUsedOnlyAfterOtherSongsRunOut() {
        var library = MusicLibrary()
        let recent = song("最近"), skipped = song("跳过"), untouched = song("待听")
        library.add([recent, skipped, untouched])
        library.toggleFavorite(recent)
        library.markPlayed(recent.id, now: now.addingTimeInterval(-20))
        library.recordExit(skipped.id, completed: false, listened: 4)
        library.recordExit(skipped.id, completed: false, listened: 4)
        var random = RadioTestRandom(state: 99)
        let mix = library.radioMix(.personal, local: library.collection, online: [],
                                   taste: RadioTaste(freshness: 0), count: 2, now: now, using: &random)
        XCTAssertEqual(mix.first, untouched)
        XCTAssertEqual(mix.count, 2)
    }
}
