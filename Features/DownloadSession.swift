#if canImport(UIKit)
import Foundation

/// The named session is reserved for direct cloud CDN offers. Untrusted
/// providers use a separate session that asks us before *each* redirected GET,
/// including resumed requests. Both delegates run on the main queue
/// so that a completed temporary file can be moved before the callback returns,
/// and a finished-events notification cannot overtake the corresponding jobs.
@MainActor
final class DownloadSession: NSObject, URLSessionDownloadDelegate, DownloadScheduling {
    static let identifier = "com.xiaoxiong.music.downloads"
    private weak var owner: DownloadStore?
    private let limit: Int
    private let transport: LXTransport
    private var redirects: [UUID: Int] = [:]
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

    private lazy var controlled: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 600
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    init(owner: DownloadStore, limit: Int, transport: LXTransport = .live) {
        self.owner = owner
        self.limit = limit
        self.transport = transport
    }

    func reconnect(_ tokens: Set<UUID>) {
        session.getAllTasks { [weak self] tasks in
            Task { @MainActor in
                guard let self else { return }
                for case let task as URLSessionDownloadTask in tasks {
                    guard let token = Self.token(task), let url = task.originalRequest?.url ?? task.currentRequest?.url,
                          self.owner?.acceptsSystemTask(token, url: url) == true else {
                        task.cancel()
                        continue
                    }
                    if let current = task.currentRequest?.url, !self.permits(task, in: self.session, token: token, url: current) {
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

    private func permits(_ task: URLSessionTask, in driver: URLSession, token: UUID, url: URL) -> Bool {
        if driver === controlled { return running[token] === task }
        return driver === session && owner?.acceptsSystemTask(token, url: url) == true
    }

    func start(_ token: UUID, url: URL, resume: Data?, managed: Bool) {
        let driver = managed ? session : controlled
        let task = resume.map { driver.downloadTask(withResumeData: $0) } ?? driver.downloadTask(with: url)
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
                                        data: resume, error: CancellationError(), paused: true, failedURL: task.response?.url)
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
        redirects[token] = nil
        failed[token] = nil
        if let url = received.removeValue(forKey: token) { try? FileManager.default.removeItem(at: url) }
    }

    nonisolated private static func token(_ task: URLSessionTask) -> UUID? {
        task.taskDescription.flatMap(UUID.init(uuidString:))
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                                completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let token = Self.token(task) else { completionHandler(nil); return }
        Task { @MainActor in
            guard session === self.controlled, self.running[token] === task else { completionHandler(nil); return }
            let hop = self.redirects[token, default: 0]
            self.redirects[token] = hop + 1
            do {
                let next = try await DownloadRedirect.request(response, hop: hop, transport: self.transport,
                                                              original: task.currentRequest)
                completionHandler(self.running[token] === task && !self.pausing.contains(token) ? next : nil)
            } catch {
                if self.running[token] === task { self.failed[token] = error }
                completionHandler(nil)
            }
        }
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
            guard let url = downloadTask.response?.url ?? downloadTask.currentRequest?.url,
                  permits(downloadTask, in: session, token: token, url: url) else {
                failed[token] = LXError.blocked
                downloadTask.cancel()
                return
            }
            guard count <= limit, total <= limit,
                  (downloadTask.response?.expectedContentLength ?? -1) <= Int64(limit) else {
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
            guard let url = downloadTask.response?.url,
                  permits(downloadTask, in: session, token: token, url: url) else {
                failed[token] = LXError.blocked
                return
            }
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
                                  error: failed[token] ?? error ?? DownloadFailure.incomplete,
                                  failedURL: response?.url ?? task.currentRequest?.url)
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

    func preflight(_ origin: URL) async throws -> HTTPURLResponse {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: LXSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: origin, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        let (_, raw) = try await session.bytes(for: request)
        guard let http = raw as? HTTPURLResponse else { throw DownloadFailure.badSource }
        return http
    }
}
#endif
