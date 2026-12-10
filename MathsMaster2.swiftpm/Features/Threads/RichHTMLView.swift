import SwiftUI

/// Card HTML or Markdown + MathJax inside a chat bubble, feedback panel, or selectable card pane:
/// reports its own height via `ResizeObserver` + post-typeset callback, and optionally lets you
/// tap a line to quote its TeX source.
struct RichHTMLView: View {
    var html: String
    var mode: RichMathHTML.Mode = .cardHTML
    var style: RichMathHTML.Style = .chat
    var mediaFolder: URL?
    var fontSize: CGFloat = 16
    /// Tapping a line calls `onSelect` with its source text (including `\( \)`), and highlights it.
    var selectable = false
    var isStreaming = false
    var onHeight: (CGFloat) -> Void = { _ in }
    var onSelect: (String) -> Void = { _ in }

    var body: some View {
        RichMathWebView(
            content: html,
            mode: mode,
            style: style,
            autoHeight: true,
            mediaFolder: mediaFolder,
            fontSize: fontSize,
            selectable: selectable,
            isStreaming: isStreaming,
            onHeight: onHeight,
            onSelect: onSelect
        )
    }
}

/// Auto-sizing wrapper around `RichMathView` (kept as a compatibility alias for existing call sites).
struct AutoHeightHTMLView: View {
    var html: String
    var mode: RichMathHTML.Mode = .cardHTML
    var style: RichMathHTML.Style = .chat
    var mediaFolder: URL?
    var fontSize: CGFloat = 16
    var isStreaming: Bool = false

    var body: some View {
        RichMathView(
            content: html,
            mode: mode,
            style: style,
            mediaFolder: mediaFolder,
            fontSize: fontSize,
            isStreaming: isStreaming
        )
    }
}
