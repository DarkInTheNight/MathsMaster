import Foundation

/// One problem found by the card editor's live lint (design plan §4.4, guidelines §8.2).
struct CardLintIssue: Hashable, Identifiable, Sendable {
    enum Field: String, Hashable, Sendable { case front, back }
    enum Kind: String, Hashable, Sendable {
        case dollar, markdownBold, unbalancedInline, unbalancedDisplay, unbalancedEnvironment
        case unbalancedBraces, unbalancedTag, rawLessThan, contextualNumbering, crossReference
    }

    var field: Field
    var kind: Kind
    var message: String
    /// The whole field with the problem fixed, when a one-tap fix exists.
    var fixed: String?

    var id: String { "\(field.rawValue)-\(kind.rawValue)-\(message)" }
}

/// Pure text helpers for card fields: lint, one-tap fixes and section headers.
enum CardText {
    static let allowedTags: Set<String> = [
        "b", "i", "u", "em", "strong", "br", "ul", "ol", "li", "div", "span", "p", "sub", "sup", "hr", "img",
        "table", "tr", "td", "th", "tbody", "thead",
        "svg", "g", "path", "line", "polyline", "polygon", "rect", "circle", "ellipse", "text", "tspan",
        "defs", "marker", "use", "title", "foreignobject", "lineargradient", "radialgradient", "stop",
    ]

    // MARK: Hoisted Static Regexes

