import SwiftUI

/// Course-level (or global, `course == nil`) "Chat with Antigravity": unified AI deck manager & Exam Mastery scheduler.
/// Every proposed change (content, metadata, tags, lecture/source, star, create/split, delete/trash, cross-course move,
/// reorder, pool tier, spot-repeat/pass clearance, and deck goals) is normalized into `AIMutationBatch`, displayed with
/// deterministic field-by-field `Before → After` summaries, applied in 1 tap, and 100% reversible with 1-tap `Undo`.
struct DeckChatSheet: View {
    let course: Course?

    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library
    @Environment(ScheduleStore.self) private var scheduleStore
    @Environment(\.dismiss) private var dismiss

    @State private var history = DeckChatHistory()
    @State private var loadedHistory = false
    @State private var confirmingClear = false
    @State private var input = ""
    @State private var isSending = false
    @State private var errorMessage: String?

    private var turns: [DeckChatTurn] { history.turns }

    private var storage: DeckChatStorage? {
        guard let fileStore = library.fileStore else { return nil }
        let folder = course.flatMap { library.courseFolderURL($0) }
        return DeckChatStorage(store: fileStore, courseFolder: folder)
    }

    private let suggestions = [
        "Initialise this deck: keep starred & riders in Main Pool, move #1–#15 to Full-course only",
        "Set target to 3 passes by April 15",
        "Spot-repeat the cards from Lectures 13–14 tomorrow",
        "Split any overly dense card into two and tidy up unclear fronts",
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
                    .task {
                        guard !loadedHistory else { return }
                        if let storage {
                            history = await storage.load()
                        }
                        loadedHistory = true
                        if let last = turns.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
                composer
            }
            .background(Theme.background)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button(role: .destructive) {
                            confirmingClear = true
                        } label: {
                            Label("Clear chat history", systemImage: "trash")
                        }
                        .disabled(turns.isEmpty || isSending)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Chat options")
                }
            }
            .confirmationDialog("Clear Deck Chat history?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Clear Chat", role: .destructive) {
                    Task { await clearHistory() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This clears your conversation log for \(course?.name ?? "all decks"). Your cards and schedule remain untouched.")
            }
        }
    }

    private var intro: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                Label("Ask Antigravity to edit cards, split or reorder them, manage Main Pool vs Full-course only, schedule spot-repeats, or configure Exam Mastery goals. Every change is shown Before → After and is 1-tap reversible.", systemImage: "sparkles")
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

    @ViewBuilder private func turnView(_ turn: DeckChatTurn) -> some View {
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
                    let batch = AIMutationEngine.normalize(deckResponse: r, defaultCourseID: course?.id)
                    if !batch.isEmpty {
                        UnifiedDeckProposalView(
                            batch: batch,
                            defaultCourseID: course?.id,
                            persistedState: turn.proposalState
                        ) { updatedState in
                            updateProposalState(updatedState, forTurnID: turn.id)
                        }
                    }
                }
            }
        }
    }

    // MARK: Persistence & Sending

    private func persistHistory() async {
        guard let storage else { return }
        await storage.save(history)
    }

    private func clearHistory() async {
        errorMessage = nil
        if let storage {
            history = await storage.clear(existing: history)
        } else {
            history = history.cleared()
        }
    }

    private func updateProposalState(_ state: DeckChatProposalState, forTurnID id: UUID) {
        guard let idx = history.turns.firstIndex(where: { $0.id == id }) else { return }
        history.turns[idx].proposalState = state
        history.updatedAt = Date()
        let snapshot = history
        let targetStorage = storage
        Task { await targetStorage?.save(snapshot) }
    }

    private func send() async {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        input = ""
        errorMessage = nil
        history.turns.append(DeckChatTurn(role: "user", content: text))
        await persistHistory()
        isSending = true
        defer { isSending = false }
        do {
            let client = try VPSConnection.shared.makeClient()
            let now = Date()
            let scoped = store.cards(in: course?.id)
            let events = scheduleStore.events.filter { course == nil || $0.courseID == nil || $0.courseID == course?.id }
            var configs: [UUID: CourseMasteryConfig] = [:]
            for c in library.manifest.courses {
                configs[c.id] = store.masteryConfig(for: c.id)
            }
            let masteryCtx: VPSDeckMasteryContext? = course.map {
                DeckAssistant.masteryContext(from: store.courseMasterySummary(for: $0.id, now: now))
            }
            let otherCourses: [VPSDeckCourseRef] = library.manifest.courses
                .filter { $0.id != course?.id && !$0.archived }
                .map { VPSDeckCourseRef(id: $0.id.uuidString, name: $0.name) }

            let request = VPSDeckChatRequest(
                courseName: course?.name,
                messages: turns.suffix(20).map { VPSDeckChatMessage(role: $0.role, content: $0.content) },
                cards: DeckAssistant.chatCards(scoped, states: store.states, masteryStates: store.masteryStates, masteryConfigs: configs),
                upcomingEvents: DeckAssistant.chatEvents(events, from: now),
                today: StudyDay.day(of: now).description,
                masteryContext: masteryCtx,
                otherCourses: otherCourses.isEmpty ? nil : otherCourses
            )
            let response = try await client.deckChat(request)
            history.turns.append(DeckChatTurn(role: "assistant", content: response.reply, response: response))
            await persistHistory()
        } catch {
            errorMessage = "Couldn't reach Antigravity: \(VPSError.from(error).userMessage)"
        }
    }
}

