import AVFoundation
import Combine
import Foundation

/// Explicit downloads live outside AudioCache. Each UUID directory is one complete
/// recording plus a small receipt. A directory rename commits both files together.
@MainActor
final class DownloadStore: ObservableObject {
    struct Item: Identifiable, Codable, Sendable {
        let id: UUID
        let title: String
        let artist: String
        let songKey: String
        let quality: String
        let source: String
        let format: String
        let bytes: Int
        let date: Date
        var duration: Double?
    }

    struct Job: Identifiable {
        var id: UUID { track.id }
        let track: Track
        let requested: SoundQuality
        fileprivate let token = UUID()
        var bytes = 0
        var total: Int?
        var error: String?
        var fraction: Double? {
            guard let total, total > 0 else { return nil }
            return min(1, Double(bytes) / Double(total))
        }
    }

    @Published private(set) var items: [Item] {
        didSet { rebuildIndex() }
    }
    @Published private(set) var jobs: [Job] = []
    @Published var message: String?
    private let files: DownloadFiles
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var byID: [UUID: Item] = [:]
    private var bySong: [String: Item] = [:]
    private var byRecording: [SongMatch.RecordingKey: [Item]] = [:]

    var trackIDs: Set<UUID> { Set(items.map(\.id)) }
    var bytesUsed: Int { items.reduce(0) { $0 + $1.bytes } }

    init(directory: URL = URL.applicationSupportDirectory, cache: AudioCache = .shared,
         configuration: URLSessionConfiguration = .ephemeral, transport: LXTransport = .live,
         byteLimit: Int = 512 * 1_048_576) {
        let files = DownloadFiles(directory: directory, cache: cache, configuration: configuration,
                                  transport: transport, limit: byteLimit)
        self.files = files
        items = files.load()
        rebuildIndex()
    }

    // Index receipt identities, never file validity. A deleted or truncated file
    // must stop qualifying immediately, even without a published items change.
    private func rebuildIndex() {
        byID.removeAll(keepingCapacity: true)
        bySong.removeAll(keepingCapacity: true)
        byRecording.removeAll(keepingCapacity: true)
        for item in items {
            byID[item.id] = item
            if bySong[item.songKey] == nil { bySong[item.songKey] = item }
            if let key = SongMatch.recordingKey(title: item.title, artist: item.artist) {
                byRecording[key, default: []].append(item)
            }
        }
    }

    /// Receipts written before 0.4.1 have no duration. Use the library without rewriting them.
    func restoreDurations(from library: MusicLibrary) {
        guard items.contains(where: { $0.duration == nil }) else { return }
        let durations = Dictionary(library.tracks.map { ($0.id, $0.duration) }, uniquingKeysWith: { a, _ in a })
        var restored = items
        for i in restored.indices where restored[i].duration == nil {
            restored[i].duration = durations[restored[i].id]
        }
        items = restored
    }

    func item(for track: Track) -> Item? {
        match(track)?.item
    }

    private func match(_ track: Track) -> (item: Item, url: URL)? {
        if let item = byID[track.id], let url = files.url(for: item) { return (item, url) }
        guard let song = track.online, !items.isEmpty else { return nil }
        if let item = bySong[song.key], let url = files.url(for: item) { return (item, url) }
        guard let key = SongMatch.recordingKey(title: track.title, artist: track.artist),
              let candidates = byRecording[key] else { return nil }
        for item in candidates where SongMatch.compatibleDuration(track.duration, item.duration ?? 0) {
            if let url = files.url(for: item) { return (item, url) }
        }
        return nil
    }

    func job(for track: Track) -> Job? {
        jobs.first { job in
            job.id == track.id || (track.online != nil && (job.track.online?.key == track.online?.key ||
                SongMatch.sameRecording(job.track, track)))
        }
    }

    func url(for id: UUID) -> URL? {
        guard let item = byID[id] else { return nil }
        return files.url(for: item)
    }

    func contains(_ id: UUID) -> Bool { url(for: id) != nil }

    func audio(for track: Track) -> ResolvedAudio? {
        guard let (item, url) = match(track) else { return nil }
        return ResolvedAudio(url: url, quality: item.quality, source: item.source, cached: true, downloaded: true)
    }

    func audio(for id: UUID) -> ResolvedAudio? {
        guard let item = byID[id], let url = files.url(for: item) else { return nil }
        return ResolvedAudio(url: url, quality: item.quality, source: item.source, cached: true, downloaded: true)
    }

