import SwiftUI
import WebKit

/// B2 Single-WebView transcript for `CardThreadView`: renders the entire chat conversation,
/// live streaming reply, quoted chips, handwriting thumbnails, and MathJax-rendered card proposals
/// inside ONE auto-scrolling `WKWebView` using the bundled offline MathJax 3 engine.
struct ThreadTranscriptWebView: UIViewRepresentable {
    enum Action: Equatable {
        case apply(proposalId: String)
        case applyAll(messageId: String)
        case addCard(proposalId: String)
        case dismiss(proposalId: String)
        case undoApplied(proposalId: String)
        case undoAdded(proposalId: String)
        case keepTalking(proposalId: String)
    }

    let payload: ThreadTranscriptHTML.Payload
    var mediaFolder: URL?
    var attachmentsFolder: URL?
    var onAction: (Action) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let c = context.coordinator
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(c.scheme, forURLScheme: "mm")
        config.userContentController.add(WeakTranscriptHandler(c), name: "action")

        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        web.navigationDelegate = c
        c.web = web
        c.shellHTML = ThreadTranscriptHTML.documentHTML()
        web.loadHTMLString(c.shellHTML, baseURL: URL(string: "mm://app/"))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        let c = context.coordinator
        c.scheme.mediaFolder = mediaFolder
        c.scheme.attachmentsFolder = attachmentsFolder
        c.onAction = onAction

        let isStreaming = payload.liveKind == ThreadTranscriptHTML.LiveState.Kind.streaming.rawValue
        let becameFinal = c.wasStreaming && !isStreaming
        if c.lastPayload != payload {
            c.lastPayload = payload
            c.wasStreaming = isStreaming
            c.scheduleFlush(immediate: !isStreaming || becameFinal || !c.hasFlushedOnce)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let scheme = CardSchemeHandler()
        weak var web: WKWebView?
        var shellHTML = ""
        var lastPayload: ThreadTranscriptHTML.Payload?
        var wasStreaming = false
        var hasFlushedOnce = false
        var onAction: (Action) -> Void = { _ in }

        private var ready = false
        private var pendingWork: DispatchWorkItem?
        private var lastFlushTime: CFAbsoluteTime = 0

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            flushNow()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            ready = false
            hasFlushedOnce = false
            guard !shellHTML.isEmpty else { return }
            webView.loadHTMLString(shellHTML, baseURL: URL(string: "mm://app/"))
        }

        func scheduleFlush(immediate: Bool) {
            pendingWork?.cancel()
            pendingWork = nil
            guard ready else { return }

            let now = CFAbsoluteTimeGetCurrent()
            if immediate || (now - lastFlushTime) >= 0.12 {
                flushNow()
                return
            }
            let delay = max(0.02, 0.12 - (now - lastFlushTime))
            let work = DispatchWorkItem { [weak self] in self?.flushNow() }
            pendingWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }

        func flushNow() {
            guard ready, let web, let payload = lastPayload else { return }
            lastFlushTime = CFAbsoluteTimeGetCurrent()
            hasFlushedOnce = true
            let json = ThreadTranscriptHTML.encodePayloadJSON(payload)
            web.evaluateJavaScript("updateTranscript(\(json))")
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "action",
                  let dict = message.body as? [String: Any],
                  let type = dict["type"] as? String else { return }
            let proposalId = dict["proposalId"] as? String ?? ""
            let messageId = dict["messageId"] as? String ?? ""
            switch type {
            case "apply": onAction(.apply(proposalId: proposalId))
            case "applyAll": onAction(.applyAll(messageId: messageId))
            case "addCard": onAction(.addCard(proposalId: proposalId))
            case "dismiss": onAction(.dismiss(proposalId: proposalId))
            case "undoApplied": onAction(.undoApplied(proposalId: proposalId))
            case "undoAdded": onAction(.undoAdded(proposalId: proposalId))
            case "keepTalking": onAction(.keepTalking(proposalId: proposalId))
            default: break
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            action.navigationType == .linkActivated ? .cancel : .allow
        }
    }

    private final class WeakTranscriptHandler: NSObject, WKScriptMessageHandler {
        weak var target: WKScriptMessageHandler?
        init(_ target: WKScriptMessageHandler) { self.target = target }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(controller, didReceive: message)
        }
    }
}
