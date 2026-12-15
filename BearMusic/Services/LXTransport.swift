import Darwin
import Foundation

struct LXRequest: Decodable, Sendable {
    let url: String
    let method: String
    let headers: [String: String]
    let body: String?
    let timeout: Int
}

struct LXResponse: Sendable {
    let statusCode: Int
    var headers: [String: String]
    let body: String
    var statusMessage: String { HTTPURLResponse.localizedString(forStatusCode: statusCode) }
}

struct LXTransport: Sendable {
    var isPublicHost: @Sendable (String) async throws -> Bool
    var send: @Sendable (URLRequest) async throws -> LXResponse

    static let live = LXTransport(
        isPublicHost: { try await LXTransport.resolveHost($0, lookup: { await publicDNS($0) }) },
        send: { try await LXTransport.fetch($0) }
    )

    static func parsedURL(_ value: String) throws -> URL {
        guard value.utf8.count <= 16_384, !value.contains("\\"),
              let url = URL(string: value, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              (1...65_535).contains(url.port ?? 443),
              let host = url.host?.lowercased(), Self.validHost(host) else { throw LXError.blocked }
        return url
    }

    func checkedURL(_ value: String) async throws -> URL {
        let url = try Self.parsedURL(value)
        guard let host = url.host?.lowercased(), try await isPublicHost(host) else { throw LXError.blocked }
        try Task.checkCancellation()
        return url
    }

    func checkedRedirect(_ response: HTTPURLResponse) async throws -> URL {
        guard [301, 302, 303, 307, 308].contains(response.statusCode), let origin = response.url,
              let location = response.value(forHTTPHeaderField: "Location"),
              let target = StreamPolicy.secureRedirect(location, from: origin) else { throw LXError.blocked }
        return try await checkedURL(target.absoluteString)
    }

    private static func allowsWorkerHeader(_ key: String) -> Bool {
        // Some upstream servers normalize underscores to hyphens.
        let name = key.replacingOccurrences(of: "_", with: "-")
        let reserved = ["host", "content-length", "connection", "keep-alive", "transfer-encoding",
                        "te", "trailer", "upgrade", "via", "forwarded", "expect", "x-forwarded",
                        "x-real-ip", "x-http-method-override", "x-http-method", "x-method-override"]
        return !reserved.contains(name) && !name.hasPrefix("x-forwarded-") &&
            !name.hasPrefix("proxy-") && !name.hasPrefix("sec-")
    }

    func perform(_ input: LXRequest, fromWorker: Bool = false) async throws -> LXResponse {
        guard ["GET", "POST", "HEAD"].contains(input.method),
              input.headers.count <= 20, (input.body?.utf8.count ?? 0) <= 262_144 else {
            throw LXError.blocked
        }
        var address = input.url
        // Only worker API calls can upgrade a legacy explicit HTTP URL. Subscriptions,
        // generated audio addresses and every redirect still require HTTPS at entry.
        if fromWorker && address.lowercased().hasPrefix("http://") {
            guard !address.contains("\\"), var parts = URLComponents(string: address),
                  parts.port == nil || parts.port == 80, parts.user == nil, parts.password == nil,
                  let host = parts.host, Self.validHost(host.lowercased()) else { throw LXError.blocked }
            parts.scheme = "https"
            parts.port = nil
            guard let upgraded = parts.string else { throw LXError.blocked }
            address = upgraded
        }
        var url = try await checkedURL(address)
        let allowed = ["accept", "accept-language", "content-type", "user-agent", "x-requested-with", "referer", "origin"]
        var seen = Set<String>()
        let deadline = TimeInterval(min(12_000, max(250, input.timeout))) / 1_000
        for hop in 0...3 {
            try Task.checkCancellation()
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: deadline)
            request.httpShouldHandleCookies = false
            if hop == 0 {
                request.httpMethod = input.method
                if input.method == "POST" { request.httpBody = input.body?.data(using: .utf8) }
                for (field, value) in input.headers {
                    let key = field.lowercased()
                    guard (1...96).contains(field.utf8.count),
                          field.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
                          seen.insert(key).inserted,
                          allowed.contains(key) || (fromWorker && Self.allowsWorkerHeader(key)),
                          value.utf8.count <= 2_048,
                          value.rangeOfCharacter(from: .controlCharacters) == nil else { throw LXError.blocked }
                    request.setValue(value, forHTTPHeaderField: field)
                }
            }
            var response = try await send(request)
            response.headers = response.headers.reduce(into: [:]) { $0[$1.key.lowercased()] = $1.value }
            guard [301, 302, 303, 307, 308].contains(response.statusCode) else {
                response.headers = response.headers.filter {
                    ["content-type", "content-length", "date", "cache-control"].contains($0.key)
                }
                return response
            }
            // Never forward script headers, cookies or a POST body to a redirect target.
            guard hop < 3, input.method == "GET", let location = response.headers["location"],
                  let target = URL(string: location, relativeTo: url)?.absoluteURL else { throw LXError.blocked }
            url = try await checkedURL(target.absoluteString)
        }
        throw LXError.blocked
    }