    func start(_ track: Track, quality: SoundQuality = .exhigh, resolve: @escaping @MainActor (Track) async throws -> ResolvedAudio) {
        guard track.online != nil else { message = "这首歌已保存在本机。"; return }
        guard item(for: track) == nil else { return }
        if let stale = byID[track.id] ?? track.online.flatMap({ bySong[$0.key] }) {
            remove(stale.id)
        }
        let existing = job(for: track)
        if let existing, existing.error == nil { return }
        guard tasks.count < 3 else { message = "已有 3 首歌正在下载，请稍后再试。"; return }
        if let existing { cancel(existing.id) }
        let job = Job(track: track, requested: quality)
        jobs.insert(job, at: 0)
        let id = job.id
        tasks[id] = Task { [weak self, files] in
            do {
                try Task.checkCancellation()
                let audio = try await resolve(track)
                try Task.checkCancellation()
                let item = try await files.stage(track, audio: audio, token: job.token) { [weak self] count, total in
                    Task { @MainActor in
                        guard let self, let index = self.jobs.firstIndex(where: { $0.token == job.token }),
                              self.jobs[index].error == nil, self.jobs[index].bytes < count else { return }
                        self.jobs[index].bytes = count
                        self.jobs[index].total = total
                    }
                }
                // Checking the token and committing on the same actor prevents an old
                // completion from publishing over a cancelled or retried download.
                defer { files.discard(job.token) }
                guard let self, self.jobs.contains(where: { $0.token == job.token }) else { return }
                try Task.checkCancellation()
                try files.commit(item, token: job.token)
                self.tasks[id] = nil
                self.jobs.removeAll { $0.token == job.token }
                self.items.insert(item, at: 0)
            } catch {
                guard let self, let index = self.jobs.firstIndex(where: { $0.token == job.token }) else { return }
                self.tasks[id] = nil
                if Task.isCancelled || error is CancellationError {
                    self.jobs.remove(at: index)
                } else if let network = error as? URLError {
                    switch network.code {
                    case .cannotFindHost, .dnsLookupFailed:
                        self.jobs[index].error = LXError.dns.localizedDescription
                    case .timedOut:
                        self.jobs[index].error = "下载连接超时，请稍后重试。"
                    default:
                        self.jobs[index].error = "下载连接失败，请检查网络后重试。"
                    }
                } else if error is DownloadFailure || error is PlaybackResolver.Failure ||
                          error is LXError || error is AudioEndpoint.Failure {
                    self.jobs[index].error = error.localizedDescription
                } else {
                    self.jobs[index].error = "下载未完成，请检查网络和可用存储空间后重试。"
                }
            }
        }
    }

    func cancel(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        jobs.removeAll { $0.id == id }
    }

    func remove(_ id: UUID) {
        cancel(id)
        do {
            try files.remove(id)
            items.removeAll { $0.id == id }
        } catch {
            message = "未能移除下载，请稍后再试。"
        }
    }
}

private enum DownloadFailure: LocalizedError {
    case badSource, incomplete, large, unsupported, expired
    var errorDescription: String? {
        switch self {
        case .badSource: return "没有可下载的完整 HTTPS 音频。"
        case .incomplete: return "音频不完整或仅有试听片段，未保存。"
        case .large: return "单首下载上限为 512 MB。"
        case .unsupported: return "这不是可单独播放的音频文件。"
        case .expired: return "缓存已变化，请重新下载。"
        }
    }
}

private struct DownloadFiles: Sendable {
    typealias Item = DownloadStore.Item
    typealias Progress = @Sendable (Int, Int?) -> Void

    private static let formats: Set<String> = ["mp3", "aac", "m4a", "flac", "caf", "wav", "aiff"]
    private let root: URL
    private let cache: AudioCache
    private let configuration: URLSessionConfiguration
    private let transport: LXTransport
    private let limit: Int

    init(directory: URL, cache: AudioCache, configuration: URLSessionConfiguration,
         transport: LXTransport, limit: Int) {
        root = directory.appendingPathComponent("Downloads-v1", isDirectory: true)
        self.cache = cache
        self.limit = limit
        self.transport = transport
        let config = configuration.copy() as? URLSessionConfiguration ?? .ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 600
        self.configuration = config
    }

    private func directory(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func staging(_ token: UUID) -> URL {
        root.appendingPathComponent(".pending-" + token.uuidString, isDirectory: true)
    }

    private func regularDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    private func size(_ file: URL) -> Int {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return 0 }
        return values.fileSize ?? 0
    }

