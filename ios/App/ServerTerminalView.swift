import Serverctl
import SwiftUI
import UIKit
import WebKit

/// Bondtun's terminal page (terminal/terminal.html) joined to something running
/// on the server: the shell, or a button's output (view only).
struct ServerTerminalView: UIViewRepresentable {
    let client: ServerctlClient
    /// nil: the terminal. Otherwise the button whose output to show.
    let button: String?

    func makeCoordinator() -> Pipe { Pipe(client: client, button: button) }

    func makeUIView(context: Context) -> WKWebView {
        let setup = WKWebViewConfiguration()
        setup.websiteDataStore = .nonPersistent()
        setup.userContentController.add(context.coordinator, name: "bt")
        let web = WKWebView(frame: .zero, configuration: setup)
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = UIColor(red: 0.055, green: 0.067, blue: 0.086, alpha: 1)
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.web = web
        context.coordinator.load()
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    static func dismantleUIView(_ web: WKWebView, coordinator: Pipe) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "bt")
        coordinator.stop()
    }

    @MainActor
    final class Pipe: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        private struct Message: Decodable {
            let t: String
            var d: String?
            var c: Int?
            var r: Int?
        }

        weak var web: WKWebView?
        private let client: ServerctlClient
        private let button: String?
        private var stream: ServerctlStream?
        private var started = false
        private var stopped = false
        /// One piece of output at a time: the next is read once this one is on screen.
        private let shown = DispatchSemaphore(value: 0)
        private let typing = DispatchQueue(label: "bondtun.server.typing")

        init(client: ServerctlClient, button: String?) {
            self.client = client
            self.button = button
        }

        func load() {
            guard let url = Bundle.main.url(forResource: "terminal", withExtension: "html"),
                  let page = try? String(contentsOf: url, encoding: .utf8) else { return }
            web?.loadHTMLString(page, baseURL: nil)
        }

        func stop() {
            stopped = true
            stream?.close()
            shown.signal()
        }

        private func js(_ call: String, _ text: String) {
            // JSON is a safe way to write any text as a JavaScript string
            guard let d = try? JSONEncoder().encode(text) else { return }
            web?.evaluateJavaScript("bt.\(call)(\(String(decoding: d, as: UTF8.self)))", completionHandler: nil)
        }

        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let text = message.body as? String,
                  let m = try? JSONDecoder().decode(Message.self, from: Data(text.utf8)) else { return }
            switch m.t {
            case "size": size(m.c ?? 80, m.r ?? 24)
            case "ack": shown.signal()
            case "in":
                guard let s = stream, let d = m.d.flatMap({ Data(base64Encoded: $0) }) else { return }
                typing.async { try? s.write(d) }
            case "copy": UIPasteboard.general.string = m.d
            case "paste": if let s = UIPasteboard.general.string { js("paste", s) }
            default: break
            }
        }

        private func size(_ cols: Int, _ rows: Int) {
            if let s = stream {
                if button == nil { typing.async { s.resize(cols, rows: rows) } }
                return
            }
            guard !started else { return }
            started = true
            if button != nil { web?.evaluateJavaScript("bt.view()", completionHandler: nil) }
            let client = client, button = button
            Task {
                do {
                    let s = try await Task.detached {
                        if let button { return try client.run(button) }
                        return try client.shell(cols, rows: rows)
                    }.value
                    if stopped { s.close(); return }
                    stream = s
                    read(s)
                } catch {
                    js("end", "Couldn't start: \(error.localizedDescription)")
                }
            }
        }

        private func read(_ s: ServerctlStream) {
            let shown = shown
            Thread.detachNewThread { [weak self] in
                while let d = try? s.read() {
                    let text = d.base64EncodedString()
                    DispatchQueue.main.async { self?.js("out", text) }
                    shown.wait()
                }
                let why = s.result()
                DispatchQueue.main.async { self?.js("end", why.isEmpty ? "— finished —" : "— \(why) —") }
            }
        }

        // The page only ever shows itself.
        func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
        }

        /// iOS threw the page away to save memory. The terminal starts over; a
        /// button is never run a second time.
        func webViewWebContentProcessDidTerminate(_ web: WKWebView) {
            stream?.close()
            shown.signal()
            guard button == nil, !stopped else { return }
            stream = nil
            started = false
            load()
        }
    }
}
