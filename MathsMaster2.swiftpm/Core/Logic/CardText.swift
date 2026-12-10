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
        for match in matches(of: #"\b(Theorem|Lemma|Proposition|Corollary|Definition|Example|Exercise|Section|Chapter)\s+\d+(\.\d+)*"#, in: text) {
            add(.contextualNumbering, "“\(match)” refers to the notes' numbering. Name the result instead.")
        }
        for match in matches(of: #"(?i)\b(equation|eq\.)\s*\(\d+(\.\d+)*\)"#, in: text) {
            add(.contextualNumbering, "“\(match)” refers to the notes' numbering. Restate it instead.")
        }
        for match in matches(of: #"(?i)\b(previous|next|earlier|last|other|above)\s+card"#, in: text) {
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
        for m in matchGroups(of: #"\\(begin|end)\{([^}]*)\}"#, in: text) {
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
        for m in matchGroups(of: #"<(/?)([a-zA-Z][a-zA-Z0-9]*)\b[^>]*?(/?)>"#, in: text) {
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

    // MARK: Sections

    /// The guidelines' bold section headers, e.g. `<b>1. Motivation:</b>` → "Motivation".
    /// The card web view numbers the same `<b>` elements, so chip `n` scrolls to header `n`.
    static func sections(in html: String) -> [String] {
        matchGroups(of: #"<b>([^<]{1,60}?):\s*</b>"#, in: html).map { m in
            var title = m[1].trimmingCharacters(in: .whitespaces)
            if let r = title.range(of: #"^\d+[.)]\s*"#, options: .regularExpression) {
                title.removeSubrange(r)
            }
            return plainPreview(title, limit: 60)
        }
    }

    // MARK: Plain text

    /// A clean one-line preview for lists: tags dropped, entities decoded, and common LaTeX converted to Unicode
    /// so card rows never show raw ugly backslashes.
    static func plainPreview(_ html: String, limit: Int = 140) -> String {
        var s = html.replacingOccurrences(of: #"<svg[\s\S]*?</svg>"#, with: " [diagram] ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<br\s*/?>"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"</(p|div|li|tr|h[1-6])>"#, with: " ", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        for (entity, char) in [("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&"), ("&nbsp;", " "), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'")] {
            s = s.replacingOccurrences(of: entity, with: char)
        }
        s = latexToUnicode(s)
        s = s.replacingOccurrences(of: #"\*\*([^\*]+)\*\*"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"`([^`]+)`"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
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
        s = replaceRegex(s, pattern: #"(?<!\\)\$([^$\n]+?)(?<!\\)\$"#) { $0[1] }

        // Strip \begin{env} / \end{env}
        s = s.replacingOccurrences(of: #"\\(begin|end)\{[^}]*\}"#, with: " ", options: .regularExpression)
        // Row breaks \\ inside environments
        s = s.replacingOccurrences(of: #"\\\\(\[[^\]]*\])?"#, with: "; ", options: .regularExpression)

        // Blackboard bold \mathbb{X}
        let bb: [String: String] = [
            "P": "ℙ", "E": "𝔼", "R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ", "F": "𝔽", "H": "ℍ", "1": "𝟙"
        ]
        s = replaceRegex(s, pattern: #"\\mathbb\{([A-Za-z0-9])\}"#) { bb[$0[1]] ?? $0[1] }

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
        s = s.replacingOccurrences(of: #"\\(left|right|bigl|bigr|Bigl|Bigr|biggl|biggr|Biggl|Biggr|big|Big|bigg|Bigg|displaystyle|textstyle|scriptstyle|limits|nolimits|notag|nonumber)\b"#,
                                   with: "", options: .regularExpression)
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

    private static func replaceRegex(_ text: String, pattern: String, transform: ([String]) -> String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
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

    private static func matches(of pattern: String, in text: String) -> [String] {
        matchGroups(of: pattern, in: text).map { $0[0] }
    }

    private static func matchGroups(of pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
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
        var s = html
        for tag in ["script", "style", "iframe", "object", "embed", "link", "meta"] {
            s = s.replacingOccurrences(of: "<\(tag)[\\s\\S]*?</\(tag)\\s*>", with: "", options: [.regularExpression, .caseInsensitive])
            s = s.replacingOccurrences(of: "<\(tag)\\b[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
        }
        s = s.replacingOccurrences(of: #"\s+on[a-zA-Z]+\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)(href|src|xlink:href)\s*=\s*("|')\s*javascript:[^"']*("|')"#, with: "", options: .regularExpression)
        return s
    }
}
