import Foundation

/// What applying a proposal to the card as it is now would do, and whether it needs the owner's explicit say-so.
struct ProposalAssessment: Hashable, Sendable {
    var isNewCard: Bool
    var front: TextDiff.Result?
    var back: TextDiff.Result?
    /// Lint problems in the proposed text (a `$`, unbalanced `\( \)`, …), from the app's own check.
    var lintProblems: [String]
    /// The card was edited after Claude saw it, so the diff is against newer text than Claude's.
    var cardChangedSinceProposal: Bool

    var hasChanges: Bool { isNewCard || [front, back].contains { $0 != nil && !($0!.isUnchanged) } }
    /// Some of the card's existing text would be removed or rewritten.
    var isDestructive: Bool { [front, back].contains { $0 != nil && !$0!.additionsOnly } }
    var removedCount: Int { (front?.removedCount ?? 0) + (back?.removedCount ?? 0) }
    var addedCount: Int { (front?.addedCount ?? 0) + (back?.addedCount ?? 0) }
    /// Apply goes through a confirmation (never silently): existing wording would be lost, or the new text breaks the card format.
    var needsConfirmation: Bool { isDestructive || !lintProblems.isEmpty }
    /// An edit to an existing card that passes the additions-only check.
    var isAdditionsOnly: Bool { !isNewCard && !isDestructive }
}

enum ProposalPolicy {
    /// Re-checks `proposal` against `card` (the card as it is now; nil for a new card).
    static func assess(_ proposal: CardProposal, against card: Card?) -> ProposalAssessment {
        guard let card, !proposal.isNewCard else {
            let front = proposal.front ?? "", back = proposal.back ?? ""
            return ProposalAssessment(isNewCard: true, front: nil, back: nil,
                                      lintProblems: CardText.lint(front: front, back: back).map(\.message),
                                      cardChangedSinceProposal: false)
        }
        let frontDiff = proposal.front.map { TextDiff.evaluate(original: card.front, proposed: $0) }
        let backDiff = proposal.back.map { TextDiff.evaluate(original: card.back, proposed: $0) }
        // Lint only the fields that actually change, so old problems in untouched text don't block a good edit.
        var problems: [String] = []
        if let f = proposal.front, f != card.front { problems += CardText.lint(f, field: .front).map(\.message) }
        if let b = proposal.back, b != card.back { problems += CardText.lint(b, field: .back).map(\.message) }
        let seenFront = proposal.original?.front, seenBack = proposal.original?.back
        let changed = (seenFront != nil && seenFront != card.front) || (seenBack != nil && seenBack != card.back)
        return ProposalAssessment(isNewCard: false, front: frontDiff, back: backDiff, lintProblems: problems, cardChangedSinceProposal: changed)
    }

    /// The card with the proposal applied (keeps id, scheduling and history; the old text becomes a revision),
    /// or nil when it needs confirmation and `confirmed` is false: destructive edits are never applied silently.
    static func apply(_ proposal: CardProposal, to card: Card, confirmed: Bool, now: Date = Date()) -> Card? {
        let assessment = assess(proposal, against: card)
        guard assessment.hasChanges, !assessment.isNewCard else { return nil }
        if assessment.needsConfirmation && !confirmed { return nil }
        var updated = card
        updated.edit(front: proposal.front ?? card.front, back: proposal.back ?? card.back, by: .claude,
                     note: proposal.effectiveReason, now: now)
        if let label = proposal.effectiveLabel, let l = CardLabel(rawValue: label.lowercased()), l != updated.label { updated.label = l }
        if !proposal.tags.isEmpty {
            var seen = Set(updated.tags.map { $0.lowercased() })
            for raw in proposal.tags {
                let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty, seen.insert(t.lowercased()).inserted { updated.tags.append(t) }
            }
        }
        updated.origin.threadID = card.id.uuidString
        return updated
    }

    /// Encodes `proposal.id` into a revision note so `undoApplied` can locate the exact applied proposal.
    static func revisionNote(for proposal: CardProposal) -> String {
        let tag = "[proposal:\(proposal.id)]"
        guard let summary = proposal.effectiveReason else {
            return tag
        }
        return "\(tag) \(summary)"
    }

    /// Finds the revision created when `proposal` was applied, falling back to the latest Claude revision for older cards.
    static func revision(for proposal: CardProposal, in revisions: [CardRevision]) -> CardRevision? {
        let tag = "[proposal:\(proposal.id)]"
        if let exact = revisions.last(where: { $0.by == .claude && ($0.note?.contains(tag) == true || $0.note == proposal.id) }) {
            return exact
        }
        return revisions.last(where: { $0.by == .claude })
    }

    /// A new card from a `create` proposal (or legacy proposal with `cardId == nil`).
    static func newCard(from proposal: CardProposal, courseID: UUID, threadID: String, now: Date = Date()) -> Card? {
        guard let front = proposal.front, !front.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var card = Card.new(courseID: courseID, front: front, back: proposal.back ?? "",
                            origin: CardOrigin(kind: .claude, jobID: nil, threadID: threadID), now: now)
        if let label = proposal.effectiveLabel, let l = CardLabel(rawValue: label.lowercased()) { card.label = l }
        if !proposal.tags.isEmpty {
            var seen = Set<String>()
            card.tags = proposal.tags.compactMap { raw in
                let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty, seen.insert(t.lowercased()).inserted else { return nil }
                return t
            }
        }
        return card
    }
}
