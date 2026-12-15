import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct LyricCandidate: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let artist: String
    let album: String
    let duration: Double
    let source: String
    let text: String
    let timeline: Lyrics
    let match: Match

    func fits(_ seconds: Double) -> Bool {
        duration > 0 && seconds > 0 && abs(duration - seconds) <= 3
    }

    func timingLabel(_ seconds: Double) -> String {
        guard seconds.isFinite, duration.isFinite, seconds > 0, duration > 0 else { return "时长未知" }
        return fits(seconds) ? "时长吻合" : String(format: "时长差 %.1f 秒", abs(duration - seconds))
    }

    enum Match: Int, Sendable {
        case original, recording, alternative

        var label: String {
            switch self {
            case .original: return "原曲来源"
            case .recording: return "版本匹配"
            case .alternative: return "请核对版本"
            }
        }
    }

    init?(title: String, artist: String, album: String, duration: Double, source: String,
          text: String?, match: Match) {
        guard let text, let timeline = LyricsLookup.timeline(text, allowPlain: source == "paste") else { return nil }
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.source = source
        self.text = text
        self.timeline = timeline
        self.match = match
    }
}

/// Read-only lyric matching. Automatic repair needs an ID or a verified recording.
/// Only a listener can apply a different cut or a manually edited query.
enum LyricsLookup {
    private typealias Fetch = @Sendable (URL, Int) async -> Data?
    enum Issue: Sendable, Equatable {
        case unavailable, noMatch

        var message: String {
            switch self {
            case .unavailable: return "在线词库暂时繁忙或网络超时，已保留原有资料，请稍后再试或直接粘贴 LRC"
            case .noMatch: return "未找到带时间标记的匹配歌词（常见于纯音乐、DJ/Live 混音或歌名带多余括号/后缀），已保留原有资料"
            }
        }
    }

    struct Outcome: Sendable {
        let choices: [LyricCandidate]
        let issue: Issue?
    }

    // Each lookup owns this state. Concurrent catalog requests can fail independently.
    private actor Availability {
        private(set) var failed = false
        func markFailed() { failed = true }
    }

    static func simplifiedTitle(_ original: String) -> String {
        var title = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = [
            #"\s*[\(（\[【{「][^\)）\]】}」]*[\)）\]】}」]\s*$"#,
            #"(?i)(?:[\s\-–—_·]+|(?<=[\p{Han}]))(?:feat\.?|ft\.?|featuring|dj|live|remix|mix|remaster(?:ed)?|现场版|现场|混音版|完整版|伴奏版|加长版)(?:版|版本)?(?:[\s\-–—_·].*)?$"#
        ]
        while true {
            let before = title
            for pattern in suffixes {
                title = title.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
            }
            title = title.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—_·")))
            if title.isEmpty { return before }
            if title == before { return title }
        }
    }

    typealias Update = @MainActor @Sendable ([LyricCandidate]) -> Void
    private typealias Object = [String: Any]

    static func validLyrics(_ text: String?) -> String? {
        guard let text, timeline(text) != nil else { return nil }
        return text
    }

    static func timeline(_ text: String, allowPlain: Bool = false) -> Lyrics? {
        guard !text.isEmpty, text.utf8.count <= 2_000_000 else { return nil }
        let parsed = Lyrics(text)
        if allowPlain && !parsed.plainLines.isEmpty { return parsed }
        guard parsed.hasSynchronizedText else { return nil }
        return parsed
    }

    static func automatic(_ track: Track, activeSources: [String],
                          fetch: @escaping MetadataRepair.Fetch = { try await MetadataHTTP.fetch($0, limit: $1) }) async -> LyricCandidate? {
        await outcome(track, title: track.title, artist: track.artist, activeSources: activeSources,
                      manual: false, fetch: fetch).choices.first
    }

    static func search(_ track: Track, title: String, artist: String, activeSources: [String],
                       update: Update? = nil,
                       fetch: @escaping MetadataRepair.Fetch = { try await MetadataHTTP.fetch($0, limit: $1) }) async -> [LyricCandidate] {
        await outcome(track, title: title, artist: artist, activeSources: activeSources,
                      manual: true, update: update, fetch: fetch).choices
    }

