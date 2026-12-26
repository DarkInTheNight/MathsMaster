import SwiftUI
import WebKit

/// Reusable, auto-sizing offline math + Markdown view backed by bundled MathJax 3 (TeX + SVG).
///
/// - Transparent background, light/dark mode aware, native `-apple-system` typography.
/// - Zero flash of raw LaTeX before typeset.
/// - Dynamic height via `ResizeObserver` + post-typeset `WKScriptMessageHandler`: exact content height,
///   no clipped bottom lines, no giant empty whitespace, no nested vertical scrollbars.
/// - Display equations, code blocks, and tables scroll horizontally cleanly inside their container.
struct RichMathView: View {
    var content: String
    var mode: RichMathHTML.Mode = .cardHTML
    var style: RichMathHTML.Style = .chat
    var mediaFolder: URL?
    var fontSize: CGFloat = 16
    var selectable: Bool = false
    var isStreaming: Bool = false
    var minHeight: CGFloat = 24
    var onSelect: (String) -> Void = { _ in }

    @State private var height: CGFloat

    init(
        content: String,
        mode: RichMathHTML.Mode = .cardHTML,
        style: RichMathHTML.Style = .chat,
        mediaFolder: URL? = nil,
        fontSize: CGFloat = 16,
        selectable: Bool = false,
        isStreaming: Bool = false,
        minHeight: CGFloat = 24,
        onSelect: @escaping (String) -> Void = { _ in }
    ) {
        self.content = content
        self.mode = mode
        self.style = style
        self.mediaFolder = mediaFolder
        self.fontSize = fontSize
        self.selectable = selectable
        self.isStreaming = isStreaming
        self.minHeight = minHeight
        self.onSelect = onSelect
        self._height = State(initialValue: minHeight)
    }

    var body: some View {
        RichMathWebView(
            content: content,
            mode: mode,
            style: style,
            autoHeight: true,
            mediaFolder: mediaFolder,
            fontSize: fontSize,
            selectable: selectable,
            isStreaming: isStreaming,
            onHeight: { h in
                let target = max(minHeight, h)
                if abs(target - height) > 0.5 {
                    height = target
                }
            },
            onSelect: onSelect
        )
        .frame(height: height)
    }
}

/// Low-level `WKWebView` wrapper shared by `RichMathView` and `CardWebView`.
/// Loads the offline MathJax shell once and pushes content updates via `setContent(...)`.
struct RichMathWebView: UIViewRepresentable {
    var content: String
    var mode: RichMathHTML.Mode = .cardHTML
    var style: RichMathHTML.Style = .card
    var autoHeight: Bool = true
    var bottomPadding: CGFloat = 16
    var mediaFolder: URL?
    var fontSize: CGFloat = 17
    var selectable: Bool = false
    var isStreaming: Bool = false
    var scrollToSection: Int?
    var onHeight: (CGFloat) -> Void = { _ in }
    var onSelect: (String) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let c = context.coordinator
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(c.scheme, forURLScheme: "mm")
        if autoHeight {
            config.userContentController.add(WeakMathScriptHandler(c), name: "height")
        }
        config.userContentController.add(WeakMathScriptHandler(c), name: "line")

        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        if autoHeight {
            web.scrollView.isScrollEnabled = false
            web.scrollView.bounces = false
        }
        web.navigationDelegate = c
        c.web = web
        c.shellHTML = RichMathHTML.documentHTML(style: style, autoHeight: autoHeight, bottomPadding: Int(bottomPadding))
        web.loadHTMLString(c.shellHTML, baseURL: URL(string: "mm://app/"))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        let c = context.coordinator
        c.scheme.mediaFolder = mediaFolder
        c.onHeight = onHeight
        c.onSelect = onSelect

        let contentChanged = c.lastRawContent != content || c.lastMode != mode
        let rendered: String
        if contentChanged {
            c.lastRawContent = content
            c.lastMode = mode
            rendered = RichMathHTML.render(content, mode: mode)
        } else {
            rendered = c.pending
        }

        let changed = c.pending != rendered || c.fontSize != fontSize || c.selectable != selectable || c.wasStreaming != isStreaming
        if changed {
            let becameFinal = c.wasStreaming && !isStreaming
            c.pending = rendered
            c.fontSize = fontSize
            c.selectable = selectable
            c.wasStreaming = isStreaming
            c.scheduleFlush(immediate: !isStreaming || becameFinal || !c.hasFlushedOnce)
        }
        if let n = scrollToSection {
            if n != c.lastSection {
                c.lastSection = n
                c.scheduleScroll(to: n)
            }
        } else {
            c.lastSection = nil
            c.pendingScrollSection = nil
        }
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.teardown(web)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let scheme = CardSchemeHandler()
        weak var web: WKWebView?
        var shellHTML = ""
        var lastRawContent: String?
        var lastMode: RichMathHTML.Mode?
        var pending = ""
        var fontSize: CGFloat = 17
        var selectable = false
        var wasStreaming = false
        var hasFlushedOnce = false
        var lastSection: Int?
        var pendingScrollSection: Int?
        var onHeight: (CGFloat) -> Void = { _ in }
        var onSelect: (String) -> Void = { _ in }

        private var ready = false
        private var pendingWork: DispatchWorkItem?
        private var lastFlushTime: CFAbsoluteTime = 0

        func teardown(_ webView: WKWebView) {
            pendingWork?.cancel()
            pendingWork = nil
            ready = false
            webView.navigationDelegate = nil
            webView.configuration.userContentController.removeScriptMessageHandler(forName: "height")
            webView.configuration.userContentController.removeScriptMessageHandler(forName: "line")
        }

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

        func scheduleScroll(to section: Int) {
            if ready, hasFlushedOnce, let web {
                pendingScrollSection = nil
                web.evaluateJavaScript("scrollToSection(\(section))")
            } else {
                pendingScrollSection = section
            }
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
            guard ready, let web else { return }
            lastFlushTime = CFAbsoluteTimeGetCurrent()
            hasFlushedOnce = true
            let payload = (try? JSONSerialization.data(withJSONObject: [pending], options: []))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
            web.evaluateJavaScript("setContent(\(payload)[0], \(Int(fontSize)), \(selectable ? "true" : "false"), \(wasStreaming ? "true" : "false"))")
            if let section = pendingScrollSection {
                pendingScrollSection = nil
                web.evaluateJavaScript("scrollToSection(\(section))")
            }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            switch message.name {
            case "height":
                if let h = message.body as? Double { onHeight(CGFloat(h)) }
                else if let h = message.body as? Int { onHeight(CGFloat(h)) }
            case "line":
                if let text = message.body as? String { onSelect(text) }
            default:
                break
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            action.navigationType == .linkActivated ? .cancel : .allow
        }
    }

    /// Avoids the retain cycle `WKWebView` → `WKUserContentController` → `Coordinator`.
    final class WeakMathScriptHandler: NSObject, WKScriptMessageHandler {
        weak var target: WKScriptMessageHandler?
        init(_ target: WKScriptMessageHandler) { self.target = target }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(controller, didReceive: message)
        }
    }
}
