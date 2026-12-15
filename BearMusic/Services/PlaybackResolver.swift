import Foundation
import Network
import Combine

struct ResolvedAudio: Sendable {
    let url: URL
    let quality: String
    let source: String
    let cached: Bool
    var cloudID: String? = nil
    var downloaded = false
    // Only an unredirected offer from the built-in cloud catalog is eligible
    // for system-managed redirects. Never infer provenance from a script URL.
    var directCloudOffer = false
    func badge(preference: SoundQuality) -> String {
        if downloaded { return label.replacingOccurrences(of: " ", with: "") }
        guard let actual = SoundQuality(rawValue: quality), actual != .auto else { return preference.name }
        return actual.name
    }

    var label: String {
        let name = SoundQuality(rawValue: quality)?.name ?? "源端音质"
        if downloaded { return "本地 · \(name)" }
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
        case noSource, access, offline, invalid, unavailable, restricted

        var errorDescription: String? {
            switch self {
            case .noSource: return "没有启用能播放这首歌的线路。请在音源设置里开启线路。"
            case .access: return "目录有这首歌，但可用线路没找到相同录音。请换一个已验证的版本。"
            case .offline: return "当前离线。可播放已下载、已缓存或导入的歌曲。"
            case .invalid: return "返回的地址不是可播放的 HTTPS 音频。"
            case .unavailable: return "音频连接失败，稍后可重试。"
            case .restricted: return "音源没有提供这个版本的完整播放权限，试试其他版本。"
            }
        }
    }

    typealias CloudLookup = @Sendable (String, Bool) async -> CloudAudio