    private static let reContextualNumbering = try! NSRegularExpression(pattern: #"\b(Theorem|Lemma|Proposition|Corollary|Definition|Example|Exercise|Section|Chapter)\s+\d+(\.\d+)*"#)
    private static let reContextualEquation = try! NSRegularExpression(pattern: #"(?i)\b(equation|eq\.)\s*\(\d+(\.\d+)*\)"#)
    private static let reCrossReference = try! NSRegularExpression(pattern: #"(?i)\b(previous|next|earlier|last|other|above)\s+card"#)
    private static let reLatexEnv = try! NSRegularExpression(pattern: #"\\(begin|end)\{([^}]*)\}"#)
    private static let reHTMLTag = try! NSRegularExpression(pattern: #"<(/?)([a-zA-Z][a-zA-Z0-9]*)\b[^>]*?(/?)>"#)
    private static let reSectionBold = try! NSRegularExpression(pattern: #"<b>([^<]{1,60}?):\s*</b>"#)

    private static let reProtectedBlocks: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"(?is)<svg\b[^>]*>[\s\S]*?</svg\s*>"#),
        try! NSRegularExpression(pattern: #"(?is)<table\b[^>]*>[\s\S]*?</table\s*>"#),
        try! NSRegularExpression(pattern: #"(?is)<pre\b[^>]*>[\s\S]*?</pre\s*>"#),
        try! NSRegularExpression(pattern: #"(?s)\\\[[\s\S]*?\\\]"#),
        try! NSRegularExpression(pattern: #"(?s)\\begin\{([a-zA-Z*]+)\}[\s\S]*?\\end\{\1\}"#),
    ]
    private static let reListBlock = try! NSRegularExpression(pattern: #"(?is)<(ul|ol)\b[^>]*>[\s\S]*?</\1\s*>"#)
    private static let reListCapture = try! NSRegularExpression(pattern: #"(?is)<(ul|ol)\b[^>]*>([\s\S]*?)</\1\s*>"#)
    private static let reListItem = try! NSRegularExpression(pattern: #"(?is)<li\b[^>]*>([\s\S]*?)</li\s*>"#)
    private static let reSectionHeader = try! NSRegularExpression(pattern: #"(?is)<(b|strong|h[1-4])\b[^>]*>([^<]{1,80}?)</\1\s*>"#)
    private static let reParagraphSep = try! NSRegularExpression(pattern: #"(?is)(?:<hr\s*/?>|(?:<br\s*/?>\s*){2,}|</p\s*>\s*(?=<p\b)|\n[ \t]*\n)"#)
    private static let reLeadingBoldTitle = try! NSRegularExpression(pattern: #"(?is)^\s*(?:<p\b[^>]*>\s*)?<(b|strong|h[1-4])\b[^>]*>([^<]{1,60}?)</\1\s*>"#)

    private static let rePreviewSVG = try! NSRegularExpression(pattern: #"<svg[\s\S]*?</svg>"#)
    private static let rePreviewBR = try! NSRegularExpression(pattern: #"<br\s*/?>"#)
    private static let rePreviewBlockClose = try! NSRegularExpression(pattern: #"</(p|div|li|tr|h[1-6])>"#, options: [.caseInsensitive])
    private static let rePreviewAnyTag = try! NSRegularExpression(pattern: #"<[^>]+>"#)
    private static let rePreviewMDBold = try! NSRegularExpression(pattern: #"\*\*([^\*]+)\*\*"#)
    private static let rePreviewCode = try! NSRegularExpression(pattern: #"`([^`]+)`"#)
    private static let rePreviewWhitespace = try! NSRegularExpression(pattern: #"\s+"#)

    private static let reSingleDollar = try! NSRegularExpression(pattern: #"(?<!\\)\$([^$\n]+?)(?<!\\)\$"#)
    private static let reBeginEnd = try! NSRegularExpression(pattern: #"\\(begin|end)\{[^}]*\}"#)
    private static let reRowBreak = try! NSRegularExpression(pattern: #"\\\\(\[[^\]]*\])?"#)
    private static let reMathbb = try! NSRegularExpression(pattern: #"\\mathbb\{([A-Za-z0-9])\}"#)
    private static let reSpacingMacros = try! NSRegularExpression(pattern: #"\\(left|right|bigl|bigr|Bigl|Bigr|biggl|biggr|Biggl|Biggr|big|Big|bigg|Bigg|displaystyle|textstyle|scriptstyle|limits|nolimits|notag|nonumber)\b"#)

    private static let reSanitizeTagPairs: [(block: NSRegularExpression, open: NSRegularExpression)] =
        ["script", "style", "iframe", "object", "embed", "link", "meta"].map { tag in
            (
                try! NSRegularExpression(pattern: "<\(tag)[\\s\\S]*?</\(tag)\\s*>", options: [.caseInsensitive]),
                try! NSRegularExpression(pattern: "<\(tag)\\b[^>]*>", options: [.caseInsensitive])
            )
        }
    private static let reSanitizeEventHandler = try! NSRegularExpression(pattern: #"\s+on[a-zA-Z]+\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)"#)
    private static let reSanitizeJavascriptURL = try! NSRegularExpression(pattern: #"(?i)(href|src|xlink:href)\s*=\s*("|')\s*javascript:[^"']*("|')"#)

    private static func replacing(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
    }

    // MARK: Lint

    static func lint(front: String, back: String) -> [CardLintIssue] {
        lint(front, field: .front) + lint(back, field: .back)
    }

    static func lint(_ text: String, field: CardLintIssue.Field) -> [CardLintIssue] {
        var issues: [CardLintIssue] = []
        func add(_ kind: CardLintIssue.Kind, _ message: String, fixed: String? = nil) {
            issues.append(CardLintIssue(field: field, kind: kind, message: message, fixed: fixed))
        }

        if containsUnescapedDollar(text) {
            let fixed = fixDollars(text)
            add(.dollar, "Uses $ for maths. Use \\( … \\) inline and \\[ … \\] for display.",
                fixed: containsUnescapedDollar(fixed) ? nil : fixed)
        }
        if text.contains("**") {
            add(.markdownBold, "Markdown ** isn't rendered. Use <b>…</b>.", fixed: fixMarkdownBold(text))
        }
        let inlineOpen = count(of: "\\(", in: text), inlineClose = count(of: "\\)", in: text)
        if inlineOpen != inlineClose {
            add(.unbalancedInline, "Unbalanced \\( \\): \(inlineOpen) opened, \(inlineClose) closed.")
        }
        let displayOpen = count(of: "\\[", in: text), displayClose = count(of: "\\]", in: text)
        if displayOpen != displayClose {
            add(.unbalancedDisplay, "Unbalanced \\[ \\]: \(displayOpen) opened, \(displayClose) closed.")
        }
        for env in unbalancedEnvironments(text) {
            add(.unbalancedEnvironment, "\\begin{\(env)} and \\end{\(env)} don't match.")
        }
        let braces = braceBalance(text)
        if braces != 0 {
            add(.unbalancedBraces, braces > 0 ? "\(braces) unclosed {." : "\(-braces) extra }.")
        }
        for tag in unbalancedTags(text) {
            add(.unbalancedTag, "<\(tag)> isn't closed properly.")
        }
        if hasRawLessThan(text) {
            add(.rawLessThan, "A raw < can break the card. Write &lt; (or \\lt in maths).", fixed: escapeRawLessThan(text))
        }
        for match in matches(of: reContextualNumbering, in: text) {
            add(.contextualNumbering, "“\(match)” refers to the notes' numbering. Name the result instead.")
        }
        for match in matches(of: reContextualEquation, in: text) {
            add(.contextualNumbering, "“\(match)” refers to the notes' numbering. Restate it instead.")
        }
        for match in matches(of: reCrossReference, in: text) {
            add(.crossReference, "“\(match)”: cards must stand alone.")
        }
        return issues
    }

    static func containsUnescapedDollar(_ text: String) -> Bool {
        var previous: Character = " "
        for ch in text {
            if ch == "$" && previous != "\\" { return true }
            previous = ch
        }
        return false
    }

    /// `$$…$$` → `\[…\]`, `$…$` → `\(…\)`; `\$` stays. Unpaired `$` are left alone.
    static func fixDollars(_ text: String) -> String {
        var s = replacePairs(in: text, delimiter: "$$", open: "\\[", close: "\\]")
        s = replacePairs(in: s, delimiter: "$", open: "\\(", close: "\\)")
        return s
    }

    private static func replacePairs(in text: String, delimiter: String, open: String, close: String) -> String {
        let chars = Array(text)
        let d = Array(delimiter)
        var positions: [Int] = []
        var i = 0
        while i <= chars.count - d.count {
            if Array(chars[i..<(i + d.count)]) == d && (i == 0 || chars[i - 1] != "\\") {
                // For single $, skip ones that are part of $$ (already replaced) — none remain after the first pass.
                positions.append(i)
                i += d.count
            } else {
                i += 1
            }
        }
        guard positions.count >= 2 else { return text }
        let usable = positions.count - positions.count % 2
        var result = ""
        var cursor = 0
        for (n, pos) in positions.prefix(usable).enumerated() {
            result += String(chars[cursor..<pos])
            result += n % 2 == 0 ? open : close
            cursor = pos + d.count
        }
        result += String(chars[cursor...])
        return result
    }

    static func fixMarkdownBold(_ text: String) -> String {
        let parts = text.components(separatedBy: "**")
        guard parts.count >= 3 else { return text }
        var result = parts[0]
        let pairs = (parts.count - 1) / 2
        for k in 0..<pairs {
            result += "<b>" + parts[2 * k + 1] + "</b>" + parts[2 * k + 2]
        }
        if (parts.count - 1) % 2 == 1 { result += "**" + parts[parts.count - 1] }
        return result
    }

    static func count(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    static func unbalancedEnvironments(_ text: String) -> [String] {
        var stack: [String] = []
        var bad: [String] = []
        for m in matchGroups(of: reLatexEnv, in: text) {
            if m[1] == "begin" {
                stack.append(m[2])
            } else if stack.last == m[2] {
                stack.removeLast()
            } else {
                bad.append(m[2])
            }
        }
        return Array(Set(bad + stack)).sorted()
    }

    /// `{` minus `}`, ignoring escaped `\{` and `\}`.
    static func braceBalance(_ text: String) -> Int {
        var balance = 0
        var previous: Character = " "
        for ch in text {
            if previous != "\\" {
                if ch == "{" { balance += 1 } else if ch == "}" { balance -= 1 }
            }
            previous = (previous == "\\" && ch == "\\") ? " " : ch
        }
        return balance
    }

    /// Paired tags of the card subset (`b`, `i`, `ul`, `li`, …) that are not properly nested.
    static func unbalancedTags(_ text: String) -> [String] {
        let paired: Set<String> = ["b", "i", "u", "em", "strong", "ul", "ol", "li", "sub", "sup", "svg"]
        var stack: [String] = []
        var bad = Set<String>()
        for m in matchGroups(of: reHTMLTag, in: text) {
            let name = m[2].lowercased()
            guard paired.contains(name), m[3] != "/" else { continue }
            if m[1].isEmpty {
                stack.append(name)
            } else if let index = stack.lastIndex(of: name) {
                if index != stack.count - 1 { bad.formUnion(stack[(index + 1)...]) }
                stack.removeSubrange(index...)
            } else {
                bad.insert(name)
            }
        }
        // Inside an <svg>, other tags are not ours to check.
        bad.formUnion(stack)
        return bad.sorted()
    }

    /// A `<` that doesn't start a known tag, a closing tag or a comment.
    static func hasRawLessThan(_ text: String) -> Bool {
        rawLessThanOffsets(text).isEmpty == false
    }

    static func escapeRawLessThan(_ text: String) -> String {
        var chars = Array(text)
        for offset in rawLessThanOffsets(text).reversed() {
            chars.replaceSubrange(offset...offset, with: Array("&lt;"))
        }
        return String(chars)
    }

    private static func rawLessThanOffsets(_ text: String) -> [Int] {
        let chars = Array(text)
        var offsets: [Int] = []
        for (i, ch) in chars.enumerated() where ch == "<" {
            var j = i + 1
            if j < chars.count && (chars[j] == "/" || chars[j] == "!") { j += 1 }
            var name = ""
            while j < chars.count && (chars[j].isLetter || chars[j].isNumber) {
                name.append(chars[j]); j += 1
            }
            let terminatesName = j < chars.count && (chars[j] == ">" || chars[j] == " " || chars[j] == "/" || chars[j] == "\n")
            let isComment = i + 3 < chars.count && String(chars[i...(i + 3)]) == "<!--"
            if isComment { continue }
            if !name.isEmpty && terminatesName && allowedTags.contains(name.lowercased()) { continue }
            offsets.append(i)
        }
        return offsets
    }

    // MARK: Sections & Progressive Proof Reveal

    /// One logical stage of a card's back for step-by-step proof reveal (e.g. Statement → Key Idea → Proof).
    struct ProofStage: Hashable, Sendable {
        var title: String?
        var html: String
    }

    /// The guidelines' bold section headers, e.g. `<b>1. Motivation:</b>` → "Motivation".
    /// The card web view numbers the same `<b>` elements, so chip `n` scrolls to header `n`.
    static func sections(in html: String) -> [String] {
        matchGroups(of: reSectionBold, in: html).map { m in
            var title = m[1].trimmingCharacters(in: .whitespaces)
            if let r = title.range(of: #"^\d+[.)]\s*"#, options: .regularExpression) {
                title.removeSubrange(r)
            }
            return plainPreview(title, limit: 60)
        }
    }

    /// Parses a card's back HTML into logical progressive reveal stages so a student can peek at
    /// one idea/step at a time without spoiling the entire proof.
    /// Priority: (1) top-level bold/heading section headers (`<b>1. Statement</b>`, `<b>2. Key Idea:</b>`, …),
    /// (2) top-level `<ul>`/`<ol>` list items, (3) top-level `<hr>`, `<br><br>`, `</p><p>`, or blank-line paragraphs.
    static func proofStages(in html: String) -> [ProofStage] {
        let trimmed = html.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let protected = protectedRanges(in: trimmed)

        if let byHeaders = splitBySectionHeaders(trimmed, protected: protected), byHeaders.count >= 2 {
            return byHeaders
        }
        if let byList = splitByTopLevelList(trimmed, protected: protected), byList.count >= 2 {
            return byList
        }
        if let byBlocks = splitByParagraphBlocks(trimmed, protected: protected), byBlocks.count >= 2 {
            return byBlocks
        }
        return [ProofStage(title: extractLeadingBoldTitle(from: trimmed), html: trimmed)]
    }

    /// Joins the first `revealedCount` stages into clean HTML for `CardWebView`.
    static func progressiveHTML(stages: [ProofStage], revealedCount: Int) -> String {
        guard revealedCount > 0, !stages.isEmpty else { return "" }
        let slice = stages.prefix(min(revealedCount, stages.count))
        return slice.map { "<div class=\"mm-stage\">\($0.html)</div>" }.joined(separator: "\n")
    }

    private static func protectedRanges(in text: String) -> [NSRange] {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var ranges: [NSRange] = []
        for regex in reProtectedBlocks {
            for match in regex.matches(in: text, range: full) {
                ranges.append(match.range)
            }
        }
        return ranges
    }

    private static func isInside(_ location: Int, ranges: [NSRange]) -> Bool {
        ranges.contains { location >= $0.location && location < $0.location + $0.length }
    }

    private static func splitBySectionHeaders(_ html: String, protected: [NSRange]) -> [ProofStage]? {
        let ns = html as NSString
        let full = NSRange(location: 0, length: ns.length)

        // Also avoid splitting on bold labels nested inside <ul>/<ol>.
        var excluded = protected
        for m in reListBlock.matches(in: html, range: full) where !isInside(m.range.location, ranges: protected) {
            excluded.append(m.range)
        }

        // Matches <b>...</b>, <strong>...</strong>, or <h1>..<h4> headers.
        // Bold headers qualify if they end with ":" OR start with a stage number ("1. ", "2) ", "Step 1")
        // OR match a known proof section heading ("Statement", "Key Idea", "Proof", "Intuition", ...).
        let regex = reSectionHeader

        let knownHeadings: Set<String> = [
            "statement", "definition", "key idea", "idea", "intuition", "motivation", "proof",
            "sketch", "proof sketch", "outline", "example", "examples", "remark", "remarks",
            "warning", "pitfall", "note", "notes", "check", "verification", "application",
            "corollary", "setup", "construction", "base case", "inductive step", "conclusion"
        ]

        var hits: [(location: Int, title: String)] = []
        for match in regex.matches(in: html, range: full) {
            let loc = match.range.location
            guard !isInside(loc, ranges: excluded) else { continue }
            let tag = ns.substring(with: match.range(at: 1)).lowercased()
            let inner = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty else { continue }

            let isHeadingTag = tag.hasPrefix("h")
            let hasColon = inner.hasSuffix(":")
            let hasLeadingNumber = inner.range(of: #"^(?:step\s+)?\d+[.):\s]"#, options: [.regularExpression, .caseInsensitive]) != nil
            let cleanTitle = cleanStageTitle(inner)
            let isKnown = knownHeadings.contains(cleanTitle.lowercased())

            guard isHeadingTag || hasColon || hasLeadingNumber || isKnown else { continue }

            // Require the header to sit at the start of the string or after a structural break (not mid-sentence).
            if loc > 0 {
                let prefixStart = max(0, loc - 48)
                let prefix = ns.substring(with: NSRange(location: prefixStart, length: loc - prefixStart))
                let atBoundary = prefix.range(of: #"(?is)(?:<br\s*/?>|<hr\s*/?>|</(?:p|div|ul|ol|li|svg|table|blockquote|h[1-6])>|\n)\s*$"#, options: .regularExpression) != nil
                    || prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                guard atBoundary else { continue }
            }

            hits.append((loc, cleanTitle))
        }

        guard hits.count >= 2 else { return nil }

        var stages: [ProofStage] = []
        if hits[0].location > 0 {
            let intro = stripBoundaryBreaks(ns.substring(to: hits[0].location))
            if hasVisibleContent(intro) {
                stages.append(ProofStage(title: extractLeadingBoldTitle(from: intro), html: intro))
            }
        }
        for i in 0..<hits.count {
            let start = hits[i].location
            let end = (i + 1 < hits.count) ? hits[i + 1].location : ns.length
            let chunk = stripBoundaryBreaks(ns.substring(with: NSRange(location: start, length: end - start)))
            if hasVisibleContent(chunk) {
                stages.append(ProofStage(title: hits[i].title, html: chunk))
            }
        }
        return stages.count >= 2 ? stages : nil
    }

    private static func splitByTopLevelList(_ html: String, protected: [NSRange]) -> [ProofStage]? {
        let ns = html as NSString
        let full = NSRange(location: 0, length: ns.length)
        let listRegex = reListCapture
        let itemRegex = reListItem

        for listMatch in listRegex.matches(in: html, range: full) {
            guard !isInside(listMatch.range.location, ranges: protected) else { continue }
            let tag = ns.substring(with: listMatch.range(at: 1)).lowercased()
            let innerRange = listMatch.range(at: 2)
            let inner = ns.substring(with: innerRange)
            let itemMatches = itemRegex.matches(in: inner, range: NSRange(location: 0, length: (inner as NSString).length))
            guard itemMatches.count >= 2 else { continue }

            var stages: [ProofStage] = []
            if listMatch.range.location > 0 {
                let intro = stripBoundaryBreaks(ns.substring(to: listMatch.range.location))
                if hasVisibleContent(intro) {
                    stages.append(ProofStage(title: extractLeadingBoldTitle(from: intro), html: intro))
                }
            }
            let innerNS = inner as NSString
            for (idx, item) in itemMatches.enumerated() {
                let itemBody = innerNS.substring(with: item.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard hasVisibleContent(itemBody) else { continue }
                let wrapped: String
                if tag == "ol" {
                    wrapped = "<ol start=\"\(idx + 1)\"><li>\(itemBody)</li></ol>"
                } else {
                    wrapped = "<ul><li>\(itemBody)</li></ul>"
                }
                let title = extractLeadingBoldTitle(from: itemBody) ?? "Step \(idx + 1)"
                stages.append(ProofStage(title: title, html: wrapped))
            }
            let afterLoc = listMatch.range.location + listMatch.range.length
            if afterLoc < ns.length {
                let tail = stripBoundaryBreaks(ns.substring(from: afterLoc))
                if hasVisibleContent(tail) {
                    stages.append(ProofStage(title: extractLeadingBoldTitle(from: tail), html: tail))
                }
            }
            if stages.count >= 2 { return stages }
        }
        return nil
    }

    private static func splitByParagraphBlocks(_ html: String, protected: [NSRange]) -> [ProofStage]? {
        let ns = html as NSString
        let full = NSRange(location: 0, length: ns.length)

        var excluded = protected
        for m in reListBlock.matches(in: html, range: full) where !isInside(m.range.location, ranges: protected) {
            excluded.append(m.range)
        }

        // Split on top-level <hr>, double <br>, </p><p>, or blank lines.
        let seps = reParagraphSep.matches(in: html, range: full).filter { !isInside($0.range.location, ranges: excluded) }
        guard !seps.isEmpty else { return nil }

        var rawBlocks: [String] = []
        var cursor = 0
        for sep in seps {
            let isClosingP = ns.substring(with: sep.range).lowercased().hasPrefix("</p")
            let sliceEnd = isClosingP ? (sep.range.location + sep.range.length) : sep.range.location
            if sliceEnd > cursor {
                let piece = stripBoundaryBreaks(ns.substring(with: NSRange(location: cursor, length: sliceEnd - cursor)))
                if hasVisibleContent(piece) { rawBlocks.append(piece) }
            }
            cursor = sep.range.location + sep.range.length
        }
        if cursor < ns.length {
            let tail = stripBoundaryBreaks(ns.substring(from: cursor))
            if hasVisibleContent(tail) { rawBlocks.append(tail) }
        }
        guard rawBlocks.count >= 2 else { return nil }
        return rawBlocks.map { block in
            ProofStage(title: extractLeadingBoldTitle(from: block), html: block)
        }
    }

    private static func cleanStageTitle(_ raw: String) -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.hasSuffix(":") {
            title = String(title.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let r = title.range(of: #"^\d+[.)]\s*"#, options: .regularExpression) {
            title.removeSubrange(r)
        }
        return plainPreview(title, limit: 48)
    }

    private static func extractLeadingBoldTitle(from html: String) -> String? {
        guard let groups = matchGroups(of: reLeadingBoldTitle, in: html).first, groups.count > 2 else { return nil }
        let cleaned = cleanStageTitle(groups[2])
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func stripBoundaryBreaks(_ html: String) -> String {
        var s = html.trimmingCharacters(in: .whitespacesAndNewlines)
        while let r = s.range(of: #"(?is)^(?:<br\s*/?>|<hr\s*/?>|\s)+"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        while let r = s.range(of: #"(?is)(?:<br\s*/?>|<hr\s*/?>|\s)+$"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func hasVisibleContent(_ html: String) -> Bool {
        if html.range(of: "<svg", options: .caseInsensitive) != nil || html.range(of: "<img", options: .caseInsensitive) != nil {
            return true
        }
        return !plainPreview(html, limit: 40).isEmpty
    }

    // MARK: Plain text

    /// A clean one-line preview for lists: tags dropped, entities decoded, and common LaTeX converted to Unicode
    /// so card rows never show raw ugly backslashes.
    static func plainPreview(_ html: String, limit: Int = 140) -> String {
        var s = html
        if s.contains("<") {
            s = replacing(rePreviewSVG, in: s, with: " [diagram] ")
            s = replacing(rePreviewBR, in: s, with: " ")
            s = replacing(rePreviewBlockClose, in: s, with: " ")
            s = replacing(rePreviewAnyTag, in: s, with: "")
        }
        if s.contains("&") {
            for (entity, char) in [("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&"), ("&nbsp;", " "), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'")] {
                s = s.replacingOccurrences(of: entity, with: char)
            }
        }
        s = latexToUnicode(s)
        if s.contains("**") { s = replacing(rePreviewMDBold, in: s, with: "$1") }
        if s.contains("`") { s = replacing(rePreviewCode, in: s, with: "$1") }
        s = replacing(rePreviewWhitespace, in: s, with: " ").trimmingCharacters(in: .whitespaces)
        return s.count > limit ? String(s.prefix(limit)) + "…" : s
    }

    /// Best-effort LaTeX-to-Unicode converter for compact 1-2 line previews (never for full card/chat rendering).
    static func latexToUnicode(_ text: String) -> String {
        var s = text
        // Strip inline math delimiters cleanly (no extra spaces inside parens like (\(n=2\)) -> (n=2))
        for d in ["\\\\(", "\\\\)", "\\(", "\\)"] {
            s = s.replacingOccurrences(of: d, with: "")
        }
        // Display delimiters get a space so adjacent words never glue together
        for d in ["\\\\[", "\\\\]", "\\[", "\\]", "$$"] {
            s = s.replacingOccurrences(of: d, with: " ")
        }
        // Strip safe paired single-$ delimiters without touching escaped \$
        if s.contains("$") {
            s = replaceRegex(s, regex: reSingleDollar) { $0[1] }
        }

        // Strip \begin{env} / \end{env}
        if s.contains("\\") {
            s = replacing(reBeginEnd, in: s, with: " ")
            // Row breaks \\ inside environments
            s = replacing(reRowBreak, in: s, with: "; ")

            // Blackboard bold \mathbb{X}
            let bb: [String: String] = [
                "P": "ℙ", "E": "𝔼", "R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ", "F": "𝔽", "H": "ℍ", "1": "𝟙"
            ]
            s = replaceRegex(s, regex: reMathbb) { bb[$0[1]] ?? $0[1] }
        }

        // \frac{a}{b}, \dfrac{a}{b}, \tfrac{a}{b} (two passes handles one level of nesting)
        for _ in 0..<2 {
            s = replaceTwoArgCommand(s, names: ["frac", "dfrac", "tfrac"]) { num, den in
                let n = num.count > 1 && num.contains(where: { $0 == " " || $0 == "+" || $0 == "-" }) ? "(\(num))" : num
                let d = den.count > 1 && den.contains(where: { $0 == " " || $0 == "+" || $0 == "-" }) ? "(\(den))" : den
                return "\(n)/\(d)"
            }
            s = replaceTwoArgCommand(s, names: ["binom", "dbinom", "tbinom"]) { n, k in "C(\(n), \(k))" }
            s = replaceOneArgCommand(s, names: ["sqrt"]) { inner in
                inner.count <= 1 ? "√\(inner)" : "√(\(inner))"
            }
            s = replaceOneArgCommand(s, names: [
                "text", "textrm", "textit", "textbf", "mathrm", "mathbf", "mathit", "mathcal",
                "mathsf", "mathfrak", "mathscr", "operatorname", "boldsymbol", "bm", "overline",
                "underline", "widehat", "widetilde", "hat", "bar", "tilde", "vec", "dot", "ddot"
            ]) { $0 }
        }

        // Spacing & sizing macros
        if s.contains("\\") {
            s = replacing(reSpacingMacros, in: s, with: "")
        }
        for space in ["\\qquad", "\\quad", "\\,", "\\;", "\\:", "\\!", "\\ "] {
            s = s.replacingOccurrences(of: space, with: " ")
        }

        // Common LaTeX symbols -> Unicode (word-boundary safe via command scanner)
        s = replaceLatexCommands(s)

        // Simple superscripts
        let supers: [(String, String)] = [
            ("^{-1}", "⁻¹"), ("^2", "²"), ("^3", "³"), ("^n", "ⁿ"), ("^{2}", "²"), ("^{3}", "³"), ("^{n}", "ⁿ"), ("^*", "*")
        ]
        for (pat, rep) in supers { s = s.replacingOccurrences(of: pat, with: rep) }

        // Escaped punctuation \{ \} \% \_ \$ \& \#
        for (esc, ch) in [("\\{", "{"), ("\\}", "}"), ("\\%", "%"), ("\\_", "_"), ("\\$", "$"), ("\\&", "&"), ("\\#", "#")] {
            s = s.replacingOccurrences(of: esc, with: ch)
        }
        // Clean alignment tabs & remaining grouping braces
        s = s.replacingOccurrences(of: " & ", with: " ")
        s = s.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
        return s
    }

    private static let latexSymbols: [String: String] = [
        // Greek lowercase
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε", "varepsilon": "ε",
        "zeta": "ζ", "eta": "η", "theta": "θ", "vartheta": "θ", "iota": "ι", "kappa": "κ",
        "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ", "pi": "π", "varpi": "π",
        "rho": "ρ", "varrho": "ρ", "sigma": "σ", "varsigma": "ς", "tau": "τ", "upsilon": "υ",
        "phi": "φ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        // Greek uppercase
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π",
        "Sigma": "Σ", "Upsilon": "Υ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        // Relations & logic
        "le": "≤", "leq": "≤", "leqslant": "≤", "ge": "≥", "geq": "≥", "geqslant": "≥",
        "ne": "≠", "neq": "≠", "approx": "≈", "equiv": "≡", "sim": "∼", "simeq": "≃", "cong": "≅",
        "propto": "∝", "ll": "≪", "gg": "≫", "lt": "<", "gt": ">", "coloneqq": "≔",
        "in": "∈", "notin": "∉", "ni": "∋", "subset": "⊂", "subseteq": "⊆", "supset": "⊃", "supseteq": "⊇",
        "cup": "∪", "cap": "∩", "bigcup": "⋃", "bigcap": "⋂", "bigsqcup": "⨆", "sqcup": "⊔",
        "setminus": "∖", "emptyset": "∅", "varnothing": "∅",
        "forall": "∀", "exists": "∃", "nexists": "∄", "neg": "¬", "lnot": "¬", "land": "∧", "wedge": "∧", "lor": "∨", "vee": "∨",
        // Arrows
        "to": "→", "rightarrow": "→", "longrightarrow": "→", "leftarrow": "←", "longleftarrow": "←",
        "leftrightarrow": "↔", "Rightarrow": "⇒", "Longrightarrow": "⇒", "implies": "⇒",
        "Leftarrow": "⇐", "Longleftarrow": "⇐", "Leftrightarrow": "⇔", "iff": "⇔",
        "mapsto": "↦", "uparrow": "↑", "downarrow": "↓", "nearrow": "↗", "searrow": "↘",
        // Operators & calculus
        "infty": "∞", "sum": "∑", "prod": "∏", "int": "∫", "iint": "∬", "oint": "∮",
        "partial": "∂", "nabla": "∇", "times": "×", "cdot": "·", "cdots": "⋯", "ldots": "…", "dots": "…", "vdots": "⋮", "ddots": "⋱",
        "pm": "±", "mp": "∓", "circ": "∘", "oplus": "⊕", "otimes": "⊗", "perp": "⊥", "parallel": "∥",
        "mid": "|", "Vert": "‖", "vert": "|", "langle": "⟨", "rangle": "⟩", "lfloor": "⌊", "rfloor": "⌋", "lceil": "⌈", "rceil": "⌉",
        "blacksquare": "∎", "square": "□", "qed": "∎", "ell": "ℓ", "hbar": "ℏ", "Re": "Re", "Im": "Im",
        // Common function names (drop backslash cleanly)
        "sin": "sin", "cos": "cos", "tan": "tan", "cot": "cot", "sec": "sec", "csc": "csc",
        "arcsin": "arcsin", "arccos": "arccos", "arctan": "arctan", "sinh": "sinh", "cosh": "cosh", "tanh": "tanh",
        "exp": "exp", "log": "log", "ln": "ln", "det": "det", "dim": "dim", "ker": "ker", "deg": "deg",
        "gcd": "gcd", "min": "min", "max": "max", "sup": "sup", "inf": "inf", "lim": "lim", "limsup": "lim sup", "liminf": "lim inf",
        "arg": "arg", "Pr": "Pr", "hom": "hom", "mod": "mod", "pmod": "mod", "bmod": "mod"
    ]

    private static func replaceLatexCommands(_ text: String) -> String {
        guard text.contains("\\") else { return text }
        let chars = Array(text)
        let n = chars.count
        var out = ""
        out.reserveCapacity(n)
        var i = 0
        while i < n {
            if chars[i] == "\\" && i + 1 < n && chars[i + 1].isLetter {
                var j = i + 1
                while j < n && chars[j].isLetter { j += 1 }
                let cmd = String(chars[(i + 1)..<j])
                if let sym = latexSymbols[cmd] {
                    out += sym
                    // Add a separating space if followed immediately by a letter/digit and symbol is a word
                    if j < n && (chars[j].isLetter || chars[j].isNumber) && sym.last?.isLetter == true {
                        out.append(" ")
                    }
                } else {
                    // Drop the raw backslash for unknown commands so previews stay readable
                    out += cmd
                }
                i = j
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    private static func replaceOneArgCommand(_ text: String, names: [String], format: (String) -> String) -> String {
        var s = text
        for name in names {
            let needle = "\\\(name){"
            while let range = s.range(of: needle) {
                guard let (arg, endIdx) = readBracedGroup(in: s, openBrace: s.index(before: range.upperBound)) else { break }
                s.replaceSubrange(range.lowerBound..<endIdx, with: format(arg))
            }
        }
        return s
    }

    private static func replaceTwoArgCommand(_ text: String, names: [String], format: (String, String) -> String) -> String {
        var s = text
        for name in names {
            let needle = "\\\(name){"
            while let range = s.range(of: needle) {
                guard let (first, afterFirst) = readBracedGroup(in: s, openBrace: s.index(before: range.upperBound)) else { break }
                var nextStart = afterFirst
                while nextStart < s.endIndex && s[nextStart] == " " { nextStart = s.index(after: nextStart) }
                guard nextStart < s.endIndex && s[nextStart] == "{",
                      let (second, afterSecond) = readBracedGroup(in: s, openBrace: nextStart) else { break }
                s.replaceSubrange(range.lowerBound..<afterSecond, with: format(first, second))
            }
        }
        return s
    }

    private static func readBracedGroup(in text: String, openBrace: String.Index) -> (String, String.Index)? {
        guard openBrace < text.endIndex && text[openBrace] == "{" else { return nil }
        var depth = 0
        var idx = openBrace
        var escaped = false
        while idx < text.endIndex {
            let ch = text[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    let contentStart = text.index(after: openBrace)
                    return (String(text[contentStart..<idx]), text.index(after: idx))
                }
            }
            idx = text.index(after: idx)
        }
        return nil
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

    // MARK: Regex helpers

    private static func matches(of regex: NSRegularExpression, in text: String) -> [String] {
        matchGroups(of: regex, in: text).map { $0[0] }
    }

    private static func matchGroups(of regex: NSRegularExpression, in text: String) -> [[String]] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            (0..<match.numberOfRanges).map { i in
                let r = match.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
        }
    }
}

extension CardText {
    /// Strips everything outside the card subset: scripts, styles, iframes, event handlers and `javascript:` URLs.
    static func sanitize(_ html: String) -> String {
        guard html.contains("<") || html.contains("=") else { return html }
        var s = html
        if s.contains("<") {
            for pair in reSanitizeTagPairs {
                s = replacing(pair.block, in: s, with: "")
                s = replacing(pair.open, in: s, with: "")
            }
        }
        if s.contains("=") {
            s = replacing(reSanitizeEventHandler, in: s, with: "")
            s = replacing(reSanitizeJavascriptURL, in: s, with: "")
        }
        return s
    }
}
