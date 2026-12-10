import SwiftUI
import WebKit

/// Serves the offline embedded MathJax 3 script and a course's `cards-media/` over `mm://app/…`,
/// so cards, chat bubbles, and feedback render completely offline with zero CDN dependency,
/// and `<img src="name">` from imported Anki cards resolves without opening broad file access.
final class CardSchemeHandler: NSObject, WKURLSchemeHandler {
    var mediaFolder: URL?

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            return urlSchemeTask.didFailWithError(URLError(.badURL))
        }
        let path = url.path

        if path == "/mathjax.js" {
            guard let data = MathJaxBundle.scriptData else {
                AppLog.shared.error("Offline MathJax bundle failed to decompress")
                return urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            }
            let response = URLResponse(
                url: url,
                mimeType: "text/javascript",
                expectedContentLength: data.count,
                textEncodingName: "utf-8"
            )
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
            return
        }

        if path.hasPrefix("/media/"), let folder = mediaFolder {
            let name = String(path.dropFirst("/media/".count))
            if !name.contains("..") && !name.contains("/") {
                let file = folder.appendingPathComponent(name)
                if let data = try? Data(contentsOf: file) {
                    let mime: String
                    switch (name as NSString).pathExtension.lowercased() {
                    case "png": mime = "image/png"
                    case "jpg", "jpeg": mime = "image/jpeg"
                    case "gif": mime = "image/gif"
                    case "svg": mime = "image/svg+xml"
                    case "webp": mime = "image/webp"
                    default: mime = "application/octet-stream"
                    }
                    let response = URLResponse(
                        url: url,
                        mimeType: mime,
                        expectedContentLength: data.count,
                        textEncodingName: nil
                    )
                    urlSchemeTask.didReceive(response)
                    urlSchemeTask.didReceive(data)
                    urlSchemeTask.didFinish()
                    return
                }
            }
        }

        urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

/// Scrollable flashcard web view (e.g. review answer pane with `scrollToSection`),
/// backed by the shared offline MathJax 3 engine (`RichMathWebView`).
struct CardWebView: View {
    var html: String
    var mediaFolder: URL?
    /// Set to scroll to the n-th bold section header.
    var scrollToSection: Int?
    var fontSize: CGFloat = 19
    var bottomPadding: CGFloat = 120

    var body: some View {
        RichMathWebView(
            content: html,
            mode: .cardHTML,
            style: .card,
            autoHeight: false,
            bottomPadding: bottomPadding,
            mediaFolder: mediaFolder,
            fontSize: fontSize,
            scrollToSection: scrollToSection
        )
    }
}
