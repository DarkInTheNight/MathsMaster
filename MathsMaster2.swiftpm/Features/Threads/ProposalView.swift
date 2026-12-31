import SwiftUI

/// Claude's suggested change to a card, inside the conversation: the diff, the additions-only badge, and Apply / Keep talking.
/// Everything shown comes from the app's own check of the proposal against the card as it is now.
struct ProposalView: View {
    let proposal: CardProposal
    let session: CardThreadSession
    var mediaFolder: URL?
    var onKeepTalking: () -> Void

    @State private var showPreview = false
    @State private var confirming = false
    @State private var refused = false

    var body: some View {
        let report = session.report(for: proposal)
        let assessment = session.assessment(of: proposal)
        let decision = session.decision(for: proposal)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label(report.header, systemImage: proposal.effectiveAction == .delete ? "trash" : "pencil.and.outline")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Spacer()
                badge(assessment, report: report)
            }
            if let summary = proposal.effectiveReason {
                if RichMathHTML.containsRichContent(summary) {
                    RichMathView(content: summary, mode: .markdown, style: .compact, mediaFolder: mediaFolder, fontSize: 15, minHeight: 20)
                } else {
                    Text(summary).font(.callout)
                }
            }
            if !report.fieldChanges.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(report.fieldChanges.enumerated()), id: \.offset) { _, ch in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(ch.field).font(.caption.weight(.semibold)).foregroundStyle(Theme.ink2).frame(width: 96, alignment: .leading)
                            Text("\(ch.before) → \(ch.after)")
                                .font(.caption)
                                .foregroundStyle(ch.tone == .destructive ? Theme.again : Theme.ink)
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if report.cardChangedSinceProposal && decision == nil {
                note("You edited this card after Antigravity looked at it, so the diff below is against your current text.", systemImage: "info.circle", colour: Theme.hard)
            }
            ForEach(report.lintProblems, id: \.self) { note("Format: \($0)", systemImage: "exclamationmark.triangle", colour: Theme.hard) }
            ForEach(proposal.lint, id: \.self) { note("Antigravity's own check: \($0)", systemImage: "exclamationmark.triangle", colour: Theme.hard) }
            if assessment.isNewCard { newCardBody } else { diffBody(assessment) }
            if let decision { decided(decision) } else { actions(assessment, report: report) }
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(borderColour(report, decision), lineWidth: 1.5))
        .confirmationDialog("Apply a change that has format warnings?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Apply anyway") {
                Task { await session.apply(proposal, confirmed: true) }
            }
            Button("Keep talking", role: .cancel) { onKeepTalking() }
        } message: {
            Text("The new text doesn't follow the card format (see the warnings). You can Undo with 1 tap.")
        }
    }

    // MARK: Pieces

    private func badge(_ a: ProposalAssessment, report: AIMutationItemReport) -> some View {
        Text(report.actionBadge)
            .font(.caption.weight(.semibold))
            .foregroundStyle(proposal.effectiveAction == .delete ? Theme.again : (report.needsLintConfirmation ? Theme.hard : Theme.accent))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Theme.surface2, in: Capsule())
    }

    private func note(_ text: String, systemImage: String, colour: Color) -> some View {
        Label { Text(text).font(.footnote) } icon: { Image(systemName: systemImage).foregroundStyle(colour) }
    }

    @ViewBuilder
    private func diffBody(_ a: ProposalAssessment) -> some View {
        if let front = a.front, !front.isUnchanged { diffBlock("Front", front) }
        if let back = a.back, !back.isUnchanged { diffBlock("Back", back) }
        if a.hasChanges {
            Button { showPreview.toggle() } label: { Label(showPreview ? "Hide preview" : "Preview the result", systemImage: "eye") }
                .font(.footnote).buttonStyle(.borderless)
            if showPreview {
                VStack(alignment: .leading, spacing: 8) {
                    if let front = proposal.front, front != session.card?.front {
                        RichMathView(content: front, mode: .cardHTML, style: .chat, mediaFolder: mediaFolder, fontSize: 16, minHeight: 24)
                    }
                    if let back = proposal.back {
                        RichMathView(content: back, mode: .cardHTML, style: .chat, mediaFolder: mediaFolder, fontSize: 16, minHeight: 24)
                    }
                }
                .padding(12).background(Theme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func diffBlock(_ title: String, _ result: TextDiff.Result) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(Theme.ink2)
            ScrollView {
                Text(DiffText.attributed(result))
                    .font(.system(.footnote, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 200)
            .padding(8)
            .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            if !result.additionsOnly {
                Text("Removed text is struck through in red.").font(.caption).foregroundStyle(Theme.ink2)
            }
        }
    }

    @ViewBuilder
    private var newCardBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let front = proposal.front {
                RichMathView(content: "<b>" + front + "</b>", mode: .cardHTML, style: .chat, mediaFolder: mediaFolder, fontSize: 16, minHeight: 24)
            }
            if let back = proposal.back, !back.isEmpty {
                Divider()
                RichMathView(content: back, mode: .cardHTML, style: .chat, mediaFolder: mediaFolder, fontSize: 16, minHeight: 24)
            }
        }
        .padding(12).background(Theme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func actions(_ a: ProposalAssessment, report: AIMutationItemReport) -> some View {
        HStack(spacing: 10) {
            if proposal.effectiveAction == .create {
                Button {
                    if report.needsLintConfirmation { confirming = true } else { Task { await session.addAsNewCard(proposal) } }
                } label: { Label("Add card", systemImage: "plus") }
                    .buttonStyle(.borderedProminent)
            } else if report.hasEffectiveChanges {
                Button {
                    if report.needsLintConfirmation { confirming = true } else { Task { refused = !(await session.apply(proposal, confirmed: false)) } }
                } label: {
                    Label(proposal.effectiveAction == .delete ? "Move to Trash" : (report.needsLintConfirmation ? "Apply…" : "Apply"),
                          systemImage: proposal.effectiveAction == .delete ? "trash" : "checkmark")
                }
                    .buttonStyle(.borderedProminent)
                    .tint(proposal.effectiveAction == .delete ? Theme.again : (report.needsLintConfirmation ? Theme.hard : Theme.accent))
            }
            Button("Keep talking") { onKeepTalking() }.buttonStyle(.bordered)
            Spacer()
            Button("Dismiss") { Task { await session.dismiss(proposal) } }.buttonStyle(.borderless).foregroundStyle(Theme.ink2)
        }
        if refused { Text("That change couldn't be applied.").font(.footnote).foregroundStyle(Theme.again) }
    }

    @ViewBuilder
    private func decided(_ d: ProposalDecision) -> some View {
        HStack {
            switch d.outcome {
            case .applied:
                Label("Applied", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.good)
                Spacer()
                Button("Undo") { Task { await session.undoApplied(proposal) } }.buttonStyle(.bordered)
            case .addedAsNew:
                Label("Added to your cards", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.good)
                Spacer()
                if d.createdCardID != nil || d.undoSnapshot != nil {
                    Button("Undo") { Task { await session.undoAddedCard(proposal) } }.buttonStyle(.bordered)
                }
            case .dismissed:
                Label("Dismissed", systemImage: "xmark.circle").foregroundStyle(Theme.ink2)
                Spacer()
            }
        }
        .font(.subheadline)
    }

    private func borderColour(_ report: AIMutationItemReport, _ d: ProposalDecision?) -> Color {
        if d != nil { return Theme.line }
        if proposal.effectiveAction == .delete { return Theme.again.opacity(0.65) }
        return report.needsLintConfirmation ? Theme.hard.opacity(0.7) : Theme.accent.opacity(0.5)
    }
}