    static func outcome(_ track: Track, title: String, artist: String, activeSources: [String],
                        manual: Bool, update: Update? = nil,
                        fetch: @escaping MetadataRepair.Fetch = { try await MetadataHTTP.fetch($0, limit: $1) }) async -> Outcome {
        let query = Query(track: track, title: title, artist: artist)
        guard !Task.isCancelled, !manual || query.valid else { return Outcome(choices: [], issue: nil) }
        let availability = Availability()
        let choices = await lookup(query, sources: activeSources, manual: manual, update: update,
                                   availability: availability) { url, limit in
            do {
                let data = try await fetch(url, limit)
                if let data, data.first == 123,
                   let body = (try? JSONSerialization.jsonObject(with: data)) as? Object,
                   ["405", "408", "429", "503"].contains(String(describing: body["code"] ?? "")) {
                    await availability.markFailed()
                    return nil
                }
                return data
            } catch {
                if !Task.isCancelled { await availability.markFailed() }
                return nil
            }
        }
        let failed = await availability.failed
        let issue: Issue? = choices.isEmpty && !Task.isCancelled ? (failed ? .unavailable : .noMatch) : nil
        return Outcome(choices: choices, issue: issue)
    }

    private struct Query: Sendable {
        let track: Track
        let title: String
        let artist: String
        let unchanged: Bool

        init(track: Track, title: String, artist: String) {
            self.track = track
            self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            self.artist = RecommendationEngine.artistKey(artist) == nil ? "" :
                artist.trimmingCharacters(in: .whitespacesAndNewlines)
            unchanged = normalize(self.title) == normalize(track.title) &&
                (artists(self.artist) == artists(track.artist) ||
                    (self.artist.isEmpty && RecommendationEngine.artistKey(track.artist) == nil))
        }

        var valid: Bool { !title.isEmpty && (title.utf8.count + artist.utf8.count) <= 510 }
        var term: String { artist.isEmpty ? title : title + " " + artist }

        func matches(_ item: Track) -> Bool {
            unchanged && sameRecording(track, item)
        }
    }

    static func sameRecording(_ original: Track, _ candidate: Track) -> Bool {
        if let key = original.online?.key, key == candidate.online?.key { return true }
        guard original.duration.isFinite, original.duration > 0,
              candidate.duration.isFinite, candidate.duration > 0,
              abs(original.duration - candidate.duration) <= min(4, max(1.5, original.duration * 0.016)),
              !normalize(original.title).isEmpty, normalize(original.title) == normalize(candidate.title),
              RecommendationEngine.artistKey(original.artist) != nil,
              !artists(original.artist).isEmpty, artists(original.artist) == artists(candidate.artist) else {
            return false
        }
        let album = normalize(original.album), otherAlbum = normalize(candidate.album)
        return album.isEmpty || album == "未知专辑" || album == "unknownalbum" || otherAlbum.isEmpty ||
            album == otherAlbum
    }

    // Preserve version markers such as Live, cover, remix, 伴奏 and 现场.
    private static func normalize(_ input: String) -> String {
        let folded = input.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN"))
        let simplified = folded.applyingTransform(StringTransform(rawValue: "Traditional-Simplified"), reverse: false)
        return (simplified ?? folded).filter { $0.isLetter || $0.isNumber }
    }

    private static func artists(_ value: String) -> Set<String> {
        let parts = value.components(separatedBy: CharacterSet(charactersIn: "/、,，＆&;；"))
        return Set(parts.map(normalize).filter { !$0.isEmpty })
    }

