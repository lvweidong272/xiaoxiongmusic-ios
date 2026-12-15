import Foundation
import WebKit
#if canImport(UIKit)
import UIKit
#endif

enum LXOutput {
    case ready([String: [String]])
    case audio(URL)
    case lyrics(String)
}

/// Reuse WebKit's volatile data store only for one installed source. Every
/// action still has a fresh page, script bridge, worker and cancellation scope.
@MainActor
final class LXWebSession {
    lazy var dataStore = WKWebsiteDataStore.nonPersistent()
    #if targetEnvironment(simulator)
    // Another source's page says nothing about this ephemeral store's readiness.
    fileprivate var realHostReady = false
    #endif
}

/// One job owns its page, worker, timer and network requests. A bad script can be
/// terminated without waiting for its JS event loop or invalidating another song.
@MainActor
final class LXInvocation: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private struct Event: Decodable {
        let kind: String
        let sources: [String: [String]]?
        let text: String?
        let id: Int?
        let request: LXRequest?
    }

    #if targetEnvironment(simulator)
    private static let coldHostTimeout: Duration = .seconds(90)
    private let usesDefaultHostTimeout: Bool
    #endif

    private let timeout: Duration
    private let hostTimeout: Duration
    private let budgetEnd: ContinuousClock.Instant?
    private let session: LXWebSession
    private let transport: LXTransport
    private let origin = URL(string: "https://lx.bearmusic.invalid/")
    private var webView: WKWebView?
    private var payload: [String: Any] = [:]
    private var action: String?
    private var result: CheckedContinuation<LXOutput, Error>?
    private var timer: Task<Void, Never>?
    private var startup: Task<Void, Never>?
    private var retriedHost = false
    private let launch: (@MainActor (WKWebView, URL?) -> Void)?
    private var validation: Task<Void, Never>?
    private var requests: [Int: Task<Void, Never>] = [:]
    private var requestCount = 0
    private(set) var failureStatus: Int?
    private var requestFailure: LXError?
    private var phase = "starting"

    init(timeout: Duration, transport: LXTransport, session: LXWebSession? = nil,
         hostTimeout: Duration? = nil, budgetEnd: ContinuousClock.Instant? = nil,
         launch: (@MainActor (WKWebView, URL?) -> Void)? = nil) {
        self.timeout = timeout
        self.budgetEnd = budgetEnd
        let webSession = session ?? LXWebSession()
        self.session = webSession
        // On an idle device the local document loads in milliseconds. A cold
        // Simulator may have to schedule WebContent and Network processes first.
        // Never charge that startup time to the script's execution budget.
        #if targetEnvironment(simulator)
        usesDefaultHostTimeout = hostTimeout == nil
        self.hostTimeout = hostTimeout ?? (webSession.realHostReady ? .seconds(60) : Self.coldHostTimeout)
        #else
        self.hostTimeout = hostTimeout ?? min(timeout, .seconds(8))
        #endif
        self.transport = transport
        self.launch = launch
    }

    func run(_ definition: LXDefinition, request: [String: Any]?) async throws -> LXOutput {
        try Task.checkCancellation()
        action = request?["action"] as? String
        payload = ["script": definition.script, "metadata": definition.metadata]
        payload["request"] = request
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                result = continuation
                armDeadline(hostTimeout)
                loadHost()
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    private func armDeadline(_ duration: Duration) {
        timer?.cancel()
        let deadline = ContinuousClock.now.advanced(by: duration)
        // Host startup, host restart and worker execution share the caller's
        // absolute budget. Standalone installation keeps its cold-host allowance.
        let stop = min(deadline, budgetEnd ?? deadline)
        timer = Task { [weak self] in
            do { try await Task.sleep(until: stop, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.finish(.failure(LXError.timeout))
        }
    }

    private func loadHost() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = session.dataStore
        config.preferences.inactiveSchedulingPolicy = .none
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.userContentController.add(self, name: "lxEvent")
        let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        webView = page
        page.navigationDelegate = self
        #if canImport(UIKit)
        attachToForegroundWindow(page)
        #endif
        phase = "loading host"
        // Recreate a stalled, empty WebKit host at most once.
        // Never replay an executed worker or issue a duplicate script request.
        if !retriedHost {
            startup = Task { [weak self, weak page, hostTimeout] in
                do { try await Task.sleep(for: min(.seconds(5), hostTimeout / 2)) } catch { return }
                guard let self, let page, self.webView === page, !self.payload.isEmpty else { return }
                // Do not tear down a still-loading WebContent process. Retrying
                // from scratch on a slow simulator makes the cold start worse.
                guard !page.isLoading, page.url != self.origin else { return }
                self.retryHostOrFail()
            }
        }
        if let launch { launch(page, origin) }
        else { page.loadHTMLString(LXJavaScript.html, baseURL: origin) }
    }

    #if canImport(UIKit)
    private func attachToForegroundWindow(_ page: WKWebView) {
        // A detached WebContent process can be suspended before its first navigation.
        // Keep the empty document behind the app without creating or activating a window.
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive &&
                            $0.session.role == .windowApplication && $0.keyWindow != nil })?.keyWindow else { return }
        page.isOpaque = false
        page.backgroundColor = .clear
        page.scrollView.backgroundColor = .clear
        page.alpha = 0.01
        page.isHidden = false
        page.isUserInteractionEnabled = false
        page.isAccessibilityElement = false
        page.accessibilityElementsHidden = true
        window.insertSubview(page, at: 0)
    }
    #endif

    private func retryHostOrFail() {
        guard result != nil else { return }
        guard !retriedHost, !payload.isEmpty else { finish(.failure(LXError.failed)); return }
        retriedHost = true
        releaseHost()
        #if targetEnvironment(simulator)
        // A replacement may need a fresh WebContent process even on a warm store.
        // Explicit deadlines and the device budget remain shared across attempts.
        if usesDefaultHostTimeout { armDeadline(Self.coldHostTimeout) }
        #endif
        loadHost()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let url = navigationAction.request.url
        return self.webView === webView && !payload.isEmpty &&
            (url == origin || url?.absoluteString == "about:blank") ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard self.webView === webView, !payload.isEmpty, result != nil else { return }
        startup?.cancel()
        #if targetEnvironment(simulator)
        if launch == nil { session.realHostReady = true }
        #endif
        armDeadline(timeout)
        phase = "starting worker"
        evaluate(LXJavaScript.host, arguments: ["workerCode": LXJavaScript.worker, "payload": payload])
        payload = [:]
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if self.webView === webView { retryHostOrFail() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if self.webView === webView { retryHostOrFail() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if self.webView === webView { retryHostOrFail() }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard result != nil, validation == nil, message.frameInfo.isMainFrame, message.webView === webView else { return }
        guard let body = message.body as? String, body.utf8.count <= 1_100_000,
              let event = try? JSONDecoder().decode(Event.self, from: Data(body.utf8)) else {
            finish(.failure(LXError.failed))
            return
        }
        switch event.kind {
        case "ready" where action == nil:
            let supported = LXDefinition.supported(event.sources ?? [:])
            finish(supported.isEmpty ? .failure(LXError.incompatible) : .success(.ready(supported)))
        case "audio" where action == "musicUrl":
            guard let text = event.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                finish(.failure(LXError.noAudio))
                return
            }
            validation = Task { [weak self, transport] in
                do {
                    let url = try await transport.checkedURL(text)
                    self?.finish(.success(.audio(url)))
                } catch {
                    self?.finish(.failure(error))
                }
            }
        case "lyrics" where action == "lyric":
            if let text = event.text, text.utf8.count <= 524_288,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finish(.success(.lyrics(text)))
            } else { finish(.failure(LXError.unavailableLyrics)) }
        case "http":
            phase = "network request"
            guard let id = event.id, let request = event.request, requests[id] == nil,
                  requests.count < LXJavaScript.parallelLimit, requestCount < LXJavaScript.requestLimit else { finish(.failure(LXError.failed)); return }
            requestCount += 1
            requests[id] = Task { [weak self, transport] in
                let response: LXResponse?
                do {
                    let received = try await transport.perform(request, fromWorker: true)
                    try Task.checkCancellation()
                    if received.statusCode >= 400 { self?.failureStatus = received.statusCode }
                    if [408, 504].contains(received.statusCode) { self?.requestFailure = .timeout }
                    else if received.statusCode == 429 || received.statusCode >= 500 { self?.requestFailure = .network }
                    response = received
                } catch {
                    guard !Task.isCancelled else { return }
                    if let failure = LXError.networkFailure(error) ?? (error as? LXError), let self {
                        self.requestFailure = (self.requestFailure ?? .unavailable).retaining(failure)
                    }
                    response = nil
                }
                guard !Task.isCancelled, let self, self.result != nil else { return }
                self.requests[id] = nil
                var reply: [String: Any] = ["id": id]
                if let response {
                    reply["response"] = ["statusCode": response.statusCode, "statusMessage": response.statusMessage,
                                         "headers": response.headers, "body": response.body] as [String: Any]
                }
                self.evaluate(LXJavaScript.reply, arguments: ["message": reply])
                self.phase = "response sent"
            }
        case "cancel":
            if let id = event.id { requests.removeValue(forKey: id)?.cancel() }
        case "incompatible":
            finish(.failure(LXError.incompatible))
        default:
            finish(.failure(action == "lyric" ? LXError.unavailableLyrics : LXError.failed))
        }
    }

    private func evaluate(_ code: String, arguments: [String: Any]) {
        webView?.callAsyncJavaScript(code, arguments: arguments, in: nil, in: .page) { [weak self] result in
            if case .failure = result { self?.finish(.failure(LXError.failed)) }
            else if self?.phase == "starting worker" { self?.phase = "waiting for worker" }
        }
    }

    private func finish(_ output: Result<LXOutput, Error>) {
        guard let result else { return }
        // Let the script try its own fallbacks. Recover the native error only
        // when the worker ultimately reports failure or empty lyrics.
        var outcome = output
        if case .failure(let error) = output, let requestFailure,
           let reason = error as? LXError, reason == .failed || reason == .unavailableLyrics || reason == .noAudio {
            outcome = .failure(requestFailure)
        }
        #if DEBUG
        if case .failure(let error) = outcome, let reason = error as? LXError {
            print("LX stage: \(phase), operation=\(action ?? "install"), result=\(reason)")
        }
        #endif
        self.result = nil
        timer?.cancel()
        validation?.cancel()
        for request in requests.values { request.cancel() }
        requests.removeAll()
        releaseHost()
        result.resume(with: outcome)
    }

    private func releaseHost() {
        startup?.cancel()
        startup = nil
        webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "lxEvent")
        webView?.stopLoading()
        if payload.isEmpty { webView?.evaluateJavaScript("window.stopLX?.()", completionHandler: nil) }
        #if canImport(UIKit)
        webView?.removeFromSuperview()
        #endif
        webView = nil
    }
}