    static func validHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2, let last = labels.last,
              last.count >= 2, last.first?.isLetter == true,
              !["localhost", "local", "internal", "lan", "home", "arpa", "onion"].contains(last) else { return false }
        return labels.allSatisfy { part in
            (1...63).contains(part.utf8.count) && part.first != "-" && part.last != "-" &&
                part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    // A transient lookup failure is distinct from a successful lookup of a private address.
    static func resolveHost(_ host: String, lookup: @Sendable (String) async -> Bool?) async throws -> Bool {
        if let allowed = await lookup(host) { return allowed }
        try await Task.sleep(for: .milliseconds(180))
        guard let allowed = await lookup(host) else { throw LXError.dns }
        return allowed
    }

    // Proxy Fake-IP answers are only valid after checking the original DNS name.
    // Keep the name in the URL for HTTPS trust evaluation. Never accept IP literals.
    static func acceptsDNSAnswer(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 16, bytes.starts(with: [0, 100, 255, 155, 0, 0, 0, 0, 0, 0, 0, 0]) {
            return acceptsDNSAnswer(Array(bytes.suffix(4)))
        }
        if bytes.count == 4, bytes[0] == 198, (18...19).contains(bytes[1]) { return true }
        return publicAddress(bytes)
    }

    // A DNS answer containing even one local address is unsuitable, regardless of address order.
    private static func publicDNS(_ host: String) async -> Bool? {
        await withCheckedContinuation { completion in
            DispatchQueue.global(qos: .userInitiated).async {
                var list: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, nil, nil, &list) == 0, let first = list else {
                    completion.resume(returning: nil)
                    return
                }
                defer { freeaddrinfo(first) }
                var item = list
                while let node = item {
                    defer { item = node.pointee.ai_next }
                    guard let address = node.pointee.ai_addr else {
                        completion.resume(returning: false)
                        return
                    }
                    let bytes: [UInt8]
                    switch node.pointee.ai_family {
                    case AF_INET:
                        let ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                        bytes = withUnsafeBytes(of: ip) { Array($0) }
                    case AF_INET6:
                        let ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
                        bytes = withUnsafeBytes(of: ip) { Array($0) }
                    default: bytes = []
                    }
                    guard acceptsDNSAnswer(bytes) else {
                        completion.resume(returning: false)
                        return
                    }
                }
                completion.resume(returning: true)
            }
        }
    }

    static func publicAddress(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 16 {
            // The well-known DNS64 prefix may wrap either a public or a private IPv4 address.
            if bytes.starts(with: [0, 100, 255, 155, 0, 0, 0, 0, 0, 0, 0, 0]) {
                return publicAddress(Array(bytes.suffix(4)))
            }
            return bytes[0] & 0xe0 == 0x20 && !bytes.starts(with: [0x20, 0x02]) &&
                !bytes.starts(with: [0x20, 0x01, 0x0d, 0xb8]) && !bytes.starts(with: [0x20, 0x01, 0])
        }
        guard bytes.count == 4 else { return false }
        switch (bytes[0], bytes[1], bytes[2]) {
        case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _), (169, 254, _),
             (172, 16...31, _), (192, 0, 0), (192, 0, 2), (192, 88, 99), (192, 168, _),
             (198, 18...19, _), (198, 51, 100), (203, 0, 113), (224..., _, _): return false
        default: return true
        }
    }

    private static func fetch(_ request: URLRequest) async throws -> LXResponse {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 12
        let session = URLSession(configuration: configuration, delegate: LXSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            let (bytes, response) = try await session.bytes(for: request)
            let limit = 1_048_576
            guard let http = response as? HTTPURLResponse, response.expectedContentLength <= limit else { throw LXError.failed }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw LXError.failed }
                data.append(byte)
            }
            var headers: [String: String] = [:]
            for key in ["content-type", "content-length", "date", "cache-control", "location"] {
                headers[key] = http.value(forHTTPHeaderField: key)
            }
            return LXResponse(statusCode: http.statusCode, headers: headers, body: String(decoding: data, as: UTF8.self))
        } onCancel: {
            session.invalidateAndCancel()
        }
    }
}

final class LXSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                          ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }
}
