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
        let assessment = session.assessment(of: proposal)
        let decision = session.decision(for: proposal)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label(assessment.isNewCard ? "Suggested new card" : "Suggested change", systemImage: "pencil.and.outline")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                badge(assessment)
            }
            if let summary = proposal.effectiveReason {
                if RichMathHTML.containsRichContent(summary) {
                    RichMathView(content: summary, mode: .markdown, style: .compact, mediaFolder: mediaFolder, fontSize: 15, minHeight: 20)
                } else {
                    Text(summary).font(.callout)
                }
            }
            if !proposal.tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(proposal.tags, id: \.self) { tag in
                            Text("#\(tag)")
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Theme.surface2, in: Capsule())
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                }
            }
            if assessment.cardChangedSinceProposal && decision == nil {
                note("You edited this card after Antigravity looked at it, so the diff below is against your current text.", systemImage: "info.circle", colour: Theme.hard)
            }
            ForEach(assessment.lintProblems, id: \.self) { note("Format: \($0)", systemImage: "exclamationmark.triangle", colour: Theme.hard) }
            ForEach(proposal.lint, id: \.self) { note("Antigravity's own check: \($0)", systemImage: "exclamationmark.triangle", colour: Theme.hard) }
            if assessment.isNewCard { newCardBody } else { diffBody(assessment) }
            if let decision { decided(decision) } else { actions(assessment) }
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(borderColour(assessment, decision), lineWidth: 1.5))
        .confirmationDialog(confirmTitle(assessment), isPresented: $confirming, titleVisibility: .visible) {
            Button(assessment.isDestructive ? "Replace my wording" : "Apply anyway", role: assessment.isDestructive ? .destructive : nil) {
                Task { await session.apply(proposal, confirmed: true) }
            }
            Button("Keep talking", role: .cancel) { onKeepTalking() }
        } message: {
            Text(assessment.isDestructive
                 ? "This removes or rewrites \(assessment.removedCount) characters of what's on the card now. The old wording is kept in the card's revisions."
                 : "The new text doesn't follow the card format (see the warnings). The old wording is kept in the card's revisions.")
        }
    }

    // MARK: Pieces

    private func badge(_ a: ProposalAssessment) -> some View {
        Group {
            if a.isNewCard {
                let kindLabel = proposal.effectiveLabel.flatMap { CardLabel(rawValue: $0.lowercased())?.displayName } ?? "New card"
                Label(kindLabel, systemImage: "plus.circle").foregroundStyle(Theme.accent)
            } else if !a.hasChanges {
                Label("No change", systemImage: "equal.circle").foregroundStyle(Theme.ink2)
            } else if a.isAdditionsOnly {
                Label("Additions only", systemImage: "checkmark.seal.fill").foregroundStyle(Theme.good)
            } else {
                Label("Rewrites your wording", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.hard)
            }
        }
        .font(.caption.weight(.semibold))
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
    private func actions(_ a: ProposalAssessment) -> some View {
        HStack(spacing: 10) {
            if a.isNewCard {
                Button { Task { await session.addAsNewCard(proposal) } } label: { Label("Add card", systemImage: "plus") }
                    .buttonStyle(.borderedProminent)
            } else if a.hasChanges {
                Button {
                    if a.needsConfirmation { confirming = true } else { Task { refused = !(await session.apply(proposal, confirmed: false)) } }
                } label: { Label(a.needsConfirmation ? "Apply…" : "Apply", systemImage: "checkmark") }
                    .buttonStyle(.borderedProminent)
                    .tint(a.needsConfirmation ? Theme.hard : Theme.accent)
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
                Label("Applied to the card", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.good)
                Spacer()
                Button("Undo") { Task { await session.undoApplied(proposal) } }.buttonStyle(.bordered)
            case .addedAsNew:
                Label("Added to your cards", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.good)
                Spacer()
                if d.createdCardID != nil {
                    Button("Undo") { Task { await session.undoAddedCard(proposal) } }.buttonStyle(.bordered)
                }
            case .dismissed:
                Label("Dismissed", systemImage: "xmark.circle").foregroundStyle(Theme.ink2)
                Spacer()
            }
        }
        .font(.subheadline)
    }

    private func confirmTitle(_ a: ProposalAssessment) -> String {
        a.isDestructive ? "This replaces wording on your card" : "Apply a change that breaks the card format?"
    }

    private func borderColour(_ a: ProposalAssessment, _ d: ProposalDecision?) -> Color {
        if d != nil { return Theme.line }
        return a.needsConfirmation ? Theme.hard.opacity(0.7) : Theme.accent.opacity(0.5)
    }
}
