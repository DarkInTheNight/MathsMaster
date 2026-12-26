import SwiftUI
import PencilKit

/// Full-screen review (design plan §4.3): supports both Scheduled (Anki / FSRS-6) and
/// Quizlet-style Free Study (FSRS paused), with persistent Apple Pencil/finger scratchpad,
/// Star, Skip (bury for today), Undo, and Suspend controls.
struct ReviewSessionView: View {
    let request: ReviewSessionRequest

    init(request: ReviewSessionRequest) {
        self.request = request
    }

    init(scope: ReviewScope) {
        self.request = .scheduled(scope)
    }

    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss

    private enum UndoAction {
        case graded(card: Card, entry: ReviewEntry, index: Int, requeued: Bool)
        case skipped(card: Card, index: Int, buriedInStore: Bool, previousFreeMark: FreeStudyProgress.Mark?)
        case freeMarked(card: Card, previousMark: FreeStudyProgress.Mark?, index: Int)
        case suspended(card: Card, index: Int)
    }

    @AppStorage("review.stepByStepReveal") private var stepByStepReveal = false
    @State private var queue: [Card] = []
    @State private var index = 0
    @State private var started = false
    @State private var revealed = false
    @State private var revealedStages = 0
    @State private var hasInk = false
    @State private var scratchpad = ScratchpadState()
    @State private var canvasController = AttemptCanvasController()
    @State private var canUndoInk = false
    @State private var canRedoInk = false
    @State private var shownAt = Date()
    @State private var session = UUID()
    @State private var done: [ReviewEntry] = []
    @State private var skippedCount = 0
    @State private var freeProgress = FreeStudyProgress()
    @State private var undoStack: [UndoAction] = []
    @State private var sideBySide = true
    @State private var section: Int?
    @State private var editing: Card?
    @State private var thread: ThreadRequest?
    @State private var reflips = ReflipTracker()
    @AppStorage("review.splitRatio") private var splitRatio = ScratchpadGeometry.defaultSplit
    @State private var splitDragStart: Double?

    private var isFreeStudy: Bool { request.mode == .freeStudy }
    private var current: Card? { index < queue.count ? queue[index] : nil }

    private func stages(for card: Card) -> [CardText.ProofStage] {
        CardText.proofStages(in: card.back)
    }

    private func usesStepReveal(for card: Card) -> Bool {
        stepByStepReveal && stages(for: card).count > 1
    }

    private func isFullyRevealed(for card: Card) -> Bool {
        guard revealed else { return false }
        guard usesStepReveal(for: card) else { return true }
        return revealedStages >= stages(for: card).count
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if let card = current {
                cardArea(card)
            } else if started {
                summary
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
        }
        .background(Theme.background)
        .navigationBarBackButtonHidden()
        .toolbar(.hidden, for: .navigationBar)
        .defersSystemGestures(on: .all)
        .task {
            wire(canvasController)
            guard !started else { return }
            buildInitialQueue()
            started = true
            shownAt = Date()
            if ProcessInfo.processInfo.environment["MM_SMOKE_SCREEN"] == "math-card" {
                revealed = true
            }
        }
        .sheet(item: $editing) { card in
            CardEditorView(card: card) { updated in
                replace(updated)
            }
        }
        .fullScreenCover(item: $thread, onDismiss: {
            refreshCurrentFromStore()
        }) {
            CardThreadView(request: $0)
        }
    }

    private func wire(_ controller: AttemptCanvasController) {
        controller.onDrawingChange = { updated, canUndo, canRedo in
            let nextHasInk = !updated.strokes.isEmpty
            if hasInk != nextHasInk { hasInk = nextHasInk }
            if canUndoInk != canUndo { canUndoInk = canUndo }
            if canRedoInk != canRedo { canRedoInk = canRedo }
        }
        controller.onPencilDoubleTap = { action in
            scratchpad.handlePencilDoubleTap(action)
        }
    }

