import Foundation

/// Pure Foundation HTML shell & incremental DOM payload builder for the B2 single-WebView per-card chat transcript.
///
/// Renders the entire message history, quoted math chips, handwriting thumbnails, live streaming reply,
/// and MathJax-rendered card edit / new-card proposals inside **one** `WKWebView` backed by offline MathJax 3.
/// Interactive buttons (Apply, Add Card, Keep talking, Dismiss, Undo) post structured messages to Swift
/// via `window.webkit.messageHandlers.action`.
enum ThreadTranscriptHTML {
    struct LiveState: Equatable, Sendable {
        enum Kind: String, Equatable, Sendable {
            case idle
            case sending
            case streaming
        }

        var kind: Kind = .idle
        var text: String = ""
        var status: String?
    }

    struct RenderedMessage: Codable, Hashable, Sendable {
        var id: String
        var sig: String
        var html: String
    }

    struct Payload: Codable, Hashable, Sendable {
        var messages: [RenderedMessage]
        var liveKind: String
        var liveHTML: String
        var liveStatus: String
        var scrollRequest: Int
    }

    /// Thread-safe bounded cache of rendered messages keyed by message ID + input fingerprint,
    /// so streaming tokens never re-render historical messages through `RichMathHTML.render`.
    private final class MessageRenderCache: @unchecked Sendable {
        struct Entry {
            let inputKey: Int
            let rendered: RenderedMessage
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]
        private let maxEntries = 256

        func get(id: String, inputKey: Int) -> RenderedMessage? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[id], entry.inputKey == inputKey else { return nil }
            return entry.rendered
        }

