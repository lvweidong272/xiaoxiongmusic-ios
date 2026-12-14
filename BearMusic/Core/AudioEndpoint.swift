import Foundation

/// Opt-in transport contract. Catalog subscriptions cannot enable this endpoint.
/// The service operator must support the client and grant the listener access.
enum AudioEndpoint {
    static let supported: Set<String> = ["kw", "kg", "wy", "tx", "qs"]
    struct Request: Codable, Equatable, Sendable {
        let source: String
        let rid: String
        let level: String
    }
    struct Audio: Equatable, Sendable {
        let url: URL
        let quality: String
    }

    enum Failure: LocalizedError, Equatable {
        case address, denied, restricted, unsupported, invalid, version
        var errorDescription: String? {
            switch self {
            case .address: return "请填写可信的 HTTPS 取音接口完整地址，不要包含账号、查询参数或密钥。"
            case .denied: return "取音服务没有授权这个客户端。请更换获授权的接口或音源。"
            case .restricted: return "该服务没有返回可播放的录音。"
            case .unsupported: return "这个接口不提供所选品质。"
            case .invalid: return "取音服务返回了无法识别的数据。"
            case .version: return "返回的录音时长不匹配，已停止加载。"
            }
        }
    }

    static func endpoint(_ string: String) throws -> URL {
        let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 2_048, !text.contains("\\"),
              let url = URL(string: text), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil, url.query == nil,
              url.fragment == nil, !url.path.isEmpty, url.path != "/" else { throw Failure.address }
        return url
    }

    static func body(_ song: OnlineSong, quality: SoundQuality) throws -> String {
        guard supported.contains(song.source), quality != .auto, !song.songID.isEmpty,
              song.songID.utf8.count <= 256 else { throw Failure.invalid }
        let message = Request(source: song.source, rid: song.songID, level: quality.rawValue)
        return String(decoding: try JSONEncoder().encode(message), as: UTF8.self)
    }

    static func decode(status: Int, body: String, duration: Double) throws -> Audio {
        if [401, 403, 426].contains(status) { throw Failure.denied }
        guard body.utf8.count <= 1_048_576,
              let result = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else {
            throw Failure.invalid
        }
        let code = result["code"].map { String(describing: $0) } ?? ""
        switch code {
        case "APP_UPGRADE_REQUIRED", "UNAUTHORIZED", "ACCESS_DENIED", "FORBIDDEN", "401", "403":
            throw Failure.denied
        case "QUALITY_UNAVAILABLE", "UNSUPPORTED_QUALITY": throw Failure.unsupported
        case "0": break
        default: throw Failure.restricted
        }
        guard (200...299).contains(status), let data = result["data"] as? [String: Any],
              let raw = data["url"] as? String, raw.utf8.count <= 16_384, !raw.contains("\\"),
              let url = URL(string: raw), url.scheme?.lowercased() == "https", url.user == nil,
              url.password == nil, url.host?.isEmpty == false else { throw Failure.invalid }
        if let seconds = data["duration"].flatMap({ Double(String(describing: $0)) }),
           seconds > 0, duration > 0 {
            let observed = seconds > duration * 50 ? seconds / 1_000 : seconds
            guard observed.isFinite, abs(observed - duration) <= max(4, min(10, duration * 0.04)) else {
                throw Failure.version
            }
        }
        let reported = (data["level"] as? String).flatMap(SoundQuality.init(rawValue:))
        return Audio(url: url, quality: reported == .auto ? "native" : reported?.rawValue ?? "native")
    }
}
