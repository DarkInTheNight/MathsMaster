import SwiftUI
import WebKit

/// Card HTML + MathJax inside a chat bubble or panel: reports its own height (so it sits in a normal scrolling list),
/// and optionally lets you tap a line (a sentence between line breaks, a list item or a display equation) to quote it.
/// Uses the same bundled MathJax and `mm://` scheme as `CardWebView`, but its own page, so the card renderer stays untouched.
struct RichHTMLView: UIViewRepresentable {
    var html: String
    var mediaFolder: URL?
    var fontSize: CGFloat = 18
    /// Tapping a line calls `onSelect` with its source text (including `\( \)`), and highlights it.
    var selectable = false
    var onHeight: (CGFloat) -> Void = { _ in }
    var onSelect: (String) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let c = context.coordinator
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(c.scheme, forURLScheme: "mm")
        config.userContentController.add(WeakScriptHandler(c), name: "height")
        config.userContentController.add(WeakScriptHandler(c), name: "line")
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.navigationDelegate = c
        c.web = web
        web.loadHTMLString(Self.page, baseURL: URL(string: "mm://app/"))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        let c = context.coordinator
        c.scheme.mediaFolder = mediaFolder
        c.onHeight = onHeight
        c.onSelect = onSelect
        let safe = CardText.sanitize(html)
        if c.pending != safe || c.fontSize != fontSize || c.selectable != selectable {
            c.pending = safe
            c.fontSize = fontSize
            c.selectable = selectable
            c.flush()
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let scheme = CardSchemeHandler()
        weak var web: WKWebView?
        var pending = ""
        var fontSize: CGFloat = 18
        var selectable = false
        var onHeight: (CGFloat) -> Void = { _ in }
        var onSelect: (String) -> Void = { _ in }
        private var ready = false

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            flush()
        }

        func flush() {
            guard ready, let web else { return }
            let payload = (try? JSONSerialization.data(withJSONObject: [pending], options: [])).flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
            web.evaluateJavaScript("setContent(\(payload)[0], \(Int(fontSize)), \(selectable))")
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            switch message.name {
            case "height":
                if let h = message.body as? Double { onHeight(CGFloat(h)) }
                else if let h = message.body as? Int { onHeight(CGFloat(h)) }
            case "line":
                if let text = message.body as? String { onSelect(text) }
            default: break
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            action.navigationType == .linkActivated ? .cancel : .allow
        }
    }

    /// Avoids the retain cycle web view → content controller → handler.
    final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
        weak var target: WKScriptMessageHandler?
        init(_ target: WKScriptMessageHandler) { self.target = target }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(controller, didReceive: message)
        }
    }

    static let page = """
    <!doctype html><html><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <style>
      :root { color-scheme: light dark; }
      html { -webkit-text-size-adjust: none; overflow: hidden; }
      body { margin: 0; padding: 2px 2px 4px; font: 18px/1.5 "Latin Modern Roman", "Times New Roman", Georgia, serif;
             color: #1c1b19; background: transparent; overflow-wrap: anywhere; overflow: hidden; -webkit-touch-callout: none; }
      @media (prefers-color-scheme: dark) { body { color: #f2f1ee; } }
      svg { max-width: 100%; height: auto; }
      img { max-width: 100%; }
      mjx-container { color: inherit; }
      mjx-container[display="true"] { overflow-x: auto; overflow-y: hidden; padding: 2px 0; }
      b { font-weight: 700; }
      ul, ol { padding-left: 1.4em; margin: 0.3em 0; }
      #c > :first-child { margin-top: 0; } #c > :last-child { margin-bottom: 0; }
      .sel-on .ln { cursor: pointer; border-radius: 6px; box-decoration-break: clone; -webkit-box-decoration-break: clone; padding: 1px 3px; margin: 0 -3px; }
      .sel-on .ln:active, .ln.sel { background: rgba(31, 127, 116, 0.22); }
    </style>
    <script>
      window.MathJax = { tex: { inlineMath: [['\\\\(', '\\\\)']], displayMath: [['\\\\[', '\\\\]']], processEscapes: true },
                         options: { enableMenu: false }, svg: { fontCache: 'global' } };
    </script>
    <script src="mm://app/mathjax.js" async></script>
    </head><body><div id="c"></div>
    <script>
      function fixMedia(root) {
        root.querySelectorAll('img').forEach(function (img) {
          var s = img.getAttribute('src') || '';
          if (s && !/^(mm|data|https?):/.test(s)) img.setAttribute('src', 'mm://app/media/' + encodeURIComponent(decodeURIComponent(s)));
        });
      }
      // Wraps each run of inline content between <br>s and block elements in <span class="ln" data-src="source text">.
      // Runs before MathJax, so data-src keeps the TeX source.
      var BLOCK = /^(DIV|P|LI|UL|OL|TABLE|TBODY|THEAD|TR|TD|TH|HR|SVG)$/;
      function wrapLines(container) {
        var kids = Array.prototype.slice.call(container.childNodes), group = [];
        function flush() {
          if (!group.length) return;
          var text = group.map(function (n) { return n.textContent; }).join('').replace(/\\s+/g, ' ').trim();
          if (text) {
            var span = document.createElement('span');
            span.className = 'ln';
            span.setAttribute('data-src', text);
            group[0].parentNode.insertBefore(span, group[0]);
            group.forEach(function (n) { span.appendChild(n); });
          }
          group = [];
        }
        kids.forEach(function (n) {
          if (n.nodeType === 1 && n.tagName === 'BR') flush();
          else if (n.nodeType === 1 && BLOCK.test(n.tagName)) { flush(); if (n.tagName !== 'SVG' && n.tagName !== 'HR') wrapLines(n); }
          else group.push(n);
        });
        flush();
      }
      document.addEventListener('click', function (e) {
        var el = e.target.closest ? e.target.closest('.ln') : null;
        if (!el || !document.body.classList.contains('sel-on')) return;
        document.querySelectorAll('.ln.sel').forEach(function (x) { x.classList.remove('sel'); });
        el.classList.add('sel');
        window.webkit.messageHandlers.line.postMessage(el.getAttribute('data-src'));
      });
      var lastHeight = -1;
      function report() {
        var h = Math.ceil(document.getElementById('c').getBoundingClientRect().height) + 8;
        if (h !== lastHeight) { lastHeight = h; window.webkit.messageHandlers.height.postMessage(h); }
      }
      new ResizeObserver(report).observe(document.getElementById('c'));
      function setContent(html, size, selectable) {
        document.body.style.fontSize = size + 'px';
        document.body.classList.toggle('sel-on', !!selectable);
        var c = document.getElementById('c');
        c.innerHTML = html;
        fixMedia(c);
        if (selectable) wrapLines(c);
        report();
        var tries = 0;
        var go = function () {
          if (window.MathJax && MathJax.typesetPromise) { MathJax.typesetClear && MathJax.typesetClear([c]); MathJax.typesetPromise([c]).then(report); }
          else if (tries++ < 100) setTimeout(go, 50);
        };
        go();
      }
    </script></body></html>
    """
}

/// A `RichHTMLView` that sizes itself to its content.
struct AutoHeightHTMLView: View {
    var html: String
    var mediaFolder: URL?
    var fontSize: CGFloat = 18
    @State private var height: CGFloat = 28

    var body: some View {
        RichHTMLView(html: html, mediaFolder: mediaFolder, fontSize: fontSize, onHeight: { h in
            if abs(h - height) > 1 { height = h }
        })
        .frame(height: height)
    }
}
