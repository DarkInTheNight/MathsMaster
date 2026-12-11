import SwiftUI
import WebKit

/// Serves the offline embedded MathJax 3 script and a course's `cards-media/` over `mm://app/…`,
/// so cards, chat bubbles, and feedback render completely offline with zero CDN dependency,
/// and `<img src="name">` from imported Anki cards resolves without opening broad file access.
final class CardSchemeHandler: NSObject, WKURLSchemeHandler {
    var mediaFolder: URL?
    /// Per-card thread handwriting attachments (`Courses/<course>/attempts/<cardID>/`), served over `mm://app/attempt/<name>`.
    var attachmentsFolder: URL?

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
            let response: URLResponse = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "text/javascript; charset=utf-8",
                    "Content-Length": "\(data.count)",
                    "Cache-Control": "max-age=31536000, immutable",
                ]
            ) ?? URLResponse(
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
            if serveFile(named: name, from: folder, url: url, to: urlSchemeTask) { return }
        }

        if path.hasPrefix("/attempt/"), let folder = attachmentsFolder {
            let name = String(path.dropFirst("/attempt/".count))
            if serveFile(named: name, from: folder, url: url, to: urlSchemeTask) { return }
        }

        urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
    }

    private func serveFile(named rawName: String, from folder: URL, url: URL, to urlSchemeTask: WKURLSchemeTask) -> Bool {
        let name = rawName.removingPercentEncoding ?? rawName
        guard !name.isEmpty, !name.contains(".."), !name.contains("/") else { return false }
        let file = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: file.path) {
            let placeholder = folder.appendingPathComponent(".\(name).icloud")
            if FileManager.default.fileExists(atPath: placeholder.path) {
                do {
                    try FileManager.default.startDownloadingUbiquitousItem(at: file)
                    AppLog.shared.info("Triggered iCloud download for evicted card media: \(name)")
                } catch {
                    AppLog.shared.error("Failed to start iCloud download for card media \(name): \(error)")
                }
            }
        }
        guard let data = try? Data(contentsOf: file) else { return false }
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
        return true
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