// MARK: Unified Deck Proposal Preview (1-tap Apply all + 1-tap Undo)

private struct UnifiedDeckProposalView: View {
    let batch: AIMutationBatch
    let defaultCourseID: UUID?
    let persistedState: DeckChatProposalState?
    let onProposalStateChange: (DeckChatProposalState) -> Void

    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library

    @State private var skippedIDs: Set<String>
    @State private var expandedIDs: Set<String> = []
    @State private var appliedCount: Int?
    @State private var undoSnapshot: AIMutationUndoSnapshot?
    @State private var undone: Bool
    @State private var isApplying = false
    @State private var confirmingLint = false
    @State private var applyError: String?

    init(
        batch: AIMutationBatch,
        defaultCourseID: UUID?,
        persistedState: DeckChatProposalState? = nil,
        onProposalStateChange: @escaping (DeckChatProposalState) -> Void = { _ in }
    ) {
        self.batch = batch
        self.defaultCourseID = defaultCourseID
        self.persistedState = persistedState
        self.onProposalStateChange = onProposalStateChange
        _skippedIDs = State(initialValue: Set(persistedState?.skippedIDs ?? []))
        _appliedCount = State(initialValue: persistedState?.appliedCount)
        _undoSnapshot = State(initialValue: persistedState?.undoSnapshot)
        _undone = State(initialValue: persistedState?.undone ?? false)
    }

    private func publishState() {
        onProposalStateChange(DeckChatProposalState(
            skippedIDs: Array(skippedIDs).sorted(),
            appliedCount: appliedCount,
            undone: undone,
            undoSnapshot: undoSnapshot
        ))
    }

    private var report: AIMutationReport {
        store.describeAIMutations(batch, library: library, defaultCourseID: defaultCourseID)
    }

    private var selectedItems: [AIMutationItemReport] {
        report.items.filter { $0.hasEffectiveChanges && !skippedIDs.contains($0.id) }
    }

    private var selectedBatch: AIMutationBatch {
        AIMutationBatch(mutations: selectedItems.map(\.mutation), summary: batch.summary, sourceThreadID: batch.sourceThreadID)
    }