    static func find(_ track: Track, config: SourceConfig, lx: LXSource,
                     constrained: Bool, offline: Bool, ignoring badURL: URL? = nil,
                     pool: [Track] = [], limitLookup: Bool = false,
                     failures: PlaybackRecovery = PlaybackRecovery(), downloaded: ResolvedAudio? = nil,
                     downloadQuality: SoundQuality? = nil, playing: ResolvedAudio? = nil,
                     forceRefresh: Bool = false,
                     endpointTransport: LXTransport = .live,
                     cloud: CloudLookup? = nil,
                     verify: Verify? = nil) async throws -> ResolvedAudio {
        guard let original = track.online else { throw Failure.invalid }
        try Task.checkCancellation()
        var rejected = failures.failedURLs
        if let badURL { rejected.insert(badURL) }
        if let audio = downloaded, audio.url.isFileURL, !rejected.contains(audio.url),
           FileManager.default.fileExists(atPath: audio.url.path) { return audio }
        var config = config
        if let downloadQuality { config.quality = downloadQuality }
        let active = config.active
        let supported = active.first { $0.id == original.source }
        let levels = config.quality.levels(constrained: constrained, supported: supported?.levels ?? [])
        if let downloadQuality {
            // Do not let an existing lower-quality audition override a new download request.
            let tiers = SoundQuality.allCases.filter { $0 != .auto }.map(\.rawValue)
            let offlineLevels = downloadQuality.levels(constrained: false, supported: tiers).map(\.rawValue)
            let candidates = offline ? offlineLevels + ["native"] : [downloadQuality.rawValue]
            for level in candidates {
                if let file = await AudioCache.shared.cached(track.id, level: level), !rejected.contains(file) {
                    return ResolvedAudio(url: file, quality: level, source: original.source, cached: true)
                }
            }
            if !forceRefresh, let audio = playing, !offline, !audio.cached, audio.quality == downloadQuality.rawValue,
               StreamPolicy.accepts(audio.url), !rejected.contains(audio.url) { return audio }
        } else if config.cacheMB > 0 || offline {
            let available = offline ? [levels[0].rawValue, "hires", "lossless", "exhigh", "standard", "native"] :
                [levels[0].rawValue] + (config.quality == .auto ? ["standard", "native"] : [])
            for level in available {
                if let file = await AudioCache.shared.cached(track.id, level: level), !rejected.contains(file) {
                    return ResolvedAudio(url: file, quality: level, source: original.source, cached: true)
                }
            }
        }
        guard !offline else { throw Failure.offline }
        guard !active.isEmpty else { throw Failure.noSource }
        let lookup: CloudLookup = cloud ?? { id, standard in
            await CloudAudioLookup.shared.get(id, standard: standard, refresh: forceRefresh)
        }
        // Keep trying other sources, but preserve the actual address or network
        // error if every route fails. A DNS failure is not a catalog mismatch.
        var networkIssue: LXError?
        func report(_ error: Error) {
            if let issue = LXError.networkFailure(error) { networkIssue = networkIssue?.retaining(issue) ?? issue }
            else if case LXError.blocked = error, networkIssue == nil { networkIssue = .blocked }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(limitLookup ? 9 : 22))
        let verifyAudio: Verify = verify ?? { await probe($0, deadline: deadline, report: report) }
        let usable: Verify = { url in
            guard !Task.isCancelled, !rejected.contains(url), let target = await verifyAudio(url),
                  !rejected.contains(target) else { return nil }
            return target
        }
        func remembered(_ key: String) -> ResolvedAudio? {
            guard !forceRefresh, let item = checked[key], item.expiry > Date(), !item.audio.cached,
                  !rejected.contains(item.audio.url), StreamPolicy.accepts(item.audio.url),
                  downloadQuality.map({ item.audio.quality == $0.rawValue }) ?? (item.limited == constrained),
                  !failures.failedSources.contains(item.audio.source),
                  active.contains(where: { $0.id == item.audio.source }) else { return nil }
            return item.audio
        }
        if let item = remembered(original.key) { return item }

        // Only contact enabled providers that can actually resolve this recording.
        // A stream failure moves that provider behind the remaining providers.
        var routes = active.filter {
            $0.id == "wy" || lx.sources[$0.id] != nil || config.endpointSources.contains($0.id) ||
            ($0.id == original.source && original.url != nil)
        }
        func priority(_ line: SourceLine) -> Int {
            let failed = failures.failedSources.contains(line.id) ? 100 : 0
            if line.id == original.source { return failed }
            if pool.contains(where: { $0.online?.source == line.id && SongMatch.sameRecording(track, $0) }) {
                return failed + 1
            }
            return failed + (line.id == "wy" ? 2 : 3)
        }
        routes.sort { priority($0) < priority($1) }
        var gatewayError: AudioEndpoint.Failure?
        var restricted = false
        var throttled = false
        var tried = Set<String>()
        for line in routes {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { break }
            var matches = [Track]()
            if line.id == original.source { matches.append(track) }
            if line.id == "wy", original.source != "wy", let id = track.alternateCloudID,
               CloudAudio.validID(id) {
                var prior = track
                prior.online = OnlineSong(source: "wy", songID: id)
                matches.append(prior)
            }
            let known = pool.filter {
                $0.online?.source == line.id && $0.online?.key != original.key && SongMatch.sameRecording(track, $0)
            }
            matches.append(contentsOf: known.prefix(2))
            if matches.isEmpty {
                if limitLookup && pool.contains(where: { $0.online?.source == line.id }) { continue }
                for query in SongMatch.queries(for: track).prefix(limitLookup ? 1 : 2) {
                    guard ContinuousClock.now < deadline else { break }
                    do {
                        let result = try await CatalogSearch.search(query, source: line.id)
                        matches = Array(result.lazy.filter { SongMatch.sameRecording(track, $0) }.prefix(2))
                        if !matches.isEmpty { break }
                    } catch CatalogSearch.Failure.rateLimited {
                        throttled = true
                        break
                    } catch {
                        try Task.checkCancellation()
                        report(error)
                        break
                    }
                }
            }
            let options = config.quality.levels(constrained: constrained, supported: line.levels)
            for candidate in matches {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline, let song = candidate.online, tried.insert(song.key).inserted else { continue }
                if let item = remembered(song.key) { return item }
                if let endpoint = config.audioEndpoint, config.endpointSources.contains(line.id), gatewayError != .denied {
                    do {
                        return try await resolveEndpoint(endpoint, song: song, duration: candidate.duration,
                            levels: options, transport: endpointTransport, verify: usable)
                    } catch let error as AudioEndpoint.Failure {
                        gatewayError = error
                    } catch {
                        try Task.checkCancellation()
                        report(error)
                        gatewayError = .restricted
                    }
                }
                do {
                    // LX advertises its own tiers independently of the public catalog.
                    let declared = lx.sources[line.id] ?? []
                    let scriptLevels = SoundQuality.allCases.filter { $0 != .auto && declared.contains($0.lx) }
                    let supported = line.levels + scriptLevels.map(\.rawValue)
                    let directLevels = config.quality.levels(constrained: constrained, supported: supported)
                    if let result = try await direct(candidate, levels: directLevels, lx: lx, skipStatic: forceRefresh,
                                                     deadline: deadline, cloud: lookup, verify: usable, report: report) { return result }
                } catch Failure.restricted { restricted = true }
            }
        }
        try Task.checkCancellation()
        if let networkIssue { throw networkIssue }
        if let gatewayError { throw gatewayError }
        if restricted { throw Failure.restricted }
        if throttled { throw CatalogSearch.Failure.rateLimited }
        if supported == nil && routes.isEmpty { throw Failure.noSource }
        throw Failure.access
    }

