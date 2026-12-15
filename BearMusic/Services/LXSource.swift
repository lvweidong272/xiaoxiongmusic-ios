import Combine
import Foundation

enum LXError: LocalizedError {
    case invalidScript, incompatible, unavailable, quality, timeout, failed, blocked, dns, network, unavailableLyrics, busy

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

    var errorDescription: String? {
        switch self {
        case .invalidScript: return "请选择带 @name 头部的 LX 脚本，大小不超过 1 MB。"
        case .incompatible: return "音源未正确初始化，或未声明兼容的歌曲平台和音质。"
        case .unavailable: return "当前音源不支持这首歌的平台。"
        case .quality: return "当前音源不支持所选音质。"
        case .timeout: return "音源响应超时，请稍后重试。"
        case .network: return "音源连接失败，请检查网络或稍后重试。"
        case .failed: return "音源运行失败，请检查脚本兼容性或网络连接。"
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
        let head = script.prefix(8_192).drop(while: { $0 == "\u{feff}" || $0.isWhitespace })
        guard head.hasPrefix("/*"), let end = head.range(of: "*/") else { throw LXError.invalidScript }
        var fields = [String: String]()
        let padding = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "*"))
        for line in head[..<end.lowerBound].dropFirst(2).split(whereSeparator: \.isNewline) {
            let parts = line.trimmingCharacters(in: padding).split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2, parts[0].hasPrefix("@") else { continue }
            let key = String(parts[0].dropFirst())
            guard ["name", "version", "author", "description", "homepage"].contains(key) else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { fields[key] = String(value.prefix(key == "name" ? 64 : 512)) }
        }
        guard fields["name"] != nil else { throw LXError.invalidScript }
        self.script = script
        metadata = fields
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

@MainActor
final class LXSource: ObservableObject {
    @Published private(set) var name: String?
    @Published private(set) var sources: [String: [String]] = [:]

    private let file: URL
    private let timeout: Duration
    private let transport: LXTransport
    private var definition: LXDefinition?
    private var session = LXWebSession()
    private var pendingInstall: LXInvocation?
    private var active: [UUID: LXInvocation] = [:]

    convenience init() {
        self.init(directory: URL.applicationSupportDirectory.appending(path: "BearMusic/LX"))
    }

    init(directory: URL, timeout: Duration = .seconds(15), transport: LXTransport = .live) {
        self.file = directory.appending(path: "source.json")
        self.timeout = timeout
        self.transport = transport
        // Restore the validated manifest only. Reopening the app never executes an installed script.
        if let data = try? Data(contentsOf: file), data.count <= 7 * 1_048_576,
           let stored = try? JSONDecoder().decode(LXDefinition.self, from: data),
           !stored.sources.isEmpty, stored.sources == LXDefinition.supported(stored.sources),
           stored.metadata["name"] != nil, stored.script.utf8.count <= 1_048_576 {
            definition = stored
            name = stored.metadata["name"]
            sources = stored.sources
        }
    }

    func install(_ script: String) async throws {
        try Task.checkCancellation()
        var candidate = try LXDefinition(script: script)
        pendingInstall?.cancel()
        let candidateSession = LXWebSession()
        let job = LXInvocation(timeout: timeout, transport: transport, session: candidateSession)
        pendingInstall = job
        defer { if pendingInstall === job { pendingInstall = nil } }
        let result = try await job.run(candidate, request: nil)
        try Task.checkCancellation()
        guard pendingInstall === job else { throw CancellationError() }
        guard case .ready(let declared) = result, !declared.isEmpty else { throw LXError.incompatible }
        candidate.sources = declared

        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        try JSONEncoder().encode(candidate).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        cancelActive()
        session = candidateSession
        definition = candidate
        name = candidate.metadata["name"]
        sources = declared
    }

    func remove() {
        pendingInstall?.cancel()
        pendingInstall = nil
        cancelActive()
        session = LXWebSession()
        try? FileManager.default.removeItem(at: file)
        definition = nil
        name = nil
        sources = [:]
    }

    func resolve(_ track: Track, quality: String) async throws -> URL {
        guard case .audio(let url) = try await perform(track, quality: quality) else { throw LXError.failed }
        return url
    }

    func lyrics(_ track: Track) async throws -> String {
        guard case .lyrics(let text) = try await perform(track, quality: nil) else { throw LXError.unavailableLyrics }
        return text
    }

    private func perform(_ track: Track, quality: String?) async throws -> LXOutput {
        guard let definition else { throw LXError.unavailable }
        let request = try definition.request(for: track, quality: quality)
        guard active.count < 4 else { throw LXError.busy }
        let id = UUID()
        let job = LXInvocation(timeout: timeout, transport: transport, session: session)
        active[id] = job
        defer { active[id] = nil }
        let result = try await job.run(definition, request: request)
        try Task.checkCancellation()
        guard active[id] != nil else { throw CancellationError() }
        return result
    }

    private func cancelActive() {
        for job in active.values { job.cancel() }
        active.removeAll()
    }
}
