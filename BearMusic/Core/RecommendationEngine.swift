import Foundation

struct ListeningStats: Codable, Equatable, Sendable {
    var isFavorite = false
    var completions = 0
    var skips = 0
    var lastPlayedAt: Date?
}

struct Recommendation: Identifiable, Equatable, Sendable {
    var id: UUID { track.id }
    let track: Track
    let score: Double
    let reason: String
}

enum RecommendationEngine {
    static func rank(
        _ tracks: [Track],
        stats: [UUID: ListeningStats],
        excluding currentID: UUID? = nil,
        now: Date = Date()
    ) -> [Recommendation] {
        // A playing track still contributes to its artist's signal.
        var artistScores: [String: Double] = [:]
        var seen = Set<UUID>()
        let candidates = tracks.filter { seen.insert($0.id).inserted }
        for track in candidates {
            if let history = stats[track.id], let artist = artistKey(track.artist) {
                artistScores[artist, default: 0] += preference(history)
            }
        }

        var ranked: [Recommendation] = []
        for track in candidates where track.id != currentID {
            let history = stats[track.id] ?? ListeningStats()
            let direct = preference(history)
            // Subtract this track so a solo artist cannot double the track's own score.
            let others = artistKey(track.artist).map { artistScores[$0, default: 0] - direct } ?? 0
            let affinity = min(2.5, max(-0.5, others * 0.4))
            let unheard = history.lastPlayedAt == nil && history.completions == 0 && history.skips == 0
            let recency = history.lastPlayedAt.map { date in
                let elapsed = max(0, now.timeIntervalSince(date))
                return 12 * max(0, 1 - elapsed / (6 * 3600))
            } ?? 0
            let score = direct + affinity + (unheard ? 0.4 : 0) - recency
            let reason: String
            if history.isFavorite {
                reason = "你喜欢的歌"
            } else if affinity > 0 && affinity > direct {
                reason = "来自你常听的歌手"
            } else if history.completions > 0 && direct > 0 {
                reason = "你曾完整听过"
            } else if unheard {
                reason = "还没听过"
            } else {
                reason = "再听一次"
            }
            ranked.append(Recommendation(track: track, score: score, reason: reason))
        }
        return ranked.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.track.addedAt > $1.track.addedAt
        }
    }

    private static func preference(_ history: ListeningStats) -> Double {
        // Diminishing returns keep long-running favourites from dominating forever.
        let finished = Double(max(0, history.completions))
        let skipped = Double(max(0, history.skips))
        return (history.isFavorite ? 6 : 0) + 5 * finished / (finished + 3) - 8 * skipped / (skipped + 2)
    }

    private static func artistKey(_ name: String) -> String? {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "", "未知", "未知歌手", "未知艺术家", "unknown", "unknown artist", "various artists":
            return nil
        default:
            return key
        }
    }
}