    func url(for item: Item) -> URL? {
        guard regularDirectory(root), regularDirectory(directory(item.id)),
              item.bytes > 0, item.bytes <= limit, Self.formats.contains(item.format) else { return nil }
        let file = directory(item.id).appendingPathComponent("Audio." + item.format)
        return size(file) == item.bytes ? file : nil
    }

    func load() -> [Item] {
        guard regularDirectory(root), let folders = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ) else { return [] }
        return folders.compactMap { folder -> Item? in
            guard regularDirectory(folder) else { return nil }
            let name = folder.lastPathComponent
            if name.hasPrefix(".pending-"), let token = UUID(uuidString: String(name.dropFirst(9))),
               let created = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate,
               created.timeIntervalSinceNow < -3600 {
                discard(token)
                return nil
            }
            let receipt = folder.appendingPathComponent("Receipt.json")
            guard let id = UUID(uuidString: name), (1...65_536).contains(size(receipt)),
                  let data = try? Data(contentsOf: receipt),
                  let item = try? JSONDecoder().decode(Item.self, from: data),
                  item.id == id, url(for: item) != nil else { return nil }
            return item
        }.sorted { $0.date > $1.date }
    }

    private func excludeFromBackup(_ url: URL) throws {
        var resource = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try resource.setResourceValues(values)
    }

    func stage(_ track: Track, audio: ResolvedAudio, token: UUID, progress: @escaping Progress) async throws -> Item {
        guard let song = track.online else { throw DownloadFailure.badSource }
        let fm = FileManager.default
        let scratch = staging(token)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        guard regularDirectory(root) else { throw DownloadFailure.badSource }
        try excludeFromBackup(root)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        do {
            try excludeFromBackup(scratch)
            let partial = scratch.appendingPathComponent("Audio.part")
            if audio.url.isFileURL {
                guard audio.cached, let hit = await cache.cached(track.id, level: audio.quality),
                      hit.standardizedFileURL == audio.url.standardizedFileURL else { throw DownloadFailure.expired }
                let count = size(hit)
                guard count > 0 else { throw DownloadFailure.expired }
                guard count <= limit else { throw DownloadFailure.large }
                try fm.copyItem(at: hit, to: partial)
                guard size(partial) == count else { throw DownloadFailure.incomplete }
                progress(count, count)
            } else {
                let url = try await transport.checkedURL(audio.url.absoluteString)
                try await DownloadTransfer.receive(url, to: partial, limit: limit, configuration: configuration,
                                                   transport: transport, progress: progress)
            }
            try Task.checkCancellation()
            let bytes = size(partial)
            guard bytes > 0, bytes <= limit else { throw DownloadFailure.incomplete }
            let format = try Self.format(of: partial)
            let file = scratch.appendingPathComponent("Audio." + format)
            try fm.moveItem(at: partial, to: file)
            try await Self.validate(file, expected: track.duration)
            try Task.checkCancellation()
            try excludeFromBackup(file)
            let item = Item(id: track.id, title: track.title, artist: track.artist, songKey: song.key,
                            quality: audio.quality, source: audio.source, format: format, bytes: bytes, date: Date(),
                            duration: track.duration)
            let receipt = scratch.appendingPathComponent("Receipt.json")
            let data = try JSONEncoder().encode(item)
            guard data.count <= 65_536 else { throw DownloadFailure.badSource }
            try data.write(to: receipt, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try excludeFromBackup(receipt)
            return item
        } catch {
            discard(token)
            throw error
        }
    }

    func commit(_ item: Item, token: UUID) throws {
        guard regularDirectory(root), regularDirectory(staging(token)) else { throw DownloadFailure.incomplete }
        let final = directory(item.id)
        if FileManager.default.fileExists(atPath: final.path) {
            // A corrupt receipt or a file lost between launches may still occupy this UUID.
            guard regularDirectory(final) else { throw DownloadFailure.badSource }
            try FileManager.default.removeItem(at: final)
        }
        try FileManager.default.moveItem(at: staging(token), to: final)
    }

    func discard(_ token: UUID) {
        guard regularDirectory(root), regularDirectory(staging(token)) else { return }
        try? FileManager.default.removeItem(at: staging(token))
    }

    func remove(_ id: UUID) throws {
        let folder = directory(id)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        guard regularDirectory(root), regularDirectory(folder) else { throw DownloadFailure.badSource }
        try FileManager.default.removeItem(at: folder)
    }

    private static func format(of file: URL) throws -> String {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        let header = try reader.read(upToCount: 16) ?? Data()
        guard header.count >= 12 else { throw DownloadFailure.unsupported }
        if header.starts(with: "fLaC".utf8) { return "flac" }
        if header.starts(with: "caff".utf8) { return "caf" }
        if header.starts(with: "RIFF".utf8), header.dropFirst(8).starts(with: "WAVE".utf8) { return "wav" }
        if header.starts(with: "FORM".utf8) { return "aiff" }
        if header.dropFirst(4).starts(with: "ftyp".utf8) { return "m4a" }
        if header.starts(with: "ID3".utf8) { return "mp3" }
        if header[0] == 0xff, header[1] & 0xe0 == 0xe0 { return header[1] & 0x06 == 0 ? "aac" : "mp3" }
        throw DownloadFailure.unsupported
    }

    private static func validate(_ file: URL, expected: Double) async throws {
        if file.pathExtension == "m4a" {
            let asset = AVURLAsset(url: file)
            let video = try await asset.loadTracks(withMediaType: .video)
            let protected = try await asset.load(.hasProtectedContent)
            guard video.isEmpty, !protected else { throw DownloadFailure.unsupported }
        }
        guard let audio = try? AVAudioPlayer(contentsOf: file),
              audio.duration.isFinite, audio.duration > 0 else { throw DownloadFailure.unsupported }
        if expected > 0, audio.duration + max(3, expected * 0.025) < expected {
            throw DownloadFailure.incomplete
        }
    }
}

