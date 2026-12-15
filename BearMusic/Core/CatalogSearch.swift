import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Read-only catalog lookups. The result contains identifiers and display metadata only.
enum CatalogSearch {
    typealias Object = [String: Any]
    static let pageSize = 20
    private static let cursors = SearchCursors()
    static let requests = CatalogRequests()
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        return URLSession(configuration: configuration)
    }()

    enum Failure: LocalizedError {
        case unsupported, invalidQuery, unavailable, malformed, expiredPage, rateLimited

        var errorDescription: String? {
            switch self {
            case .unsupported: return "暂不支持这个音乐来源。"
            case .invalidQuery: return "请缩短搜索词或检查页码。"
            case .unavailable: return "该来源暂时无法提供公开搜索，请切换来源。"
            case .malformed: return "该来源的搜索结果暂时无法读取。"
            case .expiredPage: return "请从第一页重新搜索。"
            case .rateLimited: return "这条线路暂时限制搜索频率，请稍后再试。"
            }
        }
    }

    static func search(_ keyword: String, source: String, page: Int = 1) async throws -> [Track] {
        let term = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        try Task.checkCancellation()
        var cursor: String?
        if source == "qs", page > 1 {
            guard let next = await cursors.get(term, page: page) else { throw Failure.expiredPage }
            if next.isEmpty { return [] }
            cursor = next
        }
        let request = try makeRequest(term, source: source, page: page, cursor: cursor)
        let result = try await fetchPage(request, source: source)
        if source == "qs" { await cursors.save(result.cursor, for: term, page: page + 1) }
        return result.tracks
    }

    static func isLimited(_ source: String) async -> Bool { await requests.limited(source) }
    static func clearCache() async { await requests.clear() }

    static func lyricPage(_ url: URL, source: String) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("BearMusic/0.3", forHTTPHeaderField: "User-Agent")
        return try await fetchPage(request, source: source).data
    }

    private static func fetchPage(_ request: URLRequest, source: String) async throws -> CatalogRequests.Page {
        guard let url = request.url else { throw Failure.invalidQuery }
        return try await requests.load(url, source: source) {
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse, response.url?.scheme == "https" else {
                throw Failure.unavailable
            }
            if response.statusCode == 429 { throw Failure.rateLimited }
            guard (200...299).contains(response.statusCode) else { throw Failure.unavailable }
            let result = try decode(data, source: source)
            return CatalogRequests.Page(data: data, tracks: result.tracks, cursor: result.next)
        }
    }

    /// The search response may include an album ID with no image. Resolve one
    /// page of artwork in a single request, keyed by ID rather than result order.
    static func cloudCovers(for ids: [String]) async -> [String: String] {
        let keys = Array(ids.prefix(pageSize)).filter { id in
            (1...20).contains(id.count) && id.allSatisfy { $0.isASCII && $0.isNumber }
        }
        guard let first = keys.first, !Task.isCancelled,
              var parts = URLComponents(string: "https://music.163.com/api/song/detail/") else { return [:] }
        parts.queryItems = [URLQueryItem(name: "id", value: first),
                            URLQueryItem(name: "ids", value: "[" + keys.joined(separator: ",") + "]")]
        guard let url = parts.url,
              let (data, response) = try? await session.data(for: URLRequest(url: url, timeoutInterval: 5)),
              !Task.isCancelled, response.url?.scheme == "https",
              (response as? HTTPURLResponse)?.statusCode == 200 else { return [:] }
        return decodeCovers(data, requested: Set(keys))
    }

    static func decodeCovers(_ data: Data, requested: Set<String>) -> [String: String] {
        guard data.count <= 2_097_152,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? Object,
              let rows = root["songs"] as? [Object] else { return [:] }
        var urls: [String: String] = [:]
        for row in rows.prefix(pageSize) {
            let id = text(row["id"])
            guard requested.contains(id), let cover = imageURL(text(object(row["album"])["picUrl"])) else { continue }
            urls[id] = cover
        }
        return urls
    }

    static func makeRequest(_ term: String, source: String, page: Int, cursor: String? = nil,
                            scope: SearchScope = .songs) throws -> URLRequest {
        guard (1...1_000).contains(page), !term.isEmpty, term.utf8.count <= 512 else {
            throw Failure.invalidQuery
        }
        guard scope.supports(source) else { throw Failure.unsupported }
        let size = String(pageSize), number = String(page)
        let endpoint: String
        var parameters: [String: String]
        switch source {
        case "kw":
            endpoint = "https://search.kuwo.cn/r.s"
            parameters = ["all": term, "pn": String(page - 1), "rn": size, "ft": "music", "client": "kt",
                          "encoding": "utf8", "rformat": "json", "newver": "1", "vermerge": "1",
                          "mobi": "1", "issubtitle": "1"]
        case "kg":
            endpoint = "https://songsearch.kugou.com/song_search_v2"
            parameters = ["keyword": term, "page": number, "pagesize": size,
                          "platform": "WebFilter", "filter": "2", "iscorrection": "1"]
        case "wy":
            endpoint = "https://music.163.com/api/search/get/web"
            parameters = ["s": term, "type": scope.cloudType, "offset": String((page - 1) * pageSize), "limit": size]
        case "tx":
            endpoint = "https://c.y.qq.com/soso/fcgi-bin/client_search_cp"
            parameters = ["w": term, "p": number, "n": size, "format": "json", "t": "0", "cr": "1"]
        case "qs":
            endpoint = "https://api-vehicle.volcengine.com/v2/search/type"
            parameters = ["keyword": term, "search_source": "qishui", "search_type": "music", "limit": size]
            if let cursor { parameters["search_params"] = cursor }
        case "bili":
            endpoint = "https://api.bilibili.com/x/web-interface/search/type"
            parameters = ["search_type": "video", "keyword": term, "page": number, "page_size": size]
        case "mg":
            endpoint = "https://jadeite.migu.cn/music_search/v3/search/searchAll"
            parameters = ["text": term, "pageNo": number, "pageSize": size, "searchSwitch": #"{"song":1}"#]
        default:
            throw Failure.unsupported
        }
        guard var components = URLComponents(string: endpoint) else { throw Failure.unsupported }
        components.queryItems = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        // Form-style servers interpret a literal plus as whitespace.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw Failure.invalidQuery }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("BearMusic/0.3", forHTTPHeaderField: "User-Agent")
        return request
    }

    static func decode(_ data: Data, source: String) throws -> (tracks: [Track], next: String) {
        guard data.count <= 4_194_304,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? Object else {
            throw Failure.malformed
        }
        let payload = object(root["data"])
        let rows: Any?
        var next = ""
        switch source {
        case "kw":
            rows = root["abslist"]
        case "kg":
            guard text(root["status"]) == "1" else { throw Failure.unavailable }
            rows = payload["lists"]
        case "wy":
            if ["405", "429"].contains(text(root["code"])) { throw Failure.rateLimited }
            guard text(root["code"]) == "200" else { throw Failure.unavailable }
            let result = object(root["result"])
            rows = result["songs"] ?? (text(result["songCount"]) == "0" ? [] : nil)
        case "tx":
            guard text(root["code"]) == "0" else { throw Failure.unavailable }
            rows = object(payload["song"])["list"]
        case "qs":
            guard text(root["errno"]) == "0" else { throw Failure.unavailable }
            rows = payload["list"]
            if text(payload["has_more"]) != "0" { next = text(payload["search_params"]) }
        case "bili":
            guard text(root["code"]) == "0" else { throw Failure.unavailable }
            rows = payload["result"] ?? (text(payload["numResults"]) == "0" ? [] : nil)
        case "mg":
            let result = object(root["songResultData"] ?? payload["songResultData"])
            guard !result.isEmpty else { throw Failure.unavailable }
            rows = result["result"] ?? result["list"]
        default:
            throw Failure.unsupported
        }
        guard let items = rows as? [Any] else { throw Failure.malformed }
        var seen = Set<String>()
        var tracks: [Track] = []
        for row in items.prefix(100) {
            guard let track = song(object(row), source: source), let key = track.online?.key,
                  seen.insert(key).inserted else { continue }
            tracks.append(track)
        }
        if !items.isEmpty && tracks.isEmpty { throw Failure.malformed }
        return (tracks, next)
    }

    static func song(_ row: Object, source: String) -> Track? {
        var id: String, title: String, artist: String, duration: Double
        var album = "", cover = "", extra: [String: String] = [:]
        switch source {
        case "kw":
            id = text(row["MUSICRID"])
            if id.hasPrefix("MUSIC_") { id.removeFirst(6) }
            title = text(row["SONGNAME"], row["NAME"])
            artist = text(row["ARTIST"])
            album = text(row["ALBUM"])
            duration = seconds(row["DURATION"])
            let short = text(row["web_albumpic_short"])
            if !short.isEmpty { cover = "https://img4.kuwo.cn/star/albumcover/" + short }
            extra["albumID"] = text(row["ALBUMID"])
        case "kg":
            id = text(row["FileHash"])
            title = text(row["SongName"])
            artist = text(row["SingerName"])
            album = text(row["AlbumName"])
            cover = text(row["AlbumImage"], row["Image"]).replacingOccurrences(of: "{size}", with: "400")
            duration = seconds(row["Duration"])
            extra = ["hash": id, "audioID": text(row["Audioid"]), "songID": text(row["SongID"]),
                     "albumID": text(row["AlbumID"]), "mixSongID": text(row["MixSongID"], row["ID"])]
        case "wy":
            id = text(row["id"])
            title = text(row["name"])
            artist = names(row["artists"] ?? row["ar"])
            let release = object(row["album"] ?? row["al"])
            album = text(release["name"])
            duration = seconds(row["duration"] ?? row["dt"]) / 1000
            cover = text(release["picUrl"])
            extra["albumID"] = text(release["id"])
        case "tx":
            id = text(row["songmid"])
            title = text(row["songname"])
            artist = names(row["singer"])
            album = text(row["albumname"])
            duration = seconds(row["interval"])
            let albumMID = text(row["albummid"])
            if !albumMID.isEmpty {
                cover = "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(albumMID).jpg"
            }
            extra = ["mid": id, "songID": text(row["songid"]), "albumMID": albumMID,
                     "mediaMID": text(row["media_mid"], row["strMediaMid"])]
        case "qs":
            id = text(row["item_id"], row["track_id"], row["id"])
            title = text(row["title"], row["name"])
            artist = text(object(row["author_info"])["name"], row["artist_name"], row["sub_title"])
            album = text(row["collection_name"], row["album_name"])
            duration = seconds(row["duration"])
            if duration <= 0 { duration = seconds(row["duration_ms"]) / 1000 }
            cover = text(row["cover_url"])
            extra["collectionID"] = text(row["collection_id"])
            let trackID = text(row["track_id"])
            if !trackID.isEmpty, trackID != id { extra["trackID"] = trackID }
        case "bili":
            id = text(row["bvid"])
            title = text(row["title"])
            artist = text(row["author"])
            album = text(row["typename"])
            duration = seconds(row["duration"])
            cover = text(row["pic"])
            extra = ["bvid": id, "aid": text(row["aid"], row["id"]), "cid": text(row["cid"])]
        case "mg":
            id = text(row["copyrightId"], row["copyrightID"])
            title = text(row["songName"], row["name"])
            artist = text(row["singerName"], names(row["singers"]))
            album = text(row["albumName"])
            duration = seconds(row["duration"] ?? row["length"])
            if duration > 86_400 { duration /= 1000 }
            cover = text(row["img"], row["cover"], row["largePic"])
            extra = ["copyrightID": id, "songID": text(row["songId"]), "contentID": text(row["contentId"])]
        default:
            return nil
        }
        title = clean(title)
        guard !id.isEmpty, id != "0", !title.isEmpty else { return nil }
        var track = Track(title: title, artist: clean(artist), album: clean(album),
                          filename: "", duration: duration)
        let genre = text(row["genreName"], row["styleName"])
        track.genre = genre.isEmpty ? nil : clean(genre)
        track.online = OnlineSong(source: source, songID: id, cover: imageURL(cover),
                                  extra: extra.filter { !$0.value.isEmpty })
        return track
    }

    static func object(_ value: Any?) -> Object { value as? Object ?? [:] }

    static func text(_ values: Any?...) -> String {
        for value in values {
            if let value = value as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            } else if let number = value as? NSNumber {
                return number.stringValue
            }
        }
        return ""
    }

    static func names(_ value: Any?) -> String {
        (value as? [Object] ?? []).map { text($0["name"], $0["singerName"]) }
            .filter { !$0.isEmpty }.joined(separator: " / ")
    }

    private static func seconds(_ value: Any?) -> Double {
        let parts = text(value).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return 0 }
        var time = 0.0
        for part in parts {
            guard let number = Double(part), number.isFinite, number >= 0 else { return 0 }
            time = time * 60 + number
        }
        return time
    }

    static func clean(_ value: String) -> String {
        value.replacingOccurrences(of: #"</?(?:em|b|emphasis)(?:\s[^>]*)?>"#, with: "",
                                    options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func imageURL(_ raw: String) -> String? {
        let value = raw.hasPrefix("//") ? "https:" + raw : raw
        guard var parts = URLComponents(string: value), let host = parts.host?.lowercased(),
              parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              parts.scheme == "https" || parts.scheme == "http" else { return nil }
        let providers = ["kuwo.cn", "kugou.com", "music.126.net", "music.163.com", "gtimg.cn",
                         "qpic.cn", "douyinpic.com", "qishui.com", "hdslb.com", "migu.cn"]
        guard providers.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        parts.scheme = "https"
        return parts.url?.absoluteString
    }
}

/// Qishui returns a continuation token instead of accepting a page number.
/// Keep only recent continuations in memory, separate from the saved music library.
private actor SearchCursors {
    private var pages: [(term: String, page: Int, cursor: String)] = []

    func get(_ term: String, page: Int) -> String? {
        pages.first { $0.term == term && $0.page == page }?.cursor
    }

    func save(_ cursor: String, for term: String, page: Int) {
        pages.removeAll { $0.term == term && $0.page >= page }
        if pages.count >= 32 { pages.removeFirst() }
        pages.append((term, page, cursor))
    }
}

/// A text hit never establishes recording identity or playback rights.
enum MusicSearch {
    private static let cache: NSCache<NSString, NSArray> = {
        let cache = NSCache<NSString, NSArray>()
        cache.countLimit = 6000
        return cache
    }()

    static func compact(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func romanizations(_ text: String) -> [String] {
        if let found = cache.object(forKey: text as NSString) as? [String] { return found }
        // Foundation's .toLatin uses the system CFStringTransform transliterator.
        let latin = text.applyingTransform(.toLatin, reverse: false) ?? text
        let words = latin.folding(options: .diacriticInsensitive, locale: nil)
            .lowercased().split { !$0.isLetter && !$0.isNumber }
        let result = [words.joined(), String(words.compactMap(\.first))]
        cache.setObject(result as NSArray, forKey: text as NSString)
        return result
    }

    struct Query: Sendable {
        let term: String
        let roman: Bool
        init(_ text: String) {
            term = compact(text)
            roman = term.utf8.allSatisfy { $0 < 128 }
        }

        private func scoreKey(_ key: String) -> Int {
            if key == term { return 100 }
            if key.hasPrefix(term) { return 90 }
            if key.contains(term) { return 75 }
            guard term.count >= 2 else { return 0 }
            // Ordered matches with one or two skipped characters within the match.
            let letters = Array(term)
            var waiting = [Int: Int]()
            for (position, letter) in key.enumerated() {
                var next = [Int: Int]()
                for (count, start) in waiting where position - start - count <= 2 {
                    if letters[count] == letter {
                        if count + 1 == letters.count { return 59 - (position - start - count) * 4 }
                        next[count + 1] = max(next[count + 1] ?? 0, start)
                    } else {
                        next[count] = max(next[count] ?? 0, start)
                    }
                }
                if letters.first == letter { next[1] = position }
                waiting = next
            }
            return 0
        }

        func score(_ text: String) -> Int {
            guard !term.isEmpty else { return 0 }
            let direct = scoreKey(compact(text))
            guard roman, direct < 75, text.utf8.contains(where: { $0 >= 128 }) else { return direct }
            return max(direct, (romanizations(text).map(scoreKey).max() ?? 0) - 8)
        }

        var allowsOnlineSuggestions: Bool {
            !term.isEmpty && (!roman || term.count >= 2)
        }

        // Online matches must be contiguous. Keep the looser ordered-gap search local.
        func matchesSuggestion(_ value: String) -> Bool {
            guard !term.isEmpty else { return false }
            if compact(value).contains(term) { return true }
            guard roman, value.utf8.contains(where: { $0 >= 128 }) else { return false }
            return romanizations(value).contains { term.count == 2 ? $0.hasPrefix(term) : $0.contains(term) }
        }

        func ranked<T>(_ values: [T], fields: (T) -> [String]) -> [T] {
            guard !term.isEmpty else { return values }
            var results = [(T, Int)]()
            for value in values {
                if Task.isCancelled { return [] }
                let rank = fields(value).map(score).max() ?? 0
                if rank > 0 { results.append((value, rank)) }
            }
            return results.sorted { $0.1 > $1.1 }.map(\.0)
        }
    }

    struct Suggestion: Identifiable, Sendable {
        enum Origin: Sendable { case history, library, song, artist }
        let text: String
        let origin: Origin
        let detail: String?

        init(text: String, origin: Origin, detail: String? = nil) {
            self.text = text
            self.origin = origin
            self.detail = detail
        }

        var id: String { compact(text) }
    }

    static func completions(_ text: String, local: [Suggestion], remote: [Suggestion]) -> [Suggestion] {
        let query = Query(text)
        var result = Array(local.prefix(8))
        guard query.allowsOnlineSuggestions else { return result }
        var seen = Set(result.map(\.id))
        for item in remote {
            if result.count == 8 { break }
            let artist = item.origin == .song ? item.detail ?? "" : ""
            guard query.matchesSuggestion(item.text) || query.matchesSuggestion(artist) ||
                    (!artist.isEmpty && query.matchesSuggestion(item.text + " " + artist)),
                  !item.id.isEmpty, seen.insert(item.id).inserted else { continue }
            result.append(item)
        }
        return result
    }

    // A nonisolated async call keeps romanization off the UI executor while
    // inheriting cancellation from the search field's current task.
    static func localSuggestions(_ text: String, history: [String], library: [Track]) async -> [Suggestion] {
        suggestions(text, history: history, library: library)
    }

    static func suggestions(_ text: String, history: [String], library: [Track], remote: [String] = []) -> [Suggestion] {
        let query = Query(text)
        guard !query.term.isEmpty else { return [] }
        var seen = Set<String>(), output = [Suggestion]()
        func append(_ values: [String], _ origin: Suggestion.Origin, count: Int) {
            var remaining = count
            for value in values where !value.isEmpty {
                let suggestion = Suggestion(text: value, origin: origin)
                guard !suggestion.id.isEmpty, seen.insert(suggestion.id).inserted else { continue }
                output.append(suggestion)
                remaining -= 1
                if remaining == 0 { break }
            }
        }
        append(query.ranked(history) { [$0] }, .history, count: 3)
        let fields = library.flatMap { [$0.title, $0.artist] }
        append(query.ranked(fields) { [$0] }, .library, count: 4)
        return completions(text, local: output, remote: remote.map { Suggestion(text: $0, origin: .song) })
    }

    static func alternative(_ text: String) -> String? {
        let bare = text.replacingOccurrences(of: #"[\(（\[【][^\)）\]】]*[\)）\]】]"#, with: " ", options: .regularExpression)
        let tokens = bare.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let cleaned = tokens.joined(separator: " ")
        if !cleaned.isEmpty && cleaned != text { return cleaned }
        if tokens.count > 1 { return tokens.max { $0.count < $1.count } }
        guard let word = tokens.first, word.count >= 4 else { return nil }
        return String(word.dropLast())
    }
}
