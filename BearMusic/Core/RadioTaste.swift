import Foundation

/// Stored locally alongside source preferences. No listening history is part of this value.
struct RadioTaste: Codable, Equatable, Sendable {
    static let options = ["华语流行", "民谣", "摇滚", "电子", "爵士", "说唱",
                          "古典", "轻音乐", "R&B", "粤语", "日系", "独立音乐"]

    var genres: [String] = []
    var freshness: Double = 0.5

    var ratio: Double { freshness.isFinite ? min(1, max(0, freshness)) : 0.5 }

    var choices: [String] {
        var seen = Set<String>()
        return genres.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.utf8.count <= 90 && seen.insert($0.lowercased()).inserted }
    }

    func match(_ track: Track) -> String? {
        let labels = [track.genre ?? "", track.album, track.title].joined(separator: " ").lowercased()
        return choices.first { Self.matches($0, labels: labels) }
    }

    static func matches(_ term: String, labels: String) -> Bool {
        let key = term.lowercased()
        if labels.contains(key) { return true }
        let aliases: [String]
        switch key {
        case "华语流行": aliases = ["mandopop", "c-pop", "华语", "華語", "国语流行", "國語流行"]
        case "民谣": aliases = ["folk", "民謠"]
        case "摇滚": aliases = ["rock", "搖滾"]
        case "电子", "电子舞曲": aliases = ["电子", "電子", "电音", "舞曲", "electronic", "edm", "techno", "house"]
        case "爵士", "松弛爵士", "律动爵士": aliases = ["爵士", "jazz", "bossa nova"]
        case "说唱": aliases = ["说唱", "說唱", "嘻哈", "hip-hop", "hip hop", "hiphop", "rap"]
        case "古典": aliases = ["classical", "协奏曲", "奏鸣曲", "交响曲", "sonata", "symphony"]
        case "轻音乐": aliases = ["輕音樂", "纯音乐", "鋼琴", "钢琴", "instrumental", "ambient", "piano"]
        case "r&b": aliases = ["rnb", "r & b", "rhythm and blues"]
        case "粤语": aliases = ["cantopop", "粤语", "粵語", "广东歌", "廣東歌"]
        case "日系": aliases = ["日语", "日文", "j-pop", "jpop", "j-rock"]
        case "独立音乐": aliases = ["indie", "独立", "獨立"]
        case "复古迪斯科": aliases = ["迪斯科", "disco", "funk", "city pop"]
        case "夜跑": aliases = ["运动", "跑步", "舞曲", "edm", "dance", "running", "workout"]
        default: return false
        }
        return aliases.contains { alias in
            if alias.unicodeScalars.allSatisfy({ $0.isASCII }) && !alias.contains(" ") &&
               !alias.contains("-") {
                return labels.split(whereSeparator: { !$0.isASCII || !$0.isLetter }).contains(Substring(alias))
            }
            return labels.contains(alias)
        }
    }
}

enum DJSelection {
    static let alternatives = ["电子舞曲 DJ", "电音 DJ", "派对舞曲 DJ", "复古迪斯科 DJ", "夜跑节奏 DJ"]
    private static let scenes = ["电子舞曲": "EDM", "复古迪斯科": "Disco DJ", "夜跑": "夜跑节奏 DJ",
                                 "松弛爵士": "Jazz House", "律动爵士": "Jazz House"]
    private static let excluded = [
        "轻音乐", "輕音樂", "纯音乐", "純音樂", "民谣", "民謠", "助眠", "睡眠", "冥想", "白噪",
        "钢琴", "鋼琴", "古筝", "古箏", "舒缓", "舒緩", "催眠", "疗愈", "放松", "摇篮曲",
        "instrumental", "ambient", "piano", "meditation", "sleep", "white noise", "light music",
        "relaxing", "lullaby", "guzheng", "folk", "easy listening", "easy-listening",
        "new age", "new-age", "lo-fi", "lo fi", "lofi"
    ]

