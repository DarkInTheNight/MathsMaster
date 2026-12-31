import SwiftUI
import PencilKit

/// Side-by-side docked Question AI Pane (`Chat` | `Theory Cards`) shared across Example Sheets
/// and untimed Past Paper / Tripos Question Bank questions (strictly gated by `ExamPracticeAIPolicy`).
struct QuestionAIPane: View {
    @Bindable var model: EditorModel
    var onWholeSheetTheory: () -> Void = {}

    @Environment(CardStore.self) private var cardStore
    @Environment(LibraryStore.self) private var library
    @Environment(CoachingStore.self) private var coaching
    @Environment(\.openRoute) private var openRoute

    @State private var session: QuestionThreadSession?
    @State private var scrollTick = 0

    // Chat composer state
    @State private var showInkPad = false
    @State private var composerInk = PKDrawing()
    @State private var inkState = ScratchpadState()
    @State private var inkUndoTrigger = 0
    @State private var showWorkingPeek = false
    @State private var workingPeekImage: UIImage?

    // Theory Cards tab state
    enum TheoryDisplayMode: String, CaseIterable { case flip, list }
    @State private var theoryMode: TheoryDisplayMode = .flip
    @State private var flipIndex = 0
    @State private var showingBack = false
    @State private var confirmClearChat = false
    @State private var confirmRegenerateTheory = false
    @State private var confirmDeleteTheory = false
    @State private var pendingProposalForCoursePick: CardProposal?
    @State private var pendingTheoryCardForCoursePick: QuestionTheoryCard?

    private var activeCourses: [Course] {
        library.manifest.courses.filter { !$0.archived }
    }

