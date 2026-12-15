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
            if station == .dj && !DJSelection.accepts(item) { continue }
            if station == .favorites && !isFavorite(item) { continue }
            if let offlineCache, item.online != nil, !offlineCache.contains(item.id) { continue }
            return item
        }
        return nil
    }

    func radio(_ mode: RadioMode, count: Int = 30, offlineCache: Set<UUID>? = nil,
               taste: RadioTaste = RadioTaste()) -> [Track] {
        var random = SystemRandomNumberGenerator()
        return radio(mode, count: count, now: Date(), using: &random, offlineCache: offlineCache, taste: taste)
    }

    func radio<R: RandomNumberGenerator>(
        _ mode: RadioMode, count: Int, now: Date, using random: inout R, offlineCache: Set<UUID>? = nil,
        taste: RadioTaste = RadioTaste()
    ) -> [Track] {
        guard count > 0, !tracks.isEmpty else { return [] }
        let available = collection.filter { track in
            guard let offlineCache else { return true }
            return track.online == nil || offlineCache.contains(track.id)
        }
        return radioMix(mode, local: available, online: [], taste: taste, count: count, now: now, using: &random)
    }

    /// Mix known recordings and catalog hits without mutating the queue. This lets
    /// the caller complete/cancel network lookups before committing one stable order.
    func radioMix(_ mode: RadioMode, local: [Track], online: [Track],
                  taste: RadioTaste = RadioTaste(), count: Int = 24) -> [Track] {
        var random = SystemRandomNumberGenerator()
        return radioMix(mode, local: local, online: online, taste: taste,
                        count: count, now: Date(), using: &random)
    }

    func radioMix<R: RandomNumberGenerator>(_ mode: RadioMode, local: [Track], online: [Track],
                                           taste: RadioTaste, count: Int, now: Date, using random: inout R) -> [Track] {
        guard count > 0 else { return [] }
        let known = collection
        let knownIDs = Set(known.map(\.id))
        let byKey = Dictionary(known.compactMap { track in track.online.map { ($0.key, track) } },
                               uniquingKeysWith: { first, _ in first })
        let byTitle = Dictionary(grouping: known, by: RadioChoice.titleKey)
        var seenIDs = Set<UUID>(), seenKeys = Set<String>()
        var titles = [String: [Track]]()
        var pool = [Track]()
        for candidate in local + (mode == .favorites ? [] : online) {
            let key = RadioChoice.titleKey(candidate)
            let matches = byTitle[key] ?? []
            // Never replace an available file or cached item with another provider's
            // uncached copy. Resolve only newly returned catalog identifiers.
            let item: Track
            if knownIDs.contains(candidate.id) {
                item = candidate
            } else {
                item = candidate.online.flatMap { byKey[$0.key] }
                    ?? matches.first { SongMatch.sameRecording($0, candidate) } ?? candidate
            }
            if mode == .dj && (!DJSelection.accepts(candidate) || !DJSelection.accepts(item)) { continue }
            guard !isDisliked(item), !(mode == .favorites && !isFavorite(item)),
                  !matches.contains(where: { isDisliked($0) && SongMatch.sameRecording($0, candidate) }),
                  seenIDs.insert(item.id).inserted else { continue }
            if let onlineKey = item.online?.key, !seenKeys.insert(onlineKey).inserted { continue }
            if titles[key]?.contains(where: { SongMatch.sameRecording($0, item) }) == true { continue }
            titles[key, default: []].append(item)
            pool.append(item)
        }
        let eligible = Set(pool.map(\.id))
        let profile = mode == .dj ? known.filter(DJSelection.accepts) : known
        let rankingTaste = mode == .dj ? DJSelection.rankingTaste(taste) : taste
        let ranked = RecommendationEngine.rank(profile + pool, stats: stats, now: now, taste: rankingTaste)
        var familiar = [RadioChoice](), fresh = [RadioChoice](), deferred = [RadioChoice]()
        for entry in ranked where eligible.contains(entry.id) {
            let history = stats[entry.id] ?? ListeningStats()
            let energetic = mode == .dj && RadioChoice.isEnergetic(entry.track)
            let score = entry.score + (energetic ? 7 : 0) + Double.random(in: -1.2...1.2, using: &random)
            let choice = RadioChoice(entry.track, score: score)
            let recent = history.lastPlayedAt.map { now.timeIntervalSince($0) < 30 * 60 } ?? false
            if (entry.id == queue.currentID && !history.unheard) || recent ||
                (history.skips >= 2 && history.skips > history.completions && !history.isFavorite) {
                deferred.append(choice)
            } else if history.unheard && !history.isFavorite {
                fresh.append(choice)
            } else {
                familiar.append(choice)
            }
        }
        fresh.sort { $0.score > $1.score }
        familiar.sort { $0.score > $1.score }
        deferred.sort { $0.score > $1.score }
        let ratio = mode == .discovery ? max(0.8, taste.ratio) : taste.ratio
        var result = [RadioChoice]()
        var newCount = 0
        while result.count < count && (!fresh.isEmpty || !familiar.isEmpty) {
            let target = Int((Double(result.count + 1) * ratio).rounded(.toNearestOrEven))
            let wantNew = familiar.isEmpty || (!fresh.isEmpty && newCount < target)
            if wantNew {
                result.append(RadioChoice.take(from: &fresh, after: result, dj: mode == .dj))
                newCount += 1
            } else {
                result.append(RadioChoice.take(from: &familiar, after: result, dj: mode == .dj))
            }
        }
        result.append(contentsOf: deferred.prefix(count - result.count))
        return result.map(\.track)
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

    static func titleKey(_ track: Track) -> String {
        track.title.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func take(from candidates: inout [RadioChoice], after previous: [RadioChoice], dj: Bool) -> RadioChoice {
        var best = 0
        var highest = -Double.infinity
        for i in candidates.indices.prefix(12) {
            let next = candidates[i]
            var value = next.score
            if let artist = next.artist {
                let recentCount = previous.suffix(3).filter { $0.artist == artist }.count
                if recentCount >= 2 { value -= 12 }
                else if previous.last?.artist == artist { value += dj ? 0.8 : -3.0 }
            }
            if dj, let genre = next.genre, genre == previous.last?.genre { value += 3.5 }
            if value > highest { highest = value; best = i }
        }
        return candidates.remove(at: best)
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