    static func accepts(_ track: Track) -> Bool {
        let labels = [track.title, track.artist, track.album, track.genre ?? ""].joined(separator: " ")
            .lowercased().replacingOccurrences(of: "‑", with: "-").replacingOccurrences(of: "–", with: "-")
        return !excluded.contains(where: labels.contains)
    }

    static func rankingTaste(_ taste: RadioTaste) -> RadioTaste {
        let styles = taste.choices.filter { ["电子", "摇滚", "说唱", "爵士", "R&B"].contains($0) }
        return RadioTaste(genres: styles, freshness: taste.ratio)
    }

    static func seeds(mood: String, taste: RadioTaste) -> [String] {
        if let scene = scenes[mood] { return [scene] }
        let styles = rankingTaste(taste).genres
        return styles.isEmpty ? alternatives.shuffled() : styles.shuffled().map { "\($0) DJ" }
    }
}

extension MusicLibrary {
    /// Re-evaluate the evidence when the listener gives feedback or edits their taste.
    func radioReason(for song: Track, taste: RadioTaste, mode: RadioMode?) -> String? {
        if isDisliked(song) { return "不再推荐这首歌" }
        if isFavorite(song) { return "你喜欢的歌" }
        if let style = taste.match(song) { return "符合你选的「\(style)」" }
        if let artist = RecommendationEngine.artistKey(song.artist),
           tracks.contains(where: { item in
               guard item.id != song.id, RecommendationEngine.artistKey(item.artist) == artist,
                     item.queueOnly != true, let record = stats[item.id], !record.isDisliked else { return false }
               return record.isFavorite || record.completions > 0 || record.listeningSeconds >= 60
           }) { return "你喜欢或常听这位歌手的歌" }
        if let genre = song.genre, let style = RecommendationEngine.genreKey(genre),
           tracks.contains(where: { item in
               item.id != song.id && isFavorite(item) && RecommendationEngine.genreKey(item.genre) == style
           }) { return "和你喜欢的歌一样，属于\(genre)" }
        if let history = stats[song.id], history.completions > 0 { return "你曾完整听过" }
        if mode == .discovery { return "探索新歌 · 换种风格听听" }
        return nil
    }

    /// Return a small list of independent public search terms, never a listening log.
    func radioSeeds(_ mode: RadioMode, mood: String? = nil, taste: RadioTaste = RadioTaste(),
                    limit: Int = 3) -> [String] {
        guard mode != .favorites, limit > 0 else { return [] }
        let mood = mood?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if mode == .dj { return Array(DJSelection.seeds(mood: mood, taste: taste).prefix(limit)) }
        if !mood.isEmpty { return [mood] }
        var byArtist: [String: Double] = [:], byStyle: [String: Double] = [:]
        for track in collection where track.artist != "小熊音乐" {
            guard let history = stats[track.id] else { continue }
            let score = RecommendationEngine.preference(history)
            let positive = history.isFavorite || history.completions > 0 || history.listeningSeconds >= 30
            guard positive || score < 0 else { continue }
            if RecommendationEngine.artistKey(track.artist) != nil {
                byArtist[track.artist, default: 0] += score
            }
            if let style = track.genre, RecommendationEngine.genreKey(style) != nil {
                byStyle[style, default: 0] += score
            }
        }
        func best(_ scores: [String: Double]) -> [String] {
            scores.filter { $0.value > 0 }.sorted {
                $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
            }.map(\.key)
        }
        let artist = best(byArtist)
        let style = best(byStyle)
        let explicit = taste.choices.shuffled()
        let explore = mode == .discovery || taste.ratio > 0.5
        let first = explore ? explicit + style : artist
        let second = explore ? artist : explicit + style
        var terms = [String]()
        for i in 0..<max(first.count, second.count) {
            if i < first.count { terms.append(first[i]) }
            if i < second.count { terms.append(second[i]) }
        }
        if terms.isEmpty {
            terms = ["华语流行", "民谣", "爵士", "轻音乐", "摇滚"].shuffled()
        }
        var seen = Set<String>()
        return Array(terms.compactMap { term -> String? in
            let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.utf8.count <= 128, seen.insert(clean.lowercased()).inserted else { return nil }
            return clean
        }.prefix(limit))
    }
}
