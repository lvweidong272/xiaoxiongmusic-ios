import Foundation
import Network
import Combine

struct ResolvedAudio: Sendable {
    let url: URL
    let quality: String
    let source: String
    let cached: Bool
    var label: String {
        let name = SoundQuality(rawValue: quality)?.name ?? "源端音质"
        return cached ? "\(name) · 缓存" : name
    }
}

@MainActor
final class Connection: ObservableObject {
    private let monitor = NWPathMonitor()
    @Published private(set) var offline = false
    @Published private(set) var constrained = false
    @Published private(set) var mobile = false

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.offline = path.status == .unsatisfied
                self?.constrained = path.isConstrained
                self?.mobile = path.isExpensive
            }
        }
        monitor.start(queue: DispatchQueue(label: "BearMusic.network"))
    }

    deinit { monitor.cancel() }
}

@MainActor
enum PlaybackResolver {
    typealias Verify = @MainActor (URL) async -> URL?
    /// Only short-lived search checks are kept here. Never serialize CDN URLs,
    /// and discard them immediately if the user changes the source or quality.
    private struct CheckedAudio {
        let audio: ResolvedAudio
        let expiry: Date
        let limited: Bool
    }
    private static var checked: [String: CheckedAudio] = [:]
    static func invalidateChecks() { checked.removeAll() }

    static func check(_ track: Track, pool: [Track], config: SourceConfig,
                      lx: LXSource, constrained: Bool, offline: Bool) async -> ResolvedAudio? {
        guard let song = track.online, !Task.isCancelled else { return nil }
        let audio = try? await find(track, config: config, lx: lx, constrained: constrained,
                                    offline: offline, pool: pool, limitLookup: constrained)
        guard let audio, !Task.isCancelled else { return nil }
        if checked.count > 64 { checked.removeAll() }
        checked[song.key] = CheckedAudio(audio: audio, expiry: Date().addingTimeInterval(120), limited: constrained)
        return audio
    }

    enum Failure: LocalizedError {
        case noSource, access, offline, invalid, unavailable

        var errorDescription: String? {
            switch self {
            case .noSource: return "这条线路已关闭。请在音源设置中启用，或换个版本。"
            case .access: return "未取得可播地址。请改选版本，或在音源设置中导入支持这条线路的 LX 脚本。"
            case .offline: return "网络不可用，这首歌还没有缓存。可播放已缓存或本地歌曲。"
            case .invalid: return "返回的地址不是可播放的 HTTPS 音频。"
            case .unavailable: return "这首歌暂时无法播放。"
            }
        }
    }

    static func find(_ track: Track, config: SourceConfig, lx: LXSource,
                     constrained: Bool, offline: Bool, ignoring badURL: URL? = nil,
                     pool: [Track] = [], limitLookup: Bool = false,
                     endpointTransport: LXTransport = .live,
                     verify: Verify? = nil) async throws -> ResolvedAudio {
        guard let original = track.online else { throw Failure.invalid }
        try Task.checkCancellation()
        let verifyAudio: Verify = verify ?? { await probe($0) }
        let active = config.active
        let supported = active.first { $0.id == original.source }
        let levels = config.quality.levels(constrained: constrained, supported: supported?.levels ?? [])
        if config.cacheMB > 0 || offline {
            let candidates = offline ? [levels[0].rawValue, "hires", "lossless", "exhigh", "standard", "native"] :
                [levels[0].rawValue] + (config.quality == .auto ? ["standard", "native"] : [])
            for level in candidates {
                if let file = await AudioCache.shared.cached(track.id, level: level), file != badURL {
                    return ResolvedAudio(url: file, quality: level, source: original.source, cached: true)
                }
            }
        }
        guard !offline else { throw Failure.offline }
        guard supported != nil else { throw Failure.noSource }
        if let item = checked[original.key], item.expiry > Date(), !item.audio.cached, item.audio.url != badURL,
           item.limited == constrained, active.contains(where: { $0.id == item.audio.source }) {
            return item.audio
        }
        var gatewayError: AudioEndpoint.Failure?
        if let address = config.audioEndpoint, config.endpointSources.contains(original.source) {
            do {
                let audio = try await resolveEndpoint(address, song: original, duration: track.duration, levels: levels,
                                                      badURL: badURL, transport: endpointTransport, verify: verifyAudio)
                return audio
            } catch let error as AudioEndpoint.Failure {
                gatewayError = error
            } catch {
                try Task.checkCancellation()
                gatewayError = .restricted
            }
        }
        if let result = try await direct(track, levels: levels, lx: lx, badURL: badURL, verify: verifyAudio) { return result }
        // Only switch editions when title, artist and running time all match.
        var alternatives = [String]()
        for line in active where line.id != original.source {
            if line.id == "wy" { alternatives.insert(line.id, at: 0) }
            else if lx.sources[line.id] != nil { alternatives.append(line.id) }
        }
        for source in alternatives.prefix(2) {
            try Task.checkCancellation()
            let known = pool.first { $0.online?.source == source && SongMatch.sameRecording(track, $0) }
            let exact: Track
            if let known {
                exact = known
            } else {
                if limitLookup && pool.contains(where: { $0.online?.source == source }) { continue }
                guard let songs = try? await CatalogSearch.search("\(track.title) \(track.artist)", source: source),
                      let match = songs.first(where: { SongMatch.sameRecording(track, $0) }) else { continue }
                exact = match
            }
            let options = active.first { $0.id == source }?.levels ?? []
            let fallbackLevels = config.quality.levels(constrained: constrained, supported: options)
            if let key = exact.online?.key, let item = checked[key], item.expiry > Date(),
               !item.audio.cached, item.audio.url != badURL, item.limited == constrained,
               item.audio.source == source {
                return item.audio
            }
            if let result = try await direct(exact, levels: fallbackLevels, lx: lx, badURL: badURL, verify: verifyAudio) { return result }
        }
        try Task.checkCancellation()
        if let gatewayError { throw gatewayError }
        throw Failure.access
    }

