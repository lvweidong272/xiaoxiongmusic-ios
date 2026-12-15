import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum SearchScope: String, CaseIterable, Sendable {
    case songs = "单曲", playlists = "歌单", albums = "专辑", artists = "歌手"

    var cloudType: String {
        switch self {
        case .songs: return "1"
        case .playlists: return "1000"
        case .albums: return "10"
        case .artists: return "100"
        }
    }

    // A line must provide both search and a public track list for the same IDs.
    func supports(_ id: String) -> Bool { self == .songs || id == "wy" }
}

enum SearchLine: Hashable, Sendable {
    case all, line(String)
}

struct CatalogSelection: Equatable, Sendable {
    var scope = SearchScope.songs
    private(set) var line = SearchLine.all
    var expanded = false

    init(scope: SearchScope = .songs) { self.scope = scope }

    mutating func select(_ source: SearchLine) {
        line = source
        expanded = false
    }

    func targets(in enabled: [String]) -> [String] {
        let supported = enabled.filter(scope.supports)
        if case .line(let id) = line { return supported.filter { $0 == id } }
        return supported
    }
}

struct RemotePlaylistSummary: Hashable, Identifiable, Sendable {
    let id: String, title: String, creator: String, cover: String?
    let trackCount: Int?, playCount: Int?
    let source: String
}

struct RemoteAlbumSummary: Hashable, Identifiable, Sendable {
    let id: String, title: String, artist: String, cover: String?
    let released: Date?, trackCount: Int?
    let source: String
}

struct RemoteArtistSummary: Hashable, Identifiable, Sendable {
    let id: String, name: String, avatar: String?
    let songCount: Int?, albumCount: Int?
    let source: String
}

enum CatalogEntry: Hashable, Identifiable, Sendable {
    case playlist(RemotePlaylistSummary), album(RemoteAlbumSummary), artist(RemoteArtistSummary)

    var id: String {
        switch self {
        case .playlist(let value): return "playlist:\(value.source):\(value.id)"
        case .album(let value): return "album:\(value.source):\(value.id)"
        case .artist(let value): return "artist:\(value.source):\(value.id)"
        }
    }
}

struct RemotePlaylistDetail: Sendable {
    let summary: RemotePlaylistSummary
    let tracks: [Track]
}

struct RemoteAlbumDetail: Sendable {
    let summary: RemoteAlbumSummary
    let tracks: [Track]
}

struct RemoteArtistDetail: Sendable {
    let summary: RemoteArtistSummary
    let tracks: [Track]
    let albums: [RemoteAlbumSummary]
    let albumError: String?
}

// The catalog endpoints are fixed. Do not let a redirect relay a search or
// playlist ID to a different origin, including an HTTP downgrade.
private final class CatalogRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension CatalogSearch {
    typealias CatalogLoader = @Sendable (URLRequest) async throws -> Data