    private static func lookup(_ query: Query, sources: [String], manual: Bool,
                               update: Update?, availability: Availability, fetch: @escaping Fetch) async -> [LyricCandidate] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(manual ? 14 : 12))
        let original = query.track
        var found: [LyricCandidate] = []
        if query.unchanged, let song = original.online, sources.contains(song.source) {
            let first = await withTaskGroup(of: LyricCandidate?.self) { group in
                group.addTask { await direct(original, match: .original, fetch: fetch) }
                group.addTask {
                    try? await Task.sleep(for: .seconds(4))
                    if !Task.isCancelled { await availability.markFailed() }
                    return nil
                }
                defer { group.cancelAll() }
                return await group.next() ?? nil
            }
            if let first {
                if !manual { return [first] }
                found.append(first)
                await update?([first])
            }
        }
        guard query.valid, !Task.isCancelled else { return found }
        if !manual && (query.artist.isEmpty || original.duration <= 0 || original.duration > 86_400) {
            return found
        }
        // Only fan out to public catalog / synchronized-lyric pairs. A provider without
        // anonymous lyric access can still use either enabled recording match below.
        let enabled = ["kg", "wy"].filter { sources.contains($0) && (manual || $0 != original.online?.source) }
        // Keep completed results even if a different catalog hits the deadline.
        await withTaskGroup(of: [LyricCandidate]?.self) { group in
            group.addTask {
                try? await Task.sleep(until: deadline, clock: .continuous)
                if !Task.isCancelled { await availability.markFailed() }
                return nil
            }
            defer { group.cancelAll() }
            for source in enabled {
                group.addTask { await catalog(query, source: source, manual: manual, fetch: fetch) }
            }
            group.addTask { await publicLibrary(query, manual: manual, fetch: fetch) }
            var pending = enabled.count + 1
            for await response in group {
                guard !Task.isCancelled, let batch = response else { break }
                found.append(contentsOf: batch)
                pending -= 1
                if pending == 0 || (!manual && !batch.isEmpty) { break }
                if manual && !batch.isEmpty {
                    await update?(sorted(found, original: original, sources: sources))
                }
            }
        }
        guard !Task.isCancelled else { return [] }
        return sorted(found, original: original, sources: sources)
    }

    static func sorted(_ found: [LyricCandidate], original: Track, sources: [String]) -> [LyricCandidate] {
        var distinct = Set<[LyricLine]>()
        let priority = sources + ["lrclib"]
        let ranked = found.sorted { a, b in
            if a.fits(original.duration) != b.fits(original.duration) { return a.fits(original.duration) }
            if a.match != b.match { return a.match.rawValue < b.match.rawValue }
            let aDelta = abs(a.duration - original.duration), bDelta = abs(b.duration - original.duration)
            if aDelta != bDelta { return aDelta < bDelta }
            return (priority.firstIndex(of: a.source) ?? Int.max) < (priority.firstIndex(of: b.source) ?? Int.max)
        }
        return Array(ranked.filter { distinct.insert($0.timeline.lines).inserted }.prefix(10))
    }

    private static func catalog(_ query: Query, source: String, manual: Bool,
                                fetch: @escaping Fetch) async -> [LyricCandidate] {
        guard !Task.isCancelled,
              let url = try? CatalogSearch.makeRequest(query.term, source: source, page: 1).url,
              let data = await fetch(url, 2_000_000), !Task.isCancelled,
              let tracks = try? CatalogSearch.decode(data, source: source).tracks else { return [] }

        var candidates: [(track: Track, match: LyricCandidate.Match)] = []
        let key = normalize(query.title)
        for track in tracks.prefix(20) {
            if query.unchanged && track.online?.key == query.track.online?.key { continue }
            if query.matches(track) {
                candidates.append((track, .recording))
            } else if manual && normalize(track.title) == key {
                candidates.append((track, .alternative))
            }
        }
        let options = candidates.sorted {
            let duration = query.track.duration
            let left = duration > 0 && $0.track.duration > 0 && abs($0.track.duration - duration) <= 3
            let right = duration > 0 && $1.track.duration > 0 && abs($1.track.duration - duration) <= 3
            if left != right { return left }
            if $0.match != $1.match { return $0.match.rawValue < $1.match.rawValue }
            let wanted = artists(query.artist)
            let first = artists($0.track.artist) == wanted
            let second = artists($1.track.artist) == wanted
            if first != second { return first }
            return abs($0.track.duration - query.track.duration) < abs($1.track.duration - query.track.duration)
        }
        var found = [LyricCandidate]()
        for item in options.prefix(manual ? 3 : 2) {
            guard !Task.isCancelled else { return [] }
            if let candidate = await direct(item.track, match: item.match, fetch: fetch) {
                found.append(candidate)
                if !manual || found.count == 2 { break }
            }
        }
        return found
    }

    private static func direct(_ track: Track, match: LyricCandidate.Match,
                               fetch: @escaping Fetch) async -> LyricCandidate? {
        guard let song = track.online, !song.songID.isEmpty, !Task.isCancelled else { return nil }
        func candidate(_ raw: String?) -> LyricCandidate? {
            LyricCandidate(title: track.title, artist: track.artist, album: track.album, duration: track.duration,
                           source: song.source, text: raw, match: match)
        }
        if let value = candidate(song.lyric) { return value }
        if let url = MetadataHTTP.trustedURL(song.lyric), let data = await fetch(url, 2_000_000),
           let value = candidate(String(data: data, encoding: .utf8)) { return value }
        guard !Task.isCancelled else { return nil }
        switch song.source {
        case "kg":
            let hash = song.extra["hash"] ?? song.songID
            guard hash.count == 32, hash.allSatisfy(\.isHexDigit) else { return nil }
            let duration = track.duration.isFinite ? min(86_400, max(0, track.duration)) : 0
            let params = ["cmd": "100", "hash": hash, "timelength": String(Int(duration * 1000)),
                          "keyword": "\(track.artist) - \(track.title)"]
            guard let url = url("https://m.kugou.com/app/i/krc.php", params),
                  let data = await fetch(url, 2_000_000), !Task.isCancelled else { return nil }
            return candidate(String(data: data, encoding: .utf8))
        case "wy":
            guard song.songID.allSatisfy(\.isNumber) else { return nil }
            let body = await request("https://music.163.com/api/song/lyric",
                                     ["id": song.songID, "lv": "-1", "kv": "-1", "tv": "-1"], fetch: fetch)
            return candidate((body["lrc"] as? Object)?["lyric"] as? String)
        case "tx":
            let body = await request("https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg",
                                     ["songmid": song.songID, "format": "json", "nobase64": "1"], fetch: fetch)
            guard String(describing: body["code"] ?? "") == "0" else { return nil }
            return candidate(body["lyric"] as? String)
        case "kw":
            let body = await request("https://m.kuwo.cn/newh5/singles/songinfoandlrc",
                                     ["musicId": song.songID, "httpsStatus": "1"], fetch: fetch)
            guard let rows = (body["data"] as? Object)?["lrclist"] as? [Object] else { return nil }
            let lines = rows.compactMap { row -> String? in
                guard let raw = row["time"], let time = Double(String(describing: raw)),
                      time >= 0, time < 86_400, let line = row["lineLyric"] as? String else { return nil }
                let ms = Int((time * 1000).rounded())
                return String(format: "[%02d:%02d.%03d]", ms / 60_000, ms / 1000 % 60, ms % 1000) + line
            }
            return candidate(lines.joined(separator: "\n"))
        default:
            return nil
        }
    }

    private static func publicLibrary(_ query: Query, manual: Bool, fetch: @escaping Fetch) async -> [LyricCandidate] {
        let original = query.track
        var params = ["track_name": query.title]
        if !query.artist.isEmpty { params["artist_name"] = query.artist }
        if !manual && query.unchanged && !query.artist.isEmpty && !original.album.isEmpty &&
            original.duration > 0 && original.duration <= 86_400 {
            var exact = params
            exact["duration"] = String(Int(original.duration.rounded()))
            exact["album_name"] = original.album
            let row = await request("https://lrclib.net/api/get", exact, fetch: fetch)
            if let result = libraryItem(row, query: query, manual: false) { return [result] }
        }
        guard !Task.isCancelled, let url = url("https://lrclib.net/api/search", params),
              let data = await fetch(url, 2_000_000), !Task.isCancelled,
              let rows = (try? JSONSerialization.jsonObject(with: data)) as? [Object] else { return [] }
        return rows.prefix(30).compactMap { libraryItem($0, query: query, manual: manual) }
    }

    private static func libraryItem(_ row: Object, query: Query, manual: Bool) -> LyricCandidate? {
        guard row["instrumental"] as? Bool != true, let title = row["trackName"] as? String,
              normalize(title) == normalize(query.title), let artist = row["artistName"] as? String,
              let duration = (row["duration"] as? NSNumber)?.doubleValue,
              let lyrics = row["syncedLyrics"] as? String else { return nil }
        let album = row["albumName"] as? String ?? ""
        let track = Track(title: title, artist: artist, album: album, filename: "", duration: duration)
        let strict = query.matches(track)
        guard strict || manual else { return nil }
        return LyricCandidate(title: title, artist: artist, album: album, duration: duration,
                              source: "lrclib", text: lyrics, match: strict ? .recording : .alternative)
    }

    private static func url(_ endpoint: String, _ parameters: [String: String]) -> URL? {
        guard var parts = URLComponents(string: endpoint) else { return nil }
        parts.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }

    private static func request(_ endpoint: String, _ parameters: [String: String], fetch: Fetch) async -> Object {
        guard !Task.isCancelled, let url = url(endpoint, parameters),
              let data = await fetch(url, 2_000_000), !Task.isCancelled else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? Object ?? [:]
    }
}