/// One serial URLSession delegate per active job. Bounded writes are independent
/// of Content-Length. Forward only coarse progress to the main actor.
private final class DownloadTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let output: FileHandle
    private let limit: Int
    private let transport: LXTransport
    private let progress: DownloadFiles.Progress
    private let done: AsyncThrowingStream<Void, Error>.Continuation
    private var expected: Int?
    private var bytes = 0
    private var reported = 0
    private var failure: Error?
    private var redirects = 0

    private init(output: FileHandle, limit: Int, transport: LXTransport,
                 progress: @escaping DownloadFiles.Progress, done: AsyncThrowingStream<Void, Error>.Continuation) {
        self.output = output
        self.limit = limit
        self.transport = transport
        self.progress = progress
        self.done = done
    }

    static func receive(_ url: URL, to file: URL, limit: Int, configuration: URLSessionConfiguration,
                        transport: LXTransport, progress: @escaping DownloadFiles.Progress) async throws {
        try Task.checkCancellation()
        try Data().write(to: file, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        let (status, done) = AsyncThrowingStream<Void, Error>.makeStream()
        let transfer = try DownloadTransfer(output: FileHandle(forWritingTo: file), limit: limit,
                                            transport: transport, progress: progress, done: done)
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: url).resume()
        for try await _ in status {}
        try Task.checkCancellation()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard redirects < 3 else {
            done.finish(throwing: LXError.blocked)
            completionHandler(nil)
            return
        }
        redirects += 1
        Task { [transport, done] in
            do {
                let url = try await transport.checkedRedirect(response)
                completionHandler(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
            } catch {
                // Report the policy or DNS error before URLSession surfaces the declined 3xx.
                done.finish(throwing: error)
                completionHandler(nil)
            }
        }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let trust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(trust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let type = response.mimeType?.lowercased() ?? ""
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.value(forHTTPHeaderField: "Content-Range") == nil,
              !type.contains("mpegurl"), !type.contains("playlist"),
              type.hasPrefix("audio/") || ["", "application/octet-stream", "binary/octet-stream",
                                           "application/mp4", "application/x-download"].contains(type) else {
            failure = DownloadFailure.badSource
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= Int64(limit) else {
            failure = DownloadFailure.large
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength >= 0, http.value(forHTTPHeaderField: "Content-Encoding") == nil {
            expected = Int(response.expectedContentLength)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard data.count <= limit - bytes else { throw DownloadFailure.large }
            try output.write(contentsOf: data)
            bytes += data.count
            if reported == 0 || bytes - reported >= 262_144 || bytes == expected {
                reported = bytes
                progress(bytes, expected)
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do {
            try output.close()
            if let error = failure ?? error { throw error }
            guard bytes > 0, expected == nil || expected == bytes else { throw DownloadFailure.incomplete }
            done.finish()
        } catch { done.finish(throwing: error) }
    }
}