    var body: some View {
        let rep = report
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "wand.and.stars").foregroundStyle(Theme.accent)
                Text(batch.summary ?? "Proposed changes (\(rep.items.count))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if rep.items.count > 1 && appliedCount == nil {
                    Button(skippedIDs.isEmpty ? "Deselect all" : "Select all") {
                        skippedIDs = skippedIDs.isEmpty ? Set(rep.items.map(\.id)) : []
                        publishState()
                    }
                    .font(.caption.weight(.semibold))
                }
            }

            ForEach(rep.items) { item in
                itemRow(item)
            }

            if let count = appliedCount {
                HStack {
                    if undone {
                        Label("Undone — deck restored to prior state", systemImage: "arrow.uturn.backward.circle.fill")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink2)
                    } else {
                        Label("Applied \(count) change\(count == 1 ? "" : "s")", systemImage: "checkmark.seal.fill")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.good)
                        Spacer()
                        if let snap = undoSnapshot, !snap.isEmpty {
                            Button("Undo") {
                                guard !isApplying else { return }
                                isApplying = true
                                Task {
                                    defer { isApplying = false }
                                    await store.undoAIMutations(snap)
                                    undone = true
                                    publishState()
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(isApplying)
                        }
                    }
                }
            } else {
                let n = selectedItems.count
                if let applyError {
                    Label(applyError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.again)
                }
                if rep.applicableCount == 0 && !rep.items.isEmpty {
                    Label("Already up to date — no changes needed", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                }
                Button {
                    guard !isApplying, n > 0 else { return }
                    applyError = nil
                    if selectedItems.contains(where: \.needsLintConfirmation) {
                        confirmingLint = true
                    } else {
                        applySelected()
                    }
                } label: {
                    Label(n == 1 ? "Apply 1 Change" : "Apply All \(n) Changes", systemImage: "checkmark.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(n == 0 || isApplying)
            }
        }
        .padding(14)
        .background(Theme.accentSoft.opacity(0.55), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .confirmationDialog("Apply changes with format warnings?", isPresented: $confirmingLint, titleVisibility: .visible) {
            Button("Apply anyway") { applySelected() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("One or more proposed cards have MathJax/HTML format warnings. You can Undo with 1 tap.")
        }
    }

    private func applySelected() {
        isApplying = true
        applyError = nil
        let toApply = selectedBatch
        Task {
            defer { isApplying = false }
            let result = await store.applyAIMutations(toApply, library: library, defaultCourseID: defaultCourseID)
            if result.appliedCount > 0 {
                appliedCount = result.appliedCount
                undoSnapshot = result.undoSnapshot
                undone = false
                publishState()
            } else {
                applyError = "Couldn't apply those changes — the deck may already be in that state or the referenced card wasn't found."
            }
        }
    }

    private func itemRow(_ item: AIMutationItemReport) -> some View {
        let isSkipped = skippedIDs.contains(item.id)
        let isDelete = item.mutation.action == .delete
        let hasPreview = item.proposedFront != nil || item.proposedBack != nil
        return HStack(alignment: .top, spacing: 10) {
            if appliedCount == nil {
                Button {
                    if isSkipped { skippedIDs.remove(item.id) } else { skippedIDs.insert(item.id) }
                    publishState()
                } label: {
                    Image(systemName: isSkipped ? "circle" : "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(isSkipped ? Theme.ink2 : (isDelete ? Theme.again : Theme.accent))
                }
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.header)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isDelete ? Theme.again : Theme.ink)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Text(item.actionBadge)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background((isDelete ? Theme.again.opacity(0.16) : Theme.surface2), in: Capsule())
                        .foregroundStyle(isDelete ? Theme.again : Theme.ink2)
                }

                if let reason = item.reason, !reason.isEmpty {
                    Text(reason).font(.caption).foregroundStyle(Theme.ink2)
                }

                if !item.fieldChanges.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(item.fieldChanges.enumerated()), id: \.offset) { _, ch in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(ch.field)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Theme.ink2)
                                    .frame(width: 92, alignment: .leading)
                                Text("\(ch.before) → \(ch.after)")
                                    .font(.caption2)
                                    .foregroundStyle(ch.tone == .destructive ? Theme.again : Theme.ink)
                            }
                        }
                    }
                }

                ForEach(item.lintProblems, id: \.self) { problem in
                    Label("Format: \(problem)", systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(Theme.hard)
                }

                if hasPreview {
                    Button {
                        if expandedIDs.contains(item.id) { expandedIDs.remove(item.id) } else { expandedIDs.insert(item.id) }
                    } label: {
                        Label(expandedIDs.contains(item.id) ? "Hide card preview" : "Preview card content",
                              systemImage: expandedIDs.contains(item.id) ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.borderless)

                    if expandedIDs.contains(item.id) {
                        RichMathView(content: Self.previewHTML(item), mode: .cardHTML, style: .chat, fontSize: 14, minHeight: 40)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
            .opacity(isSkipped ? 0.45 : 1)
        }
        .padding(10)
        .background(isDelete ? Theme.again.opacity(0.08) : Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(isDelete ? Theme.again.opacity(0.45) : Theme.line.opacity(0.5), lineWidth: 1)
        )
    }

    private static func previewHTML(_ item: AIMutationItemReport) -> String {
        var parts: [String] = []
        if let f = item.proposedFront {
            parts.append("<div style=\"font-size:11px;font-weight:700;color:#6B6862;margin-bottom:3px;\">FRONT</div><div><b>\(f)</b></div>")
        }
        if let b = item.proposedBack {
            if !parts.isEmpty { parts.append("<hr>") }
            parts.append("<div style=\"font-size:11px;font-weight:700;color:#6B6862;margin-bottom:3px;\">BACK</div><div>\(b)</div>")
        }
        return parts.joined()
    }
}

// MARK: Entry points

/// "Chat with Antigravity" + "Mine example sheets" for a course deck (or the whole Cards hub).
struct DeckAntigravityBar: View {
    let course: Course?
    @State private var showingChat = false
    @State private var showingMine = false

    var body: some View {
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
                }
            }
        }
        .sheet(isPresented: $showingChat) { DeckChatSheet(course: course) }
        .sheet(isPresented: $showingMine) {
            if let course { MineSheetsSheet(course: course) }
        }
    }
}
