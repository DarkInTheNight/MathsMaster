import SwiftUI

/// Course-level (or global, `course == nil`) "Chat with Antigravity": a deck manager and natural-language scheduler.
/// Antigravity can only PROPOSE: new cards, edits to existing cards and schedule changes come back as previews that
/// need a tap to apply, and nothing ever deletes a card or rewrites review history.
struct DeckChatSheet: View {
    let course: Course?

    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library
    @Environment(ScheduleStore.self) private var scheduleStore
    @Environment(\.dismiss) private var dismiss

    private struct Turn: Identifiable {
        let id = UUID()
        let role: String
        let content: String
        var response: VPSDeckChatResponse?
    }

    @State private var turns: [Turn] = []
    @State private var input = ""
    @State private var isSending = false
    @State private var errorMessage: String?

    private let suggestions = [
        "Schedule the cards from Lectures 13–14 twice before my next supervision",
        "Pause all cards from last term",
        "Add a card for the most important theorem we haven't covered",
        "Tidy up cards with unclear fronts",
    ]

    private var title: String { course.map { "\($0.name) · Antigravity" } ?? "Chat with Antigravity" }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if turns.isEmpty { intro }
                            ForEach(turns) { turn in
                                turnView(turn).id(turn.id)
                            }
                            if isSending {
                                HStack(spacing: 10) { ProgressView(); Text("Antigravity is thinking…").font(.subheadline).foregroundStyle(Theme.ink2) }
                                    .id("sending")
                            }
                            if let errorMessage {
                                Text(errorMessage).font(.subheadline).foregroundStyle(Theme.again)
                            }
                        }
                        .padding(20)
                        .frame(maxWidth: 820, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: turns.count) { _, _ in
                        if let last = turns.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                    }
                }
                composer
            }
            .background(Theme.background)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
    }

    private var intro: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                Label("Ask Antigravity to add cards, tidy existing ones, or plan your revision. Every change is shown as a preview first; nothing happens until you tap Apply.", systemImage: "sparkles")
                    .font(.subheadline).foregroundStyle(Theme.ink2)
                ForEach(suggestions, id: \.self) { s in
                    Button { input = s } label: {
                        Text(s).font(.subheadline).multilineTextAlignment(.leading)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(Theme.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextEntryField("Ask Antigravity about \(course?.name ?? "your decks")…", text: $input, kind: .plain, multiline: true, minHeight: 44,
                           voiceContextHint: "Cambridge maths flashcard deck and revision schedule")
                .padding(10)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            Button {
                Task { await send() }
            } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 34))
            }
            .disabled(isSending || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel("Send")
        }
        .padding(14)
        .background(Theme.background)
    }

    @ViewBuilder private func turnView(_ turn: Turn) -> some View {
        if turn.role == "user" {
            HStack {
                Spacer(minLength: 60)
                Text(turn.content)
                    .padding(12)
                    .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                if !turn.content.isEmpty {
                    Panel {
                        if RichMathHTML.containsRichContent(turn.content) {
                            RichMathView(content: turn.content, mode: .markdown, style: .chat, fontSize: 16, minHeight: 28)
                        } else {
                            Text(turn.content)
                                .font(.body)
                                .foregroundStyle(Theme.ink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                if let r = turn.response {
                    if !r.proposedNewCards.isEmpty {
                        ProposedCardsPanel(
                            proposals: r.proposedNewCards.map { VPSProposedCard(front: $0.front, back: $0.back, tags: $0.tags, courseOrder: $0.courseOrder, insertAfterCardID: $0.insertAfterCardID) },
                            defaultCourseID: course?.id, sourceTag: nil,
                            lectures: r.proposedNewCards.map { $0.lectureNumber }, countedButton: true
                        )
                    }
                    if !r.proposedEdits.isEmpty {
                        EditsProposalView(edits: r.proposedEdits)
                    }
                    if let reorder = r.proposedReorder {
                        ReorderProposalView(reorder: reorder)
                    }
                    if let schedule = r.proposedSchedule {
                        ScheduleProposalView(schedule: schedule)
                    }
                }
            }
        }
    }

    // MARK: Sending

    private func send() async {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        input = ""
        errorMessage = nil
        turns.append(Turn(role: "user", content: text))
        isSending = true
        defer { isSending = false }
        do {
            let client = try VPSConnection.shared.makeClient()
            let now = Date()
            let scoped = store.cards(in: course?.id)
            let events = scheduleStore.events.filter { course == nil || $0.courseID == nil || $0.courseID == course?.id }
            let request = VPSDeckChatRequest(
                courseName: course?.name,
                messages: turns.suffix(20).map { VPSDeckChatMessage(role: $0.role, content: $0.content) },
                cards: DeckAssistant.chatCards(scoped, states: store.states),
                upcomingEvents: DeckAssistant.chatEvents(events, from: now),
                today: CalendarDate(now).description
            )
            let response = try await client.deckChat(request)
            turns.append(Turn(role: "assistant", content: response.reply, response: response))
        } catch {
            errorMessage = "Couldn't reach Antigravity: \(VPSError.from(error).userMessage)"
        }
    }
}

// MARK: Edits preview

private struct EditsProposalView: View {
    let edits: [VPSProposedEdit]
    @Environment(CardStore.self) private var store
    @State private var skipped: Set<Int> = []
    @State private var expanded: Set<Int> = []
    @State private var applied: Int?
    @State private var isApplying = false

    private var chosen: [VPSProposedEdit] { edits.enumerated().filter { !skipped.contains($0.offset) }.map(\.element) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Edit \(edits.count) existing card\(edits.count == 1 ? "" : "s")", systemImage: "pencil.and.list.clipboard")
                .font(.subheadline.weight(.semibold))
            Text("Review history is kept; the old wording is saved as a revision.").font(.caption).foregroundStyle(Theme.ink2)
            ForEach(Array(edits.enumerated()), id: \.offset) { i, edit in
                HStack(alignment: .top, spacing: 10) {
                    Button {
                        if skipped.contains(i) { skipped.remove(i) } else { skipped.insert(i) }
                    } label: {
                        Image(systemName: skipped.contains(i) ? "circle" : "checkmark.circle.fill")
                            .font(.title3).foregroundStyle(skipped.contains(i) ? Theme.ink2 : Theme.accent)
                    }
                    .buttonStyle(.plain)
                    VStack(alignment: .leading, spacing: 6) {
                        Button {
                            if expanded.contains(i) { expanded.remove(i) } else { expanded.insert(i) }
                        } label: {
                            HStack {
                                Text(edit.reason.isEmpty ? "Edit" : edit.reason).font(.subheadline).multilineTextAlignment(.leading)
                                Spacer()
                                Image(systemName: expanded.contains(i) ? "chevron.up" : "chevron.down").font(.caption)
                            }
                            .foregroundStyle(Theme.ink)
                        }
                        .buttonStyle(.plain)
                        if expanded.contains(i) {
                            RichMathView(content: Self.combinedDiffHTML(edit), mode: .cardHTML, style: .chat, fontSize: 14, minHeight: 40)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                    .opacity(skipped.contains(i) ? 0.5 : 1)
                }
            }
            if let applied {
                Label("Applied \(applied) edit\(applied == 1 ? "" : "s")", systemImage: "checkmark.seal.fill")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.good)
            } else {
                Button {
                    guard !isApplying else { return }
                    isApplying = true
                    let toApply = chosen
                    Task {
                        defer { isApplying = false }
                        applied = await store.applyDeckEdits(toApply)
                    }
                } label: {
                    Label("Apply \(chosen.count) Edit\(chosen.count == 1 ? "" : "s")", systemImage: "checkmark.circle.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(chosen.isEmpty || isApplying)
            }
        }
        .padding(14)
        .background(Theme.accentSoft.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// Combines Before + After (front & back) into a single `WKWebView` instead of spawning 4 separate WebViews per edit.
    private static func combinedDiffHTML(_ edit: VPSProposedEdit) -> String {
        func section(_ title: String, color: String, front: String, back: String) -> String {
            var parts: [String] = ["<div style=\"font-size:11px;font-weight:700;letter-spacing:0.04em;color:\(color);margin-bottom:4px;\">\(title)</div>"]
            if !front.isEmpty { parts.append("<div><b>\(front)</b></div>") }
            if !back.isEmpty { parts.append("<div style=\"margin-top:4px;font-size:0.93em;\">\(back)</div>") }
            return "<div>\(parts.joined())</div>"
        }
        return section("BEFORE", color: "#CC3D3D", front: edit.oldFront, back: edit.oldBack)
            + "<hr>"
            + section("AFTER", color: "#2E8B57", front: edit.newFront, back: edit.newBack)
    }
}

// MARK: Reorder preview (v0.31)

private struct ReorderProposalView: View {
    let reorder: VPSProposedReorder
    @Environment(CardStore.self) private var store
    @State private var skipped: Set<Int> = []
    @State private var outcome: String?
    @State private var isApplying = false

    private func card(_ id: String) -> Card? {
        store.cards(in: nil).first { $0.id.uuidString.lowercased() == id.lowercased() }
    }
    /// Only moves that point at a real card are shown and applied.
    private var rows: [(index: Int, move: VPSProposedCardMove, card: Card)] {
        reorder.moves.enumerated().compactMap { i, m in card(m.cardID).map { (i, m, $0) } }
    }
    private var chosen: [VPSProposedCardMove] { rows.filter { !skipped.contains($0.index) }.map(\.move) }

    private static func preview(_ front: String) -> String {
        let flat = front.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 70 ? String(flat.prefix(70)) + "…" : flat
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.up.arrow.down.circle").foregroundStyle(Theme.accent)
                Text(reorder.summary.isEmpty ? "Reorder cards" : reorder.summary).font(.subheadline.weight(.semibold))
                Spacer()
                Button(skipped.isEmpty ? "Deselect all" : "Select all") {
                    skipped = skipped.isEmpty ? Set(rows.map(\.index)) : []
                }
                .font(.caption.weight(.semibold))
            }
            ForEach(rows, id: \.index) { row in
                HStack(alignment: .top, spacing: 10) {
                    Button {
                        if skipped.contains(row.index) { skipped.remove(row.index) } else { skipped.insert(row.index) }
                    } label: {
                        Image(systemName: skipped.contains(row.index) ? "circle" : "checkmark.circle.fill")
                            .foregroundStyle(skipped.contains(row.index) ? Theme.ink2 : Theme.accent)
                    }
                    .buttonStyle(.plain)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(row.card.courseOrder.map { "#\($0)" } ?? "—") → #\(row.move.courseOrder) · \(Self.preview(row.card.front))")
                            .font(.caption.weight(.semibold)).lineLimit(2)
                        if !row.move.reason.isEmpty {
                            Text(row.move.reason).font(.caption2).foregroundStyle(Theme.ink2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .background(Theme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .opacity(skipped.contains(row.index) ? 0.5 : 1)
            }
            Text("Only card numbers change; wording and review history stay exactly as they are. The rest of the deck renumbers 1…N.")
                .font(.caption).foregroundStyle(Theme.ink2)
            if let outcome {
                Label(outcome, systemImage: "checkmark.seal.fill").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.good)
            } else {
                Button {
                    guard !isApplying else { return }
                    isApplying = true
                    let moves = chosen
                    Task {
                        defer { isApplying = false }
                        let n = await store.applyDeckReorder(VPSProposedReorder(summary: reorder.summary, moves: moves))
                        outcome = n == 0 ? "Nothing to change." : "Reordered: \(n) card number\(n == 1 ? "" : "s") updated."
                    }
                } label: {
                    Label("Apply Order", systemImage: "checkmark.circle.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(chosen.isEmpty || isApplying)
            }
        }
        .padding(14)
        .background(Theme.accentSoft.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: Schedule preview

private struct ScheduleProposalView: View {
    let schedule: VPSProposedSchedule
    @Environment(CardStore.self) private var store
    @State private var outcome: String?
    @State private var isApplying = false

    private var samples: [Card] {
        let ids = Set(schedule.actions.prefix(40).map { $0.cardID.lowercased() })
        return Array(store.cards(in: nil).filter { ids.contains($0.id.uuidString.lowercased()) }.prefix(4))
    }

    private var breakdown: String {
        var counts: [VPSScheduleActionKind: Int] = [:]
        for a in schedule.actions { counts[a.action, default: 0] += 1 }
        var parts: [String] = []
        if let n = counts[.pause] { parts.append("pause \(n)") }
        if let n = counts[.resume] { parts.append("resume \(n)") }
        if let n = counts[.setDue] { parts.append("move \(n) due date\(n == 1 ? "" : "s")") }
        if let n = counts[.repeatBefore] { parts.append("extra reviews for \(n)") }
        return parts.joined(separator: " · ")
    }

    private static func shortFront(_ front: String) -> String {
        let flat = front.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 110 ? String(flat.prefix(110)) + "…" : flat
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "calendar.badge.clock").foregroundStyle(Theme.accent)
                Text(schedule.summary.isEmpty ? "Schedule change" : schedule.summary).font(.subheadline.weight(.semibold))
            }
            Text("\(schedule.actions.count) card\(schedule.actions.count == 1 ? "" : "s"): \(breakdown). Memory strength is never altered, and paused cards can be resumed any time.")
                .font(.caption).foregroundStyle(Theme.ink2)
            ForEach(samples) { card in
                Text(Self.shortFront(card.front))
                    .font(.caption).lineLimit(2)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if let outcome {
                Label(outcome, systemImage: "checkmark.seal.fill").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.good)
            } else {
                Button {
                    guard !isApplying else { return }
                    isApplying = true
                    Task {
                        defer { isApplying = false }
                        outcome = await store.applyDeckSchedule(schedule.actions).message
                    }
                } label: {
                    Label("Apply Schedule", systemImage: "checkmark.circle.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(schedule.actions.isEmpty || isApplying)
            }
        }
        .padding(14)
        .background(Theme.accentSoft.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: Entry points

/// "Chat with Antigravity" + "Mine example sheets" + the paused-cards chip, for a course deck (or the whole Cards hub).
struct DeckAntigravityBar: View {
    let course: Course?
    @Environment(CardStore.self) private var store
    @State private var showingChat = false
    @State private var showingMine = false

    var body: some View {
        let paused = DeckAssistant.pausedCards(store.cards(in: course?.id)).count
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button { showingChat = true } label: {
                        Label("Chat with Antigravity", systemImage: "sparkles.rectangle.stack")
                    }
                    .buttonStyle(.borderedProminent)
                    if course != nil {
                        Button { showingMine = true } label: {
                            Label("Mine example sheets (Antigravity)", systemImage: "list.number")
                        }
                        .buttonStyle(.bordered)
                    }
                    if paused > 0 {
                        Button {
                            Task { await store.resumePausedCards(in: course?.id) }
                        } label: {
                            Label("\(paused) paused · Resume", systemImage: "play.circle")
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.hard)
                    }
                }
            }
        }
        .sheet(isPresented: $showingChat) { DeckChatSheet(course: course) }
        .sheet(isPresented: $showingMine) {
            if let course { MineSheetsSheet(course: course) }
        }
    }
}
