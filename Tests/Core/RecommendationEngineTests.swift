import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class RecommendationEngineTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func song(_ artist: String, age: TimeInterval = 0) -> Track {
        Track(title: "夜曲", artist: artist, album: "日落", filename: "夜曲.m4a",
              duration: 230, addedAt: now.addingTimeInterval(-age))
    }

    func testColdStartUsesDateThenLibraryOrderAndNoDuplicates() {
        let first = song("A", age: 1), second = song("B"), third = song("C")
        let ranked = RecommendationEngine.rank([first, second, third, second], stats: [:], now: now)
        XCTAssertEqual(ranked.map(\.id), [second.id, third.id, first.id])
        XCTAssertTrue(ranked.allSatisfy { !$0.reason.isEmpty })
        XCTAssertTrue(RecommendationEngine.rank([], stats: [:]).isEmpty)
    }

    func testLikesFinishesAndSkipsAffectPersonalOrder() {
        let liked = song("A"), replayed = song("B"), fresh = song("C"), skipped = song("D")
        let history = [
            liked.id: ListeningStats(isFavorite: true),
            replayed.id: ListeningStats(completions: 4),
            skipped.id: ListeningStats(skips: 3)
        ]
        let ranked = RecommendationEngine.rank([skipped, fresh, replayed, liked], stats: history, now: now)
        XCTAssertEqual(ranked.map(\.id), [liked.id, replayed.id, fresh.id, skipped.id])
        XCTAssertEqual(ranked.first?.reason, "你喜欢的歌")
    }

    func testExcludedCurrentTrackInformsArtistAffinityWithoutFeaturingItself() {
        let playing = song(" Iris "), related = song("IRIS"), different = song("Mica")
        let ranked = RecommendationEngine.rank(
            [different, related, playing],
            stats: [playing.id: ListeningStats(isFavorite: true)],
            excluding: playing.id,
            now: now
        )
        XCTAssertEqual(ranked.map(\.id), [related.id, different.id])
        XCTAssertEqual(ranked.first?.reason, "来自你常听的歌手")
    }

    func testUnknownArtistTagsDoNotUniteUnrelatedSongs() {
        for tag in ["", "未知歌手", "未知艺术家", "Unknown Artist"] {
            let playing = song(tag), sameTag = song(tag), other = song("A")
            let ranked = RecommendationEngine.rank(
                [other, sameTag, playing], stats: [playing.id: ListeningStats(isFavorite: true)],
                excluding: playing.id, now: now
            )
            XCTAssertEqual(ranked.first?.score, ranked.last?.score)
            XCTAssertEqual(ranked.first?.id, other.id)
        }
    }

    func testRecentPlayBacksOffThenRecovers() {
        let liked = song("A"), alternative = song("B")
        let history = [liked.id: ListeningStats(isFavorite: true, completions: 5, lastPlayedAt: now)]
        let recent = RecommendationEngine.rank([liked, alternative], stats: history, now: now)
        let later = RecommendationEngine.rank([liked, alternative], stats: history, now: now.addingTimeInterval(86400))
        XCTAssertEqual(recent.first?.id, alternative.id)
        XCTAssertEqual(later.first?.id, liked.id)
    }

    func testMetadataAndStatsRoundTripAndInvalidDurationIsStorable() throws {
        let track = Track(title: "晚风", artist: "秋", album: "", filename: "01 晚风.flac", duration: .nan, addedAt: now)
        XCTAssertEqual(track.duration, 0)
        let stats = [track.id: ListeningStats(isFavorite: true, completions: 10, skips: 1, lastPlayedAt: now)]
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(Track.self, from: encoder.encode(track)), track)
        XCTAssertEqual(try decoder.decode([UUID: ListeningStats].self, from: encoder.encode(stats)), stats)
    }

    func testPickedStylesBoostRealMetadataAndDoNotMatchSubstringsOfEnglishWords() {
        var ambient = song("A"), jazz = song("B"), rock = song("C"), miss = song("D")
        ambient.genre = "Ambient"
        jazz.genre = "Smooth Jazz"
        rock.genre = "Alternative Rock"
        miss.genre = "Rocket Science"
        let taste = RadioTaste(genres: ["爵士", "摇滚"])
        let results = RecommendationEngine.rank([ambient, miss, jazz, rock], stats: [:], now: now, taste: taste)
        XCTAssertEqual(results.map(\.id), [jazz.id, rock.id, ambient.id, miss.id])
        XCTAssertEqual(results.prefix(2).map(\.reason), ["偏好 · 爵士", "偏好 · 摇滚"])
        XCTAssertNil(taste.match(miss))
    }

    func testAnExplicitDislikeStaysExcludedEvenIfGenreAndArtistArePreferred() {
        var rejected = song("雨"), related = song("雨"), alternate = song("风")
        rejected.genre = "民谣"
        related.genre = "Folk"
        alternate.genre = "Folk"
        let stats = [rejected.id: ListeningStats(isDisliked: true)]
        let results = RecommendationEngine.rank([related, rejected, alternate], stats: stats, now: now,
                                                taste: RadioTaste(genres: ["民谣"]))
        XCTAssertEqual(results.map(\.id), [alternate.id, related.id])
    }
}
