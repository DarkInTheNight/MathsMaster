import SwiftUI

/// Claude's marking of the handwritten attempt, shown above the answer in the review screen (design plan §4.3).
struct AttemptMarkingPanel: View {
    let card: Card
    let checker: AttemptChecker
    var mediaFolder: URL?
    var onDiscuss: (String?) -> Void

    @State private var collapsed = false

    var body: some View {
        let state = checker.state(for: card)
        if state != .idle {
            VStack(alignment: .leading, spacing: 8) {
                header(state)
                if !collapsed { bodyView(state) }
            }
            .padding(12)
            .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(tint(state).opacity(0.6), lineWidth: 1.5))
            .padding(.horizontal, 12).padding(.top, 8)
        }
    }

    private func header(_ state: AttemptChecker.State) -> some View {
        HStack(spacing: 8) {
            switch state {
            case .done(let marking):
                Image(systemName: icon(marking.verdict)).foregroundStyle(tint(state))
                Text("Claude's marking: \(marking.verdict.label)").font(.subheadline.weight(.semibold))
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.again)
                Text("Couldn't check your attempt").font(.subheadline.weight(.semibold))
            default:
                ProgressView().controlSize(.small)
                Text("Claude is checking your attempt").font(.subheadline.weight(.semibold))
            }
            Spacer()
            if case .done = state {
                Button { collapsed.toggle() } label: { Image(systemName: collapsed ? "chevron.down" : "chevron.up") }.buttonStyle(.borderless)
            }
            Button { checker.reset() } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless).foregroundStyle(Theme.ink2).accessibilityLabel("Close the marking")
        }
    }

    @ViewBuilder
    private func bodyView(_ state: AttemptChecker.State) -> some View {
        switch state {
        case .sending:
            Text("Sending your attempt…").font(.footnote).foregroundStyle(Theme.ink2)
        case .waiting(let line):
            Text(line).font(.footnote).foregroundStyle(Theme.ink2)
            Button("Cancel") { checker.cancel() }.buttonStyle(.bordered).controlSize(.small)
        case .failed(let error):
            Text(error.userMessage).font(.footnote)
        case .done(let marking):
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    RichMathView(
                        content: marking.displayHTML,
                        mode: .markdown,
                        style: .chat,
                        mediaFolder: mediaFolder,
                        fontSize: 16,
                        minHeight: 24
                    )
                    if !marking.issues.isEmpty && (marking.html ?? "").isEmpty == false {
                        ForEach(Array(marking.issues.enumerated()), id: \.offset) { _, issue in
                            VStack(alignment: .leading, spacing: 3) {
                                if let q = issue.quote, !q.isEmpty { issueLine("“\(q)”", italic: true, color: Theme.ink2) }
                                if let p = issue.problem, !p.isEmpty { issueLine(p, italic: false, color: Theme.ink) }
                                if let s = issue.suggestion, !s.isEmpty { issueLine("**Fix:** \(s)", italic: false, color: Theme.good) }
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 260)
            Button { onDiscuss(marking.summary) } label: { Label("Discuss this with Claude", systemImage: "bubble.left.and.bubble.right") }
                .buttonStyle(.bordered).controlSize(.small)
        case .idle:
            EmptyView()
        }
    }

    @ViewBuilder
    private func issueLine(_ text: String, italic: Bool, color: Color) -> some View {
        if RichMathHTML.containsRichContent(text) {
            RichMathView(content: text, mode: .markdown, style: .compact, mediaFolder: mediaFolder, fontSize: 14, minHeight: 18)
        } else {
            Text(text).font(italic ? .footnote.italic() : .footnote).foregroundStyle(color)
        }
    }

    private func icon(_ v: AttemptMarking.Verdict) -> String {
        switch v {
        case .correct: return "checkmark.seal.fill"
        case .minorIssues: return "exclamationmark.circle.fill"
        case .majorIssues, .incorrect: return "xmark.octagon.fill"
        case .unclear: return "questionmark.circle.fill"
        }
    }

    private func tint(_ state: AttemptChecker.State) -> Color {
        switch state {
        case .done(let m):
            switch m.verdict {
            case .correct: return Theme.good
            case .minorIssues: return Theme.hard
            case .majorIssues, .incorrect: return Theme.again
            case .unclear: return Theme.ink2
            }
        case .failed: return Theme.again
        default: return Theme.accent
        }
    }
}
