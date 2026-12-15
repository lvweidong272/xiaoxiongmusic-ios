import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(UIKit)
import UIKit
import ImageIO
#endif

struct RepairResult: Sendable {
    var track: Track
    var artwork: Data?
    var lyrics: String?
    var lyricIssue: LyricsLookup.Issue?
    var metadataUnavailable = false
}

/// Returns proposed changes only. The caller owns disk writes and can discard stale results.
enum MetadataRepair {
    private typealias Object = [String: Any]
    typealias Fetch = @Sendable (URL, Int) async throws -> Data?
    typealias EarlyLyrics = @MainActor @Sendable (String) -> Void

    static func repair(_ track: Track, needsLyrics: Bool, needsCover: Bool, allowLookup: Bool) async -> RepairResult {
        await repair(track, needsLyrics: needsLyrics, needsCover: needsCover, allowLookup: allowLookup,
                     activeSources: SourceLine.defaults.filter(\.enabled).map(\.id))
    }

    static func repair(_ track: Track, needsLyrics: Bool, needsCover: Bool, allowLookup: Bool,
                       activeSources: [String], onLyrics: EarlyLyrics? = nil) async -> RepairResult {
        await repair(track, needsLyrics: needsLyrics, needsCover: needsCover,
                     allowLookup: allowLookup, activeSources: activeSources, onLyrics: onLyrics) {
            try await MetadataHTTP.fetch($0, limit: $1)
        }
    }