        func set(id: String, inputKey: Int, rendered: RenderedMessage) {
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= maxEntries && entries[id] == nil {
                entries.removeAll(keepingCapacity: true)
            }
            entries[id] = Entry(inputKey: inputKey, rendered: rendered)
        }
    }

    private static let renderCache = MessageRenderCache()

    private static func cacheKey(
        for msg: ThreadMessage,
        decisions: [String: ProposalDecision],
        currentCard: Card?,
        mutationContext: AIMutationContext?
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(msg)
        if msg.role == .assistant && !msg.proposals.isEmpty {
            for p in msg.proposals {
                hasher.combine(p.id)
                hasher.combine(decisions[p.id])
            }
            hasher.combine(currentCard?.id)
            hasher.combine(currentCard?.front)
            hasher.combine(currentCard?.back)
            hasher.combine(currentCard?.label)
            hasher.combine(currentCard?.tags)
            hasher.combine(currentCard?.lecture)
            hasher.combine(currentCard?.courseOrder)
            hasher.combine(currentCard?.starred)
            hasher.combine(currentCard?.flagged)
            hasher.combine(currentCard?.poolTier)
            hasher.combine(currentCard?.updatedAt)
            if let ctx = mutationContext {
                hasher.combine(ctx.cards.count)
                if let cid = currentCard?.id {
                    hasher.combine(ctx.masteryStates[cid])
                }
                if let courseID = currentCard?.courseID ?? ctx.defaultCourseID {
                    hasher.combine(ctx.masteryConfigs[courseID])
                }
            }
        }
        return hasher.finalize()
    }

    /// Builds the JSON payload sent to `updateTranscript(...)` inside the single transcript `WKWebView`.
    static func buildPayload(
        messages: [ThreadMessage],
        decisions: [String: ProposalDecision],
        currentCard: Card?,
        live: LiveState,
        scrollRequest: Int = 0,
        mutationContext: AIMutationContext? = nil
    ) -> Payload {
        let renderedMessages = messages.map { msg -> RenderedMessage in
            let key = cacheKey(for: msg, decisions: decisions, currentCard: currentCard, mutationContext: mutationContext)
            if let hit = renderCache.get(id: msg.id, inputKey: key) {
                return hit
            }
            let html = renderMessage(msg, decisions: decisions, currentCard: currentCard, mutationContext: mutationContext)
            let sig = signature(for: html)
            let rendered = RenderedMessage(id: msg.id, sig: sig, html: html)
            renderCache.set(id: msg.id, inputKey: key, rendered: rendered)
            return rendered
        }
        let liveHTML: String
        let liveStatus: String
        switch live.kind {
        case .idle:
            liveHTML = ""
            liveStatus = ""
        case .sending:
            liveHTML = ""
            liveStatus = "Sending to Antigravity…"
        case .streaming:
            liveHTML = live.text.isEmpty ? "" : RichMathHTML.render(live.text, mode: .markdown)
            liveStatus = live.status ?? (live.text.isEmpty ? "Antigravity is thinking…" : "Antigravity is writing…")
        }
        return Payload(
            messages: renderedMessages,
            liveKind: live.kind.rawValue,
            liveHTML: liveHTML,
            liveStatus: liveStatus,
            scrollRequest: scrollRequest
        )
    }

    static func encodePayloadJSON(_ payload: Payload) -> String {
        guard let data = try? JSONEncoder().encode(payload),
              let json = String(data: data, encoding: .utf8) else {
            return #"{"messages":[],"liveKind":"idle","liveHTML":"","liveStatus":"","scrollRequest":0}"#
        }
        return json
    }

    // MARK: - Message HTML

    static func renderMessage(
        _ message: ThreadMessage,
        decisions: [String: ProposalDecision],
        currentCard: Card?,
        mutationContext: AIMutationContext? = nil
    ) -> String {
        switch message.role {
        case .user:
            return renderUserMessage(message)
        case .assistant:
            return renderAssistantMessage(message, decisions: decisions, currentCard: currentCard, mutationContext: mutationContext)
        }
    }

    private static func renderUserMessage(_ message: ThreadMessage) -> String {
        var inner = ""
        if let quote = message.quote?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty {
            let renderedQuote = RichMathHTML.render(quote, mode: .markdown)
            inner += "<div class=\"quote-chip\"><span class=\"quote-bar\"></span><div class=\"quote-body\">\(renderedQuote)</div></div>"
        }
        for name in message.attachments {
            let encoded = encodePathComponent(name)
            inner += "<div class=\"ink-wrap\"><img class=\"ink-thumb\" src=\"mm://app/attempt/\(encoded)\" alt=\"Handwriting\"></div>"
        }
        let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let bodyHTML = RichMathHTML.render(message.text, mode: .markdown)
            inner += "<div class=\"msg-body\">\(bodyHTML)</div>"
        }
        if message.intent == "explain" {
            inner += "<div class=\"intent-tag\">✦ Explain</div>"
        }
        return "<div class=\"row row-user\"><div class=\"bubble bubble-user\">\(inner)</div></div>"
    }

    private static func renderAssistantMessage(
        _ message: ThreadMessage,
        decisions: [String: ProposalDecision],
        currentCard: Card?,
        mutationContext: AIMutationContext?
    ) -> String {
        var out = "<div class=\"row row-assistant\">"
        let bodyHTML = RichMathHTML.render(message.text, mode: .markdown)
        out += "<div class=\"bubble bubble-assistant\"><div class=\"sparkle\" aria-hidden=\"true\">✦</div><div class=\"msg-body\">\(bodyHTML)</div></div>"
        for problem in message.lint {
            out += "<div class=\"lint-line\">⚠ Format: \(escapeHTML(problem))</div>"
        }
        let ctx = mutationContext ?? AIMutationContext(
            cards: currentCard.map { [$0] } ?? [],
            defaultCourseID: currentCard?.courseID
        )
        var undecidedApplicable = 0
        for proposal in message.proposals {
            let m = AIMutationEngine.normalize(proposal: proposal, defaultCardID: currentCard?.id, defaultCourseID: currentCard?.courseID ?? ctx.defaultCourseID)
            let report = AIMutationEngine.describe(m, context: ctx)
            let decision = decisions[proposal.id]
            if decision == nil && report.hasEffectiveChanges {
                undecidedApplicable += 1
            }
            out += renderProposal(proposal, report: report, decision: decision, currentCard: currentCard)
        }
        if undecidedApplicable >= 2 {
            let mid = escapeAttr(message.id)
            out += """
            <div class="apply-all-bar">
              <button type="button" class="btn btn-primary" data-action="applyAll" data-message-id="\(mid)">✓ Apply all \(undecidedApplicable) changes</button>
            </div>
            """
        }
        out += "</div>"
        return out
    }

    // MARK: - Proposal HTML

    /// Source-compatible overload for callers passing a `ProposalAssessment`.
    static func renderProposal(
        _ proposal: CardProposal,
        assessment: ProposalAssessment,
        decision: ProposalDecision?,
        currentCard: Card?
    ) -> String {
        let ctx = AIMutationContext(cards: currentCard.map { [$0] } ?? [], defaultCourseID: currentCard?.courseID)
        let m = AIMutationEngine.normalize(proposal: proposal, defaultCardID: currentCard?.id, defaultCourseID: currentCard?.courseID)
        let report = AIMutationEngine.describe(m, context: ctx)
        return renderProposal(proposal, report: report, decision: decision, currentCard: currentCard)
    }

    static func renderProposal(
        _ proposal: CardProposal,
        report: AIMutationItemReport,
        decision: ProposalDecision?,
        currentCard: Card?
    ) -> String {
        let isDelete = proposal.effectiveAction == .delete
        let stateClass: String
        if decision != nil {
            stateClass = "prop-decided"
        } else if isDelete {
            stateClass = "prop-delete"
        } else if report.needsLintConfirmation {
            stateClass = "prop-warn"
        } else {
            stateClass = "prop-active"
        }

        let badgeClass: String
        if isDelete {
            badgeClass = "badge-danger"
        } else if proposal.effectiveAction == .create || proposal.effectiveAction == .deck {
            badgeClass = "badge-accent"
        } else if !report.hasEffectiveChanges {
            badgeClass = "badge-muted"
        } else if report.needsLintConfirmation || !report.isAdditionsOnly {
            badgeClass = "badge-warn"
        } else {
            badgeClass = "badge-good"
        }

        var html = "<div class=\"proposal \(stateClass)\" data-proposal-id=\"\(escapeAttr(proposal.id))\">"
        html += "<div class=\"prop-head\"><span class=\"prop-title\">\(escapeHTML(report.header))</span><span class=\"badge \(badgeClass)\">\(escapeHTML(report.actionBadge))</span></div>"

        if let reason = report.reason {
            let renderedReason = RichMathHTML.render(reason, mode: .markdown)
            html += "<div class=\"prop-reason\">\(renderedReason)</div>"
        }

        if !report.fieldChanges.isEmpty {
            html += "<div class=\"field-diff-table\">"
            for ch in report.fieldChanges {
                let valClass = ch.tone == .destructive ? "field-val field-val-danger" : "field-val"
                html += "<div class=\"field-row\"><span class=\"field-name\">\(escapeHTML(ch.field))</span><span class=\"\(valClass)\">\(escapeHTML(ch.before)) → \(escapeHTML(ch.after))</span></div>"
            }
            html += "</div>"
        }

        if report.cardChangedSinceProposal && decision == nil {
            html += "<div class=\"prop-note prop-note-warn\">ℹ You edited this card after Antigravity looked at it, so the diff below is against your current text.</div>"
        }
        for problem in report.lintProblems {
            html += "<div class=\"prop-note prop-note-warn\">⚠ Format: \(escapeHTML(problem))</div>"
        }
        for problem in proposal.lint {
            html += "<div class=\"prop-note prop-note-warn\">⚠ Antigravity's check: \(escapeHTML(problem))</div>"
        }

        if proposal.effectiveAction == .create {
            html += renderNewCardPreview(proposal)
        } else if proposal.effectiveAction == .edit {
            html += renderEditPreviewAndDiff(proposal, report: report)
        }

        html += renderProposalFooter(proposal, report: report, decision: decision)
        html += "</div>"
        return html
    }

    private static func renderNewCardPreview(_ proposal: CardProposal) -> String {
        var inner = ""
        if let front = proposal.front, !front.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let renderedFront = RichMathHTML.render("<b>\(front)</b>", mode: .cardHTML)
            inner += "<div class=\"preview-label\">Front</div><div class=\"preview-math\">\(renderedFront)</div>"
        }
        if let back = proposal.back, !back.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !inner.isEmpty { inner += "<hr class=\"preview-sep\">" }
            let renderedBack = RichMathHTML.render(back, mode: .cardHTML)
            inner += "<div class=\"preview-label\">Back</div><div class=\"preview-math\">\(renderedBack)</div>"
        }
        return "<div class=\"prop-preview\">\(inner)</div>"
    }

    private static func renderEditPreviewAndDiff(
        _ proposal: CardProposal,
        report: AIMutationItemReport
    ) -> String {
        var out = ""

        var previewInner = ""
        if let front = report.proposedFront {
            let renderedFront = RichMathHTML.render("<b>\(front)</b>", mode: .cardHTML)
            previewInner += "<div class=\"preview-label\">Proposed front</div><div class=\"preview-math\">\(renderedFront)</div>"
        }
        if let back = report.proposedBack {
            if !previewInner.isEmpty { previewInner += "<hr class=\"preview-sep\">" }
            let renderedBack = RichMathHTML.render(back, mode: .cardHTML)
            previewInner += "<div class=\"preview-label\">Proposed back</div><div class=\"preview-math\">\(renderedBack)</div>"
        }
        if !previewInner.isEmpty {
            out += "<div class=\"prop-preview\">\(previewInner)</div>"
        }

        var diffInner = ""
        if let frontDiff = report.frontDiff, !frontDiff.isUnchanged {
            diffInner += renderDiffBlock(title: "Front diff", result: frontDiff)
        }
        if let backDiff = report.backDiff, !backDiff.isUnchanged {
            diffInner += renderDiffBlock(title: "Back diff", result: backDiff)
        }
        if !diffInner.isEmpty {
            let openAttr = !report.isAdditionsOnly ? " open" : ""
            out += "<details class=\"diff-details\"\(openAttr)><summary>View exact character diff</summary>\(diffInner)</details>"
        }
        return out
    }

    private static func renderDiffBlock(title: String, result: TextDiff.Result) -> String {
        var body = ""
        for seg in result.segments {
            let escaped = escapeHTML(seg.text)
            switch seg.kind {
            case .same:
                body += escaped
            case .added:
                body += "<span class=\"diff-add\">\(escaped)</span>"
            case .removed:
                body += "<span class=\"diff-del\">\(escaped)</span>"
            }
        }
        var html = "<div class=\"diff-block\"><div class=\"diff-title\">\(escapeHTML(title))</div><div class=\"diff-code\">\(body)</div>"
        if !result.additionsOnly {
            html += "<div class=\"diff-hint\">Removed text is struck through in red.</div>"
        }
        html += "</div>"
        return html
    }

    private static func renderProposalFooter(
        _ proposal: CardProposal,
        report: AIMutationItemReport,
        decision: ProposalDecision?
    ) -> String {
        let pid = escapeAttr(proposal.id)
        if let decision {
            switch decision.outcome {
            case .applied:
                let appliedLabel = proposal.effectiveAction == .delete ? "✓ Moved to Trash"
                    : (proposal.effectiveAction == .deck ? "✓ Deck settings updated" : "✓ Applied")
                return """
                <div class="prop-footer">
                  <span class="decided decided-good">\(appliedLabel)</span>
                  <div class="prop-spacer"></div>
                  <button type="button" class="btn btn-secondary" data-action="undoApplied" data-proposal-id="\(pid)">Undo</button>
                </div>
                """
            case .addedAsNew:
                let canUndo = decision.createdCardID != nil || decision.undoSnapshot != nil
                let undoBtn = canUndo
                    ? "<button type=\"button\" class=\"btn btn-secondary\" data-action=\"undoAdded\" data-proposal-id=\"\(pid)\">Undo</button>"
                    : ""
                return """
                <div class="prop-footer">
                  <span class="decided decided-good">✓ Added to your cards</span>
                  <div class="prop-spacer"></div>
                  \(undoBtn)
                </div>
                """
            case .dismissed:
                return """
                <div class="prop-footer">
                  <span class="decided decided-muted">Dismissed</span>
                </div>
                """
            }
        }

        var buttons = ""
        if proposal.effectiveAction == .create && report.hasEffectiveChanges {
            let cls = report.needsLintConfirmation ? "btn btn-warn" : "btn btn-primary"
            buttons += "<button type=\"button\" class=\"\(cls)\" data-action=\"addCard\" data-proposal-id=\"\(pid)\">+ Add card</button>"
        } else if proposal.effectiveAction == .delete && report.hasEffectiveChanges {
            buttons += "<button type=\"button\" class=\"btn btn-danger\" data-action=\"apply\" data-proposal-id=\"\(pid)\">Move to Trash</button>"
        } else if report.hasEffectiveChanges {
            let cls = report.needsLintConfirmation ? "btn btn-warn" : "btn btn-primary"
            let label = report.needsLintConfirmation ? "Apply…" : "✓ Apply"
            buttons += "<button type=\"button\" class=\"\(cls)\" data-action=\"apply\" data-proposal-id=\"\(pid)\">\(label)</button>"
        }
        buttons += "<button type=\"button\" class=\"btn btn-secondary\" data-action=\"keepTalking\" data-proposal-id=\"\(pid)\">Keep talking</button>"
        buttons += "<div class=\"prop-spacer\"></div>"
        buttons += "<button type=\"button\" class=\"btn btn-ghost\" data-action=\"dismiss\" data-proposal-id=\"\(pid)\">Dismiss</button>"
        return "<div class=\"prop-footer\">\(buttons)</div>"
    }

    // MARK: - Helpers

    private static func signature(for html: String) -> String {
        // Fast, deterministic FNV-1a 64-bit hash over UTF-8 bytes so unchanged bubbles keep their live MathJax DOM.
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in html.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16) + "-\(html.utf8.count)"
    }

    private static func encodePathComponent(_ name: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?&=#+")
        return name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
    }

    static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func escapeAttr(_ text: String) -> String {
        escapeHTML(text)
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    // MARK: - Self-Contained Single-WebView Shell

    /// Builds the HTML document loaded ONCE into the single transcript `WKWebView` of `CardThreadView`.
    static func documentHTML() -> String {
        return """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
        <style>
          :root {
            color-scheme: light dark;
            --bg: #F6F4EF;
            --surface: #FFFFFF;
            --surface2: #EFECE5;
            --ink: #1C1B19;
            --ink2: #6B6862;
            --accent: #1F7F74;
            --accent-soft: rgba(31, 127, 116, 0.13);
            --good: #2E8B57;
            --good-soft: rgba(46, 139, 87, 0.14);
            --hard: #D98218;
            --hard-soft: rgba(217, 130, 24, 0.15);
            --again: #CC3D3D;
            --again-soft: rgba(204, 61, 61, 0.14);
            --line: #E2DED6;
            --code-bg: rgba(28, 27, 25, 0.065);
            --table-head: rgba(28, 27, 25, 0.045);
          }
          @media (prefers-color-scheme: dark) {
            :root {
              --bg: #17171A;
              --surface: #212126;
              --surface2: #2B2B31;
              --ink: #F2F1EE;
              --ink2: #A3A09A;
              --accent: #5CC8B8;
              --accent-soft: rgba(92, 200, 184, 0.16);
              --good: #4EBD7C;
              --good-soft: rgba(78, 189, 124, 0.18);
              --hard: #F0A23A;
              --hard-soft: rgba(240, 162, 58, 0.18);
              --again: #F06464;
              --again-soft: rgba(240, 100, 100, 0.18);
              --line: #34343A;
              --code-bg: rgba(242, 241, 238, 0.10);
              --table-head: rgba(242, 241, 238, 0.07);
            }
          }
          * { box-sizing: border-box; }
          html, body {
            margin: 0;
            padding: 0;
            height: 100%;
            background: transparent;
            color: var(--ink);
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
            font-size: 16px;
            line-height: 1.55;
            -webkit-text-size-adjust: none;
            -webkit-font-smoothing: antialiased;
            overflow-x: hidden;
          }
          #transcript {
            padding: 16px 16px 24px;
            display: flex;
            flex-direction: column;
            gap: 14px;
          }
          #messages {
            display: flex;
            flex-direction: column;
            gap: 14px;
          }
          #live:empty { display: none; }
          #live {
            display: flex;
            flex-direction: column;
            gap: 10px;
          }

          /* Bubbles */
          .row { display: flex; flex-direction: column; gap: 10px; }
          .row-user { align-items: flex-end; }
          .row-assistant { align-items: stretch; }
          .bubble {
            border-radius: 16px;
            padding: 11px 14px;
            overflow-wrap: anywhere;
            word-break: normal;
          }
          .bubble-user {
            background: var(--accent-soft);
            max-width: min(86%, 560px);
            display: flex;
            flex-direction: column;
            gap: 8px;
          }
          .bubble-assistant {
            background: var(--surface);
            border: 1px solid var(--line);
            margin-right: 18px;
            display: flex;
            align-items: flex-start;
            gap: 10px;
          }
          .sparkle {
            color: var(--accent);
            font-size: 15px;
            line-height: 1.5;
            flex: 0 0 auto;
            user-select: none;
          }
          .msg-body { flex: 1 1 auto; min-width: 0; }
          .msg-body > :first-child { margin-top: 0 !important; }
          .msg-body > :last-child { margin-bottom: 0 !important; }

          /* Quote & handwriting */
          .quote-chip {
            display: flex;
            gap: 8px;
            align-items: stretch;
            padding: 7px 10px;
            border-radius: 10px;
            background: var(--surface2);
            font-size: 14px;
            line-height: 1.4;
          }
          .quote-bar {
            width: 3px;
            border-radius: 2px;
            background: var(--accent);
            flex: 0 0 auto;
          }
          .quote-body { flex: 1 1 auto; min-width: 0; }
          .quote-body > :first-child { margin-top: 0 !important; }
          .quote-body > :last-child { margin-bottom: 0 !important; }
          .ink-wrap { display: flex; }
          .ink-thumb {
            max-width: 100%;
            max-height: 160px;
            border-radius: 8px;
            background: #FFFFFF;
            object-fit: contain;
          }
          .intent-tag {
            font-size: 12px;
            font-weight: 600;
            color: var(--accent);
          }
          .lint-line {
            font-size: 13px;
            color: var(--hard);
            padding-left: 4px;
          }

          /* Live status */
          .status-row {
            display: flex;
            align-items: center;
            gap: 8px;
            color: var(--ink2);
            font-size: 14px;
            padding: 2px 4px;
          }
          .spinner {
            width: 14px;
            height: 14px;
            border: 2px solid var(--line);
            border-top-color: var(--accent);
            border-radius: 50%;
            animation: mm-spin 0.8s linear infinite;
            flex: 0 0 auto;
          }
          @keyframes mm-spin { to { transform: rotate(360deg); } }

          /* Proposals */
          .proposal {
            background: var(--surface);
            border: 1.5px solid var(--line);
            border-radius: 14px;
            padding: 14px;
            margin-right: 10px;
            display: flex;
            flex-direction: column;
            gap: 10px;
          }
          .proposal.prop-active { border-color: color-mix(in srgb, var(--accent) 55%, transparent); }
          .proposal.prop-warn { border-color: color-mix(in srgb, var(--hard) 70%, transparent); }
          .proposal.prop-delete { border-color: color-mix(in srgb, var(--again) 70%, transparent); }
          .proposal.prop-decided { border-color: var(--line); opacity: 0.92; }
          .prop-head {
            display: flex;
            align-items: center;
            justify-content: space-between;
            gap: 8px;
            flex-wrap: wrap;
          }
          .prop-title { font-size: 15px; font-weight: 650; }
          .badge {
            font-size: 12px;
            font-weight: 650;
            padding: 3px 9px;
            border-radius: 999px;
            background: var(--surface2);
          }
          .badge-accent { color: var(--accent); background: var(--accent-soft); }
          .badge-good { color: var(--good); background: var(--good-soft); }
          .badge-warn { color: var(--hard); background: var(--hard-soft); }
          .badge-danger { color: var(--again); background: var(--again-soft); }
          .badge-muted { color: var(--ink2); }
          .field-diff-table {
            display: flex;
            flex-direction: column;
            gap: 5px;
            padding: 9px 11px;
            border-radius: 10px;
            background: var(--surface2);
            font-size: 13.5px;
          }
          .field-row {
            display: flex;
            align-items: baseline;
            gap: 8px;
            flex-wrap: wrap;
          }
          .field-name {
            font-weight: 650;
            color: var(--ink2);
            min-width: 108px;
          }
          .field-val { color: var(--ink); flex: 1 1 auto; }
          .field-val-danger { color: var(--again); font-weight: 600; }
          .apply-all-bar {
            display: flex;
            justify-content: flex-start;
            margin-right: 10px;
          }
          .prop-reason { font-size: 15px; }
          .prop-reason > :first-child { margin-top: 0 !important; }
          .prop-reason > :last-child { margin-bottom: 0 !important; }
          .tag-row { display: flex; flex-wrap: wrap; gap: 6px; }
          .tag-chip {
            font-size: 12px;
            font-weight: 500;
            color: var(--ink2);
            background: var(--surface2);
            padding: 2px 8px;
            border-radius: 999px;
          }
          .prop-note { font-size: 13px; color: var(--ink2); }
          .prop-note-warn { color: var(--hard); }
          .prop-preview {
            background: var(--surface2);
            border-radius: 10px;
            padding: 12px;
            display: flex;
            flex-direction: column;
            gap: 6px;
          }
          .preview-label {
            font-size: 11px;
            font-weight: 700;
            text-transform: uppercase;
            letter-spacing: 0.05em;
            color: var(--ink2);
          }
          .preview-math { font-size: 16px; overflow-wrap: anywhere; }
          .preview-math > :first-child { margin-top: 0 !important; }
          .preview-math > :last-child { margin-bottom: 0 !important; }
          .preview-sep { border: none; border-top: 1px solid var(--line); margin: 4px 0; }

          /* Diff */
          .diff-details {
            font-size: 13px;
            color: var(--ink2);
          }
          .diff-details summary {
            cursor: pointer;
            font-weight: 600;
            color: var(--accent);
            user-select: none;
            padding: 2px 0;
          }
          .diff-block { margin-top: 8px; display: flex; flex-direction: column; gap: 4px; }
          .diff-title { font-size: 12px; font-weight: 650; color: var(--ink2); }
          .diff-code {
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 12.5px;
            line-height: 1.45;
            background: var(--surface2);
            color: var(--ink);
            border-radius: 9px;
            padding: 8px 10px;
            max-height: 180px;
            overflow: auto;
            white-space: pre-wrap;
            word-break: break-word;
          }
          .diff-add { background: var(--good-soft); color: var(--good); border-radius: 3px; padding: 0 2px; }
          .diff-del { background: var(--again-soft); color: var(--again); text-decoration: line-through; border-radius: 3px; padding: 0 2px; }
          .diff-hint { font-size: 11.5px; color: var(--ink2); }

          /* Proposal action buttons */
          .prop-footer {
            display: flex;
            align-items: center;
            gap: 8px;
            flex-wrap: wrap;
            padding-top: 2px;
          }
          .prop-spacer { flex: 1 1 auto; }
          .btn {
            appearance: none;
            -webkit-appearance: none;
            font-family: inherit;
            font-size: 14px;
            font-weight: 600;
            line-height: 1.2;
            padding: 8px 14px;
            border-radius: 10px;
            border: 1px solid transparent;
            cursor: pointer;
            -webkit-tap-highlight-color: transparent;
          }
          .btn:active { opacity: 0.72; transform: scale(0.98); }
          .btn-primary { background: var(--accent); color: #FFFFFF; }
          .btn-warn { background: var(--hard); color: #FFFFFF; }
          .btn-danger { background: var(--again); color: #FFFFFF; }
          .btn-secondary { background: var(--surface2); color: var(--ink); border-color: var(--line); }
          .btn-ghost { background: transparent; color: var(--ink2); padding: 8px 10px; }
          .decided { font-size: 14px; font-weight: 600; }
          .decided-good { color: var(--good); }
          .decided-muted { color: var(--ink2); }

          /* Markdown + Math typography */
          p { margin: 0 0 0.62em; }
          h1, h2, h3, h4, h5, h6 { font-weight: 650; line-height: 1.3; margin: 0.85em 0 0.35em; letter-spacing: -0.01em; }
          h1 { font-size: 1.25em; }
          h2 { font-size: 1.15em; }
          h3 { font-size: 1.06em; }
          h4, h5, h6 { font-size: 1em; color: var(--ink2); }
          b, strong { font-weight: 650; }
          hr { border: none; border-top: 1px solid var(--line); margin: 0.8em 0; }
          ul, ol { padding-left: 1.45em; margin: 0.35em 0 0.62em; }
          li { margin: 0.22em 0; }
          blockquote {
            margin: 0.55em 0;
            padding: 0.45em 0.85em;
            border-left: 3px solid var(--accent);
            background: var(--accent-soft);
            border-radius: 0 8px 8px 0;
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
          pre code { background: transparent; padding: 0; border-radius: 0; font-size: 0.86em; white-space: pre; }
          .mm-table-wrap { width: 100%; overflow-x: auto; -webkit-overflow-scrolling: touch; margin: 0.6em 0; }
          table { border-collapse: collapse; width: auto; min-width: 100%; font-size: 0.94em; }
          th, td { border: 1px solid var(--line); padding: 0.42em 0.68em; text-align: left; vertical-align: top; }
          th { background: var(--table-head); font-weight: 600; }
          img { max-width: 100%; height: auto; border-radius: 6px; }
          .msg-body svg, .preview-math svg { max-width: 100%; height: auto; display: block; margin: 0.55em auto; color: var(--ink); }
          mjx-container { color: inherit; display: inline-block; overflow: visible; }
          mjx-container svg { max-width: none !important; display: inline !important; margin: 0 !important; overflow: visible; }
          .mm-display {
            display: block; max-width: 100%; overflow-x: auto; overflow-y: hidden;
            -webkit-overflow-scrolling: touch; margin: 0.65em 0; padding: 2px 0;
          }
          mjx-container[display="true"] {
            display: flex !important; justify-content: safe center; max-width: 100%;
            overflow-x: auto; overflow-y: hidden; -webkit-overflow-scrolling: touch;
            margin: 0.65em 0 !important; padding: 3px 2px;
          }
          .mm-display mjx-container[display="true"] { margin: 0 !important; padding: 2px 2px; }
        </style>
        <script>
          var mathJaxReady = false;
          var pendingNodes = [];
          var typesetChain = Promise.resolve();
          var lastScrollReq = 0;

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
                  flushPendingTypeset();
                }).catch(function () {
                  mathJaxReady = true;
                });
              }
            }
          };
        </script>
        <script src="mm://app/mathjax.js" async></script>
        </head><body>
        <div id="transcript">
          <div id="messages"></div>
          <div id="live"></div>
        </div>
        <script>
          function isNearBottom() {
            var doc = document.documentElement;
            var body = document.body;
            var scrollTop = window.scrollY || doc.scrollTop || body.scrollTop || 0;
            var clientH = window.innerHeight || doc.clientHeight || 0;
            var scrollH = Math.max(doc.scrollHeight, body.scrollHeight);
            return (scrollH - scrollTop - clientH) < 140;
          }

          function scrollToBottom(smooth) {
            var doc = document.documentElement;
            var top = Math.max(doc.scrollHeight, document.body.scrollHeight);
            if (smooth) {
              try { window.scrollTo({ top: top, behavior: 'smooth' }); return; } catch (e) {}
            }
            window.scrollTo(0, top);
          }

          function fixMedia(root) {
            root.querySelectorAll('img').forEach(function (img) {
              var s = img.getAttribute('src') || '';
              if (s && !/^(mm|data|https?):/.test(s)) {
                var decoded = s;
                try { decoded = decodeURIComponent(s); } catch (e) {}
                img.setAttribute('src', 'mm://app/media/' + encodeURIComponent(decoded));
              }
            });
          }

          function hasMath(html) {
            return html.indexOf('\\\\(') !== -1 || html.indexOf('\\\\[') !== -1 || html.indexOf('\\\\begin{') !== -1;
          }

          function enqueueTypeset(nodes, stickBottom) {
            var valid = nodes.filter(function (n) { return n && n.isConnected; });
            if (!valid.length) return;
            if (!mathJaxReady || !window.MathJax || !MathJax.typesetPromise) {
              valid.forEach(function (n) {
                if (pendingNodes.indexOf(n) === -1) pendingNodes.push(n);
              });
              return;
            }
            typesetChain = typesetChain.then(function () {
              var liveNodes = valid.filter(function (n) { return n && n.isConnected; });
              if (!liveNodes.length) return;
              if (MathJax.typesetClear) {
                try { MathJax.typesetClear(liveNodes); } catch (e) {}
              }
              return MathJax.typesetPromise(liveNodes).then(function () {
                if (stickBottom) scrollToBottom(false);
              }).catch(function () {});
            });
          }

          function flushPendingTypeset() {
            if (!pendingNodes.length) return;
            var batch = pendingNodes.slice();
            pendingNodes = [];
            var stick = isNearBottom();
            enqueueTypeset(batch, stick);
          }

          var liveRenderSeq = 0;
          var lastLiveHTML = '';
          var lastLiveKind = 'idle';
          var lastLiveStatus = '';

          function updateTranscript(payload) {
            if (!payload) return;
            var wasNear = isNearBottom();
            var forceScroll = payload.scrollRequest && payload.scrollRequest !== lastScrollReq;
            if (forceScroll) lastScrollReq = payload.scrollRequest;

            var messagesEl = document.getElementById('messages');
            var existingMap = {};
            Array.prototype.forEach.call(messagesEl.children, function (el) {
              var id = el.getAttribute('data-id');
              if (id) existingMap[id] = el;
            });

            var incoming = payload.messages || [];
            var incomingIds = {};
            var toTypeset = [];
            var addedNewMessage = false;

            incoming.forEach(function (m, idx) {
              incomingIds[m.id] = true;
              var el = existingMap[m.id];
              if (!el) {
                el = document.createElement('div');
                el.className = 'msg-slot';
                el.setAttribute('data-id', m.id);
                el.setAttribute('data-sig', m.sig);
                el.innerHTML = m.html;
                fixMedia(el);
                messagesEl.appendChild(el);
                if (hasMath(m.html)) toTypeset.push(el);
                addedNewMessage = true;
              } else if (el.getAttribute('data-sig') !== m.sig) {
                el.setAttribute('data-sig', m.sig);
                el.innerHTML = m.html;
                fixMedia(el);
                if (hasMath(m.html)) toTypeset.push(el);
              }
              // Keep exact order if messages were merged
              if (messagesEl.children[idx] !== el) {
                messagesEl.insertBefore(el, messagesEl.children[idx] || null);
              }
            });

            // Remove stale nodes if thread was reset
            Array.prototype.slice.call(messagesEl.children).forEach(function (el) {
              var id = el.getAttribute('data-id');
              if (!id || !incomingIds[id]) messagesEl.removeChild(el);
            });

            // Update live streaming area cleanly without touching committed messages
            var liveEl = document.getElementById('live');
            var kind = payload.liveKind || 'idle';
            var liveHTML = payload.liveHTML || '';
            var liveStatus = payload.liveStatus || '';

            if (kind === 'idle') {
              if (lastLiveKind !== 'idle') {
                liveEl.innerHTML = '';
                lastLiveHTML = '';
                lastLiveStatus = '';
              }
            } else {
              var bodyNode = liveEl.querySelector('#live-body');
              var statusNode = liveEl.querySelector('#live-status-text');
              if (liveHTML) {
                if (!bodyNode) {
                  liveEl.innerHTML =
                    '<div class="row row-assistant">' +
                      '<div class="bubble bubble-assistant">' +
                        '<div class="sparkle" aria-hidden="true">✦</div>' +
                        '<div class="msg-body" id="live-body"></div>' +
                      '</div>' +
                    '</div>' +
                    '<div class="status-row"><span class="spinner"></span><span id="live-status-text"></span></div>';
                  bodyNode = liveEl.querySelector('#live-body');
                  statusNode = liveEl.querySelector('#live-status-text');
                }
                if (liveHTML !== lastLiveHTML) {
                  lastLiveHTML = liveHTML;
                  bodyNode.innerHTML = liveHTML;
                  fixMedia(bodyNode);
                  if (hasMath(liveHTML)) {
                    var mySeq = ++liveRenderSeq;
                    var stickNow = wasNear || forceScroll;
                    if (mathJaxReady && window.MathJax && MathJax.typesetPromise) {
                      typesetChain = typesetChain.then(function () {
                        if (mySeq !== liveRenderSeq || !bodyNode.isConnected) return;
                        if (MathJax.typesetClear) {
                          try { MathJax.typesetClear([bodyNode]); } catch (e) {}
                        }
                        return MathJax.typesetPromise([bodyNode]).then(function () {
                          if (stickNow) scrollToBottom(false);
                        }).catch(function () {});
                      });
                    } else if (pendingNodes.indexOf(bodyNode) === -1) {
                      pendingNodes.push(bodyNode);
                    }
                  }
                }
              } else {
                if (!statusNode || bodyNode) {
                  liveEl.innerHTML = '<div class="status-row"><span class="spinner"></span><span id="live-status-text"></span></div>';
                  statusNode = liveEl.querySelector('#live-status-text');
                  lastLiveHTML = '';
                }
              }
              if (statusNode && liveStatus !== lastLiveStatus) {
                statusNode.textContent = liveStatus;
                lastLiveStatus = liveStatus;
              }
            }
            lastLiveKind = kind;

            var shouldStick = wasNear || forceScroll || addedNewMessage;
            if (toTypeset.length) {
              enqueueTypeset(toTypeset, shouldStick);
            }
            if (shouldStick) {
              scrollToBottom(forceScroll);
            }
          }

          document.addEventListener('click', function (e) {
            var btn = e.target.closest ? e.target.closest('button[data-action]') : null;
            if (!btn) return;
            var action = btn.getAttribute('data-action');
            var proposalId = btn.getAttribute('data-proposal-id') || '';
            var messageId = btn.getAttribute('data-message-id') || '';
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.action) {
              window.webkit.messageHandlers.action.postMessage({ type: action, proposalId: proposalId, messageId: messageId });
            }
          });
        </script></body></html>
        """
    }
}