    private static func identifier(_ value: String) -> Bool {
        (1...20).contains(value.count) && value.first != "0" && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func count(_ value: Any?) -> Int? {
        guard let number = Int(text(value)), number >= 0 else { return nil }
        return number
    }

    private static func catalog(_ request: URLRequest, loader: CatalogLoader?,
                                suggestionPool: CatalogRequests? = nil) async throws -> Object {
        guard let url = request.url, url.scheme == "https", url.host == "music.163.com",
              url.user == nil, url.password == nil, url.port == nil else { throw Failure.invalidQuery }
        try Task.checkCancellation()
        if let loader, suggestionPool == nil { return try decodeRoot(await loader(request)) }
        let fetch: @Sendable () async throws -> CatalogRequests.Page = {
            if let loader {
                let data = try await loader(request)
                _ = try decodeRoot(data)
                return CatalogRequests.Page(data: data, tracks: [], cursor: "")
            }
            let (data, response) = try await session.data(for: request, delegate: CatalogRedirectPolicy())
            guard let http = response as? HTTPURLResponse, http.url == url else { throw Failure.unavailable }
            if [405, 429].contains(http.statusCode) { throw Failure.rateLimited }
            guard http.statusCode == 200 else { throw Failure.unavailable }
            _ = try decodeRoot(data)
            return CatalogRequests.Page(data: data, tracks: [], cursor: "", cacheMetadata: true)
        }
        if let suggestionPool {
            guard let page = try await suggestionPool.suggestIfIdle(source: "wy", loader: fetch) else { return [:] }
            return try decodeRoot(page.data)
        }
        let page = try await requests.load(url, source: "wy", loader: fetch)
        return try decodeRoot(page.data)
    }

    private static func decodeRoot(_ data: Data) throws -> Object {
        guard data.count <= 16_777_216, let root = try? JSONSerialization.jsonObject(with: data) as? Object else {
            throw Failure.malformed
        }
        if ["429", "405"].contains(text(root["code"])) { throw Failure.rateLimited }
        guard text(root["code"]) == "200" else { throw Failure.unavailable }
        return root
    }

    static func suggestions(_ term: String, using pool: CatalogRequests = CatalogSearch.requests,
                            loader: CatalogLoader? = nil) async throws -> [String] {
        let candidates = try await suggestionCandidates(term, using: pool, loader: loader)
        var seen = Set<String>()
        var names = [String]()
        for candidate in candidates where seen.insert(candidate.id).inserted {
            names.append(candidate.text)
            if names.count == 8 { break }
        }
        return names
    }

    static func suggestionCandidates(_ term: String, using pool: CatalogRequests = CatalogSearch.requests,
                                     loader: CatalogLoader? = nil) async throws -> [MusicSearch.Suggestion] {
        guard term.utf8.count <= 512, MusicSearch.Query(term).allowsOnlineSuggestions,
              var components = URLComponents(string: "https://music.163.com/api/search/suggest/web") else { return [] }
        components.queryItems = [URLQueryItem(name: "s", value: term)]
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.httpShouldHandleCookies = false
        let root = try await catalog(request, loader: loader, suggestionPool: pool)
        try Task.checkCancellation()
        let result = object(root["result"])
        // Keep alternate artists for the same title until completions has checked relevance.
        var terms = [MusicSearch.Suggestion]()
        for key in ["songs", "artists"] {
            for item in result[key] as? [Object] ?? [] {
                let value = clean(text(item["name"]))
                guard !value.isEmpty, value.utf8.count <= 256 else { continue }
                if key == "artists" {
                    terms.append(.init(text: value, origin: .artist, detail: "歌手"))
                } else {
                    let artist = clean(text(names(item["artists"] ?? item["ar"]), object(item["artist"])["name"]))
                    terms.append(.init(text: value, origin: .song, detail: artist.isEmpty ? nil : String(artist.prefix(128))))
                }
            }
        }
        return terms
    }

    private static func rows(_ keyword: String, _ source: String, _ scope: SearchScope,
                             key: String, loader: CatalogLoader?) async throws -> [Object] {
        let term = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = try makeRequest(term, source: source, page: 1, scope: scope)
        let root = try await catalog(request, loader: loader)
        let result = object(root["result"])
        if let list = result[key + "s"] as? [Object] { return Array(list.prefix(pageSize)) }
        if count(result[key + "Count"]) == 0 { return [] }
        throw Failure.malformed
    }

    private static func summaries<T>(_ rows: [Object], make: (Object, String, String) -> T) throws -> [T] {
        var seen = Set<String>()
        let list = rows.compactMap { row -> T? in
            let id = text(row["id"]), name = clean(text(row["name"]))
            guard identifier(id), !name.isEmpty, seen.insert(id).inserted else { return nil }
            return make(row, id, name)
        }
        if !rows.isEmpty && list.isEmpty { throw Failure.malformed }
        return list
    }

    static func searchPlaylists(_ keyword: String, source: String, loader: CatalogLoader? = nil) async throws -> [RemotePlaylistSummary] {
        let list = try await rows(keyword, source, .playlists, key: "playlist", loader: loader)
        return try summaries(list) { row, id, title in
            RemotePlaylistSummary(id: id, title: title, creator: clean(text(object(row["creator"])["nickname"])),
                                  cover: imageURL(text(row["coverImgUrl"])), trackCount: count(row["trackCount"]),
                                  playCount: count(row["playCount"]), source: source)
        }
    }

    private static func albums(_ list: [Object], source: String) throws -> [RemoteAlbumSummary] {
        try summaries(list) { row, id, title in
            let ms = count(row["publishTime"]) ?? 0
            let artist = clean(text(names(row["artists"]), object(row["artist"])["name"]))
            return RemoteAlbumSummary(id: id, title: title, artist: artist, cover: imageURL(text(row["picUrl"])),
                                      released: ms > 0 ? Date(timeIntervalSince1970: Double(ms) / 1000) : nil,
                                      trackCount: count(row["size"]), source: source)
        }
    }

    static func searchAlbums(_ keyword: String, source: String, loader: CatalogLoader? = nil) async throws -> [RemoteAlbumSummary] {
        let list = try await rows(keyword, source, .albums, key: "album", loader: loader)
        return try albums(list, source: source)
    }

    static func searchArtists(_ keyword: String, source: String, loader: CatalogLoader? = nil) async throws -> [RemoteArtistSummary] {
        let list = try await rows(keyword, source, .artists, key: "artist", loader: loader)
        return try summaries(list) { row, id, name in
            RemoteArtistSummary(id: id, name: name, avatar: imageURL(text(row["picUrl"], row["img1v1Url"])),
                                songCount: count(row["musicSize"]), albumCount: count(row["albumSize"]), source: source)
        }
    }

    private static func detail(_ source: String, _ id: String, _ path: String,
                               _ loader: CatalogLoader?) async throws -> Object {
        guard source == "wy" else { throw Failure.unsupported }
        guard identifier(id), let url = URL(string: "https://music.163.com/api/" + path) else {
            throw Failure.invalidQuery
        }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        return try await catalog(request, loader: loader)
    }

    private static func songs(_ rows: Any?) throws -> [Track] {
        guard let list = rows as? [Object], list.count <= 10_000 else { throw Failure.malformed }
        var seen = Set<String>()
        let result = list.compactMap { row -> Track? in
            let id = text(row["id"])
            guard identifier(id), seen.insert(id).inserted else { return nil }
            return song(row, source: "wy")
        }
        if !list.isEmpty && result.isEmpty { throw Failure.malformed }
        return result
    }

    static func fetchPlaylistTracks(_ playlist: RemotePlaylistSummary, loader: CatalogLoader? = nil) async throws -> RemotePlaylistDetail {
        let root = try await detail(playlist.source, playlist.id, "playlist/detail?id=\(playlist.id)&n=10000", loader)
        let info = object(root["result"] ?? root["playlist"])
        var tracks = try songs(info["tracks"])
        // Some public responses contain only the first batch of tracks plus an
        // ordered ID list. Fetch the remaining IDs in bounded, cancellable batches.
        if let rows = info["trackIds"] as? [Object], !rows.isEmpty {
            guard rows.count <= 10_000 else { throw Failure.malformed }
            var seen = Set<String>()
            let ids = rows.map { text($0["id"]) }.filter { identifier($0) && seen.insert($0).inserted }
            var byID = Dictionary(uniqueKeysWithValues: tracks.compactMap { track in
                track.online.map { ($0.songID, track) }
            })
            let missing = ids.filter { byID[$0] == nil }
            for offset in stride(from: 0, to: missing.count, by: 100) {
                let batch = missing.dropFirst(offset).prefix(100).joined(separator: ",")
                let extra = try await detail(playlist.source, playlist.id, "song/detail/?ids=%5B\(batch)%5D", loader)
                for track in try songs(extra["songs"]) {
                    if let id = track.online?.songID { byID[id] = track }
                }
            }
            if !ids.isEmpty { tracks = ids.compactMap { byID[$0] } }
        }
        return RemotePlaylistDetail(summary: playlist, tracks: tracks)
    }

    static func fetchAlbumTracks(_ album: RemoteAlbumSummary, loader: CatalogLoader? = nil) async throws -> RemoteAlbumDetail {
        let root = try await detail(album.source, album.id, "album/\(album.id)", loader)
        let info = object(root["album"])
        var tracks = try songs(root["songs"] ?? info["songs"])
        for index in tracks.indices {
            if tracks[index].album.isEmpty { tracks[index].album = album.title }
            if tracks[index].online?.cover == nil { tracks[index].online?.cover = album.cover }
        }
        return RemoteAlbumDetail(summary: album, tracks: tracks)
    }

    static func fetchArtistDetail(_ artist: RemoteArtistSummary, loader: CatalogLoader? = nil) async throws -> RemoteArtistDetail {
        let root = try await detail(artist.source, artist.id, "artists/\(artist.id)", loader)
        let tracks = try songs(root["hotSongs"])
        do {
            let discography = try await detail(artist.source, artist.id, "artist/albums/\(artist.id)?offset=0&limit=50", loader)
            guard let list = discography["hotAlbums"] as? [Object] else { throw Failure.malformed }
            return RemoteArtistDetail(summary: artist, tracks: tracks, albums: try albums(list, source: artist.source),
                                      albumError: nil)
        } catch {
            try Task.checkCancellation()
            return RemoteArtistDetail(summary: artist, tracks: tracks, albums: [], albumError: "专辑暂时无法载入")
        }
    }
}
