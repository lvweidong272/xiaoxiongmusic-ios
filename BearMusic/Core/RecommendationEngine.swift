import Foundation

struct ListeningStats: Codable, Equatable, Sendable {
    var isFavorite = false
    var completions = 0
    var skips = 0
    var lastPlayedAt: Date?
    var isDisliked = false
    var listeningSeconds: Double = 0

    var unheard: Bool {
        lastPlayedAt == nil && completions == 0 && skips == 0 && listeningSeconds == 0
    }
}

extension ListeningStats {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        isFavorite = try values.decode(Bool.self, forKey: .isFavorite)
        completions = max(0, try values.decode(Int.self, forKey: .completions))
        skips = max(0, try values.decode(Int.self, forKey: .skips))
        lastPlayedAt = try values.decodeIfPresent(Date.self, forKey: .lastPlayedAt)
        isDisliked = try values.decodeIfPresent(Bool.self, forKey: .isDisliked) ?? false
        if isDisliked { isFavorite = false }
        listeningSeconds = max(0, try values.decodeIfPresent(Double.self, forKey: .listeningSeconds) ?? 0)
    }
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
        now: Date = Date(),
        taste: RadioTaste = RadioTaste()
    ) -> [Recommendation] {
        // The currently playing track still contributes to the listener's taste profile.
        var artistScores: [String: Double] = [:]
        var genreScores: [String: Double] = [:]
        var seen = Set<UUID>()
        let candidates = tracks.filter { seen.insert($0.id).inserted }
        for track in candidates {
            guard let history = stats[track.id] else { continue }
            let signal = preference(history)
            if let artist = artistKey(track.artist) { artistScores[artist, default: 0] += signal }
            if let genre = genreKey(track.genre) { genreScores[genre, default: 0] += signal }
        }

        var ranked: [Recommendation] = []
        for track in candidates where track.id != currentID {
            let history = stats[track.id] ?? ListeningStats()
            guard !history.isDisliked else { continue }
            let direct = preference(history)
            // Subtract the candidate's own contribution to avoid counting it twice.
            let others = artistKey(track.artist).map { artistScores[$0, default: 0] - direct } ?? 0
            let affinity = min(2.5, max(-2, others * 0.4))
            let related = genreKey(track.genre).map { genreScores[$0, default: 0] - direct } ?? 0
            let style = min(1.5, max(-0.8, related * 0.25))
            let preferred = taste.genres.isEmpty ? nil : taste.match(track)
            let recency = history.lastPlayedAt.map { date in
                let elapsed = max(0, now.timeIntervalSince(date))
                return 18 * max(0, 1 - elapsed / (6 * 3600))
            } ?? 0
            let bias = history.unheard && !history.isFavorite ? 1.0 : -1.0
            let variety = (taste.ratio - 0.5) * 4 * bias
            let score = direct + affinity + style + (history.unheard ? 0.4 : 0)
                + (preferred == nil ? 0 : 4.0) + variety - recency
            let reason: String
            if history.isFavorite {
                reason = "你喜欢的歌"
            } else if let preferred {
                reason = "偏好 · \(preferred)"
            } else if affinity > 0 && affinity >= style && affinity > direct {
                reason = "来自你常听的歌手"
            } else if style > 0 && style > direct {
                reason = "与你喜欢的曲风相近"
            } else if history.completions > 0 && direct > 0 {
                reason = "你曾完整听过"
            } else if history.unheard {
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

    static func preference(_ history: ListeningStats) -> Double {
        if history.isDisliked { return -3 }
        // Diminishing returns keep long-running favourites from dominating forever.
        let finished = Double(max(0, history.completions))
        let skipped = Double(max(0, history.skips))
        let time = max(0, history.listeningSeconds)
        let attention = 1.5 * (time / (time + 360))
        return (history.isFavorite ? 6 : 0) + attention + 5 * finished / (finished + 3) - 8 * skipped / (skipped + 2)
    }

    static func artistKey(_ name: String) -> String? {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "", "未知", "未知歌手", "未知艺术家", "unknown", "unknown artist", "various artists":
            return nil
        default:
            return key
        }
    }

    static func genreKey(_ name: String?) -> String? {
        guard let key = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        switch key {
        case "", "未知", "未知曲风", "unknown", "other", "其它", "其他":
            return nil
        default:
            return key
        }
    }
}
