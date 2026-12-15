import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The public catalog may offer a full stream, only a preview, or no music
/// rights for this listener. A search hit alone says nothing about playability.
enum CloudAudio: Equatable, Sendable {
    case available(URL, SoundQuality)
    case restricted
    case unknown

    static func request(_ ids: [String], standard: Bool) -> URLRequest? {
        guard !ids.isEmpty, ids.count <= 50, ids.allSatisfy(validID),
              var parts = URLComponents(string: "https://music.163.com/api/song/enhance/player/url") else { return nil }
        parts.queryItems = [URLQueryItem(name: "ids", value: "[" + ids.joined(separator: ",") + "]"),
                            URLQueryItem(name: "br", value: standard ? "128000" : "320000")]
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("BearMusic/0.3", forHTTPHeaderField: "User-Agent")
        request.httpShouldHandleCookies = false
        return request
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 20 && id.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func decode(_ data: Data, requested ids: Set<String>) -> [String: Self] {
        guard data.count <= 1_048_576,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["code"] as? Int == 200, let rows = json["data"] as? [[String: Any]] else { return [:] }
        var result = [String: Self]()
        for row in rows {
            guard let id = row["id"].map({ String(describing: $0) }), ids.contains(id),
                  let code = row["code"] as? Int else { continue }
            guard code == 200,
                  (row["freeTrialInfo"] ?? NSNull()) is NSNull,
                  (row["trialInfo"] ?? NSNull()) is NSNull,
                  let raw = row["url"] as? String, !raw.isEmpty else {
                result[id] = .restricted
                continue
            }
            guard raw.utf8.count <= 16_384, !raw.contains("\\"),
                  var parts = URLComponents(string: raw), ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
                  parts.user == nil, parts.password == nil, parts.port == nil,
                  let host = parts.host?.lowercased(),
                  host.hasSuffix(".music.126.net") || host.hasSuffix(".music.163.com") else { continue }
            // Older metadata may describe a TLS-capable CDN using a plaintext URL.
            parts.scheme = "https"
            guard let url = parts.url else { continue }
            let bitrate = row["br"] as? Int ?? 0
            let format = (row["type"] as? String)?.lowercased()
            let quality: SoundQuality
            if format == "flac" || format == "alac" { quality = .lossless }
            else if bitrate >= 256_000 { quality = .exhigh }
            else if bitrate > 0 { quality = .standard }
            else { continue }
            result[id] = .available(url, quality)
        }
        return result
    }
}

/// Short-lived lookup results stay in memory. A single request covers a page
/// of catalog IDs, with no account, script, cookies or personal library data.
actor CloudAudioLookup {
    static let shared = CloudAudioLookup()
    private struct Key: Hashable { let id: String; let standard: Bool }
    private var recent: [Key: (answer: CloudAudio, until: Date)] = [:]
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        let config = configuration.copy() as? URLSessionConfiguration ?? .ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 7
        session = URLSession(configuration: config)
    }

    func get(_ id: String, standard: Bool, refresh: Bool = false) async -> CloudAudio {
        let key = Key(id: id, standard: standard)
        if refresh, case .available = recent[key]?.answer { recent[key] = nil }
        return await batch([id], standard: standard)[id] ?? .unknown
    }

    func batch(_ ids: [String], standard: Bool) async -> [String: CloudAudio] {
        guard !Task.isCancelled else { return [:] }
        var seen: Set<String> = []
        let valid = ids.filter { CloudAudio.validID($0) && seen.insert($0).inserted }
        let selected = Array(valid.prefix(50))
        let now = Date()
        recent = recent.filter { $0.value.until > now }
        let missing = selected.filter { recent[Key(id: $0, standard: standard)] == nil }
        if let request = CloudAudio.request(missing, standard: standard),
           let (data, response) = try? await session.data(for: request),
           !Task.isCancelled, let http = response as? HTTPURLResponse, http.statusCode == 200,
           http.url?.scheme == "https", http.url?.host == "music.163.com" {
            let results = CloudAudio.decode(data, requested: Set(missing))
            if recent.count + results.count > 240 { recent.removeAll() }
            for (id, answer) in results {
                recent[Key(id: id, standard: standard)] = (answer, now.addingTimeInterval(90))
            }
        }
        var result: [String: CloudAudio] = [:]
        for id in selected { result[id] = recent[Key(id: id, standard: standard)]?.answer }
        return result
    }
}
