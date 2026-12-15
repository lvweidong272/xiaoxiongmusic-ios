import Foundation

struct DownloadJob: Identifiable, Codable, Sendable {
    enum Phase: String, Codable, Sendable {
        case resolving, transferring, pausing, paused, failed, checking
    }

    var id: UUID { track.id }
    var track: Track
    let requested: SoundQuality
    var token = UUID()
    var phase = Phase.resolving
    var bytes = 0
    var total: Int?
    var quality: String?
    var source: String?
    var error: String?
    var hasResumeData = false
    var resuming = false
    var refreshed = false
    // Only provenance-checked direct CDN offers may use the system session.
    // Persist the host, never a signed media URL.
    var systemHost: String?
    var pendingHost: String?

    var active: Bool { phase != .paused && phase != .failed }
    var fraction: Double? {
        guard let total, total > 0 else { return nil }
        return min(1, Double(bytes) / Double(total))
    }

    mutating func progress(_ count: Int, total: Int?, reset: Bool = false) {
        guard active, count >= 0, reset || count >= bytes else { return }
        bytes = count
        if reset || total != nil { self.total = total }
    }

    mutating func interrupt(paused: Bool, error: String?, saved: Bool) {
        phase = paused ? .paused : .failed
        self.error = paused ? nil : error
        hasResumeData = saved
        resuming = false
        if !saved { bytes = 0; total = nil }
    }

    static func expired(_ status: Int?) -> Bool { status == 403 || status == 410 }

    func shouldRefresh(status: Int?, producedResumeData: Bool, invalidResume: Bool = false) -> Bool {
        active && phase != .pausing && !refreshed &&
            (Self.expired(status) || (resuming && invalidResume && !producedResumeData))
    }

    static func directHost(_ url: URL) -> String? {
        guard StreamPolicy.accepts(url), url.port == nil || url.port == 443,
              let host = url.host?.lowercased(), host.hasSuffix(".music.126.net"),
              !url.path.isEmpty, url.path != "/" else { return nil }
        return host
    }

    mutating func awaitVerification() {
        phase = .failed
        error = "音频已下载，连接恢复后请重试校验。"
        resuming = false
    }
}

/// The protected system resume blob is opaque. Never put a resolved URL in
/// the job JSON or try to reconstruct a download request by unarchiving it.
struct DownloadJournal: Sendable {
    private let directory: URL
    private let now: @Sendable () -> Date
    private let lifetime: TimeInterval = 7 * 24 * 60 * 60

    init(root: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        directory = root.appendingPathComponent("Downloads", isDirectory: true)
            .appendingPathComponent("ResumeData", isDirectory: true)
        self.now = now
    }

    private func file(_ id: UUID, _ ext: String) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension(ext)
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if canImport(UIKit)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    func save(_ job: DownloadJob) throws {
        var safe = job
        safe.track.online?.url = nil
        try write(JSONEncoder().encode(safe), to: file(job.id, "json"))
    }

    func jobs() -> [DownloadJob] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url -> DownloadJob? in
            guard url.pathExtension == "json", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: url), let job = try? JSONDecoder().decode(DownloadJob.self, from: data),
                  job.id == id, job.track.online != nil else { return nil }
            return job
        }
    }

    // Check the container only. URLSession decides whether the associated
    // temporary file and HTTP validators still permit resumption.
    static func resumeURL(_ data: Data) -> URL? {
        guard !data.isEmpty, data.count <= 4_194_304,
              let fields = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let address = fields["NSURLSessionDownloadURL"] as? String,
              let url = URL(string: address), StreamPolicy.accepts(url),
              fields["NSURLSessionResumeCurrentRequest"] is Data ||
              fields["NSURLSessionResumeOriginalRequest"] is Data else { return nil }
        return url
    }

    func checkpoint(_ job: inout DownloadJob, data: Data?, status: Int?, paused: Bool,
                    error: String?, invalidResume: Bool = false) throws {
        let saved: Bool
        if DownloadJob.expired(status) || invalidResume {
            clearResume(job.id)
            saved = false
        } else if let data, Self.resumeURL(data) != nil {
            try write(data, to: file(job.id, "resume"))
            saved = true
        } else {
            // No new blob is expected if DNS failed before submission. Reuse
            // the previous checkpoint without extending its lifetime.
            saved = job.hasResumeData && resumeData(for: job, quality: job.requested) != nil
        }
        job.interrupt(paused: paused, error: error, saved: saved)
        try save(job)
    }

    func pending(_ id: UUID) -> URL { file(id, "pending") }

    func stagePending(_ job: DownloadJob, from url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = pending(job.id)
        clearPending(job.id)
        try FileManager.default.moveItem(at: url, to: destination)
        do {
            #if canImport(UIKit)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: destination.path)
            #endif
            try save(job)
        } catch {
            clearPending(job.id)
            throw error
        }
    }

    func clearPending(_ id: UUID) { try? FileManager.default.removeItem(at: pending(id)) }

    func resumeData(for job: DownloadJob, quality: SoundQuality) -> Data? {
        let url = file(job.id, "resume")
        guard job.hasResumeData, job.requested == quality, job.quality != nil, job.source != nil,
              let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, let date = values.contentModificationDate,
              now().timeIntervalSince(date) < lifetime, let data = try? Data(contentsOf: url), Self.resumeURL(data) != nil else {
            clearResume(job.id)
            return nil
        }
        return data
    }

    func clearResume(_ id: UUID) { try? FileManager.default.removeItem(at: file(id, "resume")) }

    func remove(_ id: UUID) {
        clearPending(id)
        clearResume(id)
        try? FileManager.default.removeItem(at: file(id, "json"))
    }
}

enum DownloadResponse {
    static func accepts(status: Int, mime: String?, range: String?, resumed: Bool,
                        expected: Int64, bytes: Int, encoded: Bool) -> Bool {
        let type = mime?.lowercased() ?? ""
        guard bytes > 0, !type.contains("mpegurl"), !type.contains("playlist"),
              type.hasPrefix("audio/") || ["", "application/octet-stream", "binary/octet-stream",
                  "application/mp4", "application/x-download"].contains(type) else { return false }
        if status == 200 { return range == nil && (encoded || expected < 0 || expected == bytes) }
        guard resumed, status == 206, let range, range.hasPrefix("bytes ") else { return false }
        let parts = range.dropFirst(6).split(whereSeparator: { $0 == "-" || $0 == "/" })
        guard parts.count == 3, let start = Int(parts[0]), start >= 0, start < bytes,
              Int(parts[1]) == bytes - 1, Int(parts[2]) == bytes else { return false }
        return true
    }
}
