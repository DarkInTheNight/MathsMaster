import Foundation

/// Pure Foundation pre-processor and HTML document builder for offline MathJax 3 rendering.
///
/// Two modes:
/// - `.cardHTML`: Anki-compatible HTML + LaTeX (`\( \)`, `\[ \]`, safe `$ $`/`$$ $$`, `<svg>`, tables, lists).
/// - `.markdown`: Full Markdown + LaTeX for AI chat bubbles, explanations, attempt feedback, and reports.
///   Protects code blocks, inline code, `<svg>` diagrams, and all LaTeX blocks BEFORE Markdown parsing so
///   `_`, `*`, `\`, `<`, `>`, `&` inside maths are never mangled.
public enum RichMathHTML {
    public enum Mode: Equatable, Sendable {
        /// Anki-compatible HTML + LaTeX (`\( \)`, `\[ \]`, inline `<svg>`, `<b>`, `<i>`, `<br>`, lists, tables).
        case cardHTML
        /// Markdown + LaTeX (also tolerates inline/block HTML such as `<b>`, `<i>`, `<p>`, `<ul>`, `<br>`).
        case markdown
    }

    public enum Style: String, Equatable, Sendable {
        /// Flashcard typography & generous comfortable spacing.
        case card
        /// Balanced, Antigravity-grade chat bubble & feedback typography.
        case chat
        /// Compact inline quote / chip styling.
        case compact
    }

    // MARK: - Public API

    /// Converts raw card HTML or AI Markdown+LaTeX into safe, MathJax-ready HTML.
    public static func render(_ input: String, mode: Mode) -> String {
        switch mode {
        case .cardHTML:
            return renderCardHTML(input)
        case .markdown:
            return renderMarkdown(input)
        }
    }