    static func repair(_ track: Track, needsLyrics: Bool, needsCover: Bool,
                       allowLookup: Bool, activeSources: [String]? = nil,
                       onLyrics: EarlyLyrics? = nil, fetch: @escaping Fetch) async -> RepairResult {
        var result = RepairResult(track: track)
        guard !Task.isCancelled else { return result }
        if needsLyrics { result.lyrics = LyricsLookup.validLyrics(track.online?.lyric) }
        #if canImport(AVFoundation)
        if track.online == nil {
            await readTags(into: &result, needsLyrics: needsLyrics, needsCover: needsCover)
        }
        #endif
        guard allowLookup, !Task.isCancelled else { return result }

        // Independent deadlines keep a missing artwork URL or slow metadata endpoint
        // from using up the time available to retrieve synchronized lyrics.
        let original = result.track
        let requested = needsLyrics && result.lyrics == nil
        let sources = activeSources ?? [track.online?.source].compactMap { $0 }
        async let lyrics: LyricsLookup.Outcome? = {
            guard requested, !Task.isCancelled else { return nil }
            let found = await LyricsLookup.outcome(original, title: original.title, artist: original.artist,
                                                   activeSources: sources, manual: false, fetch: fetch)
            if let text = found.choices.first?.text, !Task.isCancelled { await onLyrics?(text) }
            return found
        }()
        let deadline = ContinuousClock.now.advanced(by: .seconds(14))
        func load(_ url: URL?, limit: Int = 2_000_000) async -> Data? {
            guard let url, !Task.isCancelled else { return nil }
            do {
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                return try await withThrowingTaskGroup(of: Data?.self) { group in
                    group.addTask { try await fetch(url, limit) }
                    group.addTask {
                        try await Task.sleep(until: deadline, clock: .continuous)
                        throw URLError(.timedOut)
                    }
                    defer { group.cancelAll() }
                    guard let data = try await group.next() ?? nil, !Task.isCancelled,
                          data.count <= limit else { return nil }
                    return data
                }
            } catch {
                result.metadataUnavailable = true
                return nil
            }
        }

        var cover = MetadataHTTP.trustedURL(track.online?.cover)
        if let song = track.online, sources.contains(song.source) {
            if song.source == "wy", song.songID.allSatisfy(\.isNumber), !song.songID.isEmpty {
                if missingArtist(result.track) || blank(result.track.album) || (needsCover && cover == nil) {
                    let url = query("https://music.163.com/api/song/detail/",
                                    ["id": song.songID, "ids": "[\(song.songID)]"])
                    let response = json(await load(url))
                    if let info = (response["songs"] as? [Object])?.first,
                       text(info["id"]) == song.songID {
                        let release = info["album"] as? Object
                        let artists = (info["artists"] as? [Object] ?? []).compactMap { text($0["name"]) }
                        fill(&result.track, artist: artists.joined(separator: " / "), album: text(release?["name"]))
                        cover = cover ?? MetadataHTTP.trustedURL(text(release?["picUrl"]))
                    }
                }
            } else if song.source == "kw" && ((needsCover && cover == nil) || missingArtist(track) || blank(track.album)) {
                let url = query("https://m.kuwo.cn/newh5/singles/songinfoandlrc",
                                ["musicId": song.songID, "httpsStatus": "1"])
                let response = json(await load(url))
                if let body = response["data"] as? Object {
                    let info = body["songinfo"] as? Object
                    fill(&result.track, artist: text(info?["artist"]), album: text(info?["album"]))
                    cover = cover ?? MetadataHTTP.trustedURL(text(info?["pic"]))
                }
            }
        }

        if needsCover && result.artwork == nil, let cover {
            result.artwork = thumbnail(await load(cover, limit: 10_000_000))
        }

        // External matching uses only title, artist, album and rounded duration.
        // Never include file bytes, a local path, playlist, account, UUID or listening history.
        let title = result.track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let wantsTags = missingArtist(result.track) || blank(result.track.album) || blank(result.track.genre)
        if !title.isEmpty, title.utf8.count <= 512, !Task.isCancelled,
           wantsTags || (needsCover && result.artwork == nil) {
            let term = missingArtist(result.track) ? title : title + " " + result.track.artist
            let region = term.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }) ? "tw" : "us"
            let url = query("https://itunes.apple.com/search",
                            ["term": term, "country": region, "entity": "song", "limit": "15"])
            let response = json(await load(url))
            let matches = (response["results"] as? [Object] ?? []).compactMap { Candidate($0) }
            if let match = bestMatch(matches, for: result.track) {
                fill(&result.track, artist: match.artist, album: match.album, genre: match.genre)
                if needsCover && result.artwork == nil,
                   let artwork = MetadataHTTP.trustedURL(match.artwork), artwork != cover {
                    result.artwork = thumbnail(await load(artwork, limit: 10_000_000))
                }
            }
        }
        let outcome = await lyrics
        result.lyricIssue = outcome?.issue
        if let match = outcome?.choices.first, !Task.isCancelled {
            fill(&result.track, artist: match.artist, album: match.album)
            result.lyrics = match.text
        }
        return result
    }

    #if canImport(AVFoundation)
    private static func readTags(into result: inout RepairResult, needsLyrics: Bool, needsCover: Bool) async {
        let url = LibraryFiles.audioURL(for: result.track)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let asset = AVURLAsset(url: url)
        let tags = (try? await asset.load(.metadata)) ?? []
        for item in tags {
            guard !Task.isCancelled else { return }
            if item.commonKey == .commonKeyArtwork {
                if needsCover && result.artwork == nil { result.artwork = thumbnail(try? await item.load(.dataValue)) }
                continue
            }
            let key = String(item.identifier?.rawValue.lowercased().split(separator: "/").last ?? "")
            if item.commonKey == .commonKeyArtist && missingArtist(result.track) {
                let value = try? await item.load(.stringValue)
                fill(&result.track, artist: value)
            } else if item.commonKey == .commonKeyAlbumName && blank(result.track.album) {
                let value = try? await item.load(.stringValue)
                fill(&result.track, album: value)
            } else if ["tcon", "©gen", "gnre", "genre", "com.apple.quicktime.genre"].contains(key) {
                let value = try? await item.load(.stringValue)
                fill(&result.track, genre: value)
            } else if needsLyrics && result.lyrics == nil &&
                      ["uslt", "sylt", "©lyr", "lyrics", "syncedlyrics", "unsyncedlyrics"].contains(key) {
                result.lyrics = LyricsLookup.validLyrics(try? await item.load(.stringValue))
            }
        }
    }
    #endif

    private struct Candidate {
        let title: String
        let artist: String
        let album: String?
        let duration: Double
        let genre: String?
        let artwork: String?
        init?(_ row: Object) {
            guard let title = text(row["trackName"]), let artist = text(row["artistName"]),
                  let duration = row["trackTimeMillis"] as? NSNumber,
                  duration.doubleValue > 0 else { return nil }
            self.title = title
            self.artist = artist
            album = text(row["collectionName"])
            self.duration = duration.doubleValue / 1_000
            genre = text(row["primaryGenreName"])
            artwork = text(row["artworkUrl100"])
        }
    }

    private static func bestMatch(_ candidates: [Candidate], for track: Track) -> Candidate? {
        let title = normalized(track.title)
        let artist = missingArtist(track) ? "" : normalized(track.artist)
        let album = blank(track.album) ? "" : normalized(track.album)
        guard !title.isEmpty, track.duration > 0, track.duration.isFinite else { return nil }
        let eligible = candidates.filter { candidate in
            guard title == normalized(candidate.title),
                  artist.isEmpty || normalized(candidate.artist) == artist,
                  abs(candidate.duration - track.duration) <= (artist.isEmpty ? 1.25 : 3.0) else { return false }
            if !album.isEmpty, let name = candidate.album, normalized(name) != album { return false }
            return true
        }
        // A duration match alone cannot decide which performer recorded a title.
        if artist.isEmpty && Set(eligible.map { normalized($0.artist) }).count != 1 { return nil }
        return eligible.min {
            abs($0.duration - track.duration) < abs($1.duration - track.duration)
        }
    }

    private static func normalized(_ value: String) -> String {
        let folded = value.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "zh_CN"))
        let simplified = folded.applyingTransform(StringTransform(rawValue: "Traditional-Simplified"), reverse: false)
        return (simplified ?? folded).filter { !$0.isWhitespace }
    }

    private static func fill(_ track: inout Track, artist: String? = nil, album: String? = nil, genre: String? = nil) {
        if missingArtist(track), let artist = text(artist), !blank(artist) { track.artist = artist }
        if blank(track.album), let album = text(album), !blank(album) { track.album = album }
        if blank(track.genre), let genre = text(genre), !blank(genre) { track.genre = genre }
    }

    private static func missingArtist(_ track: Track) -> Bool {
        RecommendationEngine.artistKey(track.artist) == nil
    }

    private static func blank(_ value: String?) -> Bool {
        guard let value = text(value)?.lowercased() else { return true }
        return ["未知", "未知歌手", "未知曲风", "未知专辑", "unknown", "unknown artist", "unknown album"].contains(value)
    }

    private static func text(_ value: Any?) -> String? {
        if let number = value as? NSNumber { return number.stringValue }
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.utf8.count > 2_048 ? nil : trimmed
    }

    private static func json(_ data: Data?) -> Object {
        guard let data else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? Object ?? [:]
    }

    private static func query(_ endpoint: String, _ parameters: [String: String]) -> URL? {
        guard var parts = URLComponents(string: endpoint) else { return nil }
        parts.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }

    static func thumbnail(_ data: Data?) -> Data? {
        #if canImport(UIKit)
        guard let data, data.count <= 15_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1_024
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.85)
        #else
        return nil
        #endif
    }
}

