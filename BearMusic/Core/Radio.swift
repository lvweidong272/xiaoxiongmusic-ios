import Foundation

enum RadioMode: String, CaseIterable, Identifiable, Sendable {
    case personal, discovery, favorites, dj

    var id: String { rawValue }

    var title: String {
        switch self {
        case .personal: return "私人电台"
        case .discovery: return "探索新歌"
        case .favorites: return "喜欢的歌"
        case .dj: return "DJ 电台"
        }
    }
}

extension MusicLibrary {
    /// The player and its preloader must agree after a negative vote, a removed
    /// favorite or a switch to offline listening. Inspect a copy so that skipping
    /// a temporary suggestion does not add it to the permanent collection.
    func nextPlayable(in station: RadioMode?, automatic: Bool, offlineCache: Set<UUID>?) -> Track? {
        guard station != nil || offlineCache != nil else { return track(queue.nextID(automatic: automatic)) }
        var cursor = queue
        let repeated = automatic && cursor.mode == .single
        let count = repeated ? 1 : max(1, cursor.ids.count - 1)
        for _ in 0..<count {
            guard let item = track(cursor.advance(automatic: automatic)) else { return nil }
            if station != nil && isDisliked(item) { continue }
            if station == .favorites && !isFavorite(item) { continue }
            if let offlineCache, item.online != nil, !offlineCache.contains(item.id) { continue }
            return item
        }
        return nil
    }

    func radio(_ mode: RadioMode, count: Int = 30, offlineCache: Set<UUID>? = nil) -> [Track] {
        var random = SystemRandomNumberGenerator()
        return radio(mode, count: count, now: Date(), using: &random, offlineCache: offlineCache)
    }

    func radio<R: RandomNumberGenerator>(
        _ mode: RadioMode, count: Int, now: Date, using random: inout R, offlineCache: Set<UUID>? = nil
    ) -> [Track] {
        guard count > 0, !tracks.isEmpty else { return [] }
        let ranked = RecommendationEngine.rank(collection, stats: stats, now: now)
        var choices: [RadioChoice] = []
        for item in ranked {
            if let offlineCache, item.track.online != nil, !offlineCache.contains(item.id) { continue }
            let history = stats[item.id] ?? ListeningStats()
            if mode == .favorites && !history.isFavorite { continue }
            var score = item.score + Double.random(in: -1.5...1.5, using: &random)
            if mode == .discovery && history.unheard { score += 24 }
            if mode == .dj && RadioChoice.isEnergetic(item.track) { score += 7 }
            // A new library has a selected track before its first play. Only defer an audible one.
            if item.id == queue.currentID && !history.unheard { score -= 35 }
            choices.append(RadioChoice(item.track, score: score))
        }
        choices.sort { $0.score > $1.score }

        // A bounded look-ahead keeps long queues inexpensive. Swapping, rather than drawing
        // with replacement, guarantees stable preloading and no repeats within a session.
        let limit = min(count, choices.count)
        for index in choices.indices.prefix(limit).dropFirst() {
            let previous = choices[index - 1]
            let earlier = index >= 2 ? choices[index - 2] : nil
            let window = index..<min(index + 12, choices.count)
            var best = index
            var bestScore = -Double.infinity
            for next in window {
                let candidate = choices[next]
                var adjusted = candidate.score
                if mode == .dj, let genre = previous.genre, candidate.genre == genre { adjusted += 3.5 }
                if let artist = previous.artist, candidate.artist == artist {
                    if earlier?.artist == artist {
                        adjusted -= 6
                    } else {
                        adjusted += mode == .dj ? 1.5 : -2
                    }
                }
                if adjusted > bestScore {
                    bestScore = adjusted
                    best = next
                }
            }
            choices.swapAt(index, best)
        }
        return choices.prefix(limit).map(\.track)
    }
}

private struct RadioChoice {
    let track: Track
    let score: Double
    let artist: String?
    let genre: String?

    init(_ track: Track, score: Double) {
        self.track = track
        self.score = score
        artist = RecommendationEngine.artistKey(track.artist)
        genre = RecommendationEngine.genreKey(track.genre)
    }

    // These are metadata cues only. They do not claim to measure tempo or perform beat matching.
    static func isEnergetic(_ track: Track) -> Bool {
        let tags = [track.genre ?? "", track.title, track.album].joined(separator: " ").lowercased()
        if ["电音", "舞曲", "电子", "蹦迪", "动感", "混音", "摇滚"].contains(where: tags.contains) {
            return true
        }
        // Split at non-Latin boundaries too, as in "夜风DJ版" or "EDM2025".
        let tokens = tags.split { !$0.isASCII || !$0.isLetter }
        return tokens.contains { danceTags.contains($0) }
    }

    private static let danceTags: Set<Substring> = [
        "dj", "edm", "dance", "disco", "house", "techno", "trance", "remix", "electro",
        "electronic", "dubstep", "dnb", "drumstep", "hardstyle", "funk", "reggaeton", "rave"
    ]
}
