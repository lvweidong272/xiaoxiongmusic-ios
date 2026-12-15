#if canImport(UIKit)
import Foundation

/// A single named session for the app. Its delegate runs on the main queue
/// so that a completed temporary file can be moved before the callback returns,
/// and a finished-events notification cannot overtake the corresponding jobs.
@MainActor
final class DownloadSession: NSObject, URLSessionDownloadDelegate, DownloadScheduling {
    static let identifier = "com.xiaoxiong.music.downloads"
    private weak var owner: DownloadStore?
    private let limit: Int
    private var running: [UUID: URLSessionDownloadTask] = [:]
    private var received: [UUID: URL] = [:]
    private var failed: [UUID: Error] = [:]
    private var pausing = Set<UUID>()
    private var cancellationData: [UUID: Data] = [:]
    private var handlers: [() -> Void] = []
    private var finishedEvents = false
    private var processing = 0

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.waitsForConnectivity = true
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = 7 * 24 * 60 * 60
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    init(owner: DownloadStore, limit: Int) {
        self.owner = owner
        self.limit = limit
    }

    func reconnect(_ tokens: Set<UUID>) {
        session.getAllTasks { [weak self] tasks in
            Task { @MainActor in
                guard let self else { return }
                for case let task as URLSessionDownloadTask in tasks {
                    guard let token = Self.token(task), self.owner?.accepts(token) == true else {
                        task.cancel()
                        continue
                    }
                    self.running[token] = task
                    if task.state == .suspended { task.resume() }
                }
                self.owner?.restoreMissing(tokens.subtracting(self.running.keys))
            }
        }
    }

    func start(_ token: UUID, url: URL, resume: Data?) {
        let task = resume.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
        task.taskDescription = token.uuidString
        running[token] = task
        task.resume()
    }

    func pause(_ token: UUID) -> Bool {
        guard let task = running[token] else { return false }
        pausing.insert(token)
        task.cancel(byProducingResumeData: { [weak self] data in
            Task { @MainActor in
                guard let self, self.pausing.remove(token) != nil else { return }
                let resume = data ?? self.cancellationData[token]
                self.cancellationData[token] = nil
                self.running[token] = nil
                self.discard(token)
                self.owner?.interrupted(token, status: (task.response as? HTTPURLResponse)?.statusCode,
                                        data: resume, error: CancellationError(), paused: true)
                self.drain()
            }
        })
        return true
    }

    func cancel(_ token: UUID) {
        pausing.remove(token)
        cancellationData[token] = nil
        running.removeValue(forKey: token)?.cancel()
        discard(token)
        drain()
    }

    private func discard(_ token: UUID) {
        failed[token] = nil
        if let url = received.removeValue(forKey: token) { try? FileManager.default.removeItem(at: url) }
    }

    nonisolated private static func token(_ task: URLSessionTask) -> UUID? {
        task.taskDescription.flatMap(UUID.init(uuidString:))
    }

    nonisolated func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                                completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        LXSessionDelegate().urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                                completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten count: Int64,
                                totalBytesExpectedToWrite total: Int64) {
        guard let token = Self.token(downloadTask) else { return }
        MainActor.assumeIsolated {
            guard count <= limit, total <= limit else {
                failed[token] = DownloadFailure.large
                downloadTask.cancel()
                return
            }
            owner?.progress(token, bytes: Int(count), total: total > 0 ? Int(total) : nil)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didResumeAtOffset offset: Int64, expectedTotalBytes total: Int64) {
        guard let token = Self.token(downloadTask) else { return }
        MainActor.assumeIsolated {
            owner?.progress(token, bytes: Int(offset), total: total > 0 ? Int(total) : nil, reset: true)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        guard let token = Self.token(downloadTask) else { return }
        MainActor.assumeIsolated {
            guard owner?.accepts(token) == true, !pausing.contains(token) else { return }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            do {
                try FileManager.default.moveItem(at: location, to: file)
                received[token] = file
            } catch { failed[token] = error }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let token = Self.token(task) else { return }
        MainActor.assumeIsolated {
            running[token] = nil
            let resume = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            if pausing.contains(token) {
                cancellationData[token] = resume
                return
            }
            defer { discard(token) }
            guard let owner, owner.accepts(token) else { return }
            let response = task.response as? HTTPURLResponse
            if failed[token] == nil, error == nil, let response, let file = received.removeValue(forKey: token) {
                owner.received(token, file: file, response: response)
            } else {
                owner.interrupted(token, status: response?.statusCode, data: failed[token] == nil ? resume : nil,
                                  error: failed[token] ?? error ?? DownloadFailure.incomplete)
            }
        }
    }

    func handle(_ handler: @escaping () -> Void) {
        handlers.append(handler)
        drain()
    }

    func beginProcessing() { processing += 1 }
    func endProcessing() { processing -= 1; drain() }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            finishedEvents = true
            drain()
        }
    }

    private func drain() {
        guard finishedEvents, !handlers.isEmpty, processing == 0, pausing.isEmpty else { return }
        finishedEvents = false
        let pending = handlers
        handlers.removeAll()
        for handler in pending { handler() }
    }

    func target(_ origin: URL, using transport: LXTransport) async throws -> URL {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: LXSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var target = try await transport.checkedURL(origin.absoluteString)
        for hop in 0...3 {
            let request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            let (_, raw) = try await session.bytes(for: request)
            guard let http = raw as? HTTPURLResponse else { throw DownloadFailure.badSource }
            if http.statusCode == 200 { return target }
            guard (300...399).contains(http.statusCode), hop < 3 else {
                throw DownloadHTTPError(status: http.statusCode)
            }
            target = try await transport.checkedRedirect(http)
        }
        throw LXError.blocked
    }
}
#endif