    /// Returns `true` when text contains LaTeX delimiters, LaTeX environments, HTML tags, or Markdown syntax
    /// that benefit from rich rendering instead of plain SwiftUI `Text`.
    public static func containsRichContent(_ text: String) -> Bool {
        if text.contains("\\(") || text.contains("\\[") || text.contains("$$") || text.contains("\\begin{") {
            return true
        }
        if text.contains("```") || text.contains("**") || text.contains("<svg") || text.contains("<br") || text.contains("<b>") {
            return true
        }
        // Check for a valid single-$ math span (ignoring currency like $5 or £5).
        if hasSafeSingleDollarMath(text) {
            return true
        }
        // Check for markdown headings, lists, blockquotes, or inline code.
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.hasPrefix("# ") || trimmed.hasPrefix("## ") || trimmed.hasPrefix("### ")
                || trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("> ") {
                return true
            }
        }
        if text.contains("`") {
            let parts = text.split(separator: "`", omittingEmptySubsequences: false)
            if parts.count >= 3 { return true }
        }
        return false
    }

    // MARK: - Card HTML Pipeline

    private static func renderCardHTML(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        var store = PlaceholderStore()

        // 1. Protect <svg>...</svg> diagrams completely (sanitized independently).
        var text = protectSVGBlocks(normalized, store: &store)

        // 2. Protect <pre>...</pre> and <code>...</code> so math inside code isn't touched.
        text = protectTagBlocks(text, tag: "pre", store: &store)
        text = protectTagBlocks(text, tag: "code", store: &store)

        // 3. Extract & normalize all math spans (\( \), \[ \], defensive \\( \\), \\[ \\], $$ $$, safe $ $,
        //    and bare \begin{env}...\end{env}), HTML-escaping <, >, bare & inside math so innerHTML never eats them.
        text = extractMath(text, store: &store, wrapDisplayBlock: false)

        // 4. If plain text with newlines and no block HTML tags, preserve line breaks cleanly.
        if text.contains("\n") && !containsBlockHTML(text) {
            text = text.replacingOccurrences(of: "\n", with: "<br>")
        }

        // 5. Restore placeholders and sanitize dangerous scripts/handlers.
        let restored = store.restore(text)
        return CardText.sanitize(restored)
    }

    // MARK: - Markdown + LaTeX Pipeline

    private static func renderMarkdown(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        var store = PlaceholderStore()

        // 1. Fenced code blocks first (```lang ... ```): math inside code is NEVER typeset.
        var text = extractFencedCodeBlocks(normalized, store: &store)

        // 2. Protect <svg>...</svg> diagrams.
        text = protectSVGBlocks(text, store: &store)

        // 3. Protect inline code (`...`) BEFORE math so `$x$` in backticks stays literal code.
        text = extractInlineCode(text, store: &store)

        // 4. Protect ALL LaTeX math spans (\[ \], $$ $$, \\[, bare \begin{env}, \( \), \\(, safe $ $)
        //    BEFORE any Markdown parsing so _, *, \, <, >, &, #, > inside math are 100% safe.
        text = extractMath(text, store: &store, wrapDisplayBlock: true)

        // 4b. Convert stray block-level HTML the model sometimes emits (`<ul><li>`, `<p>`, `<h2>` ...)
        //     into Markdown so tags split across lines never leak as literal text. Math is protected.
        //     Well-formed lines that already START with block HTML keep the existing pass-through.
        text = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            startsWithBlockHTML(line.trimmingCharacters(in: .whitespaces)) ? String(line) : normalizeBlockHTMLToMarkdown(String(line))
        }.joined(separator: "\n")

        // 5. Parse Markdown blocks (headings, lists, blockquotes, tables, hr, paragraphs, HTML pass-through).
        let html = parseMarkdownBlocks(text, store: &store)

        // 6. Restore placeholders and sanitize.
        let restored = store.restore(html)
        return CardText.sanitize(restored)
    }

    // MARK: - Placeholder Storage

    private struct PlaceholderStore {
        private var items: [String] = []
        private var displayBlockTokens: Set<String> = []
        /// Distinct tag per store: the inline-tag store must never restore (and so swallow) the
        /// outer store's math/code tokens, which would otherwise share the same `MM<idx>` numbering.
        private let tag: String

        init(tag: String = "MM") { self.tag = tag }

        mutating func add(_ html: String, isBlock: Bool = false) -> String {
            let idx = items.count
            items.append(html)
            let token = "\u{E000}\(tag)\(idx)\u{E001}"
            if isBlock { displayBlockTokens.insert(token) }
            return token
        }

        func isBlockToken(_ trimmedLine: String) -> Bool {
            displayBlockTokens.contains(trimmedLine)
        }

        func restore(_ input: String) -> String {
            var out = input
            // Up to 2 passes handles any placeholder nested inside another (e.g. inline code inside blockquote).
            for _ in 0..<2 {
                guard out.contains("\u{E000}\(tag)") else { break }
                var next = ""
                next.reserveCapacity(out.count)
                var i = out.startIndex
                while i < out.endIndex {
                    if out[i] == "\u{E000}",
                       out[i...].hasPrefix("\u{E000}\(tag)"),
                       let end = out[i...].firstIndex(of: "\u{E001}") {
                        let numStart = out.index(i, offsetBy: 1 + tag.count)
                        if let idx = Int(out[numStart..<end]), idx >= 0, idx < items.count {
                            next.append(items[idx])
                            i = out.index(after: end)
                            continue
                        }
                    }
                    next.append(out[i])
                    i = out.index(after: i)
                }
                out = next
            }
            return out
        }
    }

    // MARK: - Hoisted Static Regexes

    private static let reSVGBlock = try! NSRegularExpression(pattern: "(?is)<svg\\b[^>]*>[\\s\\S]*?</svg\\s*>")
    private static let rePreBlock = try! NSRegularExpression(pattern: "(?is)<pre\\b[^>]*>[\\s\\S]*?</pre\\s*>")
    private static let reCodeBlock = try! NSRegularExpression(pattern: "(?is)<code\\b[^>]*>[\\s\\S]*?</code\\s*>")

    private static let reOpenHeading = try! NSRegularExpression(pattern: #"<h([1-6])\b[^>]*>"#, options: [.caseInsensitive])
    private static let reCloseHeading = try! NSRegularExpression(pattern: #"</h[1-6]\s*>"#, options: [.caseInsensitive])
    private static let reHeadingMarker = try! NSRegularExpression(pattern: "\n\n([1-6])\u{1}")
    private static let reHR = try! NSRegularExpression(pattern: #"<hr\b[^>]*>"#, options: [.caseInsensitive])
    private static let reOpenLI = try! NSRegularExpression(pattern: #"<li\b[^>]*>"#, options: [.caseInsensitive])
    private static let reCloseLI = try! NSRegularExpression(pattern: #"</li\s*>"#, options: [.caseInsensitive])
    private static let reBlockWrapper = try! NSRegularExpression(pattern: #"</?(ul|ol|p|div)\b[^>]*>"#, options: [.caseInsensitive])

    private static let reLink = try! NSRegularExpression(pattern: #"\[([^\]]+)\]\((https?://[^)\s]+)\)"#)
    private static let reBoldItalic = try! NSRegularExpression(pattern: #"\*\*\*([^\*\n]+?)\*\*\*"#)
    private static let reBoldStar = try! NSRegularExpression(pattern: #"\*\*([^\*\n]+?)\*\*"#)
    private static let reBoldUnder = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])__([^_\n]+?)__(?![A-Za-z0-9_])"#)
    private static let reItalicStar = try! NSRegularExpression(pattern: #"(?<!\*)\*([^\*\n]+?)\*(?!\*)"#)
    private static let reItalicUnder = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])_([^_\n]+?)_(?![A-Za-z0-9_])"#)
    private static let reStrike = try! NSRegularExpression(pattern: #"~~([^~\n]+?)~~"#)

    private static let reStrayOpenLI = try! NSRegularExpression(pattern: #"<\s*li\b[^>]*>"#, options: [.caseInsensitive])
    private static let reStrayCloseLI = try! NSRegularExpression(pattern: #"<\s*/\s*li\s*>"#, options: [.caseInsensitive])
    private static let reStrayBlock = try! NSRegularExpression(pattern: #"<\s*/?\s*(ul|ol|p|div|table|thead|tbody|tr|td|th|blockquote|h[1-6])\b[^>]*>"#, options: [.caseInsensitive])
    private static let reInlineTag = try! NSRegularExpression(pattern: #"</?([a-zA-Z][a-zA-Z0-9]*)\b[^>]*?/?>"#)

    // MARK: - Protection Helpers

    private static func protectSVGBlocks(_ text: String, store: inout PlaceholderStore) -> String {
        protectTagBlocks(text, tag: "svg", store: &store)
    }

    private static func tagBlockRegex(for tag: String) -> NSRegularExpression? {
        switch tag {
        case "svg": return reSVGBlock
        case "pre": return rePreBlock
        case "code": return reCodeBlock
        default: return try? NSRegularExpression(pattern: "(?is)<\(tag)\\b[^>]*>[\\s\\S]*?</\(tag)\\s*>")
        }
    }

    private static func protectTagBlocks(_ text: String, tag: String, store: inout PlaceholderStore) -> String {
        guard text.range(of: "<\(tag)", options: .caseInsensitive) != nil else { return text }
        guard let regex = tagBlockRegex(for: tag) else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = 0
        for m in matches {
            let r = m.range
            if r.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: r.location - cursor))
            }
            let block = CardText.sanitize(ns.substring(with: r))
            out += store.add(block, isBlock: tag == "svg" || tag == "pre")
            cursor = r.location + r.length
        }
        if cursor < ns.length {
            out += ns.substring(from: cursor)
        }
        return out
    }

    private static func extractFencedCodeBlocks(_ text: String, store: inout PlaceholderStore) -> String {
        guard text.contains("```") else { return text }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var outLines: [String] = []
        var i = 0
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "+" }
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                let escaped = escapeHTML(codeLines.joined(separator: "\n"))
                let classAttr = lang.isEmpty ? "" : " class=\"language-\(lang)\""
                let html = "<pre><code\(classAttr)>\(escaped)</code></pre>"
                outLines.append(store.add(html, isBlock: true))
            } else {
                outLines.append(lines[i])
                i += 1
            }
        }
        return outLines.joined(separator: "\n")
    }

    private static func extractInlineCode(_ text: String, store: inout PlaceholderStore) -> String {
        guard text.contains("`") else { return text }
        let chars = Array(text)
        let n = chars.count
        var out = ""
        var i = 0
        while i < n {
            if chars[i] == "`" && !isEscaped(chars, at: i) {
                var ticks = 0
                while i + ticks < n && chars[i + ticks] == "`" { ticks += 1 }
                let contentStart = i + ticks
                var j = contentStart
                var foundEnd: Int? = nil
                while j <= n - ticks {
                    if chars[j] == "`" {
                        var run = 0
                        while j + run < n && chars[j + run] == "`" { run += 1 }
                        if run == ticks {
                            foundEnd = j
                            break
                        }
                        j += run
                        continue
                    }
                    j += 1
                }
                if let end = foundEnd {
                    var inner = String(chars[contentStart..<end])
                    if inner.count >= 2 && inner.hasPrefix(" ") && inner.hasSuffix(" ") && !inner.trimmingCharacters(in: .whitespaces).isEmpty {
                        inner = String(inner.dropFirst().dropLast())
                    }
                    out += store.add("<code>\(escapeHTML(inner))</code>")
                    i = end + ticks
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    // MARK: - Math Extraction & Normalization

    private static let standaloneMathEnvs: Set<String> = [
        "align", "align*", "aligned", "equation", "equation*",
        "gather", "gather*", "multline", "multline*", "split",
        "cases", "dcases", "matrix", "pmatrix", "bmatrix", "vmatrix", "Bmatrix", "Vmatrix"
    ]

    /// Extracts all math spans in a single left-to-right scan so nested constructs never collide.
    private static func extractMath(_ text: String, store: inout PlaceholderStore, wrapDisplayBlock: Bool) -> String {
        let chars = Array(text)
        let n = chars.count
        var out = ""
        out.reserveCapacity(n)
        var i = 0

        while i < n {
            // 1. Display math: \[ ... \]
            if chars[i] == "\\" && i + 1 < n && chars[i + 1] == "[" && !isEscaped(chars, at: i) {
                if let end = findClosingDelimiter(chars, from: i + 2, closeChar: "]", doubleEscaped: false) {
                    let body = String(chars[(i + 2)..<end])
                    out += makeDisplayPlaceholder(body, store: &store, wrapDisplayBlock: wrapDisplayBlock)
                    i = end + 2
                    continue
                }
            }

            // 2. Defensive double-escaped display math: \\[ ... \\]
            if chars[i] == "\\" && i + 2 < n && chars[i + 1] == "\\" && chars[i + 2] == "[" && !isEscaped(chars, at: i) {
                if let end = findClosingDelimiter(chars, from: i + 3, closeChar: "]", doubleEscaped: true) {
                    let body = String(chars[(i + 3)..<end])
                    out += makeDisplayPlaceholder(body, store: &store, wrapDisplayBlock: wrapDisplayBlock)
                    i = end + 3
                    continue
                }
            }

            // 3. Inline math: \( ... \)
            if chars[i] == "\\" && i + 1 < n && chars[i + 1] == "(" && !isEscaped(chars, at: i) {
                if let end = findClosingDelimiter(chars, from: i + 2, closeChar: ")", doubleEscaped: false) {
                    let body = String(chars[(i + 2)..<end])
                    out += makeInlinePlaceholder(body, store: &store)
                    i = end + 2
                    continue
                }
            }

            // 4. Defensive double-escaped inline math: \\( ... \\)
            if chars[i] == "\\" && i + 2 < n && chars[i + 1] == "\\" && chars[i + 2] == "(" && !isEscaped(chars, at: i) {
                if let end = findClosingDelimiter(chars, from: i + 3, closeChar: ")", doubleEscaped: true) {
                    let body = String(chars[(i + 3)..<end])
                    out += makeInlinePlaceholder(body, store: &store)
                    i = end + 3
                    continue
                }
            }

            // 5. Bare LaTeX environment: \begin{align}...\end{align}
            if chars[i] == "\\" && !isEscaped(chars, at: i),
               let envMatch = matchStandaloneEnvironment(chars, at: i) {
                let body = String(chars[i..<envMatch.endIndex])
                out += makeDisplayPlaceholder(body, store: &store, wrapDisplayBlock: wrapDisplayBlock)
                i = envMatch.endIndex
                continue
            }

            // 6. Display dollar math: $$ ... $$
            if chars[i] == "$" && i + 1 < n && chars[i + 1] == "$" && !isEscaped(chars, at: i) {
                if let end = findClosingDoubleDollar(chars, from: i + 2) {
                    let body = String(chars[(i + 2)..<end])
                    if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        out += makeDisplayPlaceholder(body, store: &store, wrapDisplayBlock: wrapDisplayBlock)
                        i = end + 2
                        continue
                    }
                }
            }

            // 7. Safe single-dollar inline math: $ ... $ (never breaks currency like $5 or $5-$10 or £5)
            if chars[i] == "$" && !isEscaped(chars, at: i) && (i + 1 >= n || chars[i + 1] != "$") {
                if let end = findClosingSingleDollar(chars, openIndex: i) {
                    let body = String(chars[(i + 1)..<end])
                    out += makeInlinePlaceholder(body, store: &store)
                    i = end + 1
                    continue
                }
            }

            out.append(chars[i])
            i += 1
        }
        return out
    }

    private static func makeDisplayPlaceholder(_ body: String, store: inout PlaceholderStore, wrapDisplayBlock: Bool) -> String {
        let safeBody = escapeMathForHTML(body)
        if wrapDisplayBlock {
            return store.add("<div class=\"mm-display\">\\[\(safeBody)\\]</div>", isBlock: true)
        }
        return store.add("\\[\(safeBody)\\]", isBlock: true)
    }

    private static func makeInlinePlaceholder(_ body: String, store: inout PlaceholderStore) -> String {
        let safeBody = escapeMathForHTML(body)
        return store.add("\\(\(safeBody)\\)")
    }

    /// Escapes `<`, `>`, and bare `&` inside LaTeX so `innerHTML` never interprets `a < b` as an HTML tag,
    /// while preserving existing HTML entities (`&lt;`, `&gt;`, `&amp;`, `&nbsp;`, `&quot;`, `&#...;`).
    public static func escapeMathForHTML(_ latex: String) -> String {
        var out = ""
        out.reserveCapacity(latex.count + 8)
        let chars = Array(latex)
        let n = chars.count
        var i = 0
        while i < n {
            let ch = chars[i]
            switch ch {
            case "<":
                out += "&lt;"
            case ">":
                out += "&gt;"
            case "&":
                if isExistingHTMLEntity(chars, at: i) {
                    out.append("&")
                } else {
                    out += "&amp;"
                }
            default:
                out.append(ch)
            }
            i += 1
        }
        return out
    }

    private static func isExistingHTMLEntity(_ chars: [Character], at i: Int) -> Bool {
        let n = chars.count
        guard i < n && chars[i] == "&" else { return false }
        let rem = n - i
        let known = ["&lt;", "&gt;", "&amp;", "&nbsp;", "&quot;", "&apos;"]
        for entity in known {
            let ec = Array(entity)
            if rem >= ec.count && Array(chars[i..<(i + ec.count)]) == ec {
                return true
            }
        }
        // Numeric entity: &#123; or &#x1A;
        if rem >= 4 && chars[i + 1] == "#" {
            var j = i + 2
            if j < n && (chars[j] == "x" || chars[j] == "X") { j += 1 }
            let startDigits = j
            while j < n && j - startDigits < 8 && (chars[j].isHexDigit || chars[j].isNumber) { j += 1 }
            if j > startDigits && j < n && chars[j] == ";" { return true }
        }
        return false
    }

    private static func isEscaped(_ chars: [Character], at index: Int) -> Bool {
        var backslashes = 0
        var j = index - 1
        while j >= 0 && chars[j] == "\\" {
            backslashes += 1
            j -= 1
        }
        return backslashes % 2 == 1
    }

    private static func findClosingDelimiter(_ chars: [Character], from start: Int, closeChar: Character, doubleEscaped: Bool) -> Int? {
        let n = chars.count
        var j = start
        if doubleEscaped {
            while j + 2 < n {
                if chars[j] == "\\" && chars[j + 1] == "\\" && chars[j + 2] == closeChar && !isEscaped(chars, at: j) {
                    return j
                }
                j += 1
            }
            return nil
        } else {
            while j + 1 < n {
                if chars[j] == "\\" && chars[j + 1] == closeChar && !isEscaped(chars, at: j) {
                    return j
                }
                j += 1
            }
            return nil
        }
    }

    private static func findClosingDoubleDollar(_ chars: [Character], from start: Int) -> Int? {
        let n = chars.count
        var j = start
        while j + 1 < n {
            if chars[j] == "$" && chars[j + 1] == "$" && !isEscaped(chars, at: j) {
                return j
            }
            j += 1
        }
        return nil
    }

    private static func findClosingSingleDollar(_ chars: [Character], openIndex: Int) -> Int? {
        let n = chars.count
        let start = openIndex + 1
        guard start < n else { return nil }
        // Opening $ must not be followed by whitespace or newline (rejects "$ 5" and currency lists).
        if chars[start].isWhitespace || chars[start] == "\n" { return nil }
        // If immediately preceded by a letter/digit in some currency/identifier? Allow `($x$)`, `,$x$`, etc.,
        // only reject if preceded by `$`.
        if openIndex > 0 && chars[openIndex - 1] == "$" { return nil }

        var j = start
        while j < n {
            // Never span a blank line.
            if chars[j] == "\n" && j + 1 < n && chars[j + 1] == "\n" { return nil }
            if chars[j] == "$" && !isEscaped(chars, at: j) {
                // Closing $ cannot be part of $$, cannot be preceded by whitespace, cannot be followed by a digit ($5-$10).
                if j + 1 < n && chars[j + 1] == "$" { return nil }
                if chars[j - 1].isWhitespace || chars[j - 1] == "\n" { return nil }
                if j + 1 < n && chars[j + 1].isNumber { return nil }
                return j
            }
            j += 1
        }
        return nil
    }

    private static func hasSafeSingleDollarMath(_ text: String) -> Bool {
        let chars = Array(text)
        for i in 0..<chars.count {
            if chars[i] == "$" && !isEscaped(chars, at: i) && (i + 1 >= chars.count || chars[i + 1] != "$") {
                if findClosingSingleDollar(chars, openIndex: i) != nil {
                    return true
                }
            }
        }
        return false
    }

    private static func matchStandaloneEnvironment(_ chars: [Character], at start: Int) -> (env: String, endIndex: Int)? {
        let prefix = Array("\\begin{")
        let n = chars.count
        guard start + prefix.count < n else { return nil }
        for k in 0..<prefix.count {
            if chars[start + k] != prefix[k] { return nil }
        }
        var j = start + prefix.count
        var env = ""
        while j < n && chars[j] != "}" && env.count < 24 {
            env.append(chars[j])
            j += 1
        }
        guard j < n && chars[j] == "}", standaloneMathEnvs.contains(env) else { return nil }
        let endToken = Array("\\end{\(env)}")
        var k = j + 1
        while k + endToken.count <= n {
            var matched = true
            for m in 0..<endToken.count {
                if chars[k + m] != endToken[m] { matched = false; break }
            }
            if matched {
                return (env, k + endToken.count)
            }
            k += 1
        }
        return nil
    }

    // MARK: - Block Markdown Parser

    private static func parseMarkdownBlocks(_ text: String, store: inout PlaceholderStore) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [String] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Blank line
            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Standalone block placeholder (fenced code, SVG, or display math)
            if store.isBlockToken(trimmed) {
                blocks.append(trimmed)
                i += 1
                continue
            }

            // Horizontal rule: ---, ***, ___
            if isHorizontalRule(trimmed) {
                blocks.append("<hr>")
                i += 1
                continue
            }

            // ATX Heading: # .. ######
            if let (level, content) = parseHeading(trimmed) {
                blocks.append("<h\(level)>\(parseInlineMarkdown(content))</h\(level)>")
                i += 1
                continue
            }

            // Pipe table: header line + separator line
            if i + 1 < lines.count, isTableSeparator(lines[i + 1]), trimmed.contains("|") {
                let (tableHTML, nextIndex) = parseTable(lines, start: i)
                blocks.append(tableHTML)
                i = nextIndex
                continue
            }

            // Blockquote: > ...
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix(">") {
                        var inner = String(t.dropFirst())
                        if inner.hasPrefix(" ") { inner = String(inner.dropFirst()) }
                        quoteLines.append(inner)
                        i += 1
                    } else {
                        break
                    }
                }
                let innerHTML = parseMarkdownBlocks(quoteLines.joined(separator: "\n"), store: &store)
                blocks.append("<blockquote>\(innerHTML)</blockquote>")
                continue
            }

            // Unordered list: - , * , +
            if isUnorderedListItem(line) {
                let (listHTML, nextIndex) = parseList(lines, start: i, ordered: false)
                blocks.append(listHTML)
                i = nextIndex
                continue
            }

            // Ordered list: 1. , 2)
            if isOrderedListItem(line) {
                let (listHTML, nextIndex) = parseList(lines, start: i, ordered: true)
                blocks.append(listHTML)
                i = nextIndex
                continue
            }

            // Existing HTML block pass-through (e.g. `<p>Fine.</p>`, `<ul><li>...</li></ul>`)
            if startsWithBlockHTML(trimmed) {
                var htmlLines: [String] = [line]
                i += 1
                while i < lines.count {
                    let nextTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.isEmpty || store.isBlockToken(nextTrimmed) { break }
                    htmlLines.append(lines[i])
                    i += 1
                }
                blocks.append(htmlLines.joined(separator: "\n"))
                continue
            }

            // Paragraph: gather lines until blank line or next block construct
            var paraLines: [String] = []
            while i < lines.count {
                let cur = lines[i]
                let curTrim = cur.trimmingCharacters(in: .whitespaces)
                if curTrim.isEmpty
                    || store.isBlockToken(curTrim)
                    || isHorizontalRule(curTrim)
                    || parseHeading(curTrim) != nil
                    || curTrim.hasPrefix(">")
                    || isUnorderedListItem(cur)
                    || isOrderedListItem(cur)
                    || startsWithBlockHTML(curTrim)
                    || (i + 1 < lines.count && isTableSeparator(lines[i + 1]) && curTrim.contains("|")) {
                    break
                }
                paraLines.append(parseInlineMarkdown(curTrim))
                i += 1
            }
            if !paraLines.isEmpty {
                blocks.append("<p>\(paraLines.joined(separator: "<br>"))</p>")
            }
        }

        return blocks.joined(separator: "\n")
    }

    /// Rewrites block-level HTML tags (outside protected code/math/SVG) as Markdown line structure.
    static func normalizeBlockHTMLToMarkdown(_ text: String) -> String {
        guard text.contains("<") else { return text }
        var s = text
        func sub(_ re: NSRegularExpression, _ template: String) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: template)
        }
        sub(reOpenHeading, "\n\n$1\u{1}")           // temp marker, fixed below
        sub(reCloseHeading, "\n\n")
        // Convert heading markers to '#' runs.
        do {
            let ns = s as NSString
            let matches = reHeadingMarker.matches(in: s, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var out = ""; var cur = 0
                for m in matches {
                    out += ns.substring(with: NSRange(location: cur, length: m.range.location - cur))
                    out += "\n\n" + String(repeating: "#", count: Int(ns.substring(with: m.range(at: 1))) ?? 1) + " "
                    cur = m.range.location + m.range.length
                }
                out += ns.substring(from: cur)
                s = out
            }
        }
        sub(reHR, "\n\n---\n\n")
        sub(reOpenLI, "\n- ")
        sub(reCloseLI, "\n")
        sub(reBlockWrapper, "\n\n")
        return s
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let stripped = trimmed.filter { $0 != " " && $0 != "\t" }
        guard stripped.count >= 3 else { return false }
        let first = stripped.first!
        return (first == "-" || first == "*" || first == "_") && stripped.allSatisfy { $0 == first }
    }

    private static func parseHeading(_ trimmed: String) -> (Int, String)? {
        var level = 0
        for ch in trimmed {
            if ch == "#" { level += 1 } else { break }
        }
        guard level >= 1 && level <= 6 else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        var title = rest.trimmingCharacters(in: .whitespaces)
        while title.hasSuffix("#") { title.removeLast() }
        return (level, title.trimmingCharacters(in: .whitespaces))
    }

    private static func isUnorderedListItem(_ line: String) -> Bool {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = trimmed.first, first == "-" || first == "*" || first == "+" else { return false }
        let rest = trimmed.dropFirst()
        return rest.first == " " || rest.first == "\t"
    }

    private static func unorderedItemContent(_ line: String) -> String {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        return String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    }

    private static func isOrderedListItem(_ line: String) -> Bool {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        var digits = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx].isNumber {
            digits += 1
            idx = trimmed.index(after: idx)
        }
        guard digits >= 1 && digits <= 4 && idx < trimmed.endIndex else { return false }
        guard trimmed[idx] == "." || trimmed[idx] == ")" else { return false }
        let after = trimmed.index(after: idx)
        return after < trimmed.endIndex && (trimmed[after] == " " || trimmed[after] == "\t")
    }

    private static func orderedItemContent(_ line: String) -> String {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx].isNumber { idx = trimmed.index(after: idx) }
        if idx < trimmed.endIndex { idx = trimmed.index(after: idx) } // . or )
        return String(trimmed[idx...]).trimmingCharacters(in: .whitespaces)
    }

    private static func parseList(_ lines: [String], start: Int, ordered: Bool) -> (String, Int) {
        let tag = ordered ? "ol" : "ul"
        var items: [String] = []
        var i = start
        while i < lines.count {
            let line = lines[i]
            let isMatch = ordered ? isOrderedListItem(line) : isUnorderedListItem(line)
            if isMatch {
                var itemParts = [parseInlineMarkdown(ordered ? orderedItemContent(line) : unorderedItemContent(line))]
                i += 1
                // Continuation lines indented under this list item
                while i < lines.count {
                    let next = lines[i]
                    let nextTrim = next.trimmingCharacters(in: .whitespaces)
                    if nextTrim.isEmpty { break }
                    if isUnorderedListItem(next) || isOrderedListItem(next) || parseHeading(nextTrim) != nil || isHorizontalRule(nextTrim) || nextTrim.hasPrefix(">") {
                        break
                    }
                    if next.hasPrefix("  ") || next.hasPrefix("\t") {
                        let part = parseInlineMarkdown(nextTrim)
                        if !part.isEmpty { itemParts.append(part) }
                        i += 1
                    } else {
                        break
                    }
                }
                items.append("<li>\(itemParts.joined(separator: "<br>"))</li>")
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty {
                // Allow a single blank line between loose list items if the next line continues the same list
                if i + 1 < lines.count && (ordered ? isOrderedListItem(lines[i + 1]) : isUnorderedListItem(lines[i + 1])) {
                    i += 1
                } else {
                    break
                }
            } else {
                break
            }
        }
        return ("<\(tag)>\(items.joined())</\(tag)>", i)
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-") && trimmed.contains("|") else { return false }
        let cells = splitTableRow(trimmed)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            let s = cell.trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty else { return false }
            let stripped = s.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return stripped.count >= 2 && stripped.allSatisfy { $0 == "-" }
        }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func parseTable(_ lines: [String], start: Int) -> (String, Int) {
        let headers = splitTableRow(lines[start])
        let sepCells = splitTableRow(lines[start + 1])
        let alignments: [String] = sepCells.map { cell in
            let s = cell.trimmingCharacters(in: .whitespaces)
            let left = s.hasPrefix(":"), right = s.hasSuffix(":")
            if left && right { return " style=\"text-align:center\"" }
            if right { return " style=\"text-align:right\"" }
            return ""
        }
        func align(_ idx: Int) -> String { idx < alignments.count ? alignments[idx] : "" }

        var html = "<div class=\"mm-table-wrap\"><table><thead><tr>"
        for (idx, h) in headers.enumerated() {
            html += "<th\(align(idx))>\(parseInlineMarkdown(h))</th>"
        }
        html += "</tr></thead><tbody>"

        var i = start + 2
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || !trimmed.contains("|") { break }
            let cols = splitTableRow(trimmed)
            html += "<tr>"
            for idx in 0..<max(headers.count, cols.count) {
                let val = idx < cols.count ? parseInlineMarkdown(cols[idx]) : ""
                html += "<td\(align(idx))>\(val)</td>"
            }
            html += "</tr>"
            i += 1
        }
        html += "</tbody></table></div>"
        return (html, i)
    }

    private static let blockHTMLPrefixes = [
        "<p>", "<p ", "<ul>", "<ul ", "<ol>", "<ol ", "<div>", "<div ", "<table>", "<table ",
        "<hr", "<h1", "<h2", "<h3", "<h4", "<h5", "<h6", "<blockquote", "<pre"
    ]

    private static func startsWithBlockHTML(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        return blockHTMLPrefixes.contains { lower.hasPrefix($0) }
    }

    private static func containsBlockHTML(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("<br") || lower.contains("<p>") || lower.contains("<p ")
            || lower.contains("<div") || lower.contains("<ul") || lower.contains("<ol")
            || lower.contains("<table") || lower.contains("<hr")
    }

    // MARK: - Inline Markdown Parser

    private static let safeInlineTagNames: Set<String> = [
        "b", "i", "u", "em", "strong", "br", "sub", "sup", "del", "s", "span", "code", "img", "a"
    ]

    private static func parseInlineMarkdown(_ text: String) -> String {
        // 0. Block-level tags that reach here (e.g. an indented `<ul>` continuation line under a list item)
        //    must never be shown literally: turn them into plain structure. Math is already protected.
        let text = stripStrayBlockTags(text)
        // 1. Protect safe inline HTML tags so we can escape stray `<` / `>` safely.
        var tagStore = PlaceholderStore(tag: "TG")
        var s = protectSafeInlineTags(text, store: &tagStore)

        // 2. Escape stray `<` and `>` (not part of safe HTML tags, and math is already protected).
        s = s.replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")

        // 3. Links [label](https://...)
        s = replaceRegex(s, regex: reLink) { groups in
            let label = groups[1]
            let url = groups[2].replacingOccurrences(of: "\"", with: "&quot;")
            return "<a href=\"\(url)\">\(label)</a>"
        }

        // 4. Bold + italic: ***text***
        s = replaceRegex(s, regex: reBoldItalic) { "<strong><em>\($0[1])</em></strong>" }

        // 5. Bold: **text** and word-boundary __text__
        s = replaceRegex(s, regex: reBoldStar) { "<strong>\($0[1])</strong>" }
        s = replaceRegex(s, regex: reBoldUnder) { "<strong>\($0[1])</strong>" }

        // 6. Italic: *text* and word-boundary _text_
        s = replaceRegex(s, regex: reItalicStar) { "<em>\($0[1])</em>" }
        s = replaceRegex(s, regex: reItalicUnder) { "<em>\($0[1])</em>" }

        // 7. Strikethrough: ~~text~~
        s = replaceRegex(s, regex: reStrike) { "<del>\($0[1])</del>" }

        return tagStore.restore(s)
    }

    /// Removes list/paragraph/heading/table wrapper tags (any case, whitespace, attributes) that survived into inline text.
    /// `<li>` becomes a bullet, closing/opening wrappers a line break or nothing. Only real tag shapes match,
    /// so prose like `a < b` is untouched.
    static func stripStrayBlockTags(_ text: String) -> String {
        guard text.contains("<") else { return text }
        var s = text
        func sub(_ re: NSRegularExpression, _ template: String) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: template)
        }
        sub(reStrayOpenLI, "• ")
        sub(reStrayCloseLI, "<br>")
        sub(reStrayBlock, " ")
        s = s.trimmingCharacters(in: .whitespaces)
        while s.hasSuffix("<br>") { s = String(s.dropLast(4)).trimmingCharacters(in: .whitespaces) }
        return s
    }

    private static func protectSafeInlineTags(_ text: String, store: inout PlaceholderStore) -> String {
        guard text.contains("<") else { return text }
        let ns = text as NSString
        let matches = reInlineTag.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = 0
        for m in matches {
            let full = m.range
            let nameRange = m.range(at: 1)
            let name = ns.substring(with: nameRange).lowercased()
            guard safeInlineTagNames.contains(name) else { continue }
            if full.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: full.location - cursor))
            }
            out += store.add(CardText.sanitize(ns.substring(with: full)))
            cursor = full.location + full.length
        }
        if cursor < ns.length {
            out += ns.substring(from: cursor)
        }
        return out
    }

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func replaceRegex(_ text: String, regex: NSRegularExpression, transform: ([String]) -> String) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = 0
        for m in matches {
            let r = m.range
            if r.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: r.location - cursor))
            }
            let groups = (0..<m.numberOfRanges).map { idx -> String in
                let gr = m.range(at: idx)
                return gr.location == NSNotFound ? "" : ns.substring(with: gr)
            }
            out += transform(groups)
            cursor = r.location + r.length
        }
        if cursor < ns.length {
            out += ns.substring(from: cursor)
        }
        return out
    }

    // MARK: - WebView Page Template

    /// Builds the self-contained HTML shell loaded once into `WKWebView` with offline `mm://app/mathjax.js`.
    /// Zero CDN URLs, light/dark mode aware, native `-apple-system` typography, zero raw-LaTeX flash,
    /// `ResizeObserver` + post-typeset height reporting, and horizontal scroll on wide equations/code/tables.
    public static func documentHTML(style: Style, autoHeight: Bool, bottomPadding: Int = 0) -> String {
        let paddingCSS: String
        switch style {
        case .card:
            paddingCSS = autoHeight ? "14px 18px 16px" : "18px 22px \(max(16, bottomPadding))px"
        case .chat:
            paddingCSS = "0px"
        case .compact:
            paddingCSS = "0px"
        }

        let overflowCSS = autoHeight ? "overflow: hidden;" : "overflow-x: hidden; overflow-y: auto;"
        let lineHeight = style == .compact ? "1.4" : "1.55"

        return """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
        <style>
          :root {
            color-scheme: light dark;
            --ink: #1C1B19;
            --ink2: #6B6862;
            --accent: #1F7F74;
            --accent-soft: rgba(31, 127, 116, 0.12);
            --line: #E2DED6;
            --code-bg: rgba(28, 27, 25, 0.065);
            --table-head: rgba(28, 27, 25, 0.045);
          }
          @media (prefers-color-scheme: dark) {
            :root {
              --ink: #F2F1EE;
              --ink2: #A3A09A;
              --accent: #5CC8B8;
              --accent-soft: rgba(92, 200, 184, 0.16);
              --line: #34343A;
              --code-bg: rgba(242, 241, 238, 0.10);
              --table-head: rgba(242, 241, 238, 0.07);
            }
          }
          * { box-sizing: border-box; }
          html {
            margin: 0; padding: 0;
            -webkit-text-size-adjust: none;
            \(overflowCSS)
          }
          body {
            margin: 0;
            padding: \(paddingCSS);
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
            font-size: 16px;
            line-height: \(lineHeight);
            color: var(--ink);
            background: transparent;
            overflow-wrap: anywhere;
            word-break: normal;
            -webkit-font-smoothing: antialiased;
            -webkit-touch-callout: none;
            \(overflowCSS)
          }
          #c {
            opacity: 0;
            transition: opacity 70ms ease-out;
          }
          #c.ready { opacity: 1; }
          #c > :first-child { margin-top: 0 !important; }
          #c > :last-child { margin-bottom: 0 !important; }

          p { margin: 0 0 0.62em; }
          h1, h2, h3, h4, h5, h6 {
            font-weight: 650;
            line-height: 1.3;
            margin: 0.85em 0 0.35em;
            letter-spacing: -0.01em;
          }
          h1 { font-size: 1.28em; }
          h2 { font-size: 1.16em; }
          h3 { font-size: 1.06em; }
          h4, h5, h6 { font-size: 1em; color: var(--ink2); }

          b, strong { font-weight: 650; }
          hr { border: none; border-top: 1px solid var(--line); margin: 0.85em 0; }
          ul, ol { padding-left: 1.45em; margin: 0.35em 0 0.62em; }
          li { margin: 0.22em 0; }
          li > p { margin: 0.2em 0; }

          blockquote {
            margin: 0.55em 0;
            padding: 0.45em 0.85em;
            border-left: 3px solid var(--accent);
            background: var(--accent-soft);
            border-radius: 0 8px 8px 0;
            color: var(--ink);
          }
          blockquote > :first-child { margin-top: 0; }
          blockquote > :last-child { margin-bottom: 0; }

          code {
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 0.88em;
            background: var(--code-bg);
            padding: 0.12em 0.36em;
            border-radius: 5px;
          }
          pre {
            margin: 0.55em 0;
            padding: 0.7em 0.9em;
            background: var(--code-bg);
            border-radius: 10px;
            overflow-x: auto;
            -webkit-overflow-scrolling: touch;
            line-height: 1.45;
          }
          pre code {
            background: transparent;
            padding: 0;
            border-radius: 0;
            font-size: 0.86em;
            white-space: pre;
          }

          .mm-table-wrap {
            width: 100%;
            overflow-x: auto;
            -webkit-overflow-scrolling: touch;
            margin: 0.6em 0;
          }
          table {
            border-collapse: collapse;
            width: auto;
            min-width: 100%;
            font-size: 0.94em;
          }
          th, td {
            border: 1px solid var(--line);
            padding: 0.42em 0.68em;
            text-align: left;
            vertical-align: top;
          }
          th { background: var(--table-head); font-weight: 600; }

          /* Diagrams & media scale cleanly without touching MathJax equation SVGs */
          img { max-width: 100%; height: auto; border-radius: 6px; }
          #c > svg, p > svg, div > svg, li > svg, td > svg, .ln > svg {
            max-width: 100%;
            height: auto;
            display: block;
            margin: 0.55em auto;
            color: var(--ink);
          }

          /* MathJax 3 SVG containers — preserve exact TeX inline width/height/vertical-align */
          mjx-container {
            color: inherit;
            display: inline-block;
            overflow: visible;
          }
          mjx-container svg {
            max-width: none;
            overflow: visible;
          }
          .mm-display {
            display: block;
            max-width: 100%;
            overflow-x: auto;
            overflow-y: hidden;
            -webkit-overflow-scrolling: touch;
            margin: 0.65em 0;
            padding: 2px 0;
          }
          mjx-container[display="true"] {
            display: flex !important;
            justify-content: safe center;
            max-width: 100%;
            overflow-x: auto;
            overflow-y: hidden;
            -webkit-overflow-scrolling: touch;
            margin: 0.65em 0 !important;
            padding: 3px 2px;
          }
          .mm-display mjx-container[display="true"] {
            margin: 0 !important;
            padding: 2px 2px;
          }

          /* Progressive proof reveal stages */
          .mm-stage > :first-child { margin-top: 0 !important; }
          .mm-stage > :last-child { margin-bottom: 0 !important; }
          .mm-stage + .mm-stage {
            margin-top: 0.85em;
            padding-top: 0.7em;
            border-top: 1px dashed var(--line);
          }

          /* Tappable card lines in per-card chat */
          .sel-on .ln {
            cursor: pointer;
            border-radius: 6px;
            box-decoration-break: clone;
            -webkit-box-decoration-break: clone;
            padding: 1px 3px;
            margin: 0 -3px;
          }
          .sel-on .ln:active, .ln.sel { background: rgba(31, 127, 116, 0.22); }
        </style>
        <script>
          var mathJaxReady = false;
          var pendingTypesetSeq = null;
          var typesetChain = Promise.resolve();
          window.MathJax = {
            tex: {
              inlineMath: [['\\\\(', '\\\\)']],
              displayMath: [['\\\\[', '\\\\]']],
              processEscapes: true,
              processEnvironments: true
            },
            options: {
              enableMenu: false,
              skipHtmlTags: ['script', 'noscript', 'style', 'textarea', 'pre', 'code']
            },
            svg: { fontCache: 'local' },
            startup: {
              typeset: false,
              ready: function () {
                MathJax.startup.defaultReady();
                MathJax.startup.promise.then(function () {
                  mathJaxReady = true;
                  if (pendingTypesetSeq !== null) {
                    var seqToRun = pendingTypesetSeq;
                    pendingTypesetSeq = null;
                    queueTypeset(seqToRun);
                  }
                }).catch(function () {
                  mathJaxReady = true;
                  revealNow();
                });
              }
            }
          };
        </script>
        <script src="mm://app/mathjax.js" async></script>
        </head><body><div id="c"></div>
        <script>
          function fixMedia(root) {
            root.querySelectorAll('img').forEach(function (img) {
              var s = img.getAttribute('src') || '';
              if (s && !/^(mm|data|https?):/.test(s)) {
                var decoded = s;
                try { decoded = decodeURIComponent(s); } catch (e) {}
                img.setAttribute('src', 'mm://app/media/' + encodeURIComponent(decoded));
              }
              img.addEventListener('load', scheduleReport, { once: true });
            });
          }

          var BLOCK = /^(DIV|P|LI|UL|OL|TABLE|TBODY|THEAD|TR|TD|TH|HR|SVG|H1|H2|H3|H4|H5|H6|BLOCKQUOTE|PRE)$/;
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
              else if (n.nodeType === 1 && BLOCK.test(n.tagName)) {
                flush();
                if (n.tagName !== 'SVG' && n.tagName !== 'HR' && n.tagName !== 'PRE') wrapLines(n);
              } else {
                group.push(n);
              }
            });
            flush();
          }

          document.addEventListener('click', function (e) {
            var el = e.target.closest ? e.target.closest('.ln') : null;
            if (!el || !document.body.classList.contains('sel-on')) return;
            document.querySelectorAll('.ln.sel').forEach(function (x) { x.classList.remove('sel'); });
            el.classList.add('sel');
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.line) {
              window.webkit.messageHandlers.line.postMessage(el.getAttribute('data-src'));
            }
          });

          var lastHeight = -1;
          var reportQueued = false;
          function report() {
            reportQueued = false;
            if (!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.height)) return;
            var body = document.body;
            var c = document.getElementById('c');
            var cs = window.getComputedStyle(body);
            var padV = (parseFloat(cs.paddingTop) || 0) + (parseFloat(cs.paddingBottom) || 0);
            var h = Math.ceil(Math.max(c.getBoundingClientRect().height, c.scrollHeight) + padV) + 2;
            if (h > 0 && h !== lastHeight) {
              lastHeight = h;
              window.webkit.messageHandlers.height.postMessage(h);
            }
          }
          function scheduleReport() {
            if (!reportQueued) {
              reportQueued = true;
              requestAnimationFrame(report);
            }
          }
          if (typeof ResizeObserver !== 'undefined') {
            new ResizeObserver(scheduleReport).observe(document.getElementById('c'));
          }

          var renderSeq = 0;
          var revealTimer = null;
          function revealNow() {
            if (revealTimer) { clearTimeout(revealTimer); revealTimer = null; }
            var c = document.getElementById('c');
            if (!c.classList.contains('ready')) c.classList.add('ready');
            scheduleReport();
          }

          function hasMath(html) {
            return html.indexOf('\\\\(') !== -1 || html.indexOf('\\\\[') !== -1 || html.indexOf('\\\\begin{') !== -1;
          }

          function queueTypeset(seq) {
            typesetChain = typesetChain.then(function () {
              if (seq !== renderSeq) return;
              var c = document.getElementById('c');
              if (!window.MathJax || !MathJax.typesetPromise) {
                revealNow();
                return;
              }
              if (MathJax.typesetClear) {
                try { MathJax.typesetClear([c]); } catch (e) {}
              }
              return MathJax.typesetPromise([c]).then(function () {
                if (seq !== renderSeq) return;
                revealNow();
                setTimeout(scheduleReport, 40);
              }).catch(function () {
                if (seq !== renderSeq) return;
                revealNow();
              });
            });
          }

          function setContent(html, size, selectable, isStreaming) {
            var seq = ++renderSeq;
            document.body.style.fontSize = size + 'px';
            document.body.classList.toggle('sel-on', !!selectable);
            var c = document.getElementById('c');
            var needsMath = hasMath(html);

            // Hide before typeset to avoid raw-LaTeX flash; keep visible while streaming.
            if (!isStreaming && needsMath) {
              c.classList.remove('ready');
              if (revealTimer) clearTimeout(revealTimer);
              revealTimer = setTimeout(revealNow, 1800);
            } else if (isStreaming) {
              revealNow();
            }

            c.innerHTML = html;
            fixMedia(c);
            if (selectable) wrapLines(c);

            if (!needsMath) {
              pendingTypesetSeq = null;
              revealNow();
              return;
            }

            if (mathJaxReady && window.MathJax && MathJax.typesetPromise) {
              pendingTypesetSeq = null;
              queueTypeset(seq);
            } else {
              // MathJax is still loading: startup.ready will automatically typeset this seq as soon as it finishes.
              pendingTypesetSeq = seq;
            }
          }

          function scrollToSection(n) {
            var bs = Array.prototype.filter.call(document.querySelectorAll('#c b, #c strong'), function (b) {
              return /:\\s*$/.test(b.textContent);
            });
            if (bs[n]) bs[n].scrollIntoView({ behavior: 'smooth', block: 'start' });
          }
        </script></body></html>
        """
    }
}
