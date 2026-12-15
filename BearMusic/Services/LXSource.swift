import CryptoKit
import Combine
import Foundation

enum LXError: LocalizedError {
    case invalidList, tooMany
    case invalidScript, incompatible, unavailable, quality, timeout, failed, blocked, dns, network, unavailableLyrics, noAudio, busy

    static func networkFailure(_ error: Error) -> LXError? {
        switch error {
        case LXError.dns, URLError.cannotFindHost, URLError.dnsLookupFailed: return .dns
        case LXError.timeout, URLError.timedOut: return .timeout
        case LXError.network: return .network
        case URLError.cancelled: return nil
        case is URLError: return .network
        default: return nil
        }
    }

    // An empty answer from a later script cannot rule out a usable recording
    // on an earlier route that we could not reach. Keep the first tie.
    private var priority: Int {
        switch self {
        case .dns, .timeout, .network: return 4
        case .blocked, .busy: return 3
        case .unavailableLyrics: return 1
        case .unavailable, .quality: return 0
        default: return 2
        }
    }

    func retaining(_ error: Error) -> LXError {
        let next = Self.networkFailure(error) ?? (error as? LXError) ?? .failed
        return next.priority > priority ? next : self
    }

    var errorDescription: String? {
        switch self {
        case .invalidList: return "请检查脚本清单。仅支持公开 HTTPS 脚本链接。"
        case .tooMany: return "最多保留 16 个脚本，请先移除不再使用的脚本。"
        case .invalidScript: return "请选择带 @name 头部的 LX 脚本，大小不超过 1 MB。"
        case .incompatible: return "音源未正确初始化，或未声明兼容的歌曲平台和音质。"
        case .unavailable: return "当前音源不支持这首歌的平台。"
        case .quality: return "当前音源不支持所选音质。"
        case .timeout: return "音源响应超时，请稍后重试。"
        case .network: return "音源连接失败，请检查网络或稍后重试。"
        case .failed: return "音源运行失败，请检查脚本兼容性或网络连接。"
        case .noAudio: return "未返回可播音频。"
        case .dns: return "无法解析音源域名，请检查网络或 DNS 设置后重试。"
        case .blocked: return "仅允许不含身份信息的公网 HTTPS 地址。"
        case .unavailableLyrics: return "该音源未提供歌词。"
        case .busy: return "音源正在处理其他请求，请稍后再试。"
        }
    }
}

struct LXDefinition: Codable {
    let script: String
    let metadata: [String: String]
    var sources: [String: [String]] = [:]

    init(script: String) throws {
        guard script.utf8.count <= 1_048_576 else { throw LXError.invalidScript }
        // Only consume leading comments. Never trust a fake header in executable code or a line comment.
        var head = script.prefix(8_192)
        while !head.isEmpty {
            head = head.drop(while: { $0 == "\u{feff}" || $0.isWhitespace })
            if head.hasPrefix("//") {
                // Swift treats CRLF as one Character. VT, FF and NEL do not end JS comments.
                head = head.drop(while: { !["\n", "\r", "\r\n", "\u{2028}", "\u{2029}"].contains($0) })
                continue
            }
            guard head.hasPrefix("/*") else { break }
            head = head.dropFirst(2)
            guard let end = head.firstRange(of: "*/") else { break }
            let fields = Self.fields(in: head[..<end.lowerBound])
            if fields["name"] != nil {
                self.script = script
                metadata = fields
                return
            }
            head = head[end.upperBound...]
        }
        throw LXError.invalidScript
    }