    private static func resolveEndpoint(_ address: String, song: OnlineSong, duration: Double,
                                        levels: [SoundQuality], transport: LXTransport,
                                        verify: Verify) async throws -> ResolvedAudio {
        let endpoint = try AudioEndpoint.endpoint(address)
        for quality in levels {
            try Task.checkCancellation()
            let input = LXRequest(url: endpoint.absoluteString, method: "POST",
                                  headers: ["Content-Type": "application/json", "Accept": "application/json"],
                                  body: try AudioEndpoint.body(song, quality: quality), timeout: 6_000)
            let response = try await transport.perform(input)
            do {
                let media = try AudioEndpoint.decode(status: response.statusCode, body: response.body, duration: duration)
                let url = try await transport.checkedURL(media.url.absoluteString)
                if let checked = await verify(url) {
                    return ResolvedAudio(url: checked, quality: media.quality, source: song.source, cached: false)
                }
            } catch AudioEndpoint.Failure.unsupported { continue }
        }
        throw AudioEndpoint.Failure.restricted
    }

    private static func direct(_ track: Track, levels: [SoundQuality], lx: LXSource, skipStatic: Bool,
                               deadline: ContinuousClock.Instant, cloud: CloudLookup, verify: Verify, report: (Error) -> Void) async throws -> ResolvedAudio? {
        guard let song = track.online else { return nil }
        if lx.sources[song.source] != nil {
            do {
                let hit = try await lx.resolveVerified(track, qualities: levels.map(\.lx), deadline: deadline, verify: verify)
                if let quality = levels.first(where: { $0.lx == hit.quality }) {
                    return ResolvedAudio(url: hit.url, quality: quality.rawValue, source: song.source, cached: false)
                }
            } catch { try Task.checkCancellation(); report(error) }
        }
        try Task.checkCancellation()
        guard .now < deadline else { report(LXError.timeout); return nil }
        if !skipStatic, let raw = song.url {
            do {
                let url = try await LXTransport.live.checkedURL(raw)
                if let actual = await verify(url) {
                    return ResolvedAudio(url: actual, quality: "native", source: song.source, cached: false)
                }
            } catch { try Task.checkCancellation(); report(error) }
        }
        guard .now < deadline else { report(LXError.timeout); return nil }
        guard song.source == "wy", CloudAudio.validID(song.songID) else { return nil }
        let standard = !levels.contains(.exhigh)
        let result = await cloud(song.songID, standard)
        switch result {
        case .restricted: throw Failure.restricted
        case .available(let url, let quality):
            if let actual = await verify(url) {
                return ResolvedAudio(url: actual, quality: quality.rawValue, source: song.source,
                                     cached: false, cloudID: song.songID, directCloudOffer: actual == url)
            }
            if !standard && quality != .standard, !Task.isCancelled,
               case let .available(backup, lower) = await cloud(song.songID, true),
               backup != url, let actual = await verify(backup) {
                return ResolvedAudio(url: actual, quality: lower.rawValue, source: song.source,
                                     cached: false, cloudID: song.songID, directCloudOffer: actual == backup)
            }
        case .unknown:
            // The legacy public link is only a fallback for a missing API response.
            // Never follow a refusal or preview-only response with another URL request.
            if let url = URL(string: "https://music.163.com/song/media/outer/url?id=\(song.songID).mp3"),
               let actual = await verify(url) {
                return ResolvedAudio(url: actual, quality: "native", source: song.source, cached: false)
            }
        }
        return nil
    }

    /// Read only a few bytes even when the origin ignores Range. A web error
    /// or a premium redirect must not enter the player or the warm queue.
    static func probe(_ url: URL, redirects: Int = 3, deadline: ContinuousClock.Instant? = nil,
                      status: (Int) -> Void = { _ in },
                      report: (Error) -> Void = { _ in }) async -> URL? {
        guard StreamPolicy.accepts(url), !Task.isCancelled else { return nil }
        var remaining: TimeInterval = 10
        if let deadline {
            let budget = ContinuousClock.now.duration(to: deadline)
            guard budget > .zero else { report(LXError.timeout); return nil }
            remaining = min(remaining, Double(budget.components.seconds) + Double(budget.components.attoseconds) / 1e18)
        }
        var request = URLRequest(url: url, timeoutInterval: min(8, remaining))
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        request.httpShouldHandleCookies = false
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = remaining
        let session = URLSession(configuration: configuration, delegate: LXSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, raw) = try await session.bytes(for: request)
            guard let response = raw as? HTTPURLResponse else { return nil }
            if [301, 302, 303, 307, 308].contains(response.statusCode) {
                guard redirects > 0 else { throw LXError.blocked }
                let next = try await LXTransport.live.checkedRedirect(response)
                session.invalidateAndCancel()
                return await probe(next, redirects: redirects - 1, deadline: deadline, status: status, report: report)
            }
            if response.statusCode >= 400 { status(response.statusCode) }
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
        } catch {
            report(error)
            return nil
        }
    }
}