    var body: some View {
        VStack(spacing: 0) {
            paneHeader
            Divider()
            if let session {
                switch model.questionAITab {
                case .chat:
                    chatTab(session)
                case .theory:
                    theoryTab(session)
                }
            } else {
                ProgressView("Loading…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.background)
        .task(id: model.document.id) {
            guard session == nil else { return }
            let s = QuestionThreadSession(
                model: model,
                cardStore: cardStore,
                library: library,
                coachingStore: coaching
            )
            session = s
            await s.open(questionNumber: model.currentQuestion ?? model.questions.first?.number ?? 1)
        }
        .onChange(of: model.currentQuestion) { _, newQ in
            guard let newQ, let session else { return }
            flipIndex = 0
            showingBack = false
            Task { await session.selectQuestion(newQ) }
        }
        .onDisappear {
            session?.stopListening()
            model.canvasController.yieldsFirstResponderToTextEntry = false
        }
        .confirmationDialog(
            "Clear \(session?.questionLabel ?? "question") chat history?",
            isPresented: $confirmClearChat,
            titleVisibility: .visible
        ) {
            Button("Clear chat history", role: .destructive) {
                Task { await session?.clearChatHistory() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes saved messages and working snapshots for this question and resets Antigravity's session. Your Theory Cards and Course Deck remain untouched.")
        }
        .confirmationDialog(
            "Regenerate \(session?.questionLabel ?? "question") Theory Deck?",
            isPresented: $confirmRegenerateTheory,
            titleVisibility: .visible
        ) {
            Button("Regenerate Theory Deck") {
                flipIndex = 0
                showingBack = false
                Task { await session?.generateTheoryDeck(regenerate: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Replaces this question's saved Theory Mini-Deck with a fresh match and newly synthesized gap cards. Cards already in your Course Deck remain untouched.")
        }
        .confirmationDialog(
            "Delete \(session?.questionLabel ?? "question") Theory Deck?",
            isPresented: $confirmDeleteTheory,
            titleVisibility: .visible
        ) {
            Button("Delete Theory Deck", role: .destructive) {
                flipIndex = 0
                showingBack = false
                Task { await session?.deleteTheoryDeck() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes this question's saved mini-deck. Any cards already in your Course Deck remain completely untouched.")
        }
        .confirmationDialog(
            "Choose Course Deck",
            isPresented: Binding(
                get: { pendingProposalForCoursePick != nil || pendingTheoryCardForCoursePick != nil },
                set: { if !$0 { pendingProposalForCoursePick = nil; pendingTheoryCardForCoursePick = nil } }
            ),
            titleVisibility: .visible
        ) {
            ForEach(activeCourses) { course in
                Button(course.name) {
                    if let prop = pendingProposalForCoursePick {
                        pendingProposalForCoursePick = nil
                        Task { _ = await session?.addProposalToCourseDeck(prop, targetCourse: course) }
                    } else if let card = pendingTheoryCardForCoursePick {
                        pendingTheoryCardForCoursePick = nil
                        Task { _ = await session?.promoteCardToCourseDeck(card, targetCourse: course) }
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                pendingProposalForCoursePick = nil
                pendingTheoryCardForCoursePick = nil
            }
        } message: {
            Text("Pick which Course Deck should receive this flashcard.")
        }
    }

    // MARK: Header

    private var paneHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Button { model.previousQuestion() } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.bold))
                        .frame(width: 26, height: 26)
                        .background(Theme.surface2, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled((model.viewedQuestionIndex ?? 0) <= 0)

                questionSelectorMenu

                Button { model.nextQuestion() } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .frame(width: 26, height: 26)
                        .background(Theme.surface2, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!model.questions.indices.contains((model.viewedQuestionIndex ?? -1) + 1))

                if let course = session?.resolvedCourse {
                    Text(course.name)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .foregroundStyle(Theme.accent)
                        .background(Theme.accentSoft, in: Capsule())
                }

                Spacer(minLength: 4)

                headerOverflowMenu

                Button {
                    model.showQuestionAI = false
                    model.canvasController.yieldsFirstResponderToTextEntry = false
                    model.canvasController.activateToolPicker()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.ink2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close Question AI pane")
            }

            Picker("Pane tab", selection: $model.questionAITab) {
                Text("Chat").tag(EditorModel.QuestionAITab.chat)
                let count = session?.activeTheoryCards.count ?? 0
                Text(count > 0 ? "Theory Cards (\(count))" : "Theory Cards")
                    .tag(EditorModel.QuestionAITab.theory)
            }
            .pickerStyle(.segmented)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.surface)
    }

    private func questionMenuRowTitle(for q: SheetQuestion) -> String {
        let hasChat = model.hasSavedChat(forQuestion: q.number)
        let theoryCount = model.savedTheoryCardCount(forQuestion: q.number)
        let grade = model.isPastPaper ? model.triposGrade(of: q.number) : nil
        var parts: [String] = [q.displayTitle]
        if let grade { parts.append(grade.shortLabel) }
        else if q.status == .done { parts.append("✓") }
        else if q.status == .stuck { parts.append("⚑") }
        if hasChat { parts.append("💬") }
        if theoryCount > 0 { parts.append("✦ \(theoryCount)") }
        return parts.joined(separator: "  ")
    }

    private var questionSelectorMenu: some View {
        Menu {
            ForEach(model.questions) { q in
                Button {
                    model.goToQuestion(q.number)
                } label: {
                    Label(questionMenuRowTitle(for: q), systemImage: model.currentQuestion == q.number ? "checkmark" : "questionmark.circle")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(session?.questionLabel ?? "Q\(model.currentQuestion ?? 1)")
                    .font(.subheadline.weight(.bold))
                    .monospacedDigit()
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .foregroundStyle(Theme.ink)
            .background(Theme.surface2, in: Capsule())
        }
    }

    private var headerOverflowMenu: some View {
        Menu {
            Button("Re-capture canvas working", systemImage: "camera.viewfinder") {
                if let q = model.currentQuestion, let snap = model.captureWorkingSnapshot(forQuestion: q) {
                    workingPeekImage = snap.preview
                    showWorkingPeek = true
                }
            }
            Button("Start fresh Antigravity context", systemImage: "arrow.counterclockwise") {
                Task { await session?.forgetServerSession() }
            }
            Button("Clear \(session?.questionLabel ?? "question") chat history…", systemImage: "trash", role: .destructive) {
                confirmClearChat = true
            }
            Divider()
            if let session, !session.activeTheoryCards.isEmpty {
                let unlinkedCount = session.activeTheoryCards.filter { !$0.isLinkedToCourseDeck }.count
                if unlinkedCount > 0, let course = session.resolvedCourse {
                    Button("Add all \(unlinkedCount) new cards to \(course.name)", systemImage: "plus.rectangle.on.rectangle") {
                        Task { _ = await session.promoteAllNewCardsToCourseDeck(targetCourse: course) }
                    }
                }
                Button("Regenerate Theory Deck…", systemImage: "arrow.clockwise") {
                    confirmRegenerateTheory = true
                }
                Button("Delete Theory Deck…", systemImage: "trash", role: .destructive) {
                    confirmDeleteTheory = true
                }
            }
            Button("Theory for whole \(model.isPastPaper ? "paper" : "sheet")…", systemImage: "rectangle.stack") {
                onWholeSheetTheory()
            }
            Divider()
            Button("Prepare background solutions", systemImage: "bolt.circle") {
                model.prepareSolutionsInBackground(force: false)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(Theme.ink2)
        }
    }

    // MARK: Chat Tab

    private func chatTab(_ session: QuestionThreadSession) -> some View {
        let payload = transcriptPayload(for: session)
        let isEmpty = session.state.messages.isEmpty && !session.isBusy
        return VStack(spacing: 0) {
            if session.availability.isProblem {
                questionAvailabilityBanner(session)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }

            ZStack(alignment: .topLeading) {
                ThreadTranscriptWebView(
                    payload: payload,
                    mediaFolder: session.mediaFolder,
                    attachmentsFolder: session.attachmentsFolder,
                    onAction: { action in handleTranscriptAction(action, session: session) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if isEmpty {
                    ScrollView {
                        emptyChatStarters(session)
                            .padding(14)
                    }
                    .background(Theme.background)
                }
            }

            if let banner = session.autoSavedTheoryBanner {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles").foregroundStyle(Theme.accent)
                    Text("Saved \(banner.count) card\(banner.count == 1 ? "" : "s") to \(banner.questionLabel) Theory Cards")
                        .font(.caption.weight(.semibold))
                        .lineLimit(2)
                    Spacer()
                    Button("Open Tab") {
                        model.questionAITab = .theory
                        session.dismissAutoSavedTheoryBanner()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    Button("Undo") {
                        Task { await session.undoAutoSavedTheoryCards() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.accentSoft)
            }

            if !session.pendingWeaknesses.isEmpty {
                weaknessChips(session)
            }

            if let failure = session.failure {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.again)
                    Text(failure.userMessage).font(.caption).foregroundStyle(Theme.ink)
                    Spacer()
                    Button("Retry") { session.retry() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Theme.again.opacity(0.12))
            }

            Divider()
            workingStatusPill(session)
            chatComposer(session)
        }
    }

    private func emptyChatStarters(_ session: QuestionThreadSession) -> some View {
        let starters: [(String, String, String)] = {
            var list: [(String, String, String)] = [
                ("Small nudge on next step", "lightbulb", "Give me a small nudge on the immediate next step."),
                ("Check my working so far", "checkmark.seal", "Check my working so far and point out any slip."),
                ("Relevant formula or theorem?", "book.closed", "What key formula, definition, or theorem is relevant here?"),
                ("Clarify the question setup", "questionmark.bubble", "Clarify the notation and setup of this question."),
            ]
            if model.isPastPaper {
                list.append(("Would my working get an α in Tripos?", "graduationcap", "Evaluate my completed working so far: would it earn an α in Tripos, and are any hypotheses or edge cases missing?"))
            }
            return list
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Antigravity · \(session.questionLabel)")
                        .font(.headline)
                    Text("Ask directly for formulas or theorems, or get a single-step nudge tailored to your handwriting.")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(starters, id: \.0) { title, symbol, prompt in
                    Button {
                        session.send(promptOverride: prompt)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: symbol)
                                .font(.subheadline)
                                .foregroundStyle(Theme.accent)
                                .frame(width: 20)
                            Text(title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Theme.ink)
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption2)
                                .foregroundStyle(Theme.ink2)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Theme.line, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(session.isBusy || !session.availability.canSend)
                }
            }
        }
    }

    private func workingStatusPill(_ session: QuestionThreadSession) -> some View {
        let summary = model.workingInkSummary(forQuestion: session.activeQuestionNumber)
        let hasInk = summary.strokeCount > 0
        return HStack(spacing: 8) {
            Image(systemName: hasInk ? "pencil.and.outline" : "scribble")
                .font(.caption.weight(.semibold))
                .foregroundStyle(hasInk && session.includeWorking ? Theme.accent : Theme.ink2)
            if hasInk {
                Text(session.includeWorking
                     ? "Working attached (\(summary.strokeCount) strokes · \(summary.pageCount)p)"
                     : "Working hidden (\(summary.strokeCount) strokes)")
                    .font(.caption)
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
            } else {
                Text("Write on the paper to attach working automatically")
                    .font(.caption)
                    .foregroundStyle(Theme.ink2)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if hasInk {
                Button {
                    workingPeekImage = model.captureWorkingSnapshot(forQuestion: session.activeQuestionNumber)?.preview
                    showWorkingPeek = true
                } label: {
                    Image(systemName: "eye")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.ink2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(Theme.surface2, in: Capsule())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showWorkingPeek) {
                    VStack(spacing: 8) {
                        Text("Live Working · \(session.questionLabel)")
                            .font(.subheadline.weight(.semibold))
                        if let img = workingPeekImage {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 420, maxHeight: 480)
                                .background(Color.white)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        } else {
                            Text("No strokes captured yet.").font(.caption).foregroundStyle(Theme.ink2)
                        }
                    }
                    .padding(14)
                }

                Toggle("Attach working", isOn: Binding(
                    get: { session.includeWorking },
                    set: { session.includeWorking = $0 }
                ))
                .labelsHidden()
                .scaleEffect(0.8)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Theme.surface)
    }

    private func chatComposer(_ session: QuestionThreadSession) -> some View {
        let canSend = !session.isBusy && session.availability.canSend
            && (!session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !composerInk.strokes.isEmpty)
        return VStack(alignment: .leading, spacing: 8) {
            if showInkPad {
                composerInkPad(session)
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    withAnimation(.snappy) { showInkPad.toggle() }
                } label: {
                    Image(systemName: showInkPad ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle")
                        .font(.title2)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(showInkPad ? "Hide sketch pad" : "Attach a Pencil sketch")

                TextEntryField(
                    "Ask Antigravity about \(session.questionLabel)…",
                    text: Binding(get: { session.draft }, set: { session.draft = $0 }),
                    multiline: true,
                    minHeight: 44,
                    snippets: [("\\( \\)", "\\(\\)"), ("\\[ \\]", "\\[\\]")],
                    voiceContextHint: "Cambridge mathematics \(session.resolvedCourse?.name ?? "") \(session.questionLabel) discussion"
                )
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .frame(maxHeight: TextEntryController.shared.activeInAppField == nil ? 130 : .infinity)
                .fixedSize(horizontal: false, vertical: TextEntryController.shared.activeInAppField == nil)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .simultaneousGesture(TapGesture().onEnded {
                    model.canvasController.yieldsFirstResponderToTextEntry = true
                })

                Button {
                    let png = composerInk.strokes.isEmpty ? nil : AttemptImage.png(from: composerInk)
                    session.send(noteInk: png)
                    composerInk = PKDrawing()
                    showInkPad = false
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 32))
                }
                .buttonStyle(.borderless)
                .disabled(!canSend)
                .accessibilityLabel("Send")
            }
        }
        .padding(10)
        .background(.bar)
    }

    private func composerInkPad(_ session: QuestionThreadSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            InkNoteCanvas(
                drawing: $composerInk,
                tool: inkState.tool,
                inputMode: inkState.inputMode,
                undoTrigger: inkUndoTrigger,
                onPencilDoubleTap: { inkState.handlePencilDoubleTap($0) }
            )
            .frame(height: 140)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.line))

            HStack(spacing: 8) {
                Button { inkState.selectTool(.pen) } label: { Image(systemName: "pencil.tip") }
                    .buttonStyle(.bordered).controlSize(.small)
                    .tint(inkState.tool.isInking ? Theme.accent : nil)
                Button { inkState.selectTool(.eraser) } label: { Image(systemName: "eraser") }
                    .buttonStyle(.bordered).controlSize(.small)
                    .tint(inkState.tool == .eraser ? Theme.accent : nil)
                Button { inkUndoTrigger += 1 } label: { Image(systemName: "arrow.uturn.backward") }
                    .buttonStyle(.bordered).controlSize(.small)
                Button { composerInk = PKDrawing() } label: { Image(systemName: "trash") }
                    .buttonStyle(.bordered).controlSize(.small)
                Spacer()
                if session.transcribing { ProgressView().controlSize(.small) }
                Button {
                    Task {
                        guard let png = AttemptImage.png(from: composerInk),
                              let text = await session.transcribe(ink: png) else { return }
                        session.draft = session.draft.isEmpty ? text : session.draft + "\n" + text
                        composerInk = PKDrawing()
                        showInkPad = false
                    }
                } label: {
                    Label("Read into text", systemImage: "text.viewfinder")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(composerInk.strokes.isEmpty || session.transcribing)
            }
            if let err = session.transcribeError {
                Text(err).font(.caption).foregroundStyle(Theme.again)
            }
        }
    }

    private func weaknessChips(_ session: QuestionThreadSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(session.pendingWeaknesses, id: \.self) { weakness in
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(Theme.hard)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(weakness.concept).font(.caption.weight(.semibold)).lineLimit(1)
                        Text(weakness.summary).font(.caption2).foregroundStyle(Theme.ink2).lineLimit(2)
                    }
                    Spacer()
                    Button("Log it") { Task { await session.logWeakness(weakness) } }
                        .buttonStyle(.bordered).controlSize(.mini)
                    Button("Ignore") { session.ignoreWeakness(weakness) }
                        .buttonStyle(.bordered).controlSize(.mini).tint(Theme.ink2)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Theme.hard.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func questionAvailabilityBanner(_ session: QuestionThreadSession) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.slash").foregroundStyle(Theme.hard)
            Text("Antigravity server unavailable — check your VPS connection in Settings.")
                .font(.caption)
                .foregroundStyle(Theme.ink2)
            Spacer()
            Button("Retry") { Task { await session.checkAvailability() } }
                .buttonStyle(.bordered)
                .controlSize(.mini)
        }
        .padding(10)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func transcriptPayload(for session: QuestionThreadSession) -> ThreadTranscriptHTML.Payload {
        let live: ThreadTranscriptHTML.LiveState
        switch session.phase {
        case .idle, .failed:
            live = .init(kind: .idle)
        case .sending:
            live = .init(kind: .sending)
        case .streaming(let reply):
            live = .init(kind: .streaming, text: reply.text, status: reply.status)
        }
        return ThreadTranscriptHTML.buildPayload(
            messages: session.state.messages,
            decisions: session.state.decisions,
            currentCard: nil,
            live: live,
            scrollRequest: scrollTick
        )
    }

    private func handleTranscriptAction(_ action: ThreadTranscriptWebView.Action, session: QuestionThreadSession) {
        switch action {
        case .addCard(let id), .apply(let id):
            guard let prop = session.proposal(id: id) else { return }
            if let course = session.resolvedCourse {
                Task { _ = await session.addProposalToCourseDeck(prop, targetCourse: course) }
            } else if activeCourses.count == 1, let only = activeCourses.first {
                Task { _ = await session.addProposalToCourseDeck(prop, targetCourse: only) }
            } else {
                pendingProposalForCoursePick = prop
            }
        case .applyAll(let messageId):
            guard let msg = session.state.messages.first(where: { $0.id == messageId }) else { return }
            let pending = msg.proposals.filter { session.state.decisions[$0.id] == nil }
            guard !pending.isEmpty else { return }
            if let course = session.resolvedCourse {
                Task {
                    for prop in pending {
                        _ = await session.addProposalToCourseDeck(prop, targetCourse: course)
                    }
                }
            } else if activeCourses.count == 1, let only = activeCourses.first {
                Task {
                    for prop in pending {
                        _ = await session.addProposalToCourseDeck(prop, targetCourse: only)
                    }
                }
            } else if let first = pending.first {
                pendingProposalForCoursePick = first
            }
        case .undoAdded(let id), .undoApplied(let id):
            guard let prop = session.proposal(id: id) else { return }
            Task { await session.undoAddedProposal(prop) }
        case .dismiss(let id):
            guard let prop = session.proposal(id: id) else { return }
            Task { await session.dismissProposal(prop) }
        case .keepTalking:
            scrollTick += 1
        }
    }

    // MARK: Theory Cards Tab

    private func theoryTab(_ session: QuestionThreadSession) -> some View {
        let cards = session.activeTheoryCards
        return VStack(spacing: 0) {
            if session.isLoadingTheory {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Building Theory Deck for \(session.questionLabel)…")
                        .font(.subheadline.weight(.semibold))
                    Text("Matching your Course Deck and synthesizing spoiler-free gap cards.")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if cards.isEmpty {
                emptyTheoryState(session)
            } else {
                savedTheoryDeckView(session, cards: cards)
            }

            if let undo = session.removedTheoryUndo {
                HStack(spacing: 8) {
                    Text("Removed \"\(undo.preview)\"")
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    Button("Undo") {
                        Task { await session.undoRemoveTheoryCard() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.surface)
                .overlay(alignment: .top) { Divider() }
            }
        }
    }

    private func emptyTheoryState(_ session: QuestionThreadSession) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.title3)
                        .foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Theory Deck for \(session.questionLabel)")
                            .font(.headline)
                        Text("Saved persistently with this question — loads in 0 ms next time you open it.")
                            .font(.caption)
                            .foregroundStyle(Theme.ink2)
                    }
                }

                Picker("Scope", selection: Binding(
                    get: { session.theoryScopeCourseOnly },
                    set: { session.theoryScopeCourseOnly = $0 }
                )) {
                    Text(session.resolvedCourse?.name ?? "This course").tag(true)
                    Text("All courses").tag(false)
                }
                .pickerStyle(.segmented)
                .disabled(session.resolvedCourse == nil)

                if let err = session.theoryError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(Theme.hard)
                }

                Button {
                    flipIndex = 0
                    showingBack = false
                    Task { await session.generateTheoryDeck(regenerate: false) }
                } label: {
                    Label("Generate Theory Deck", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(16)
        }
    }

    private func savedTheoryDeckView(_ session: QuestionThreadSession, cards: [QuestionTheoryCard]) -> some View {
        let safeIndex = min(max(0, flipIndex), max(0, cards.count - 1))
        let currentCard = cards[safeIndex]
        return VStack(spacing: 0) {
            // Deck toolbar
            HStack(spacing: 8) {
                Text("\(cards.count) card\(cards.count == 1 ? "" : "s")")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.ink2)
                Picker("Mode", selection: $theoryMode) {
                    Text("Flip").tag(TheoryDisplayMode.flip)
                    Text("List").tag(TheoryDisplayMode.list)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 130)

                Spacer()

                Button { confirmRegenerateTheory = true } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Regenerate Theory Deck")

                Button(role: .destructive) { confirmDeleteTheory = true } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete Theory Deck")

                Menu {
                    let unlinked = cards.filter { !$0.isLinkedToCourseDeck }.count
                    if unlinked > 0, let course = session.resolvedCourse {
                        Button("Add all \(unlinked) new cards to \(course.name)", systemImage: "plus.rectangle.on.rectangle") {
                            Task { _ = await session.promoteAllNewCardsToCourseDeck(targetCourse: course) }
                        }
                    }
                    let linkedIDs = cards.compactMap(\.linkedCourseCardID)
                    if !linkedIDs.isEmpty {
                        Button("Study linked cards full-screen", systemImage: "rectangle.stack") {
                            let scope: ReviewScope = session.resolvedCourse.map { .course($0.id) } ?? .all
                            openRoute(.study(.customCards(linkedIDs, scope: scope, title: "Theory · \(session.questionLabel)")))
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.surface)

            if let summary = session.theoryDeck?.summary, !summary.isEmpty {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(Theme.ink2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .background(Theme.surface)
            }
            Divider()

            switch theoryMode {
            case .flip:
                theoryFlipView(session, card: currentCard, index: safeIndex, total: cards.count)
            case .list:
                theoryListView(session, cards: cards)
            }
        }
    }

    private func theoryFlipView(_ session: QuestionThreadSession, card: QuestionTheoryCard, index: Int, total: Int) -> some View {
        let linkedCourseName: String? = card.linkedCourseID.flatMap { library.manifest.course($0)?.name }
        let linkedOrder: Int? = card.linkedCourseCardID.flatMap { cardStore.card(id: $0)?.courseOrder }
        return VStack(spacing: 0) {
            // Card navigation & actions
            HStack(spacing: 8) {
                Button {
                    flipIndex = max(0, index - 1)
                    showingBack = false
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.bold))
                        .frame(width: 28, height: 28)
                        .background(Theme.surface2, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(index <= 0)

                Text("\(index + 1) / \(total)")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()

                Button {
                    flipIndex = min(total - 1, index + 1)
                    showingBack = false
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .frame(width: 28, height: 28)
                        .background(Theme.surface2, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(index >= total - 1)

                Text(card.label.displayName)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .foregroundStyle(Theme.accent)
                    .background(Theme.accentSoft, in: Capsule())

                Spacer()

                if card.isLinkedToCourseDeck {
                    let badge = linkedOrder.map { "\(linkedCourseName ?? "Deck") · #\($0)" } ?? "In \(linkedCourseName ?? "Course Deck")"
                    Label(badge, systemImage: "checkmark.seal.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.good)
                        .lineLimit(1)
                } else {
                    Button {
                        if let course = session.resolvedCourse {
                            Task { _ = await session.promoteCardToCourseDeck(card, targetCourse: course) }
                        } else if activeCourses.count == 1, let only = activeCourses.first {
                            Task { _ = await session.promoteCardToCourseDeck(card, targetCourse: only) }
                        } else {
                            pendingTheoryCardForCoursePick = card
                        }
                    } label: {
                        Label(
                            session.resolvedCourse.map { "Add to \($0.name)" } ?? "Add to Deck",
                            systemImage: "plus.circle"
                        )
                        .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                Button(role: .destructive) {
                    Task {
                        await session.removeTheoryCard(card)
                        let newCount = session.activeTheoryCards.count
                        if flipIndex >= newCount { flipIndex = max(0, newCount - 1) }
                        showingBack = false
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove card from this question's Theory Deck")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.surface)

            // Single WKWebView (`CardWebView`) flipping Front <-> Front + Back
            let html = showingBack
                ? "<div><b>\(card.front)</b></div><hr>\(card.back)"
                : "<div><b>\(card.front)</b></div>"
            CardWebView(
                html: html,
                mediaFolder: session.mediaFolder,
                fontSize: 17,
                bottomPadding: 60
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)

            Divider()
            HStack {
                Button {
                    showingBack.toggle()
                } label: {
                    Label(showingBack ? "Hide Answer" : "Show Answer", systemImage: showingBack ? "eye.slash" : "eye")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }
            .padding(10)
            .background(Theme.surface)
        }
    }

    private func theoryListView(_ session: QuestionThreadSession, cards: [QuestionTheoryCard]) -> some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(Array(cards.enumerated()), id: \.element.id) { idx, card in
                    HStack(alignment: .top, spacing: 10) {
                        Button {
                            flipIndex = idx
                            showingBack = false
                            theoryMode = .flip
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(card.label.displayName)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Theme.accent)
                                    if card.isLinkedToCourseDeck {
                                        Text("In Deck")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(Theme.good)
                                    } else {
                                        Text("Gap Card")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(Theme.hard)
                                    }
                                }
                                Text(CardText.plainPreview(card.front))
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(3)
                                    .multilineTextAlignment(.leading)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)

                        VStack(spacing: 6) {
                            if !card.isLinkedToCourseDeck {
                                Button {
                                    if let course = session.resolvedCourse {
                                        Task { _ = await session.promoteCardToCourseDeck(card, targetCourse: course) }
                                    } else {
                                        pendingTheoryCardForCoursePick = card
                                    }
                                } label: {
                                    Image(systemName: "plus.circle.fill")
                                        .foregroundStyle(Theme.accent)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Add to Course Deck")
                            }
                            Button(role: .destructive) {
                                Task { await session.removeTheoryCard(card) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundStyle(Theme.ink2)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .padding(12)
        }
    }
}