    private static func fields(in block: Substring) -> [String: String] {
        var fields = [String: String]()
        let padding = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "*"))
        let body = block.first == "!" ? block.dropFirst() : block
        for line in body.split(whereSeparator: \.isNewline) {
            let parts = line.trimmingCharacters(in: padding).split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2, parts[0].hasPrefix("@") else { continue }
            let key = String(parts[0].dropFirst())
            guard ["name", "version", "author", "description", "homepage"].contains(key) else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { fields[key] = String(value.prefix(key == "name" ? 64 : 512)) }
        }
        return fields
    }

    static func supported(_ declarations: [String: [String]]) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for key in ["kw", "kg", "wy", "tx", "mg", "qs", "bili"] {
            guard let declared = declarations[key] else { continue }
            var seen = Set<String>()
            let types = declared.filter {
                ["128k", "320k", "flac", "flac24bit"].contains($0) && seen.insert($0).inserted
            }
            if !types.isEmpty { result[key] = types }
        }
        return result
    }

    func request(for track: Track, quality: String?) throws -> [String: Any] {
        guard let online = track.online, !online.songID.isEmpty, let types = sources[online.source] else {
            throw LXError.unavailable
        }
        if let quality, !types.contains(quality) { throw LXError.quality }
        // Never hand the script the library record, local file, signed playback URL or arbitrary extra fields.
        let id = online.songID
        let extra = online.extra
        let seconds = Int(min(86_400, max(0, track.duration.isFinite ? track.duration : 0)))
        var song: [String: Any] = [
            "source": online.source, "songmid": id, "id": id, "rid": id, "name": track.title,
            "singer": track.artist, "albumName": track.album, "interval": String(format: "%02d:%02d", seconds / 60, seconds % 60),
            "duration": seconds, "types": types.map { ["type": $0] },
            "_types": Dictionary(uniqueKeysWithValues: types.map { ($0, ["type": $0]) })
        ]
        let aliases = [
            "albumID": ["albumId", "albumid"], "mid": ["mid"], "songID": ["songId", "songid"],
            "mediaMID": ["strMediaMid", "mediaMID"], "albumMID": ["albummid", "albumMid"],
            "hash": ["hash"], "audioID": ["audio_id", "audioId"], "mixSongID": ["mixSongId"],
            "copyrightID": ["copyrightId"], "contentID": ["contentId"], "bvid": ["bvid"],
            "aid": ["aid"], "cid": ["cid"], "collectionID": ["collectionId"]
        ]
        for (key, names) in aliases {
            if let value = extra[key] {
                for name in names { song[name] = value }
            }
        }
        if online.source == "qs" {
            song["item_id"] = id
            song["itemId"] = id
            song["track_id"] = extra["trackID"] ?? id
            song["trackId"] = extra["trackID"] ?? id
        }
        if online.source == "kg" { song["hash"] = extra["hash"] ?? id }
        if online.source == "mg" { song["copyrightId"] = extra["copyrightID"] ?? id }
        var info: [String: Any] = ["musicInfo": song]
        info["type"] = quality
        return ["source": online.source, "action": quality == nil ? "lyric" : "musicUrl", "info": info]
    }
}

struct LXScript: Codable, Identifiable {
    let id: UUID
    var definition: LXDefinition
    var enabled: Bool
    let sourceURL: String?
    let sha256: String

    var name: String { definition.metadata["name"] ?? "LX" }
    var version: String { definition.metadata["version"] ?? "未标版本" }

    init(_ definition: LXDefinition, sourceURL: String?, replacing old: LXScript? = nil) {
        self.id = old?.id ?? UUID()
        self.enabled = old?.enabled ?? true
        self.definition = definition
        self.sourceURL = sourceURL
        sha256 = Self.digest(definition.script)
    }