    /// Swaps in a brand-new `PKCanvasView` (and bumps the key below) so UIKit/PencilKit can never reuse stale ink tiles from
    /// the previous card. `newCard: false` is a re-flip of the same card: the reflip count is kept.
    private func resetScratchpad(newCard: Bool) {
        // A re-flip keeps the student's ink (and the same canvas); only the count changes.
        guard newCard else {
            reflips.reflip()
            return
        }
        canvasController.clear()
        reflips.newCard()
        let fresh = AttemptCanvasController()
        wire(fresh)
        canvasController = fresh
        hasInk = false
        canUndoInk = false
        canRedoInk = false
    }

    private func buildInitialQueue() {
        switch request.mode {
        case .scheduled:
            queue = store.queue(scope: request.scope)
        case .freeStudy:
            queue = store.freeStudyQueue(scope: request.scope, filter: request.filter, shuffled: request.shuffled, inOrder: request.inOrder)
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Button { dismiss() } label: { Label("End", systemImage: "xmark") }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(sessionTitle).font(.headline).lineLimit(1)
                        if isFreeStudy {
                            Label("Free Study · FSRS paused", systemImage: "pause.circle.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(Theme.hard.opacity(0.16), in: Capsule())
                                .foregroundStyle(Theme.hard)
                        }
                    }
                }

                Spacer()

                countsLabel

                if let card = current {
                    Button {
                        toggleStepByStepReveal(for: card)
                    } label: {
                        Label("Step-by-step", systemImage: stepByStepReveal ? "list.number.rtl" : "list.number")
                            .font(.subheadline)
                            .foregroundStyle(stepByStepReveal ? Theme.accent : Theme.ink2)
                    }
                    .buttonStyle(.bordered)
                    .tint(stepByStepReveal ? Theme.accent : nil)
                    .accessibilityLabel(stepByStepReveal ? "Step-by-step reveal on" : "Step-by-step reveal off")

                    Button {
                        Task { await toggleStar(card) }
                    } label: {
                        Image(systemName: card.starred ? "star.fill" : "star")
                            .foregroundStyle(card.starred ? Theme.hard : Theme.ink2)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel(card.starred ? "Remove star" : "Star card")

                    Button {
                        skipCurrent(card)
                    } label: {
                        Label("Skip", systemImage: "forward.end")
                            .labelStyle(.titleAndIcon)
                            .font(.subheadline)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel(isFreeStudy ? "Skip card" : "Skip and bury for today")
                }

                Button { Task { await undoLast() } } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered)
                .disabled(undoStack.isEmpty)
                .accessibilityLabel("Undo last action")

                if let card = current {
                    cardMoreMenu(card)
                }
            }
            ProgressView(value: Double(min(index, queue.count)), total: Double(max(queue.count, 1)))
                .tint(isFreeStudy ? Theme.hard : Theme.accent)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.bar)
    }

    private func cardMoreMenu(_ card: Card) -> some View {
        Menu {
            Button { editing = card } label: { Label("Edit card", systemImage: "pencil") }
            Button {
                Task {
                    var c = card
                    c.flagged.toggle()
                    await store.save(c)
                    replace(c)
                }
            } label: {
                Label(card.flagged ? "Remove flag" : "Flag card", systemImage: card.flagged ? "flag.slash" : "flag")
            }
            Button {
                Task { await toggleSuspend(card) }
            } label: {
                Label(card.suspended ? "Unsuspend card" : "Suspend card", systemImage: card.suspended ? "play.circle" : "pause.circle")
            }
            if isFreeStudy && queue.count - index > 1 {
                Divider()
                Button {
                    shuffleRemaining()
                } label: {
                    Label("Shuffle remaining", systemImage: "shuffle")
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("Card options")
    }

    private var sessionTitle: String {
        if let custom = request.title, !custom.isEmpty { return custom }
        let base: String
        switch request.scope {
        case .all: base = "All courses"
        case .course(let id): base = library.manifest.course(id)?.name ?? "Course"
        }
        if isFreeStudy {
            return "\(base) · \(request.filter.shortTitle)"
        }
        return base
    }

    @ViewBuilder
    private var countsLabel: some View {
        if isFreeStudy {
            let pos = min(index + 1, max(queue.count, 1))
            HStack(spacing: 8) {
                Text("\(queue.isEmpty ? 0 : pos) / \(queue.count) · ✓ \(freeProgress.gotItCount) · ↻ \(freeProgress.stillLearningCount)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Theme.ink2)
                if let n = current?.courseOrder {
                    CourseOrderBadge(order: n)
                }
            }
        } else {
            let rest = queue.dropFirst(index)
            let n = rest.filter { store.state(of: $0).isNew }.count
            let l = rest.filter { store.state(of: $0).isLearning }.count
            HStack(spacing: 8) {
                Text("New \(n) · Learning \(l) · Review \(rest.count - n - l)")
                    .font(.subheadline.monospacedDigit())
                if let o = current?.courseOrder {
                    CourseOrderBadge(order: o)
                }
            }
                .foregroundStyle(Theme.ink2)
        }
    }

    // MARK: Card

    private func cardArea(_ card: Card) -> some View {
        let media = store.mediaFolder(for: card.courseID)
        return GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            let horizontal = landscape || sideBySide
            let bottomClearance: CGFloat = revealed ? 150 : 104
            let layout = horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            VStack(spacing: 0) {
                frontPane(card, media: media)
                    .frame(height: min(max(geo.size.height * 0.22, 120), 240))
                    .clipped()
                Divider()
                ZStack(alignment: .bottom) {
                    layout {
                        AttemptScratchpadView(
                            controller: canvasController,
                            state: $scratchpad,
                            hasInk: hasInk,
                            canUndo: canUndoInk,
                            canRedo: canRedoInk,
                            bottomInset: (!horizontal && revealed) ? 24 : bottomClearance
                        )
                        .id("\(card.id.uuidString)-\(reflips.scratchpadGeneration)")
                        .frame(width: (horizontal && revealed) ? max(0, geo.size.width - Self.handleWidth) * ScratchpadGeometry.clampSplit(splitRatio) : nil,
                               height: (!horizontal && revealed) ? max(220, geo.size.height * 0.34) : nil)
                        if revealed {
                            if horizontal {
                                splitHandle(totalWidth: max(1, geo.size.width - Self.handleWidth))
                            } else {
                                Divider()
                            }
                            answerPane(card, media: media)
                        }
                    }
                    bottomBar(card, portrait: !landscape)
                }
            }
        }
    }

    private static let handleWidth: CGFloat = 26

    /// Draggable divider between the live scratchpad (left) and the answer pane (right).
    /// Drag to resize, double-tap to reset to the default split, chevron button to tuck the answer to the right (≈75/25).
    private func splitHandle(totalWidth: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(Theme.surface2)
            Rectangle().fill(Theme.line).frame(width: 1)
            Capsule()
                .fill(Theme.ink2.opacity(0.55))
                .frame(width: 6, height: 54)
            VStack {
                Button {
                    withAnimation(.snappy) {
                        splitRatio = splitRatio >= 0.7 ? ScratchpadGeometry.defaultSplit : 0.75
                    }
                } label: {
                    Image(systemName: splitRatio >= 0.7 ? "chevron.left.circle.fill" : "chevron.right.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(splitRatio >= 0.7 ? "Restore answer pane" : "Tuck answer to the right")
                .padding(.top, 8)
                Spacer()
            }
        }
        .frame(width: Self.handleWidth)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { value in
                    let start = splitDragStart ?? ScratchpadGeometry.clampSplit(splitRatio)
                    splitDragStart = start
                    splitRatio = ScratchpadGeometry.clampSplit(start + Double(value.translation.width / totalWidth))
                }
                .onEnded { _ in splitDragStart = nil }
        )
        .onTapGesture(count: 2) {
            withAnimation(.snappy) { splitRatio = 0.5 }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Resize divider")
    }

    private func frontPane(_ card: Card, media: URL?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(card.label.displayName)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Theme.accentSoft, in: Capsule())
                    .foregroundStyle(Theme.accent)
                if card.starred {
                    Image(systemName: "star.fill").font(.caption).foregroundStyle(Theme.hard)
                }
                if card.flagged {
                    Image(systemName: "flag.fill").font(.caption).foregroundStyle(Theme.hard)
                }
                if isFreeStudy, let mark = freeProgress.mark(for: card.id) {
                    Text(mark == .gotIt ? "Got it" : (mark == .stillLearning ? "Still learning" : "Skipped"))
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background((mark == .gotIt ? Theme.good : Theme.hard).opacity(0.15), in: Capsule())
                        .foregroundStyle(mark == .gotIt ? Theme.good : Theme.hard)
                }
                Spacer()
                if !revealed {
                    let count = stages(for: card).count
                    Text(stepByStepReveal && count > 1 ? "Tap for step 1 of \(count)" : "Tap to reveal")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                }
            }
            .padding(.horizontal, 18).padding(.top, 10)
            CardWebView(html: card.front, mediaFolder: media, fontSize: 21, bottomPadding: 16)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if !revealed {
                revealNext(for: card)
            } else if !isFullyRevealed(for: card) {
                revealNext(for: card)
            }
        }
    }

    private func answerPane(_ card: Card, media: URL?) -> some View {
        let cardStages = stages(for: card)
        let partial = usesStepReveal(for: card) && revealedStages < cardStages.count
        let displayedHTML = partial
            ? CardText.progressiveHTML(stages: cardStages, revealedCount: max(1, revealedStages))
            : card.back
        return VStack(spacing: 0) {
            if partial {
                progressiveHeader(card: card, stages: cardStages)
            } else {
                let sections = CardText.sections(in: card.back)
                if !sections.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(Array(sections.enumerated()), id: \.offset) { i, title in
                                Button(title) { section = i }.buttonStyle(.bordered).controlSize(.small)
                            }
                        }.padding(.horizontal, 12).padding(.vertical, 6)
                    }
                }
            }
            CardWebView(html: displayedHTML, mediaFolder: media, scrollToSection: partial ? nil : section, fontSize: 19, bottomPadding: 136)
        }
        .frame(maxWidth: .infinity)
    }

    private func progressiveHeader(card: Card, stages: [CardText.ProofStage]) -> some View {
        let shown = max(1, min(revealedStages, stages.count))
        return HStack(spacing: 10) {
            Label("Step \(shown) of \(stages.count)", systemImage: "list.number")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.accent)
            if let currentTitle = stages[shown - 1].title, !currentTitle.isEmpty {
                Text("· \(currentTitle)")
                    .font(.caption)
                    .foregroundStyle(Theme.ink2)
                    .lineLimit(1)
            }
            Spacer()
            HStack(spacing: 4) {
                ForEach(0..<stages.count, id: \.self) { idx in
                    Capsule()
                        .fill(idx < shown ? Theme.accent : Theme.line)
                        .frame(width: idx < shown ? 16 : 8, height: 6)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Theme.surface2.opacity(0.65))
    }

    // MARK: Bottom bar

    private func bottomBar(_ card: Card, portrait: Bool) -> some View {
        VStack(spacing: 8) {
            if revealed { claudeRow(card) }
            mainBar(card, portrait: portrait)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(12)
    }

    /// Explain, Discuss, Check my attempt, and Jump to Source Proof (design plan §4.3 step 6, #3).
    private func claudeRow(_ card: Card) -> some View {
        HStack(spacing: 10) {
            Button { flipBack(card) } label: { Label("Flip back & try again", systemImage: "arrow.uturn.backward.circle.fill") }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .accessibilityHint("Hides the answer; your drawing is kept so you can add to it")
            Button { thread = ThreadRequest(cardID: card.id, prefill: ThreadPrompts.explain) } label: { Label("Explain", systemImage: "lightbulb") }
            Button { thread = ThreadRequest(cardID: card.id) } label: { Label("Discuss", systemImage: "bubble.left.and.bubble.right") }
            Button { checkWork(card) } label: { Label("Check my work", systemImage: "checkmark.bubble") }
                .disabled(!hasInk)
            if !hasInk { Text("Write an attempt first").font(.caption).foregroundStyle(Theme.ink2) }
            Spacer()
            if let anchor = card.source {
                SourceJumpButton(anchor: anchor, compact: true)
            }
        }
        .buttonStyle(.bordered)
    }

    /// *Check my work*: the scratchpad PNG (full canvas width, not cropped) goes straight into the card's one conversation (`CardThreadView`), where the
    /// marking is rendered with full MathJax and the student can keep asking follow-ups in the same session.
    private func checkWork(_ card: Card) {
        let currentDrawing = canvasController.canvas.drawing
        guard !currentDrawing.strokes.isEmpty,
              let png = AttemptImage.png(from: currentDrawing, canvasSize: canvasController.canvasSize) else { return }
        thread = ThreadRequest(cardID: card.id, attempt: png)
    }

    /// *Flip back & try again*: hides the back, keeps the student's ink, and counts the re-flip (logged with the review; never blocks rating).
    private func flipBack(_ card: Card) {
        withAnimation(.snappy) {
            revealed = false
            revealedStages = 0
        }
        section = nil
        canvasController.fitWidth()
        resetScratchpad(newCard: false)
    }

    private func mainBar(_ card: Card, portrait: Bool) -> some View {
        let cardStages = stages(for: card)
        let stepping = stepByStepReveal && cardStages.count > 1
        let partial = revealed && stepping && revealedStages < cardStages.count
        return HStack(spacing: 10) {
            if !revealed {
                Button { canvasController.clear() } label: { Image(systemName: "trash") }
                    .buttonStyle(.bordered)
                    .disabled(!hasInk)
                Button { canvasController.undo() } label: { Image(systemName: "arrow.uturn.backward.circle") }
                    .buttonStyle(.bordered)
                    .disabled(!canUndoInk)
                if isFreeStudy {
                    Button { stepFreeStudy(by: -1) } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(.bordered)
                        .disabled(index == 0)
                        .accessibilityLabel("Previous card")
                    Button { stepFreeStudy(by: 1) } label: { Image(systemName: "chevron.right") }
                        .buttonStyle(.bordered)
                        .disabled(index >= queue.count - 1)
                        .accessibilityLabel("Next card")
                }
                Spacer()
                if stepping {
                    Button { revealAll(for: card) } label: {
                        Label("Reveal all", systemImage: "eye")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    let firstTitle = cardStages.first?.title
                    let stepLabel = firstTitle.map { "Reveal step 1 · \($0)" } ?? "Reveal step 1 of \(cardStages.count)"
                    Button { revealNext(for: card) } label: {
                        Label(stepLabel, systemImage: "chevron.down.circle.fill").padding(.horizontal, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.space, modifiers: [])
                } else {
                    Button { revealAll(for: card) } label: { Label("Show answer", systemImage: "eye").padding(.horizontal, 12) }
                        .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.space, modifiers: [])
                }
            } else if partial {
                Button { canvasController.clear() } label: { Image(systemName: "trash") }
                    .buttonStyle(.bordered)
                    .disabled(!hasInk)
                Button { canvasController.undo() } label: { Image(systemName: "arrow.uturn.backward.circle") }
                    .buttonStyle(.bordered)
                    .disabled(!canUndoInk)
                if portrait {
                    Button { sideBySide.toggle() } label: { Image(systemName: "rectangle.split.2x1") }.buttonStyle(.bordered)
                }
                Spacer()
                Button { revealAll(for: card) } label: {
                    Label("Reveal all", systemImage: "eye")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                let nextIdx = revealedStages
                let nextTitle = nextIdx < cardStages.count ? cardStages[nextIdx].title : nil
                let nextLabel = nextTitle.map { "Reveal next · \($0)" } ?? "Reveal next step (\(nextIdx + 1)/\(cardStages.count))"
                Button { revealNext(for: card) } label: {
                    Label(nextLabel, systemImage: "chevron.down.circle.fill").padding(.horizontal, 10)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.space, modifiers: [])
            } else if isFreeStudy {
                Button { stepFreeStudy(by: -1) } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.bordered)
                    .disabled(index == 0)
                    .accessibilityLabel("Previous card")
                if portrait {
                    Button { sideBySide.toggle() } label: { Image(systemName: "rectangle.split.2x1") }.buttonStyle(.bordered)
                }
                Spacer()
                freeStudyButtons(card)
                Button { stepFreeStudy(by: 1) } label: { Image(systemName: "chevron.right") }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Next card")
            } else {
                Button { editing = card } label: { Image(systemName: "pencil") }.buttonStyle(.bordered)
                Button { Task { var c = card; c.flagged.toggle(); await store.save(c); replace(c) } } label: {
                    Image(systemName: card.flagged ? "flag.fill" : "flag")
                }.buttonStyle(.bordered)
                if portrait {
                    Button { sideBySide.toggle() } label: { Image(systemName: "rectangle.split.2x1") }.buttonStyle(.bordered)
                }
                Spacer()
                gradeButtons(card)
            }
        }
    }

    private func freeStudyButtons(_ card: Card) -> some View {
        HStack(spacing: 10) {
            Button {
                markFreeStudy(card, mark: .stillLearning)
            } label: {
                Label("Still learning", systemImage: "arrow.counterclockwise")
                    .font(.headline)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.hard)
            .keyboardShortcut("1", modifiers: [])

            Button {
                markFreeStudy(card, mark: .gotIt)
            } label: {
                Label("Got it", systemImage: "checkmark")
                    .font(.headline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.good)
            .keyboardShortcut("2", modifiers: [])
        }
    }

    private func gradeButtons(_ card: Card) -> some View {
        let outcomes = store.fsrs(for: card).outcomes(for: store.state(of: card), at: Date())
        return HStack(spacing: 8) {
            ForEach(Rating.allCases, id: \.self) { rating in
                Button { Task { await grade(card, rating) } } label: {
                    VStack(spacing: 2) {
                        Text(rating.label).font(.headline)
                        Text(outcomes[rating].map(intervalText) ?? "").font(.caption)
                    }
                    .frame(minWidth: 78).padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(color(rating))
                .keyboardShortcut(KeyEquivalent(Character("\(rating.rawValue)")), modifiers: [])
            }
        }
    }

    private func color(_ r: Rating) -> Color {
        switch r { case .again: return Theme.again; case .hard: return Theme.hard; case .good: return Theme.good; case .easy: return Theme.easy }
    }

    private func intervalText(_ s: CardSchedule) -> String {
        guard let due = s.due else { return "" }
        let seconds = due.timeIntervalSinceNow
        if seconds < 3600 { return "\(max(1, Int((seconds / 60).rounded())))m" }
        if seconds < 86_400 { return "\(Int((seconds / 3600).rounded()))h" }
        let days = Int((seconds / 86_400).rounded())
        if days < 30 { return "\(days)d" }
        if days < 365 { return String(format: "%.1fmo", Double(days) / 30.4) }
        return String(format: "%.1fy", Double(days) / 365)
    }

    // MARK: Actions

    private func toggleStepByStepReveal(for card: Card) {
        withAnimation(.snappy) {
            stepByStepReveal.toggle()
            if !stepByStepReveal && revealed {
                revealedStages = stages(for: card).count
            } else if stepByStepReveal && revealed && revealedStages == 0 {
                revealedStages = stages(for: card).count
            }
        }
    }

    private func revealNext(for card: Card) {
        let total = max(1, stages(for: card).count)
        withAnimation(.snappy) {
            if !revealed {
                revealed = true
                canvasController.fitWidth()
                revealedStages = (stepByStepReveal && total > 1) ? 1 : total
            } else if revealedStages < total {
                revealedStages += 1
            }
        }
        section = nil
    }

    private func revealAll(for card: Card) {
        let total = max(1, stages(for: card).count)
        withAnimation(.snappy) {
            revealed = true
            canvasController.fitWidth()
            revealedStages = total
        }
        section = nil
    }

    private func replace(_ card: Card) {
        for i in queue.indices where queue[i].id == card.id {
            queue[i] = card
        }
    }

    private func refreshCurrentFromStore() {
        guard index < queue.count else { return }
        let id = queue[index].id
        if let updated = store.card(id: id) {
            replace(updated)
        }
    }

    private func toggleStar(_ card: Card) async {
        var updated = card
        updated.starred.toggle()
        await store.save(updated)
        replace(updated)
    }

    private func toggleSuspend(_ card: Card) async {
        var updated = card
        updated.suspended.toggle()
        await store.save(updated)
        replace(updated)
        if updated.suspended {
            undoStack.append(.suspended(card: updated, index: index))
            advance()
        }
    }

    private func skipCurrent(_ card: Card) {
        if isFreeStudy {
            let prev = freeProgress.mark(for: card.id)
            freeProgress.set(.skipped, for: card.id)
            undoStack.append(.skipped(card: card, index: index, buriedInStore: false, previousFreeMark: prev))
        } else {
            store.buryForToday(card.id)
            skippedCount += 1
            undoStack.append(.skipped(card: card, index: index, buriedInStore: true, previousFreeMark: nil))
        }
        advance()
    }

    private func markFreeStudy(_ card: Card, mark: FreeStudyProgress.Mark) {
        let prev = freeProgress.mark(for: card.id)
        freeProgress.set(mark, for: card.id)
        undoStack.append(.freeMarked(card: card, previousMark: prev, index: index))
        advance()
    }

    private func stepFreeStudy(by delta: Int) {
        let target = index + delta
        guard target >= 0 && target <= queue.count else { return }
        index = target
        revealed = false
        revealedStages = 0
        resetScratchpad(newCard: true)
        shownAt = Date()
        section = nil
    }

    private func shuffleRemaining() {
        guard index < queue.count else { return }
        let head = Array(queue[..<index])
        var tail = Array(queue[index...])
        tail.shuffle()
        queue = head + tail
        revealed = false
        revealedStages = 0
        resetScratchpad(newCard: true)
        section = nil
    }

    private func grade(_ card: Card, _ rating: Rating) async {
        let ms = Int(Date().timeIntervalSince(shownAt) * 1000)
        let entry = await store.grade(card, rating: rating, ms: ms, session: session, reflips: reflips.count)
        done.append(entry)
        // A card still in a learning step comes back later in this session.
        let s = store.state(of: card)
        var requeued = false
        if s.isLearning, let due = s.due, due < Date().addingTimeInterval(ReviewQueue.learnAhead) {
            queue.append(card)
            requeued = true
        }
        undoStack.append(.graded(card: card, entry: entry, index: index, requeued: requeued))
        advance()
    }

    private func advance() {
        index += 1
        revealed = false
        revealedStages = 0
        resetScratchpad(newCard: true)
        shownAt = Date()
        section = nil
    }

    private func undoLast() async {
        guard let last = undoStack.popLast() else { return }
        revealed = false
        revealedStages = 0
        resetScratchpad(newCard: true)
        shownAt = Date()
        section = nil

        switch last {
        case .graded(let card, let entry, let idx, let requeued):
            await store.undo(entry)
            done.removeAll { $0.id == entry.id }
            if requeued, queue.count > idx + 1, queue.last?.id == card.id {
                queue.removeLast()
            }
            index = idx

        case .skipped(let card, let idx, let buriedInStore, let previousFreeMark):
            if buriedInStore {
                store.unbury(card.id)
                skippedCount = max(0, skippedCount - 1)
            } else {
                freeProgress.set(previousFreeMark, for: card.id)
            }
            index = idx

        case .freeMarked(let card, let previousMark, let idx):
            freeProgress.set(previousMark, for: card.id)
            index = idx

        case .suspended(let card, let idx):
            var restored = card
            restored.suspended = false
            await store.save(restored)
            replace(restored)
            index = idx
        }
    }

    private func restartFreeStudy(cards newCards: [Card], shuffled: Bool) {
        var next = newCards
        if shuffled && next.count > 1 { next.shuffle() }
        queue = next
        index = 0
        revealed = false
        revealedStages = 0
        freeProgress = FreeStudyProgress()
        undoStack = []
        resetScratchpad(newCard: true)
        shownAt = Date()
        section = nil
    }

    // MARK: End card

    @ViewBuilder
    private var summary: some View {
        if isFreeStudy {
            freeStudySummary
        } else {
            scheduledSummary
        }
    }

    private var freeStudySummary: some View {
        let stillIDs = freeProgress.stillLearningIDs(from: queue)
        let stillCards = stillIDs.compactMap { id in queue.first(where: { $0.id == id }) }
        return VStack(spacing: 18) {
            Image(systemName: queue.isEmpty ? "tray" : "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(queue.isEmpty ? Theme.ink2 : Theme.good)
            Text(queue.isEmpty ? "No matching cards" : "Free Study complete").font(.largeTitle.bold())
            Label("FSRS schedule unchanged", systemImage: "pause.circle")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.hard)
            if !queue.isEmpty {
                Text("Got it: \(freeProgress.gotItCount) · Still learning: \(freeProgress.stillLearningCount) · Skipped: \(freeProgress.skippedCount)")
                    .font(.title3)
                    .foregroundStyle(Theme.ink2)
            }
            HStack(spacing: 12) {
                if !stillCards.isEmpty {
                    Button {
                        restartFreeStudy(cards: stillCards, shuffled: false)
                    } label: {
                        Label("Review \(stillCards.count) still learning", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.hard)
                    .controlSize(.large)
                }
                if !queue.isEmpty {
                    Button {
                        restartFreeStudy(cards: queue, shuffled: true)
                    } label: {
                        Label("Shuffle & study again", systemImage: "shuffle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var scheduledSummary: some View {
        let seconds = done.reduce(0) { $0 + $1.ms } / 1000
        let again = done.filter { $0.rating == .again }.count
        let retained = done.isEmpty ? 0 : Int((Double(done.count - again) / Double(done.count) * 100).rounded())
        return VStack(spacing: 18) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 64)).foregroundStyle(Theme.good)
            Text(done.isEmpty && skippedCount == 0 ? "Nothing due" : "Session complete").font(.largeTitle.bold())
            if !done.isEmpty {
                Text("\(done.count) cards · \(seconds / 60) min \(seconds % 60) s · \(retained)% remembered")
                    .font(.title3).foregroundStyle(Theme.ink2)
            }
            if skippedCount > 0 {
                Text("\(skippedCount) card\(skippedCount == 1 ? "" : "s") buried until tomorrow")
                    .font(.subheadline).foregroundStyle(Theme.ink2)
            }
            let tomorrow = store.counts(scope: request.scope, now: Date().addingTimeInterval(86_400))
            Text("Due tomorrow: \(tomorrow.review + tomorrow.learning)").foregroundStyle(Theme.ink2)
            Button("Done") { dismiss() }.buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
