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
}

/// Returns proposed changes only. The caller owns disk writes and can discard stale results.
enum MetadataRepair {
    private typealias Object = [String: Any]
    typealias Fetch = @Sendable (URL, Int) async -> Data?

    static func repair(_ track: Track, needsLyrics: Bool, needsCover: Bool, allowLookup: Bool) async -> RepairResult {
        await repair(track, needsLyrics: needsLyrics, needsCover: needsCover, allowLookup: allowLookup) {
            await MetadataHTTP.fetch($0, limit: $1)
        }
    }

    static func repair(_ track: Track, needsLyrics: Bool, needsCover: Bool,
                       allowLookup: Bool, fetch: @escaping Fetch) async -> RepairResult {
        var result = RepairResult(track: track)
        guard !Task.isCancelled else { return result }
        if needsLyrics { result.lyrics = validLyrics(track.online?.lyric) }
        #if canImport(AVFoundation)
        if track.online == nil {
            await readTags(into: &result, needsLyrics: needsLyrics, needsCover: needsCover)
        }
        #endif
        guard allowLookup, !Task.isCancelled else { return result }

        let deadline = ContinuousClock.now.advanced(by: .seconds(14))
        func load(_ url: URL?, limit: Int = 2_000_000) async -> Data? {
            guard let url, !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            return await withTaskGroup(of: Data?.self) { group in
                group.addTask { await fetch(url, limit) }
                group.addTask {
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    return nil
                }
                defer { group.cancelAll() }
                guard let data = await group.next() ?? nil, !Task.isCancelled,
                      data.count <= limit else { return nil }
                return data
            }
        }

        var cover = MetadataHTTP.trustedURL(track.online?.cover)
        var instrumental = false
        if let song = track.online {
            if needsLyrics && result.lyrics == nil, let link = MetadataHTTP.trustedURL(song.lyric) {
                if let data = await load(link) { result.lyrics = validLyrics(String(data: data, encoding: .utf8)) }
            }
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
                if needsLyrics && result.lyrics == nil {
                    let url = query("https://music.163.com/api/song/lyric",
                                    ["id": song.songID, "lv": "-1", "kv": "-1", "tv": "-1"])
                    let response = json(await load(url))
                    instrumental = (response["nolyric"] as? Bool) == true
                    result.lyrics = validLyrics((response["lrc"] as? Object)?["lyric"] as? String)
                }
            } else if song.source == "kw" && ((needsLyrics && result.lyrics == nil) ||
                                              (needsCover && cover == nil) || missingArtist(track) || blank(track.album)) {
                let url = query("https://m.kuwo.cn/newh5/singles/songinfoandlrc",
                                ["musicId": song.songID, "httpsStatus": "1"])
                let response = json(await load(url))
                if let body = response["data"] as? Object {
                    let info = body["songinfo"] as? Object
                    fill(&result.track, artist: text(info?["artist"]), album: text(info?["album"]))
                    cover = cover ?? MetadataHTTP.trustedURL(text(info?["pic"]))
                    if needsLyrics && result.lyrics == nil {
                        result.lyrics = kuwoLyrics(body["lrclist"] as? [Object] ?? [])
                    }
                }
            } else if song.source == "tx" && needsLyrics && result.lyrics == nil {
                let url = query("https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg",
                                ["songmid": song.songID, "format": "json", "nobase64": "1"])
                let response = json(await load(url))
                if text(response["code"]) == "0" { result.lyrics = validLyrics(response["lyric"] as? String) }
            }
        }

        if needsCover && result.artwork == nil, let cover {
            result.artwork = thumbnail(await load(cover, limit: 10_000_000))
        }

