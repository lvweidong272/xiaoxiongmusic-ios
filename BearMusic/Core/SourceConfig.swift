import Foundation

struct SourceLine: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String
    var enabled: Bool
    let levels: [String]

    static let defaults: [SourceLine] = [
        .init(id: "kw", name: "小窝源", enabled: true, levels: ["standard", "exhigh", "lossless"]),
        .init(id: "kg", name: "小狗源", enabled: true, levels: ["standard", "exhigh", "lossless", "hires"]),
        .init(id: "wy", name: "小云源", enabled: true, levels: ["standard", "exhigh", "lossless", "hires"]),
        .init(id: "tx", name: "小Q源", enabled: true, levels: ["standard", "exhigh", "lossless"]),
        .init(id: "qs", name: "汽水源", enabled: true, levels: ["standard", "exhigh", "lossless", "hires"]),
        .init(id: "bili", name: "哔哩哔哩", enabled: false, levels: ["bili192"]),
        .init(id: "mg", name: "小粉源", enabled: false, levels: ["standard"])
    ]
}

enum SoundQuality: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto, standard, exhigh, lossless, hires
    var id: Self { self }

    var name: String {
        switch self {
        case .auto: return "自动"
        case .standard: return "标准"
        case .exhigh: return "高品质"
        case .lossless: return "无损"
        case .hires: return "Hi-Res"
        }
    }

    var lx: String {
        switch self {
        case .auto, .standard: return "128k"
        case .exhigh: return "320k"
        case .lossless: return "flac"
        case .hires: return "flac24bit"
        }
    }

    func levels(constrained: Bool, supported: [String]) -> [Self] {
        let target = self == .auto ? (constrained ? Self.standard : .exhigh) : self
        let all = [Self.hires, .lossless, .exhigh, .standard]
        let desired = all.drop { $0 != target }.filter { supported.contains($0.rawValue) }
        return desired.isEmpty ? [.standard] : Array(desired)
    }
}

struct SourceConfig: Equatable, Codable, Sendable {
    var title = "小熊音乐 · 推荐音源"
    var version = "1.1"
    var lines = SourceLine.defaults
    var subscription: String?
    var audioEndpoint: String?
    var quality = SoundQuality.auto
    var preload = true
    var cacheMB = 512
    var repair = true
    var radioTaste: RadioTaste?
    var lastCheck: Date?
    var active: [SourceLine] { lines.filter(\.enabled) }
    var endpointSources: Set<String> { audioEndpoint == nil ? [] : AudioEndpoint.supported }

    enum Issue: LocalizedError {
        case invalid, empty, tooLarge
        var errorDescription: String? {
            switch self {
            case .invalid: return "无法识别音源，请选择带有 lines 的 JSON 或可信的 LX 脚本。"
            case .empty: return "配置中没有可识别的音乐线路。"
            case .tooLarge: return "音源文件超过 1 MB。"
            }
        }
    }

    static func body(_ text: String) -> (header: String, json: String) {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}"))
        let source = text.trimmingCharacters(in: trim)
        if source.hasPrefix("/*"), let end = source.range(of: "*/") {
            return (String(source[..<end.lowerBound]), String(source[end.upperBound...]).trimmingCharacters(in: trim))
        }
        return ("", source)
    }

    func importing(_ text: String, from url: String?, keepSwitches: Bool) throws -> SourceConfig {
        guard text.utf8.count <= 1_048_576 else { throw Issue.tooLarge }
        let (header, body) = Self.body(text)
        guard let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
              let incoming = json["lines"] as? [[String: Any]] else { throw Issue.invalid }
        var result = self
        var seen = Set<String>()
        result.lines = incoming.compactMap { item -> SourceLine? in
            guard let id = item["id"] as? String,
                  let base = SourceLine.defaults.first(where: { $0.id == id }),
                  seen.insert(id).inserted else { return nil }
            let oldValue = keepSwitches ? lines.first(where: { $0.id == id })?.enabled : nil
            let active = oldValue ?? (base.enabled && (item["enabled"] as? Bool ?? true))
            let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let levels = (item["levels"] as? [String])?.filter { base.levels.contains($0) } ?? []
            return SourceLine(id: id, name: name.isEmpty ? base.name : String(name.prefix(20)),
                              enabled: active, levels: levels.isEmpty ? base.levels : levels)
        }
        guard !result.lines.isEmpty else { throw Issue.empty }
        func field(_ key: String) -> String? {
            for line in header.split(whereSeparator: \.isNewline) {
                let fields = line.trimmingCharacters(in: CharacterSet(charactersIn: "* \t"))
                    .split(maxSplits: 1, whereSeparator: \.isWhitespace)
                if fields.count == 2 && fields[0] == "@" + key { return String(fields[1].prefix(60)) }
            }
            return (json[key] as? String).map { String($0.prefix(60)) }
        }
        result.title = field("name") ?? "自定义音源"
        result.version = field("version") ?? "本地"
        result.lastCheck = Date()
        result.subscription = url
        return result
    }
}

enum SongMatch {
    struct RecordingKey: Hashable {
        let title: String
        let performers: Set<String>
    }

    static func recordingKey(title: String, artist: String) -> RecordingKey? {
        let name = compact(title)
        let performers = artists(artist)
        guard !name.isEmpty, !performers.isEmpty,
              performers.isDisjoint(with: ["未知歌手", "unknown", "unknownartist"]) else { return nil }
        return RecordingKey(title: name, performers: performers)
    }

    static func compatibleDuration(_ a: Double, _ b: Double) -> Bool {
        a > 0 && b > 0 && abs(a - b) <= min(4, min(a, b) * 0.035)
    }

    static func sameRecording(_ a: Track, _ b: Track) -> Bool {
        guard compatibleDuration(a.duration, b.duration),
              let key = recordingKey(title: a.title, artist: a.artist) else { return false }
        return key == recordingKey(title: b.title, artist: b.artist)
    }

    private static func compact(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN"))
            .filter { $0.isLetter || $0.isNumber }
    }

    private static func artists(_ s: String) -> Set<String> {
        let parts = s.components(separatedBy: CharacterSet(charactersIn: "/、,，＆&;；"))
        return Set(parts.map(compact).filter { !$0.isEmpty })
    }
}
