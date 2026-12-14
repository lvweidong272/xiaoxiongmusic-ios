import AVFoundation
import Foundation

/// Only complete, independently playable songs enter this cache. The app can
/// recreate it after iOS purges Library/Caches. No source URLs are persisted.
actor AudioCache {
    static let shared = AudioCache()

    private enum Problem: LocalizedError {
        case invalidSource, invalidQuality, invalidResponse, unsupported, tooLarge, disabled

        var errorDescription: String? {
            switch self {
            case .invalidSource: return "只支持 HTTPS 音频直链。"
            case .invalidQuality: return "音质标识无效。"
            case .invalidResponse: return "未能获取完整歌曲。"
            case .unsupported: return "这不是可单独播放的音频文件。"
            case .tooLarge: return "歌曲大小超过缓存限额。"
            case .disabled: return "音频缓存已关闭。"
            }
        }
    }

    private struct Pending {
        let token: UUID
        let worker: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<URL, Error>]
    }

    private static let megabyte = 1_048_576
    private static let formats = ["mp3", "m4a", "flac", "aac", "wav", "aiff", "caf"]
    private let directory: URL
    private let configuration: URLSessionConfiguration
    private var pending = [String: Pending]()
    private var recency = [String: UInt64]()
    private var accessCounter: UInt64 = 0
    private var capacity = 0

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory,
         configuration: URLSessionConfiguration = .ephemeral) {
        self.directory = directory.appendingPathComponent("AudioCache-v1", isDirectory: true)
        let config = configuration.copy() as? URLSessionConfiguration ?? .ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 300
        self.configuration = config
    }

    func cached(_ id: UUID, level: String) -> URL? {
        guard let key = Self.key(id, level) else { return nil }
        for ext in Self.formats {
            let url = directory.appendingPathComponent(key).appendingPathExtension(ext)
            if Self.fileSize(url) > 0 {
                touch(url)
                return url
            }
        }
        return nil
    }

    func fetch(_ url: URL, id: UUID, level: String, limitMB: Int) async throws -> URL {
        try Task.checkCancellation()
        guard Self.accepts(url) else { throw Problem.invalidSource }
        guard let key = Self.key(id, level) else { throw Problem.invalidQuality }
        guard limitMB > 0 else { throw Problem.disabled }
        capacity = min(limitMB, Int.max / Self.megabyte) * Self.megabyte
        let hit = cached(id, level: level)
        try makeRoom(for: 0)
        if let hit, Self.fileSize(hit) > 0 { return hit }

        let waiter = UUID()
        let result: URL = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if pending[key] != nil {
                    pending[key]?.waiters[waiter] = continuation
                    return
                }
                let token = UUID()
                let limit = capacity
                let worker = Task {
                    await download(url, key: key, token: token, limit: limit)
                }
                pending[key] = Pending(token: token, worker: worker, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { await self.cancel(waiter, for: key) }
        }
        try Task.checkCancellation()
        return result
    }

    func sizeMB() -> Double {
        entries().reduce(0.0) { $0 + Double($1.size) } / Double(Self.megabyte)
    }

    func trackIDs() -> Set<UUID> {
        Set(entries().compactMap { entry -> UUID? in
            guard entry.size > 0 else { return nil }
            return UUID(uuidString: String(entry.url.lastPathComponent.prefix(36)))
        })
    }

    func adjustLimit(_ limitMB: Int) throws {
        guard limitMB > 0 else { return }
        capacity = min(limitMB, Int.max / Self.megabyte) * Self.megabyte
        try makeRoom(for: 0)
    }

    func remove(_ id: UUID) {
        let prefix = id.uuidString + "-"
        for key in Array(pending.keys) where key.hasPrefix(prefix) {
            guard let job = pending.removeValue(forKey: key) else { continue }
            job.worker.cancel()
            for waiter in job.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
        for item in entries() where item.url.lastPathComponent.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: item.url)
            recency.removeValue(forKey: item.url.lastPathComponent)
        }
    }

    func clear() {
        for download in pending.values {
            download.worker.cancel()
            for waiter in download.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
        pending.removeAll()
        recency.removeAll()
        // The injected parent may contain other app data. Remove only our
        // private subdirectory, including any interrupted staging files.
        try? FileManager.default.removeItem(at: directory)
    }

    private func cancel(_ waiter: UUID, for key: String) {
        guard let request = pending[key]?.waiters.removeValue(forKey: waiter) else { return }
        request.resume(throwing: CancellationError())
        if pending[key]?.waiters.isEmpty == true {
            pending.removeValue(forKey: key)?.worker.cancel()
        }
    }

    private func download(_ url: URL, key: String, token: UUID, limit: Int) async {
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory.appendingPathComponent(token.uuidString)
        var staged = temporary
        defer { try? manager.removeItem(at: staged) }
        do {
            try Task.checkCancellation()
            try await Transfer.receive(url, into: temporary, limit: limit, configuration: configuration)
            try Task.checkCancellation()
            let ext = try Self.format(of: temporary)
            let typed = temporary.appendingPathExtension(ext)
            try manager.moveItem(at: temporary, to: typed)
            staged = typed
            try await Self.validate(typed)
            try Task.checkCancellation()
            guard pending[key]?.token == token else { return }
            let size = Self.fileSize(typed)
            guard size > 0 else { throw Problem.invalidResponse }
            try makeRoom(for: size)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let final = directory.appendingPathComponent(key).appendingPathExtension(ext)
            try manager.moveItem(at: typed, to: final)
            touch(final)
            complete(key, token: token, result: .success(final))
        } catch {
            complete(key, token: token, result: .failure(error))
        }
    }

    private func complete(_ key: String, token: UUID, result: Result<URL, Error>) {
        // clear() or cancellation can immediately be followed by a new fetch
        // for the same key. Never complete or evict the replacement request.
        guard pending[key]?.token == token, let job = pending.removeValue(forKey: key) else { return }
        for waiter in job.waiters.values { waiter.resume(with: result) }
    }

    private static func key(_ id: UUID, _ level: String) -> String? {
        guard (1...80).contains(level.utf8.count) else { return nil }
        // Quality names are opaque, can be non-ASCII, and are never paths.
        return id.uuidString + "-" + level.utf8.map { String(format: "%02x", $0) }.joined()
    }

    private static func fileSize(_ url: URL) -> Int {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return 0 }
        return values.fileSize ?? 0
    }

    private func entries() -> [(url: URL, size: Int)] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]
        )) ?? []
        return files.filter { Self.formats.contains($0.pathExtension) }.map { ($0, Self.fileSize($0)) }
    }

    private func touch(_ url: URL) {
        accessCounter &+= 1
        recency[url.lastPathComponent] = accessCounter
    }

    private func makeRoom(for incoming: Int) throws {
        guard incoming <= capacity else { throw Problem.tooLarge }
        let files = entries()
        var total = files.reduce(0) { $0 + $1.size }
        guard total > capacity - incoming else { return }
        // Files untouched since relaunch are evicted before recent plays.
        // Never read or mutate filesystem timestamps to maintain the order.
        let oldest = files.sorted {
            recency[$0.url.lastPathComponent, default: 0] < recency[$1.url.lastPathComponent, default: 0]
        }
        for entry in oldest where total > capacity - incoming {
            try FileManager.default.removeItem(at: entry.url)
            recency.removeValue(forKey: entry.url.lastPathComponent)
            total -= entry.size
        }
    }

    private static func accepts(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false &&
            !["m3u", "m3u8", "mpd", "ts", "m4s", "m4v", "mov", "webm"].contains(url.pathExtension.lowercased())
    }

    private static func format(of file: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let bytes = try input.read(upToCount: 16) ?? Data()
        guard bytes.count >= 12 else { throw Problem.unsupported }
        if bytes.starts(with: "fLaC".utf8) { return "flac" }
        if bytes.starts(with: "caff".utf8) { return "caf" }
        if bytes.starts(with: "RIFF".utf8), bytes.dropFirst(8).starts(with: "WAVE".utf8) { return "wav" }
        if bytes.starts(with: "FORM".utf8) { return "aiff" }
        if bytes.dropFirst(4).starts(with: "ftyp".utf8) { return "m4a" }
        if bytes.starts(with: "ID3".utf8) { return "mp3" }
        if bytes[0] == 0xff, bytes[1] & 0xe0 == 0xe0 {
            return bytes[1] & 0x06 == 0 ? "aac" : "mp3"
        }
        throw Problem.unsupported
    }

    private static func validate(_ file: URL) async throws {
        if file.pathExtension == "m4a" {
            let video = try await AVURLAsset(url: file).loadTracks(withMediaType: .video)
            guard video.isEmpty else { throw Problem.unsupported }
        }
        let audio = try AVAudioPlayer(contentsOf: file)
        guard audio.duration.isFinite, audio.duration > 0 else { throw Problem.unsupported }
    }

    /// URLSession invokes these delegate callbacks serially. Write each chunk
    /// immediately and reject over-budget responses even without Content-Length.
    private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let output: FileHandle
        private let limit: Int
        private let done: AsyncThrowingStream<Void, Error>.Continuation
        private var count = 0
        private var expected: Int64?
        private var failure: Error?

        private init(output: FileHandle, limit: Int, done: AsyncThrowingStream<Void, Error>.Continuation) {
            self.output = output
            self.limit = limit
            self.done = done
        }

        static func receive(_ url: URL, into file: URL, limit: Int,
                            configuration: URLSessionConfiguration) async throws {
            try Task.checkCancellation()
            try Data().write(to: file, options: .withoutOverwriting)
            let output = try FileHandle(forWritingTo: file)
            let (status, signal) = AsyncThrowingStream<Void, Error>.makeStream()
            let transfer = Transfer(output: output, limit: limit, done: signal)
            let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            session.dataTask(with: url).resume()
            // Cancellation of the final consumer immediately exits the stream,
            // invalidating the session even if the server is unresponsive.
            for try await _ in status {}
            try Task.checkCancellation()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(request.url.map(AudioCache.accepts) == true ? request : nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            let type = response.mimeType?.lowercased() ?? ""
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url.map(AudioCache.accepts) == true,
                  http.value(forHTTPHeaderField: "Content-Range") == nil,
                  !type.contains("mpegurl"), !type.contains("playlist"),
                  type.hasPrefix("audio/") || ["", "application/octet-stream", "binary/octet-stream",
                                              "application/mp4", "application/x-download"].contains(type) else {
                failure = Problem.invalidResponse
                completionHandler(.cancel)
                return
            }
            guard response.expectedContentLength <= Int64(limit) else {
                failure = Problem.tooLarge
                completionHandler(.cancel)
                return
            }
            // URLSession may transparently decompress encoded responses.
            if response.expectedContentLength >= 0, http.value(forHTTPHeaderField: "Content-Encoding") == nil {
                expected = response.expectedContentLength
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard failure == nil else { return }
            do {
                guard data.count <= limit - count else { throw Problem.tooLarge }
                try output.write(contentsOf: data)
                count += data.count
            } catch {
                failure = error
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            do {
                try output.close()
                if let error = failure ?? error { throw error }
                guard count > 0, expected == nil || expected == Int64(count) else { throw Problem.invalidResponse }
                done.finish()
            } catch {
                done.finish(throwing: error)
            }
        }
    }
}
