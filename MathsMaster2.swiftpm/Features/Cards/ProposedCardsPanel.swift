import SwiftUI

/// One previewable card proposal (from a chat, a mined sheet or the deck assistant).
struct ProposalDraft: Identifiable, Hashable {
    let id = UUID()
    var front: String
    var back: String
    var tags: [String]
    var lecture: Int?
    /// Small badge, e.g. "Q4" or a source reference.
    var badge: String?
    /// Why the card is worth knowing (mined cards).
    var note: String?
    /// v0.31: requested deck slot (1-indexed) / anchor card id.
    var courseOrder: Int?
    var insertAfterCardID: String?
    /// "Insert at #15" / "After #14", shown on the preview.
    var slotLabel: String?
    var selected = true
}

/// A compact, checkable list of proposed cards with the course picker and a 1-tap add button.
/// Used under every AI answer that carries `proposed_cards`, and by the deck assistant's "new cards" proposal.
/// Adding only appends new cards (sequential `courseOrder`); it never touches an existing card.
struct ProposalCardList: View {
    @Binding var drafts: [ProposalDraft]
    @Environment(CardStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach($drafts) { $draft in
                HStack(alignment: .top, spacing: 10) {
                    Button {
                        draft.selected.toggle()
                    } label: {
                        Image(systemName: draft.selected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(draft.selected ? Theme.accent : Theme.ink2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(draft.selected ? "Keep card" : "Skip card")
                    VStack(alignment: .leading, spacing: 6) {
                        if draft.badge != nil || draft.note != nil || draft.slotLabel != nil {
                            HStack(spacing: 8) {
                                if let slot = draft.slotLabel {
                                    Label(slot, systemImage: "number")
                                        .font(.caption.weight(.bold))
                                        .padding(.horizontal, 8).padding(.vertical, 3)
                                        .background(Theme.accent, in: Capsule())
                                        .foregroundStyle(.white)
                                }
                                if let badge = draft.badge, !badge.isEmpty {
                                    Text(badge)
                                        .font(.caption.weight(.bold))
                                        .padding(.horizontal, 8).padding(.vertical, 3)
                                        .background(Theme.accentSoft, in: Capsule())
                                        .foregroundStyle(Theme.accent)
                                }
                            }
                        }
                        RichMathView(content: draft.front, mode: .cardHTML, style: .chat, fontSize: 15)
                        Divider()
                        RichMathView(content: draft.back, mode: .cardHTML, style: .chat, fontSize: 14)
                        if let note = draft.note, !note.isEmpty {
                            Label(note, systemImage: "lightbulb")
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .opacity(draft.selected ? 1 : 0.5)
                }
            }
        }
    }
}

/// "Add to [Course] Deck": preview + 1-tap add for `proposed_cards` from any AI chat.
struct ProposedCardsPanel: View {
    let proposals: [VPSProposedCard]
    /// Course the chat belongs to; nil in a global chat, where the picker defaults to the course with most cards.
    var defaultCourseID: UUID?
    /// e.g. "Example sheet 3 Q4" appended to the card tags.
    var sourceTag: String?
    /// Optional lecture number per proposal (parallel to `proposals`), from the deck assistant.
    var lectures: [Int?] = []
    /// Deck-assistant style button: "Add N Cards" instead of "Add to <Course> Deck".
    var countedButton = false

    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library

    @State private var drafts: [ProposalDraft] = []
    @State private var courseID: UUID?
    @State private var addedCount: Int?
    @State private var isAdding = false

    private var courses: [Course] { library.manifest.courses.filter { !$0.archived } }
    private var selectedCount: Int { drafts.filter(\.selected).count }
    private var courseName: String { courseID.flatMap { library.manifest.course($0)?.name } ?? "a course" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.stack.badge.plus").foregroundStyle(Theme.accent)
                Text(drafts.count == 1 ? "Antigravity made a flashcard" : "Antigravity made \(drafts.count) flashcards")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if defaultCourseID == nil || courses.count > 1 {
                    Menu {
                        ForEach(courses) { course in
                            Button(course.name) { courseID = course.id }
                        }
                    } label: {
                        Label(courseName, systemImage: "folder")
                            .font(.caption.weight(.semibold))
                    }
                }
            }
            ProposalCardList(drafts: $drafts)
            if let addedCount {
                Label("Added \(addedCount) card\(addedCount == 1 ? "" : "s") to \(courseName)", systemImage: "checkmark.seal.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.good)
            } else {
                Button {
                    Task { await add() }
                } label: {
                    Label(countedButton ? "Add \(selectedCount) Card\(selectedCount == 1 ? "" : "s")" : "Add to \(courseName) Deck",
                          systemImage: "plus.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(courseID == nil || selectedCount == 0 || isAdding)
            }
        }
        .padding(14)
        .background(Theme.accentSoft.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onAppear(perform: setup)
    }

    private func setup() {
        guard drafts.isEmpty else { return }
        drafts = proposals.enumerated().filter { $0.element.isUsable }.map { i, p in
            ProposalDraft(front: p.front, back: p.back, tags: p.tags, lecture: i < lectures.count ? lectures[i] : nil,
                          badge: p.sourceRef, note: nil,
                          courseOrder: p.courseOrder.flatMap { $0 >= 1 ? $0 : nil }, insertAfterCardID: p.insertAfterCardID,
                          slotLabel: slotLabel(for: p))
        }
        courseID = defaultCourseID ?? courses.max { store.cards(in: $0.id).count < store.cards(in: $1.id).count }?.id
    }

    private func slotLabel(for p: VPSProposedCard) -> String? {
        if let anchor = p.insertAfterCardID?.lowercased(),
           let n = store.cards(in: nil).first(where: { $0.id.uuidString.lowercased() == anchor })?.courseOrder {
            return "Insert after #\(n) (at #\(n + 1))"
        }
        if let n = p.courseOrder, n >= 1 { return "Insert at #\(n)" }
        return nil
    }

    private func add() async {
        guard let courseID else { return }
        isAdding = true
        let chosen = drafts.filter(\.selected).map {
            (front: $0.front, back: $0.back, tags: $0.tags, lecture: $0.lecture, courseOrder: $0.courseOrder, insertAfter: $0.insertAfterCardID)
        }
        let placed = DeckAssistant.makePlacedCards(courseID: courseID, proposals: chosen, existing: store.cards(in: courseID),
                                                   extraTags: sourceTag.map { [$0] } ?? [])
        await store.addPlacedCards(placed, courseID: courseID)
        addedCount = placed.count
        isAdding = false
    }
}
