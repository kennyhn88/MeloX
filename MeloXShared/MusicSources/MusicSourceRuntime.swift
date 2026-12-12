import Foundation
import WebKit

/// Each evaluation runs in a disposable worker with no DOM, host bindings, or network access.
@MainActor
final class MusicSourceRuntime: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private var loading: CheckedContinuation<Void, Error>?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { continuation in
            loading = continuation
            webView.loadHTMLString("""
                <!doctype html><meta http-equiv="Content-Security-Policy"
                content="default-src 'none'; worker-src blob:; connect-src 'none'; script-src 'none'">
                """, baseURL: nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(MusicSourceError("PLUGIN"))) }

    private func finish(_ result: Result<Void, Error>) {
        loading?.resume(with: result)
        loading = nil
    }

    func evaluate(script: String, method: String, arguments: [Any]) async throws -> [String: Any] {
        let output = try await webView.callAsyncJavaScript("""
            const url = URL.createObjectURL(new Blob([source, "\\n", runner], {type: 'text/javascript'}));
            const worker = new Worker(url);
            try {
                return await new Promise((resolve, reject) => {
                    const timer = setTimeout(() => reject(Error('TIMEOUT')), 4000);
                    worker.onmessage = event => { clearTimeout(timer); resolve(event.data); };
                    worker.onerror = () => { clearTimeout(timer); reject(Error('PLUGIN')); };
                    worker.postMessage({method, args});
                });
            } finally { worker.terminate(); URL.revokeObjectURL(url); }
            """, arguments: ["source": script, "runner": Self.workerRunner, "method": method, "args": arguments],
            in: nil, contentWorld: .defaultClient)
        return try Self.parseReply(output)
    }

    /// Starts a worker that stays alive across turns, for scripts whose
    /// methods suspend on host fetches (LX compatibility scripts: the handler
    /// keeps its pending callbacks in the worker heap between `onResponse`
    /// turns). The one-shot `evaluate` discards the worker after each turn,
    /// so it cannot drive those scripts. Call `stopWorker` when done.
    func startWorker(script: String) async throws {
        _ = try await webView.callAsyncJavaScript("""
            const url = URL.createObjectURL(new Blob([source, "\\n", runner], {type: 'text/javascript'}));
            globalThis.__musicWorker = new Worker(url);
            globalThis.__musicWorkerUrl = url;
            return 'started';
            """, arguments: ["source": script, "runner": Self.workerRunner],
            in: nil, contentWorld: .defaultClient)
    }

    /// One turn against the worker started by `startWorker`: posts the call
    /// and awaits its single reply (4 s per turn; network waits happen on
    /// the host between turns, so they are not bounded by this timer).
    func callWorker(method: String, arguments: [Any]) async throws -> [String: Any] {
        let output = try await webView.callAsyncJavaScript("""
            return await new Promise((resolve, reject) => {
                const worker = globalThis.__musicWorker;
                if (!worker) { reject(Error('PLUGIN')); return; }
                const timer = setTimeout(() => reject(Error('TIMEOUT')), 4000);
                worker.onmessage = event => { clearTimeout(timer); resolve(event.data); };
                worker.onerror = () => { clearTimeout(timer); reject(Error('PLUGIN')); };
                worker.postMessage({method, args});
            });
            """, arguments: ["method": method, "args": arguments],
            in: nil, contentWorld: .defaultClient)
        return try Self.parseReply(output)
    }

    /// Terminates the session worker started by `startWorker`. Best effort:
    /// a missing worker is not an error.
    func stopWorker() async {
        _ = try? await webView.callAsyncJavaScript("""
            if (globalThis.__musicWorker) { globalThis.__musicWorker.terminate(); globalThis.__musicWorker = null; }
            if (globalThis.__musicWorkerUrl) { URL.revokeObjectURL(globalThis.__musicWorkerUrl); globalThis.__musicWorkerUrl = null; }
            return 'stopped';
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
    }

    /// The worker-side runner shared by `evaluate` and the session worker.
    /// Plugin methods are awaited: native plugins return synchronously (the
    /// await is a no-op), while LX shim methods return promises that settle
    /// when the handler needs the host or finishes.
    private static let workerRunner = """
        self.onmessage = async function(event) {
            try {
                const value = await sourcePlugin[event.data.method](...event.data.args);
                self.postMessage(JSON.stringify(value));
            } catch (_) { self.postMessage('{"error":"PLUGIN"}'); }
        };
        """

    private static func parseReply(_ output: Any?) throws -> [String: Any] {
        guard let string = output as? String, string.utf8.count <= 4_194_304,
              let object = try JSONSerialization.jsonObject(with: Data(string.utf8)) as? [String: Any] else {
            throw MusicSourceError("INVALID_RESPONSE")
        }
        return object
    }
}