final class MetadataHTTP: NSObject, URLSessionTaskDelegate, Sendable {
    private static let gate = RequestGate()
    private static let session: URLSession = {
        let options = URLSessionConfiguration.ephemeral
        options.httpShouldSetCookies = false
        options.httpCookieStorage = nil
        options.urlCredentialStorage = nil
        options.urlCache = nil
        options.timeoutIntervalForRequest = 4
        options.timeoutIntervalForResource = 9
        options.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: options, delegate: MetadataHTTP(), delegateQueue: nil)
    }()

    static func trustedURL(_ value: String?) -> URL? {
        guard let value, value.utf8.count <= 4_096, !value.contains("\\"),
              var parts = URLComponents(string: value.hasPrefix("//") ? "https:" + value : value),
              parts.scheme == "http" || parts.scheme == "https",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased() else { return nil }
        let domains = ["music.163.com", "music.126.net", "kuwo.cn", "kugou.com", "y.qq.com",
                       "gtimg.cn", "qpic.cn", "hdslb.com", "douyinpic.com", "qishui.com", "migu.cn",
                       "mzstatic.com", "itunes.apple.com", "lrclib.net"]
        guard domains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        parts.scheme = "https"
        return parts.url
    }

    static func fetch(_ url: URL, limit: Int) async throws -> Data? {
        guard let safe = trustedURL(url.absoluteString), let host = safe.host, !Task.isCancelled else { return nil }
        if (host == "music.163.com" && safe.path == "/api/search/get/web") ||
           (host == "songsearch.kugou.com" && safe.path == "/song_search_v2") {
            let data = try await CatalogSearch.lyricPage(safe, source: host == "music.163.com" ? "wy" : "kg")
            guard data.count <= limit else { return nil }
            return data
        }
        guard await gate.admit(host), !Task.isCancelled else { throw CatalogSearch.Failure.rateLimited }
        var request = URLRequest(url: safe, timeoutInterval: host == "lrclib.net" ? 8 : 4)
        request.setValue("BearMusic/0.4.1", forHTTPHeaderField: "User-Agent")
        #if canImport(Darwin)
        let (stream, response) = try await session.bytes(for: request)
        guard try accepts(response), response.expectedContentLength <= limit else { return nil }
        var bytes = Data()
        if response.expectedContentLength > 0 { bytes.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in stream {
            if bytes.count >= limit || Task.isCancelled { return nil }
            bytes.append(byte)
        }
        return bytes
        #else
        let (data, response) = try await session.data(for: request)
        guard try accepts(response), data.count <= limit else { return nil }
        return data
        #endif
    }

    private static func accepts(_ response: URLResponse) throws -> Bool {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch http.statusCode {
        case 200: return true
        case 204, 404, 410: return false
        case 429: throw CatalogSearch.Failure.rateLimited
        default: throw CatalogSearch.Failure.unavailable
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    private actor RequestGate {
        private var next: [String: ContinuousClock.Instant] = [:]

        func admit(_ host: String) async -> Bool {
            let now = ContinuousClock.now
            let slot = max(next[host] ?? now, now)
            guard slot <= now.advanced(by: .seconds(4)), !Task.isCancelled else { return false }
            let spacing = host == "itunes.apple.com" ? 3_100 : 350
            next[host] = slot.advanced(by: .milliseconds(spacing))
            do {
                try await Task.sleep(until: slot, clock: .continuous)
                return !Task.isCancelled
            } catch {
                return false
            }
        }
    }
}
