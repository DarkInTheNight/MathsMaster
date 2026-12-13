import Foundation

/// Wording the app puts into messages (kept in one place so it is testable).
enum ThreadPrompts {
    /// Sent when the question is only a Pencil image (the API needs a non-empty message).
    static let inkQuestion = "My question is handwritten in the attached image."

    /// The *Explain* button's prefilled question.
    static let explain = "Explain this card to me: what is the idea, and why does each step follow from the one before?"

    /// The question quoted into the message when the owner tapped a line of the card.
    static func compose(question: String, quote: String?) -> String {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = quote?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !line.isEmpty else { return q }
        let body = q.isEmpty ? "Can you explain this?" : q
        return "About this line of the card:\n> \(line.replacingOccurrences(of: "\n", with: "\n> "))\n\n\(body)"
    }

    /// What goes over the wire: the owner's question (or just the Pencil note), with the quoted line in front.
    static func wireText(question: String, quote: String?, hasInk: Bool) -> String {
        var q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasInk { q = q.isEmpty ? inkQuestion : q + "\n\n" + inkQuestion }
        return compose(question: q, quote: quote)
    }

    /// The user message *Check my work* sends along with the cropped scratchpad PNG (intent `check_attempt`).
    static let checkMyWork = "Check my work on this card: my handwritten attempt is in the attached image."

    /// Opens a thread from *Check my attempt* with a follow-up question about the marking.
    static func discussMarking(summary: String?) -> String {
        guard let s = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            return "Can we go through how you marked my attempt?"
        }
        return "You marked my attempt: “\(s)” Can we go through it?"
    }

    /// Text for the composer from a `transcribe` result (HTML subset with MathJax): line breaks become newlines, tags go.
    static func plainText(fromHTML html: String) -> String {
        var s = html
        for br in ["<br>", "<br/>", "<br />", "</p>", "</li>", "</div>"] { s = s.replacingOccurrences(of: br, with: "\n", options: .caseInsensitive) }
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, char) in [("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&"), ("&nbsp;", " ")] { s = s.replacingOccurrences(of: entity, with: char) }
        return s.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// How `check_attempt` marked an attempt, ready to show.
struct AttemptMarking: Codable, Hashable, Sendable {
    enum Verdict: String, Hashable, Sendable {
        case correct, minorIssues, majorIssues, incorrect, unclear
        init(raw: String) {
            switch raw.lowercased() {
            case "correct", "right": self = .correct
            case "minor_issues", "minor": self = .minorIssues
            case "major_issues", "major": self = .majorIssues
            case "incorrect", "wrong": self = .incorrect
            default: self = .unclear
            }
        }
        var label: String {
            switch self {
            case .correct: return "Correct"
            case .minorIssues: return "Minor issues"
            case .majorIssues: return "Major issues"
            case .incorrect: return "Incorrect"
            case .unclear: return "Couldn't tell"
            }
        }
    }
    var verdictRaw: String
    var summary: String?
    var html: String?
    var issues: [VPSCheckAttemptResult.Issue]
    var detectedWeaknesses: [VPSDetectedWeakness] = []
    var at: Date

    var verdict: Verdict { Verdict(raw: verdictRaw) }

    init(result: VPSCheckAttemptResult, at: Date = Date()) {
        verdictRaw = result.verdict
        summary = result.summary
        html = result.html
        issues = result.issues ?? []
        detectedWeaknesses = result.detectedWeaknesses ?? []
        self.at = at
    }

    enum CodingKeys: String, CodingKey {
        case verdictRaw, summary, html, issues, detectedWeaknesses, at
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        verdictRaw = try c.decode(String.self, forKey: .verdictRaw)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        html = try c.decodeIfPresent(String.self, forKey: .html)
        issues = try c.decodeIfPresent([VPSCheckAttemptResult.Issue].self, forKey: .issues) ?? []
        detectedWeaknesses = try c.decodeIfPresent([VPSDetectedWeakness].self, forKey: .detectedWeaknesses) ?? []
        at = try c.decodeIfPresent(Date.self, forKey: .at) ?? Date(timeIntervalSince1970: 0)
    }

    /// HTML for the marking pane: Claude's own `html` when present, else the summary and issues.
    var displayHTML: String {
        if let h = html, !h.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return h }
        var parts: [String] = []
        if let s = summary, !s.isEmpty { parts.append(s) }
        if !issues.isEmpty {
            parts.append("<ul>" + issues.map { i in
                "<li>" + [i.quote.map { "<i>\($0)</i>" }, i.problem, i.suggestion.map { "<b>Fix:</b> \($0)" }].compactMap { $0 }.joined(separator: "<br>") + "</li>"
            }.joined() + "</ul>")
        }
        return parts.joined(separator: "<br><br>")
    }
}