        // External matching uses only title, artist, album and rounded duration.
        // Never include file bytes, a local path, playlist, account, UUID or listening history.
        let title = result.track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= 512, !Task.isCancelled else { return result }
        let wantsTags = missingArtist(result.track) || blank(result.track.album) || blank(result.track.genre)
        if wantsTags || (needsCover && result.artwork == nil) {
            let term = missingArtist(result.track) ? title : title + " " + result.track.artist
            let region = term.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }) ? "tw" : "us"
            let url = query("https://itunes.apple.com/search",
                            ["term": term, "country": region, "entity": "song", "limit": "15"])
            let response = json(await load(url))
            let matches = (response["results"] as? [Object] ?? []).compactMap { Candidate($0, apple: true) }
            if let match = bestMatch(matches, for: result.track) {
                fill(&result.track, artist: match.artist, album: match.album, genre: match.genre)
                if needsCover && result.artwork == nil,
                   let artwork = MetadataHTTP.trustedURL(match.artwork), artwork != cover {
                    result.artwork = thumbnail(await load(artwork, limit: 10_000_000))
                }
            }
        }
        if needsLyrics && result.lyrics == nil && !instrumental && !Task.isCancelled &&
           result.track.duration > 0 && result.track.duration <= 86_400 {
            var params = ["track_name": title]
            if !missingArtist(result.track) { params["artist_name"] = result.track.artist }
            // Prefer the recording-specific lookup when enough tags are available. Search is
            // left for incomplete tags or editions whose album names differ between catalogs.
            if params["artist_name"] != nil && !blank(result.track.album) {
                var exact = params
                exact["album_name"] = result.track.album
                exact["duration"] = String(Int(result.track.duration.rounded()))
                let row = json(await load(query("https://lrclib.net/api/get", exact)))
                if let candidate = Candidate(row, apple: false),
                   let match = bestMatch([candidate], for: result.track) {
                    result.lyrics = validLyrics(match.lyrics)
                    if row["instrumental"] as? Bool == true { return result }
                }
            }
            if result.lyrics == nil, let data = await load(query("https://lrclib.net/api/search", params)),
               let rows = (try? JSONSerialization.jsonObject(with: data)) as? [Object] {
                let matches = rows.prefix(40).compactMap { Candidate($0, apple: false) }
                    .filter { validLyrics($0.lyrics) != nil }
                if let match = bestMatch(matches, for: result.track) {
                    fill(&result.track, artist: match.artist, album: match.album)
                    result.lyrics = match.lyrics
                }
            }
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
                result.lyrics = validLyrics(try? await item.load(.stringValue))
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
        let lyrics: String?

        init?(_ row: Object, apple: Bool) {
            guard let title = text(row["trackName"]), let artist = text(row["artistName"]),
                  let duration = row[apple ? "trackTimeMillis" : "duration"] as? NSNumber,
                  duration.doubleValue > 0 else { return nil }
            self.title = title
            self.artist = artist
            album = text(row[apple ? "collectionName" : "albumName"])
            self.duration = duration.doubleValue / (apple ? 1_000 : 1)
            genre = text(row["primaryGenreName"])
            artwork = text(row["artworkUrl100"])
            lyrics = (row["instrumental"] as? Bool) == true ? nil : row["syncedLyrics"] as? String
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

    private static func validLyrics(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 2_000_000 else { return nil }
        let lines = Lyrics(value).lines
        guard !lines.isEmpty else { return nil }
        let markers = ["纯音乐", "暂无歌词", "暂无同步歌词", "instrumental", "no lyrics"]
        if lines.count <= 2, lines.allSatisfy({ line in
            markers.contains { line.text.lowercased().hasPrefix($0) }
        }) { return nil }
        return value
    }

    private static func kuwoLyrics(_ rows: [Object]) -> String? {
        let lines = rows.compactMap { row -> String? in
            guard let raw = text(row["time"]), let time = Double(raw),
                  time >= 0, time < 86_400, let line = text(row["lineLyric"]) else { return nil }
            let millis = Int((time * 1_000).rounded())
            return String(format: "[%02d:%02d.%03d]", millis / 60_000, millis / 1_000 % 60, millis % 1_000) + line
        }
        return validLyrics(lines.joined(separator: "\n"))
    }

    private static func thumbnail(_ data: Data?) -> Data? {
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

private final class MetadataHTTP: NSObject, URLSessionTaskDelegate, Sendable {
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

    static func fetch(_ url: URL, limit: Int) async -> Data? {
        guard let safe = trustedURL(url.absoluteString), let host = safe.host,
              await gate.admit(host), !Task.isCancelled else { return nil }
        var request = URLRequest(url: safe, timeoutInterval: host == "lrclib.net" ? 8 : 4)
        request.setValue("BearMusic/0.2", forHTTPHeaderField: "User-Agent")
        do {
            #if canImport(Darwin)
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.expectedContentLength <= limit else { return nil }
            var bytes = Data()
            if http.expectedContentLength > 0 { bytes.reserveCapacity(Int(http.expectedContentLength)) }
            for try await byte in stream {
                if bytes.count >= limit || Task.isCancelled { return nil }
                bytes.append(byte)
            }
            return bytes
            #else
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= limit else { return nil }
            return data
            #endif
        } catch {
            return nil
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