    static func digest(_ script: String) -> String {
        SHA256.hash(data: Data(script.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var valid: Bool {
        let types = definition.sources
        return !types.isEmpty && types == LXDefinition.supported(types) &&
            definition.metadata["name"] != nil && definition.script.utf8.count <= 1_048_576 &&
            sha256 == Self.digest(definition.script)
    }
}

struct LXManifest: Codable {
    static let limit = 16
    var scripts: [LXScript] = []
    var subscription: String?

    var sources: [String: [String]] {
        var union = [String: [String]]()
        for script in scripts where script.enabled {
            for (key, types) in script.definition.sources {
                for type in types where !(union[key]?.contains(type) ?? false) { union[key, default: []].append(type) }
            }
        }
        return union
    }

    // A music.json catalog is never interpreted as a script subscription.
    static func links(_ text: String) throws -> [String]? {
        let data = Data(SourceConfig.body(text).json.utf8)
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let object = json as? [String: Any]
        if object?["lines"] != nil { return nil }
        guard let items = (object?["scripts"] ?? object?["sources"] ?? json) as? [Any] else { return nil }
        var seen = Set<String>(), urls = [String]()
        for item in items {
            let row = item as? [String: Any]
            let address = (item as? String) ?? (row?["url"] as? String) ?? (row?["scriptUrl"] as? String)
            if object?["sources"] != nil, address == nil { continue }
            guard let value = address,
                  let url = try? LXTransport.parsedURL(value),
                  object?["scripts"] != nil || url.pathExtension.lowercased() == "js" else { throw LXError.invalidList }
            if seen.insert(value).inserted { urls.append(value) }
            guard urls.count <= limit else { throw LXError.tooMany }
        }
        guard !urls.isEmpty else { throw LXError.invalidList }
        return urls
    }
}

extension LXManifest {
    // Request a child decoder first so a malformed entry always advances
    // the array cursor. Preserve the order and switches of surviving scripts.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var records = try container.nestedUnkeyedContainer(forKey: .scripts)
        var seen = Set<UUID>()
        while !records.isAtEnd && scripts.count < Self.limit {
            let entry = try records.superDecoder()
            guard let script = try? LXScript(from: entry), script.valid,
                  seen.insert(script.id).inserted else { continue }
            scripts.append(script)
        }
        subscription = try? container.decode(String.self, forKey: .subscription)
    }
}

struct LXReview: Identifiable {
    let script: LXScript
    let previous: LXScript?
    var id: UUID { script.id }
    var changed: Bool { previous?.sha256 != script.sha256 || previous?.version != script.version }
}

@MainActor
final class LXSource: ObservableObject {
    @Published private(set) var manifest = LXManifest()
    var scripts: [LXScript] { manifest.scripts }
    var name: String? { scripts.first(where: \.enabled)?.name }
    var sources: [String: [String]] { manifest.sources }

    private let file: URL
    private let timeout: Duration
    private let transport: LXTransport
    private var sessions: [UUID: LXWebSession] = [:]
    private var pendingInstall: LXInvocation?
    private var active: [UUID: LXInvocation] = [:]
    private var generation = UUID()

    convenience init() {
        self.init(directory: URL.applicationSupportDirectory.appending(path: "BearMusic/LX"))
    }

    init(directory: URL, timeout: Duration = .seconds(15), transport: LXTransport = .live) {
        self.file = directory.appending(path: "source.json")
        self.timeout = timeout
        self.transport = transport
        // Migrate in memory. Persist on the first successful change, without running any code.
        guard let data = try? Data(contentsOf: file), data.count <= LXManifest.limit * 7 * 1_048_576 else { return }
        let decoder = JSONDecoder()
        if let saved = try? decoder.decode(LXManifest.self, from: data) {
            manifest = saved
        } else if let legacy = try? decoder.decode(LXDefinition.self, from: data) {
            let migrated = LXScript(legacy, sourceURL: nil)
            if migrated.valid { manifest.scripts = [migrated] }
        }
    }

    func preview(_ text: String, from link: String?) throws -> LXReview {
        if let link { _ = try LXTransport.parsedURL(link) }
        let definition = try LXDefinition(script: text)
        let previous = scripts.first {
            if let link { return $0.sourceURL == link }
            return $0.sourceURL == nil && $0.name == definition.metadata["name"]
        }
        return LXReview(script: LXScript(definition, sourceURL: link, replacing: previous), previous: previous)
    }

    func fetch(_ link: String) async throws -> String {
        let response = try await transport.perform(LXRequest(url: link, method: "GET", headers: [:], body: nil, timeout: 10_000))
        try Task.checkCancellation()
        guard (200...299).contains(response.statusCode) else { throw LXError.network }
        return response.body
    }

    func reviews(for links: [String]) async throws -> (items: [LXReview], failed: [String]) {
        var items = [LXReview](), failed = [String]()
        for link in links {
            try Task.checkCancellation()
            do {
                let text = try await fetch(link)
                items.append(try preview(text, from: link))
            } catch {
                try Task.checkCancellation()
                failed.append(URL(string: link)?.host ?? "无效地址")
            }
        }
        return (items, failed)
    }

    func install(_ script: String, from link: String? = nil) async throws {
        let item = try preview(script, from: link)
        try await install([item], subscription: nil)
    }

    // The exact bytes shown to the user are validated and committed as a single transaction.
    func install(_ items: [LXReview], subscription: String?) async throws {
        try Task.checkCancellation()
        if let subscription { _ = try LXTransport.parsedURL(subscription) }
        var next = manifest
        if let subscription { next.subscription = subscription }
        guard scripts.count + items.filter({ $0.previous == nil }).count <= LXManifest.limit else { throw LXError.tooMany }
        // A second settings window must not overwrite a newer receipt with a stale review.
        for item in items {
            let existing = scripts.first { $0.id == item.id }
            guard item.previous?.sha256 == existing?.sha256 else { throw LXError.invalidList }
        }
        var nextSessions = sessions
        pendingInstall?.cancel()
        let token = generation
        for item in items where item.changed {
            try Task.checkCancellation()
            var candidate = item.script
            let candidateSession = LXWebSession()
            let job = LXInvocation(timeout: timeout, transport: transport, session: candidateSession)
            pendingInstall = job
            defer { if pendingInstall === job { pendingInstall = nil } }
            let result = try await job.run(candidate.definition, request: nil)
            try Task.checkCancellation()
            guard pendingInstall === job, token == generation else { throw CancellationError() }
            guard case .ready(let declared) = result, !declared.isEmpty else { throw LXError.incompatible }
            candidate.definition.sources = declared
            nextSessions[candidate.id] = candidateSession
            if let index = next.scripts.firstIndex(where: { $0.id == candidate.id }) {
                candidate.enabled = next.scripts[index].enabled
                next.scripts[index] = candidate
            } else {
                next.scripts.append(candidate)
            }
        }
        try Task.checkCancellation()
        try save(next)
        sessions = nextSessions
    }

    func edit(_ id: UUID, enabled: Bool? = nil, move: Int = 0, remove: Bool = false) throws {
        var next = manifest
        guard let index = scripts.firstIndex(where: { $0.id == id }) else { return }
        if remove {
            next.scripts.remove(at: index)
        } else if let enabled {
            next.scripts[index].enabled = enabled
        } else if next.scripts.indices.contains(index + move) {
            next.scripts.swapAt(index, index + move)
        }
        try save(next)
        if remove || enabled == false { sessions[id] = nil }
    }

    func remove() {
        do {
            try save(LXManifest())
            sessions.removeAll()
        } catch { return }
    }

    private func save(_ next: LXManifest) throws {
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        generation = UUID()
        pendingInstall?.cancel()
        pendingInstall = nil
        for job in active.values { job.cancel() }
        active.removeAll()
        manifest = next
    }

    func resolve(_ track: Track, quality: String) async throws -> URL {
        try await resolveVerified(track, qualities: [quality], verify: { $0 }).url
    }

    func resolveVerified(_ track: Track, qualities: [String],
                         deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(22)),
                         verify: @MainActor (URL) async -> URL?,
                         status: (Int) -> Void = { _ in }) async throws -> (url: URL, quality: String, name: String) {
        guard let platform = track.online?.source else { throw LXError.unavailable }
        var failure: LXError = sources[platform] == nil ? .unavailable : .quality
        let token = generation
        for item in scripts where item.enabled {
            guard let types = item.definition.sources[platform] else { continue }
            for quality in qualities where types.contains(quality) {
                try Task.checkCancellation()
                guard .now < deadline else { throw failure.retaining(LXError.timeout) }
                do {
                    let output = try await perform(item, track, quality: quality, deadline: deadline, status: status)
                    guard .now < deadline else { throw LXError.timeout }
                    guard case .audio(let url) = output, let actual = await verify(url) else { throw LXError.noAudio }
                    try Task.checkCancellation()
                    guard .now < deadline else { throw LXError.timeout }
                    guard token == generation else { throw CancellationError() }
                    return (actual, quality, item.name)
                } catch {
                    try Task.checkCancellation()
                    guard token == generation, !(error is CancellationError) else { throw CancellationError() }
                    failure = failure.retaining(error)
                    guard .now < deadline else { throw failure.retaining(LXError.timeout) }
                    if LXError.networkFailure(error) == .timeout { break }
                }
            }
        }
        throw failure
    }

    func lyrics(_ track: Track) async throws -> String {
        guard let platform = track.online?.source else { throw LXError.unavailable }
        var failure = LXError.unavailable
        let deadline = ContinuousClock.now.advanced(by: .seconds(22))
        for item in scripts where item.enabled && item.definition.sources[platform] != nil {
            try Task.checkCancellation()
            guard .now < deadline else { throw failure.retaining(LXError.timeout) }
            do {
                let output = try await perform(item, track, quality: nil, deadline: deadline)
                guard case .lyrics(let text) = output, Lyrics(text).hasSynchronizedText else { throw LXError.unavailableLyrics }
                return text
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                failure = failure.retaining(error)
            }
        }
        throw failure
    }

    // Explicitly exercise this platform only. Bypass cloud matches and the playback cache.
    func diagnose(_ platform: String) async throws -> String {
        guard !scripts.isEmpty else { return "未安装脚本" }
        guard scripts.contains(where: { $0.definition.sources[platform] != nil }) else { return "脚本未声明该平台" }
        guard sources[platform] != nil else { return "支持该平台的脚本未开启" }
        let start = ProcessInfo.processInfo.systemUptime
        var http: Int?
        var network: LXError?
        do {
            guard let sample = try await CatalogSearch.search("晴天", source: platform).first else {
                return "目录未找到测试曲目"
            }
            let hit = try await resolveVerified(sample, qualities: ["320k", "flac", "flac24bit", "128k"], verify: { url in
                await PlaybackResolver.probe(url, status: { http = $0 }, report: { error in
                    network = (network ?? .unavailable).retaining(error)
                })
            }, status: { http = $0 })
            let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            let quality = ["flac": "无损", "flac24bit": "Hi-Res"][hit.quality] ?? hit.quality
            return "可用 · \(quality) · \(hit.name) · \(ms) ms"
        } catch {
            try Task.checkCancellation()
            let reason = (network ?? .unavailable).retaining(error)
            if reason == .timeout { return "请求超时" }
            if reason == .dns { return "域名解析失败" }
            if reason == .blocked { return "被安全规则拦截（非公网 HTTPS 或非法请求头）" }
            if let http {
                switch http {
                case 408, 504: return "请求超时（\(http)）"
                case 429: return "请求限流（429）"
                case 404: return "资源不存在（404）"
                default: return "请求失败（HTTP \(http)）"
                }
            }
            if reason == .network { return "网络连接失败" }
            if error is CatalogSearch.Failure { return error.localizedDescription }
            if reason == .failed, error is LXError { return "脚本运行出错" }
            if reason == .noAudio { return "未返回可播音频" }
            if error is LXError { return reason.localizedDescription }
            return "网络错误，请检查连接"
        }
    }

    private func perform(_ item: LXScript, _ track: Track, quality: String?, deadline: ContinuousClock.Instant,
                         status: (Int) -> Void = { _ in }) async throws -> LXOutput {
        try Task.checkCancellation()
        let request = try item.definition.request(for: track, quality: quality)
        guard active.count < 4 else { throw LXError.busy }
        let id = UUID()
        let session = sessions[item.id] ?? LXWebSession()
        sessions[item.id] = session
        let job = LXInvocation(timeout: timeout, transport: transport, session: session, budgetEnd: deadline)
        active[id] = job
        defer {
            active[id] = nil
            if let code = job.failureStatus { status(code) }
        }
        let result = try await job.run(item.definition, request: request)
        try Task.checkCancellation()
        guard active[id] != nil else { throw CancellationError() }
        return result
    }
}
