import Foundation
import WebKit

enum LXOutput {
    case ready([String: [String]])
    case audio(URL)
    case lyrics(String)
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

    private let timeout: Duration
    private let transport: LXTransport
    private let origin = URL(string: "https://lx.bearmusic.invalid/")
    private var webView: WKWebView?
    private var payload: [String: Any] = [:]
    private var action: String?
    private var result: CheckedContinuation<LXOutput, Error>?
    private var timer: Task<Void, Never>?
    private var validation: Task<Void, Never>?
    private var requests: [Int: Task<Void, Never>] = [:]
    private var requestCount = 0
    private var phase = "starting"

    init(timeout: Duration, transport: LXTransport) {
        self.timeout = timeout
        self.transport = transport
    }

    func run(_ definition: LXDefinition, request: [String: Any]?) async throws -> LXOutput {
        try Task.checkCancellation()
        action = request?["action"] as? String
        payload = ["script": definition.script, "metadata": definition.metadata]
        payload["request"] = request
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                result = continuation
                timer = Task { [weak self, timeout] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self?.finish(.failure(LXError.timeout))
                }
                let config = WKWebViewConfiguration()
                config.websiteDataStore = .nonPersistent()
                // This web view has no window. Suspending a detached page also
                // suspends the worker that must respond to the native caller.
                config.preferences.inactiveSchedulingPolicy = .none
                config.preferences.javaScriptCanOpenWindowsAutomatically = false
                config.userContentController.add(self, name: "lxEvent")
                let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
                webView = page
                page.navigationDelegate = self
                phase = "loading host"
                page.loadHTMLString(LXJavaScript.html, baseURL: origin)
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let url = navigationAction.request.url
        return !payload.isEmpty && (url == origin || url?.absoluteString == "about:blank") ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !payload.isEmpty, result != nil else { return }
        phase = "starting worker"
        evaluate(LXJavaScript.host, arguments: ["workerCode": LXJavaScript.worker, "payload": payload])
        payload = [:]
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(LXError.failed))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(LXError.failed))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(LXError.failed))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard result != nil, validation == nil, message.frameInfo.isMainFrame else { return }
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
            guard let text = event.text else { finish(.failure(LXError.failed)); return }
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
                  requests.count < 4, requestCount < 12 else { finish(.failure(LXError.failed)); return }
            requestCount += 1
            requests[id] = Task { [weak self, transport] in
                let response = try? await transport.perform(request)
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

    private func finish(_ outcome: Result<LXOutput, Error>) {
        guard let result else { return }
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
        webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "lxEvent")
        webView?.stopLoading()
        webView?.evaluateJavaScript("window.stopLX?.()", completionHandler: nil)
        webView = nil
        result.resume(with: outcome)
    }
}