    private static func resolveEndpoint(_ address: String, song: OnlineSong, duration: Double,
                                        levels: [SoundQuality], badURL: URL?, transport: LXTransport,
                                        verify: Verify) async throws -> ResolvedAudio {
        let endpoint = try AudioEndpoint.endpoint(address)
        for quality in levels {
            try Task.checkCancellation()
            let input = LXRequest(url: endpoint.absoluteString, method: "POST",
                                  headers: ["Content-Type": "application/json", "Accept": "application/json"],
                                  body: try AudioEndpoint.body(song, quality: quality), timeout: 8_000)
            let response = try await transport.perform(input)
            do {
                let media = try AudioEndpoint.decode(status: response.statusCode, body: response.body, duration: duration)
                let url = try await transport.checkedURL(media.url.absoluteString)
                if url != badURL, let checked = await verify(url), checked != badURL {
                    return ResolvedAudio(url: checked, quality: media.quality, source: song.source, cached: false)
                }
            } catch AudioEndpoint.Failure.unsupported { continue }
        }
        throw AudioEndpoint.Failure.restricted
    }

    private static func direct(_ track: Track, levels: [SoundQuality], lx: LXSource,
                               badURL: URL?, verify: Verify) async throws -> ResolvedAudio? {
        guard let song = track.online else { return nil }
        if let allowed = lx.sources[song.source] {
            let available = levels.filter { allowed.contains($0.lx) }
            for option in available {
                try Task.checkCancellation()
                if let url = try? await lx.resolve(track, quality: option.lx), url != badURL,
                   let actual = await verify(url), actual != badURL {
                    return ResolvedAudio(url: actual, quality: option.rawValue, source: song.source, cached: false)
                }
            }
        }
        try Task.checkCancellation()
        let directURL: URL?
        if let url = song.url {
            directURL = try? await LXTransport.live.checkedURL(url)
        } else if song.source == "wy", song.songID.allSatisfy(\.isNumber), !song.songID.isEmpty {
            directURL = URL(string: "https://music.163.com/song/media/outer/url?id=\(song.songID).mp3")
        } else {
            directURL = nil
        }
        if let directURL, let actual = await verify(directURL), actual != badURL {
            return ResolvedAudio(url: actual, quality: "native", source: song.source, cached: false)
        }
        return nil
    }

    /// Read only a few bytes even when the origin ignores Range. A web error
    /// or a premium redirect must not enter the player or the warm queue.
    static func probe(_ url: URL, redirects: Int = 3) async -> URL? {
        guard url.scheme == "https", url.host != nil, !Task.isCancelled else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        request.httpShouldHandleCookies = false
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration, delegate: LXSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, raw) = try await session.bytes(for: request)
            guard let response = raw as? HTTPURLResponse else { return nil }
            if [301, 302, 303, 307, 308].contains(response.statusCode) {
                guard redirects > 0, let location = response.value(forHTTPHeaderField: "Location"),
                      let candidate = StreamPolicy.secureRedirect(location, from: url),
                      let next = try? await LXTransport.live.checkedURL(candidate.absoluteString) else { return nil }
                session.invalidateAndCancel()
                return await probe(next, redirects: redirects - 1)
            }
            guard [200, 206].contains(response.statusCode),
                  let target = raw.url, target.scheme == "https",
                  let host = target.host, LXTransport.validHost(host) else { return nil }
            var header: [UInt8] = []
            for try await byte in bytes {
                header.append(byte)
                if header.count == 16 { break }
            }
            guard header.count >= 8 else { return nil }
            let start = String(decoding: header.prefix(4), as: UTF8.self)
            let mime = raw.mimeType?.lowercased() ?? ""
            let media = start.hasPrefix("ID3") || start == "fLaC" || start == "RIFF" ||
                start == "FORM" || start == "OggS" || start == "caff" ||
                String(decoding: header[4..<8], as: UTF8.self) == "ftyp" ||
                (header[0] == 0xff && header[1] & 0xe0 == 0xe0) || start == "#EXT"
            guard media, !mime.contains("html"), !mime.contains("json") else { return nil }
            return target
        } catch { return nil }
    }
}
