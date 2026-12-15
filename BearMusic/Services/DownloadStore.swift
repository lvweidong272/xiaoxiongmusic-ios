import AVFoundation
import Combine
import Foundation

/// The actual iOS driver and the fixture driver use the same token-based
/// callbacks. The store owns retry, persistence and publication in both cases.
@MainActor
protocol DownloadScheduling: AnyObject {
    func reconnect(_ tokens: Set<UUID>)
    func preflight(_ origin: URL) async throws -> HTTPURLResponse
    func start(_ token: UUID, url: URL, resume: Data?, managed: Bool)
    func pause(_ token: UUID) -> Bool
    func cancel(_ token: UUID)
    func handle(_ handler: @escaping () -> Void)
    func beginProcessing()
    func endProcessing()
}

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

    typealias Job = DownloadJob
    typealias Resolve = @MainActor (Track) async throws -> ResolvedAudio
    var freshAudio: (@MainActor (Track, SoundQuality, URL?) async throws -> ResolvedAudio)?
    private var requestURLs: [UUID: URL] = [:]
    private let journal: DownloadJournal
    private let transport: LXTransport
    private var background: DownloadScheduling?

    func handleEvents(_ handler: @escaping () -> Void) {
        guard let background else { handler(); return }
        background.handle(handler)
    }

    @Published private(set) var items: [Item] {
        didSet { rebuildIndex() }
    }
    @Published private(set) var jobs: [Job] = []
    @Published var message: String?
    private let files: DownloadFiles
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var byID: [UUID: Item] = [:]
    private var missingTransfers = Set<UUID>()
    private var bySong: [String: Item] = [:]
    private var byRecording: [SongMatch.RecordingKey: [Item]] = [:]

    var trackIDs: Set<UUID> { Set(items.map(\.id)) }
    var bytesUsed: Int { items.reduce(0) { $0 + $1.bytes } }

    init(directory: URL = URL.applicationSupportDirectory, cache: AudioCache = .shared,
         configuration: URLSessionConfiguration? = nil, transport: LXTransport = .live,
         byteLimit: Int = 512 * 1_048_576, scheduler: DownloadScheduling? = nil) {
        self.transport = transport
        journal = DownloadJournal(root: directory)
        let files = DownloadFiles(directory: directory, cache: cache, configuration: configuration ?? .ephemeral,
                                  transport: transport, limit: byteLimit)
        self.files = files
        items = files.load()
        rebuildIndex()
        for var job in journal.jobs() {
            if byID[job.id] != nil { journal.remove(job.id); continue }
            if job.pendingHost != nil {
                if files.hasPending(job, in: journal) {
                    job.awaitVerification()
                } else {
                    job.pendingHost = nil
                    job.interrupt(paused: true, error: nil, saved: false)
                }
            }
            if !job.active && job.hasResumeData && journal.resumeData(for: job, quality: job.requested) == nil {
                job.interrupt(paused: job.phase == .paused, error: job.error, saved: false)
            }
            jobs.append(job)
        }
        let tokens = Set(jobs.filter(\.active).map(\.token))
        background = scheduler
        #if canImport(UIKit)
        if configuration == nil && scheduler == nil {
            background = DownloadSession(owner: self, limit: byteLimit, transport: transport)
        }
        #endif
        if let background { background.reconnect(tokens); return }
        restoreMissing(tokens)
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

    func start(_ track: Track, quality: SoundQuality = .exhigh, resolve: @escaping Resolve) {
        guard track.online != nil else { message = "这首歌已保存在本机。"; return }
        guard item(for: track) == nil else { return }
        if let stale = byID[track.id] ?? track.online.flatMap({ bySong[$0.key] }) { remove(stale.id) }
        let existing = job(for: track)
        guard existing?.active != true else { return }
        guard jobs.filter(\.active).count < 3 else { message = "已有 3 首歌正在下载，请稍后再试。"; return }

        var job = Job(track: track, requested: quality)
        var resume: Data?
        if let existing {
            if existing.id == track.id, existing.requested == quality, files.hasPending(existing, in: journal),
               let index = jobs.firstIndex(where: { $0.token == existing.token }) {
                var retry = existing
                retry.token = UUID()
                retry.phase = .checking
                retry.error = nil
                jobs[index] = retry
                verifyPending(retry)
                return
            }
            if existing.id == track.id, let data = journal.resumeData(for: existing, quality: quality) {
                job.bytes = existing.bytes
                job.total = existing.total
                job.quality = existing.quality
                job.source = existing.source
                job.systemHost = existing.systemHost
                job.hasResumeData = true
                job.resuming = true
                resume = data
            } else { journal.remove(existing.id) }
            missingTransfers.remove(existing.token)
            jobs.removeAll { $0.id == existing.id }
        }
        jobs.insert(job, at: 0)
        launch(job, resume: resume, resolve: resolve)
    }

    private func launch(_ job: Job, resume: Data?, resolve: @escaping Resolve) {
        background?.beginProcessing()
        tasks[job.id] = Task { [weak self, files] in
            guard let self else { return }
            defer { self.background?.endProcessing() }
            do {
                try Task.checkCancellation()
                try self.journal.save(job)
                if let resume, let background = self.background, let url = DownloadJournal.resumeURL(resume) {
                    try await self.send(job, url: url, background: background, resume: resume)
                    return
                }
                let audio = try await resolve(job.track)
                try Task.checkCancellation()
                if let background = self.background, !audio.url.isFileURL {
                    var remote = job
                    if audio.directCloudOffer && audio.source == "wy" {
                        remote.systemHost = DownloadJob.directHost(audio.url)
                    }
                    remote.quality = audio.quality
                    remote.source = audio.source
                    try await self.send(remote, url: audio.url, background: background, resume: nil)
                    return
                }
                let item = try await files.stage(job.track, audio: audio, token: job.token) { [weak self] count, total in
                    Task { @MainActor in self?.progress(job.token, bytes: count, total: total) }
                }
                try self.complete(item, token: job.token)
            } catch {
                let http = error as? DownloadHTTPError
                self.interrupted(job.token, status: http?.status, data: nil, error: error, failedURL: http?.url)
            }
        }
    }

    private func send(_ job: Job, url: URL, background: DownloadScheduling, resume: Data?) async throws {
        let checked = try await transport.checkedURL(url.absoluteString)
        var transfer = job
        // A positive probe cannot authorize arbitrary future redirects. Only
        // a direct offer from the built-in CDN is trusted with system policy.
        // LX, configured endpoints, legacy URLs and observed redirects always
        // use the controlled session, even when resuming.
        if let host = job.systemHost, DownloadJob.directHost(checked) == host {
            let response = try await background.preflight(checked)
            guard response.url == checked else { throw LXError.blocked }
            if DownloadJob.expired(response.statusCode) {
                throw DownloadHTTPError(status: response.statusCode, url: checked)
            }
            try files.checkLength(response)
            if (300...399).contains(response.statusCode) {
                transfer.systemHost = nil
            } else if response.statusCode != 200 {
                throw DownloadHTTPError(status: response.statusCode, url: checked)
            }
        } else {
            transfer.systemHost = nil
        }
        try Task.checkCancellation()
        guard let i = jobs.firstIndex(where: { $0.token == job.token && $0.active }) else { throw CancellationError() }
        transfer.phase = .transferring
        try journal.save(transfer)
        jobs[i] = transfer
        tasks[job.id] = nil
        requestURLs[job.token] = checked
        background.start(job.token, url: checked, resume: resume, managed: transfer.systemHost != nil)
    }

    func acceptsSystemTask(_ token: UUID, url: URL) -> Bool {
        guard let host = DownloadJob.directHost(url), accepts(token) else { return false }
        return jobs.contains { $0.token == token && $0.source == "wy" && $0.systemHost == host }
    }

    func accepts(_ token: UUID) -> Bool {
        jobs.contains { $0.token == token && ($0.active || missingTransfers.contains(token)) }
    }

    func restoreMissing(_ tokens: Set<UUID>) {
        for i in jobs.indices where tokens.contains(jobs[i].token) && jobs[i].active && tasks[jobs[i].id] == nil {
            var job = jobs[i]
            // Completed tasks can disappear from getAllTasks before their delegate
            // callbacks run. A later event may still finish this exact attempt.
            if job.phase == .transferring { missingTransfers.insert(job.token) }
            let saved = journal.resumeData(for: job, quality: job.requested) != nil
            job.interrupt(paused: true, error: nil, saved: saved)
            jobs[i] = job
            try? journal.save(job)
        }
    }

    func progress(_ token: UUID, bytes: Int, total: Int?, reset: Bool = false) {
        guard let i = jobs.firstIndex(where: { $0.token == token && $0.active }) else { return }
        let previous = jobs[i].bytes
        guard reset || previous == 0 || bytes - previous >= 262_144 || total == bytes else { return }
        jobs[i].progress(bytes, total: total, reset: reset)
        if reset || previous / 4_194_304 != bytes / 4_194_304 { try? journal.save(jobs[i]) }
    }

    func received(_ token: UUID, file: URL, response: HTTPURLResponse) {
        defer { try? FileManager.default.removeItem(at: file) }
        guard accepts(token), let i = jobs.firstIndex(where: { $0.token == token }) else { return }
        if missingTransfers.remove(token) != nil { jobs[i].resuming = jobs[i].hasResumeData }
        jobs[i].phase = .checking
        var job = jobs[i]
        do {
            guard let url = response.url, job.source != nil, job.quality != nil,
                  let host = try LXTransport.parsedURL(url.absoluteString).host?.lowercased(),
                  job.systemHost == nil || job.systemHost == DownloadJob.directHost(url) else {
                throw LXError.blocked
            }
            let bytes = try files.acceptedSize(file, response: response, resumed: job.resuming)
            job.progress(bytes, total: bytes, reset: true)
            job.pendingHost = host
            job.resuming = false
            job.hasResumeData = false
            // Preserve the complete body before any fallible DNS lookup. It
            // cannot be opened by playback until validation and commit succeed.
            try journal.stagePending(job, from: file)
            journal.clearResume(job.id)
            jobs[i] = job
            requestURLs[token] = nil
            verifyPending(job)
        } catch {
            interrupted(token, status: response.statusCode, data: nil, error: error, failedURL: response.url)
        }
    }

    private func verifyPending(_ job: Job) {
        background?.beginProcessing()
        tasks[job.id] = Task { [weak self, files] in
            guard let self else { return }
            defer { self.background?.endProcessing() }
            do {
                guard let host = job.pendingHost, let source = job.source, let quality = job.quality,
                      files.hasPending(job, in: self.journal) else { throw DownloadFailure.incomplete }
                let url: URL
                do {
                    url = try await self.transport.checkedURL("https://\(host)/")
                    guard url.host?.lowercased() == host else { throw LXError.blocked }
                } catch LXError.blocked {
                    throw LXError.blocked
                } catch {
                    // A lookup failure is not evidence of a bad file. Retry
                    // just this check, even if the app has since relaunched.
                    guard let i = self.jobs.firstIndex(where: { $0.token == job.token && $0.active }) else { return }
                    self.jobs[i].awaitVerification()
                    try? self.journal.save(self.jobs[i])
                    self.tasks[job.id] = nil
                    return
                }
                try Task.checkCancellation()
                guard self.accepts(job.token) else { return }
                let audio = ResolvedAudio(url: url, quality: quality, source: source, cached: false)
                let item = try await files.stage(job.track, audio: audio, token: job.token,
                                                 pending: self.journal.pending(job.id)) { _, _ in }
                try self.complete(item, token: job.token)
            } catch {
                guard let i = self.jobs.firstIndex(where: { $0.token == job.token && $0.active }) else { return }
                self.journal.clearPending(job.id)
                self.jobs[i].pendingHost = nil
                self.interrupted(job.token, status: nil, data: nil, error: error)
            }
        }
    }

    private func complete(_ item: Item, token: UUID) throws {
        defer { files.discard(token) }
        try Task.checkCancellation()
        guard accepts(token) else { return }
        try files.commit(item, token: token)
        journal.remove(item.id)
        requestURLs[token] = nil
        tasks[item.id] = nil
        jobs.removeAll { $0.token == token }
        items.insert(item, at: 0)
    }

    func interrupted(_ token: UUID, status: Int?, data: Data?, error: Error, paused: Bool = false,
                     failedURL: URL? = nil) {
        guard accepts(token), let i = jobs.firstIndex(where: { $0.token == token }) else { return }
        if missingTransfers.remove(token) != nil { jobs[i].phase = .transferring }
        let job = jobs[i]
        tasks[job.id] = nil
        let usable = data.flatMap(DownloadJournal.resumeURL) != nil
        let original = requestURLs.removeValue(forKey: token)
        let rejected = failedURL ?? original
        let invalid = job.resuming && !usable && (status == 416 ||
            [.cannotOpenFile, .fileDoesNotExist, .cannotDecodeRawData, .cannotDecodeContentData]
                .contains((error as? URLError)?.code ?? .unknown))
        if !paused, job.shouldRefresh(status: status, producedResumeData: usable, invalidResume: invalid), let freshAudio {
            journal.clearResume(job.id)
            var replacement = Job(track: job.track, requested: job.requested)
            replacement.refreshed = true
            jobs[i] = replacement
            launch(replacement, resume: nil) { try await freshAudio($0, job.requested, rejected) }
            return
        }
        let problem: String
        if DownloadJob.expired(status) {
            problem = "下载地址已过期，重试将获取新地址。"
        } else if let network = error as? URLError {
            switch network.code {
            case .cannotFindHost, .dnsLookupFailed: problem = LXError.dns.localizedDescription
            case .timedOut: problem = "下载连接超时，请稍后重试。"
            default: problem = "下载连接失败，请检查网络后重试。"
            }
        } else if error is DownloadFailure || error is PlaybackResolver.Failure ||
                    error is LXError || error is AudioEndpoint.Failure {
            problem = error.localizedDescription
        } else {
            problem = "下载未完成，请检查网络和可用存储空间后重试。"
        }
        var stopped = job
        do {
            try journal.checkpoint(&stopped, data: data, status: status, paused: paused, error: problem,
                                   invalidResume: invalid)
        } catch {
            let saved = stopped.hasResumeData && journal.resumeData(for: stopped, quality: stopped.requested) != nil
            stopped.interrupt(paused: false, error: "无法保存断点，请检查存储空间。", saved: saved)
        }
        jobs[i] = stopped
    }

    func pause(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id && $0.active }),
              jobs[i].phase != .pausing, jobs[i].phase != .checking else { return }
        let token = jobs[i].token
        if jobs[i].phase == .transferring {
            guard background?.pause(token) == true else { return }
            jobs[i].phase = .pausing
            return
        }
        tasks[id]?.cancel()
        interrupted(token, status: nil, data: nil, error: CancellationError(), paused: true)
    }

    func cancel(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        if let job = jobs.first(where: { $0.id == id }) {
            missingTransfers.remove(job.token)
            requestURLs[job.token] = nil
            background?.cancel(job.token)
        }
        journal.remove(id)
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

struct DownloadHTTPError: Error {
    let status: Int
    let url: URL?
}

enum DownloadRedirect {
    static func request(_ response: HTTPURLResponse, hop: Int, transport: LXTransport,
                        original: URLRequest? = nil) async throws -> URLRequest {
        guard hop < 3 else { throw LXError.blocked }
        let url = try await transport.checkedRedirect(response)
        var next = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        next.httpShouldHandleCookies = false
        // Rebuild the GET. Do not carry credentials or arbitrary headers to a new host.
        for field in ["Range", "If-Range"] {
            next.setValue(original?.value(forHTTPHeaderField: field), forHTTPHeaderField: field)
        }
        return next
    }
}

enum DownloadFailure: LocalizedError {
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

    func checkLength(_ response: HTTPURLResponse) throws {
        let declared = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) ?? -1
        guard max(declared, response.expectedContentLength) <= Int64(limit) else { throw DownloadFailure.large }
    }

    func acceptedSize(_ file: URL, response: HTTPURLResponse, resumed: Bool) throws -> Int {
        try checkLength(response)
        let count = size(file)
        guard count <= limit else { throw DownloadFailure.large }
        guard DownloadResponse.accepts(status: response.statusCode, mime: response.mimeType,
                range: response.value(forHTTPHeaderField: "Content-Range"), resumed: resumed,
                expected: response.expectedContentLength, bytes: count,
                encoded: response.value(forHTTPHeaderField: "Content-Encoding") != nil) else {
            throw DownloadFailure.incomplete
        }
        return count
    }

    func hasPending(_ job: DownloadJob, in journal: DownloadJournal) -> Bool {
        job.pendingHost != nil && job.bytes > 0 && job.bytes <= limit && size(journal.pending(job.id)) == job.bytes
    }

    func stage(_ track: Track, audio: ResolvedAudio, token: UUID,
               pending: URL? = nil, progress: @escaping Progress) async throws -> Item {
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
            } else if let pending {
                // Keep the durable name until commit. Prefer a same-volume
                // link where supported; some file systems forbid links.
                do { try fm.linkItem(at: pending, to: partial) }
                catch { try fm.copyItem(at: pending, to: partial) }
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
        let hop = redirects
        redirects += 1
        Task { [transport, done] in
            do {
                completionHandler(try await DownloadRedirect.request(response, hop: hop, transport: transport))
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
        if let http = response as? HTTPURLResponse, DownloadJob.expired(http.statusCode) {
            failure = DownloadHTTPError(status: http.statusCode, url: http.url)
            completionHandler(.cancel)
            return
        }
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
