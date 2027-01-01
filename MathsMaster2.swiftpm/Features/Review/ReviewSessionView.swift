import SwiftUI
import PencilKit

extension ReviewSessionRequest {
    static func initialiseCourse(_ courseID: UUID, courseName: String) -> ReviewSessionRequest {
        ReviewSessionRequest(
            scope: .course(courseID),
            mode: .scheduled,
            filter: .custom([]),
            inOrder: true,
            title: "Initialise · \(courseName)"
        )
    }

    static func spotRepeats(_ scope: ReviewScope, courseName: String? = nil) -> ReviewSessionRequest {
        let title = courseName.map { "Spot-Repeats · \($0)" } ?? "Spot-Repeats"
        return ReviewSessionRequest(
            scope: scope,
            mode: .scheduled,
            filter: .custom([]),
            inOrder: true,
            title: title
        )
    }

    static func continuePass(_ courseID: UUID, courseName: String) -> ReviewSessionRequest {
        ReviewSessionRequest(
            scope: .course(courseID),
            mode: .scheduled,
            filter: .custom([]),
            inOrder: true,
            title: "Continue Pass · \(courseName)"
        )
    }
}

/// Full-screen review (design plan §4.3 & v0.34 §5.2): supports Two-Phase Exam Mastery
/// (Phase 1 Initialisation, Phase 2 Main Pool & Spot-Repeats) and Free Study, with persistent
/// Apple Pencil/finger scratchpad, per-card session ink memory across `◀`/`▶` steps, and live AI sync.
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

    private enum SessionKind: Equatable {
        case phase1Init(courseID: UUID)
        case phase2Mastery
        case freeStudy
    }

    private struct SessionCardSnapshot {
        var drawingData: Data?
        var revealed: Bool
        var revealedStages: Int
    }

    private enum UndoAction {
        case masteryLogged(card: Card, entry: ReviewEntry, index: Int, wasCleared: Bool)
        case poolTierChanged(card: Card, previousTier: CardPoolTier?, previousSuspended: Bool, newTier: CardPoolTier, index: Int, wasInit: Bool)
        case skipped(card: Card, index: Int, movedToEnd: Bool, previousFreeMark: FreeStudyProgress.Mark?)
        case freeMarked(card: Card, previousMark: FreeStudyProgress.Mark?, index: Int)
    }

    @AppStorage("review.stepByStepReveal") private var stepByStepReveal = false
    @State private var sessionKind: SessionKind = .phase2Mastery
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
    @State private var snapshots: [UUID: SessionCardSnapshot] = [:]
    @State private var shownAt = Date()
    @State private var session = UUID()
    @State private var done: [ReviewEntry] = []
    @State private var clearedCount = 0
    @State private var spotRepeatCount = 0
    @State private var phase1KeptCount = 0
    @State private var phase1RetiredCount = 0
    @State private var completedPassNumber: Int? = nil
    @State private var skippedCount = 0
    @State private var freeProgress = FreeStudyProgress()
    @State private var undoStack: [UndoAction] = []
    @State private var sideBySide = true
    @State private var section: Int?
    @State private var editing: Card?
    @State private var thread: ThreadRequest?
    @State private var customDaysCard: Card?
    @State private var reflips = ReflipTracker()
    @State private var isApplyingLocalAction = false
    @State private var splicedCreatedIDs: Set<UUID> = []
    @State private var syncBanner: String?
    @State private var syncBannerTask: Task<Void, Never>?
    @AppStorage("review.splitRatio") private var splitRatio = ScratchpadGeometry.defaultSplit
    @State private var splitDragStart: Double?

    private var isFreeStudy: Bool { sessionKind == .freeStudy }
    private var isSingleCardPreview: Bool {
        if case .custom(let ids) = request.filter, ids.count == 1, isFreeStudy { return true }
        return false
    }
    private var isPhase1Init: Bool {
        if case .phase1Init = sessionKind { return true }
        return false
    }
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
            ZStack(alignment: .top) {
                if let card = current {
                    cardArea(card)
                } else if started {
                    summary
                } else {
                    ProgressView().frame(maxHeight: .infinity)
                }
                if let syncBanner {
                    Text(syncBanner)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.3)))
                        .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
                        .padding(.top, 10)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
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
        .onChange(of: store.mutationGeneration) { _, _ in
            guard started, !isApplyingLocalAction else { return }
            reconcileWithStore()
        }
        .sheet(item: $editing) { card in
            CardEditorView(card: card) { updated in
                replace(updated)
            }
        }
        .sheet(item: $customDaysCard) { card in
            NameEntrySheet(
                title: "Spot-repeat in how many days?",
                placeholder: "e.g. 5",
                confirmLabel: "Schedule",
                message: "Enter a number of days from today (1–90).",
                initialText: "5"
            ) { raw in
                let parsed = Int(raw.filter(\.isNumber)) ?? 0
                guard parsed >= 1 else { return }
                let days = min(parsed, 90)
                Task { await scheduleSpotRepeat(card, days: days) }
            }
        }
        .fullScreenCover(item: $thread, onDismiss: {
            reconcileWithStore()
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
    private func resetScratchpad(newCard: Bool, restoredDrawingData: Data? = nil) {
        guard newCard else {
            reflips.reflip()
            return
        }
        canvasController.clear()
        reflips.newCard()
        let fresh = AttemptCanvasController()
        wire(fresh)
        if let restoredDrawingData, !restoredDrawingData.isEmpty {
            fresh.loadDrawingData(restoredDrawingData)
        }
        canvasController = fresh
        hasInk = restoredDrawingData != nil && !(restoredDrawingData?.isEmpty ?? true)
        canUndoInk = false
        canRedoInk = false
    }

    private func saveSnapshot(for card: Card) {
        let drawing = canvasController.canvas.drawing
        let data = drawing.strokes.isEmpty ? nil : drawing.dataRepresentation()
        snapshots[card.id] = SessionCardSnapshot(
            drawingData: data,
            revealed: revealed,
            revealedStages: revealedStages
        )
    }

    private func restoreSnapshot(for card: Card) {
        if let snap = snapshots[card.id] {
            revealed = snap.revealed
            revealedStages = snap.revealedStages
            resetScratchpad(newCard: true, restoredDrawingData: snap.drawingData)
        } else {
            revealed = false
            revealedStages = 0
            resetScratchpad(newCard: true)
        }
        shownAt = Date()
        section = nil
    }

    private func buildInitialQueue() {
        splicedCreatedIDs = Set(store.lastAICreatedCardIDs)
        switch request.mode {
        case .freeStudy:
            sessionKind = .freeStudy
            queue = store.freeStudyQueue(scope: request.scope, filter: request.filter, shuffled: request.shuffled, inOrder: request.inOrder)

        case .scheduled:
            let title = request.title ?? ""
            switch request.scope {
            case .course(let courseID):
                if title.hasPrefix("Initialise") {
                    sessionKind = .phase1Init(courseID: courseID)
                    queue = store.initialisationQueue(courseID: courseID)
                } else if title.hasPrefix("Spot-Repeats") {
                    sessionKind = .phase2Mastery
                    queue = store.spotRepeatQueue(scope: .course(courseID))
                } else if title.hasPrefix("Continue Pass") {
                    sessionKind = .phase2Mastery
                    queue = store.continuePassQueue(courseID: courseID, count: 10)
                } else if !store.masteryConfig(for: courseID).isInitialised {
                    sessionKind = .phase1Init(courseID: courseID)
                    queue = store.initialisationQueue(courseID: courseID)
                } else {
                    sessionKind = .phase2Mastery
                    queue = store.todayMasteryQueue(scope: .course(courseID))
                }

            case .all:
                sessionKind = .phase2Mastery
                if title.hasPrefix("Spot-Repeats") {
                    queue = store.spotRepeatQueue(scope: .all)
                } else {
                    let todayQ = store.todayMasteryQueue(scope: .all)
                    let anyInitialised = store.allCoursesMasterySummaries().contains(where: \.isInitialised)
                    if !todayQ.isEmpty || anyInitialised {
                        queue = todayQ
                    } else {
                        // Fallback for uninitialised libraries / CI smoke tests (`MM_SMOKE_SCREEN=review`).
                        queue = CourseOrder.sorted(store.queue(scope: .all))
                    }
                }
            }
        }
    }

    // MARK: Live AI Sync (§2.5)

    private func reconcileWithStore() {
        let anchorID = current?.id
        let anchorOrder = current?.courseOrder
        let anchorIndex = index
        var bannerMessage: String?
        var orderChanged = false

        var updatedQueue: [Card] = []
        updatedQueue.reserveCapacity(queue.count)

        for oldCard in queue {
            guard let live = store.card(id: oldCard.id) else {
                if oldCard.id == anchorID {
                    let label = anchorOrder.map { "#\($0)" } ?? "Card"
                    bannerMessage = "\(label) moved to Trash"
                }
                continue
            }
            if case .course(let scopeID) = request.scope, live.courseID != scopeID {
                if oldCard.id == anchorID {
                    let dest = library.manifest.course(live.courseID)?.name ?? "another course"
                    let label = anchorOrder.map { "#\($0)" } ?? "Card"
                    bannerMessage = "\(label) moved to \(dest)"
                }
                continue
            }
            if sessionKind == .phase2Mastery && live.isFullCourseOnly {
                if oldCard.id == anchorID {
                    let label = anchorOrder.map { "#\($0)" } ?? "Card"
                    bannerMessage = "\(label) moved to Full-course only"
                }
                continue
            }
            if live.courseOrder != oldCard.courseOrder {
                orderChanged = true
            }
            updatedQueue.append(live)
        }

        // Splice in newly created / split companion cards from AI mutations.
        var splicedCount = 0
        for newID in store.lastAICreatedCardIDs where !splicedCreatedIDs.contains(newID) {
            splicedCreatedIDs.insert(newID)
            guard !updatedQueue.contains(where: { $0.id == newID }),
                  let live = store.card(id: newID) else { continue }
            if case .course(let scopeID) = request.scope, live.courseID != scopeID { continue }
            if sessionKind == .phase2Mastery && live.isFullCourseOnly { continue }
            updatedQueue.append(live)
            splicedCount += 1
            orderChanged = true
        }

        if orderChanged && (request.inOrder || !isFreeStudy) {
            updatedQueue = CourseOrder.sorted(updatedQueue)
        }

        queue = updatedQueue

        if let anchorID, let newIndex = queue.firstIndex(where: { $0.id == anchorID }) {
            // Keep the open card and its active scratchpad intact.
            index = newIndex
            if splicedCount > 0 && bannerMessage == nil {
                bannerMessage = splicedCount == 1 ? "Added 1 companion card to this session" : "Added \(splicedCount) cards to this session"
            }
        } else if anchorID != nil {
            // Current card was removed (deleted, moved, or retired); advance cleanly to the next card in courseOrder.
            index = min(anchorIndex, queue.count)
            if let nextCard = current {
                restoreSnapshot(for: nextCard)
            } else {
                revealed = false
                revealedStages = 0
                resetScratchpad(newCard: true)
            }
        }

        if let bannerMessage {
            showSyncBanner(bannerMessage)
        }
    }

    private func showSyncBanner(_ message: String) {
        syncBannerTask?.cancel()
        withAnimation(.snappy) { syncBanner = message }
        syncBannerTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { syncBanner = nil }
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
                            Label("Free Study", systemImage: "pause.circle.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(Theme.hard.opacity(0.16), in: Capsule())
                                .foregroundStyle(Theme.hard)
                        } else if isPhase1Init {
                            Label("Phase 1 · Initialise", systemImage: "tray.and.arrow.down")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(Theme.accentSoft, in: Capsule())
                                .foregroundStyle(Theme.accent)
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

                    if isSingleCardPreview {
                        Button {
                            thread = ThreadRequest(cardID: card.id)
                        } label: {
                            Label("Antigravity", systemImage: "sparkles")
                                .font(.subheadline)
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.accent)
                        .accessibilityLabel("Chat with Antigravity about this card")
                    } else if isFreeStudy {
                        Button {
                            skipCurrent(card)
                        } label: {
                            Label("Skip", systemImage: "forward.end")
                                .labelStyle(.titleAndIcon)
                                .font(.subheadline)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Skip card")
                    }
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
        let isFullOnly = card.isFullCourseOnly
        return Menu {
            Button { editing = card } label: { Label("Edit card", systemImage: "pencil") }
            Button {
                Task {
                    isApplyingLocalAction = true
                    defer { isApplyingLocalAction = false }
                    var c = card
                    c.flagged.toggle()
                    await store.save(c)
                    replace(c)
                }
            } label: {
                Label(card.flagged ? "Remove flag" : "Flag card", systemImage: card.flagged ? "flag.slash" : "flag")
            }
            Button {
                Task { await togglePoolTier(card) }
            } label: {
                Label(isFullOnly ? "Move to Main Pool" : "Move to Full-course only", systemImage: isFullOnly ? "tray.and.arrow.up" : "archivebox")
            }
            if !isFreeStudy {
                Divider()
                Button {
                    skipCurrent(card)
                } label: {
                    Label("Skip for now (keep in pass)", systemImage: "forward.end")
                }
            }
            if isFreeStudy {
                Divider()
                Button {
                    Task { await quickSpotRepeatFromFreeStudy(card, days: 1) }
                } label: {
                    Label("Spot-repeat Tomorrow (+1d)", systemImage: "clock.arrow.circlepath")
                }
                Button {
                    Task { await quickSpotRepeatFromFreeStudy(card, days: 7) }
                } label: {
                    Label("Spot-repeat Next week (+7d)", systemImage: "calendar.badge.clock")
                }
                if queue.count - index > 1 {
                    Divider()
                    Button {
                        shuffleRemaining()
                    } label: {
                        Label("Shuffle remaining", systemImage: "shuffle")
                    }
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
        case .all: base = "Today's Plan"
        case .course(let id): base = library.manifest.course(id)?.name ?? "Course"
        }
        if isFreeStudy {
            return "\(base) · \(request.filter.shortTitle)"
        }
        return base
    }

    @ViewBuilder
    private var countsLabel: some View {
        let pos = min(index + 1, max(queue.count, 1))
        if isFreeStudy {
            HStack(spacing: 8) {
                Text("\(queue.isEmpty ? 0 : pos) / \(queue.count) · ✓ \(freeProgress.gotItCount) · ↻ \(freeProgress.stillLearningCount)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Theme.ink2)
                if let n = current?.courseOrder {
                    CourseOrderBadge(order: n)
                }
            }
        } else if isPhase1Init {
            HStack(spacing: 8) {
                Text("\(queue.isEmpty ? 0 : pos) / \(queue.count) · Pool \(phase1KeptCount) · Full-only \(phase1RetiredCount)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Theme.ink2)
                if let o = current?.courseOrder {
                    CourseOrderBadge(order: o)
                }
            }
        } else {
            HStack(spacing: 8) {
                let passBadge: String = {
                    guard let card = current else { return "" }
                    let s = store.courseMasterySummary(for: card.courseID)
                    return s.isInitialised ? "Pass \(s.currentPass)/\(s.targetPasses) · " : ""
                }()
                Text("\(passBadge)\(queue.isEmpty ? 0 : pos) / \(queue.count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Theme.ink2)
                if let o = current?.courseOrder {
                    CourseOrderBadge(order: o)
                }
            }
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
        let scheduleBadge = liveScheduleBadge(for: card)
        return VStack(alignment: .leading, spacing: 0) {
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
                if let scheduleBadge {
                    Text(scheduleBadge.text)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(scheduleBadge.tint.opacity(0.15), in: Capsule())
                        .foregroundStyle(scheduleBadge.tint)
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

    private func liveScheduleBadge(for card: Card) -> (text: String, tint: Color)? {
        guard !isPhase1Init else { return nil }
        let ms = store.masteryState(of: card)
        let today = StudyDay.day(of: Date())
        if let spotDue = ms.effectiveSpotDue(for: card, lastReview: store.state(of: card).lastReview) {
            let days = today.days(to: spotDue)
            if days <= 0 {
                return ("Spot-repeat due", Theme.hard)
            } else if days == 1 {
                return ("Scheduled: Tomorrow (+1d)", Theme.accent)
            } else {
                return ("Scheduled: +\(days)d", Theme.accent)
            }
        }
        let cfg = store.masteryConfig(for: card.courseID)
        if cfg.isInitialised, ms.clearedThroughPass >= max(1, cfg.currentPass) {
            return ("Cleared for Pass \(max(1, cfg.currentPass)) ✓", Theme.good)
        }
        return nil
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

    /// Explain, Discuss, Check my attempt, and Jump to Source Proof (unchanged).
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

    private func checkWork(_ card: Card) {
        let currentDrawing = canvasController.canvas.drawing
        guard !currentDrawing.strokes.isEmpty,
              let png = AttemptImage.png(from: currentDrawing, canvasSize: canvasController.canvasSize) else { return }
        thread = ThreadRequest(cardID: card.id, attempt: png)
    }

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
                stepChevrons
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
                stepChevrons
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
                stepChevrons
                if portrait {
                    Button { sideBySide.toggle() } label: { Image(systemName: "rectangle.split.2x1") }.buttonStyle(.bordered)
                }
                Spacer()
                freeStudyButtons(card)
            } else if isPhase1Init {
                stepChevrons
                if portrait {
                    Button { sideBySide.toggle() } label: { Image(systemName: "rectangle.split.2x1") }.buttonStyle(.bordered)
                }
                Spacer()
                phase1Buttons(card)
            } else {
                stepChevrons
                if portrait {
                    Button { sideBySide.toggle() } label: { Image(systemName: "rectangle.split.2x1") }.buttonStyle(.bordered)
                }
                Spacer()
                phase2Buttons(card)
            }
        }
    }

    private var stepChevrons: some View {
        HStack(spacing: 6) {
            Button { stepCard(by: -1) } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.bordered)
                .disabled(index == 0)
                .accessibilityLabel("Previous card")
            Button { stepCard(by: 1) } label: { Image(systemName: "chevron.right") }
                .buttonStyle(.bordered)
                .disabled(index >= queue.count - 1)
                .accessibilityLabel("Next card")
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

    /// Phase 1 (Initialisation): `[Full-course only]` · `[Keep in Main Pool]` (§5.2).
    private func phase1Buttons(_ card: Card) -> some View {
        HStack(spacing: 10) {
            Button {
                Task { await classifyPhase1(card, tier: .fullCourseOnly) }
            } label: {
                Label("Full-course only", systemImage: "archivebox")
                    .font(.headline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .keyboardShortcut("1", modifiers: [])

            Button {
                Task { await classifyPhase1(card, tier: .mainPool) }
            } label: {
                Label("Keep in Main Pool", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.good)
            .keyboardShortcut("2", modifiers: [])
        }
    }

    /// Phase 2 (Main Pool & Spot-Repeats):
    /// `[Full-course only]` · `[Tomorrow (+1d)]` · `[Next week (+7d)]` + `[▾]` (`+3d`, `+14d`, `Custom days…`) · `[Good until next pass]` (§5.2).
    private func phase2Buttons(_ card: Card) -> some View {
        HStack(spacing: 8) {
            Button {
                Task { await retireFromPhase2(card) }
            } label: {
                VStack(spacing: 2) {
                    Text("Full-course only").font(.subheadline.weight(.semibold))
                    Text("Retire from pool").font(.caption2)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .buttonStyle(.bordered)
            .keyboardShortcut("0", modifiers: [])

            Button {
                Task { await scheduleSpotRepeat(card, days: 1) }
            } label: {
                VStack(spacing: 2) {
                    Text("Tomorrow").font(.headline)
                    Text("+1d").font(.caption)
                }
                .frame(minWidth: 82)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.again)
            .keyboardShortcut("1", modifiers: [])

            HStack(spacing: 2) {
                Button {
                    Task { await scheduleSpotRepeat(card, days: 7) }
                } label: {
                    VStack(spacing: 2) {
                        Text("Next week").font(.headline)
                        Text("+7d").font(.caption)
                    }
                    .frame(minWidth: 82)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.hard)
                .keyboardShortcut("2", modifiers: [])

                Menu {
                    Button { Task { await scheduleSpotRepeat(card, days: 3) } } label: {
                        Label("In 3 days (+3d)", systemImage: "calendar")
                    }
                    Button { Task { await scheduleSpotRepeat(card, days: 14) } } label: {
                        Label("In 2 weeks (+14d)", systemImage: "calendar")
                    }
                    Divider()
                    Button { customDaysCard = card } label: {
                        Label("Custom days…", systemImage: "number.circle")
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 28, height: 38)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.hard)
                .accessibilityLabel("More spot-repeat intervals")
            }

            Button {
                Task { await clearForPass(card) }
            } label: {
                VStack(spacing: 2) {
                    Text("Good").font(.headline)
                    Text("until next pass").font(.caption)
                }
                .frame(minWidth: 106)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.good)
            .keyboardShortcut("3", modifiers: [])
        }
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

    private func toggleStar(_ card: Card) async {
        isApplyingLocalAction = true
        defer { isApplyingLocalAction = false }
        var updated = card
        updated.starred.toggle()
        await store.save(updated)
        replace(updated)
    }

    private func togglePoolTier(_ card: Card) async {
        isApplyingLocalAction = true
        defer { isApplyingLocalAction = false }
        let prevTier = card.poolTier
        let prevSuspended = card.suspended
        let targetTier: CardPoolTier = card.isFullCourseOnly ? .mainPool : .fullCourseOnly
        await store.setPoolTier(targetTier, for: card)
        if let updated = store.card(id: card.id) {
            replace(updated)
        }
        if targetTier == .fullCourseOnly && !isFreeStudy {
            undoStack.append(.poolTierChanged(card: card, previousTier: prevTier, previousSuspended: prevSuspended, newTier: targetTier, index: index, wasInit: isPhase1Init))
            advance()
        } else {
            showSyncBanner(targetTier == .fullCourseOnly ? "Moved to Full-course only" : "Moved to Main Pool")
        }
    }

    private func quickSpotRepeatFromFreeStudy(_ card: Card, days: Int) async {
        isApplyingLocalAction = true
        defer { isApplyingLocalAction = false }
        await store.scheduleSpotRepeat(card, days: days, ms: 0, session: session, reflips: 0)
        showSyncBanner(days == 1 ? "Spot-repeat scheduled for Tomorrow (+1d)" : "Spot-repeat scheduled for +\(days)d")
    }

    private func classifyPhase1(_ card: Card, tier: CardPoolTier) async {
        isApplyingLocalAction = true
        defer { isApplyingLocalAction = false }
        let prevTier = card.poolTier
        let prevSuspended = card.suspended
        await store.setPoolTier(tier, for: card)
        if let updated = store.card(id: card.id) {
            replace(updated)
        }
        if tier == .mainPool {
            phase1KeptCount += 1
        } else {
            phase1RetiredCount += 1
        }
        undoStack.append(.poolTierChanged(card: card, previousTier: prevTier, previousSuspended: prevSuspended, newTier: tier, index: index, wasInit: true))

        if case .phase1Init(let courseID) = sessionKind {
            let nextIndex = index + 1
            if nextIndex < queue.count {
                await store.setInitResumeCard(queue[nextIndex].id, for: courseID)
            } else {
                // Finished initialising all queued cards in this course!
                let remaining = store.initialisationQueue(courseID: courseID)
                if remaining.isEmpty {
                    await store.updateCourseMasteryConfig(courseID) { config in
                        config.initialisedAt = config.initialisedAt ?? Date()
                        config.initResumeCardID = nil
                    }
                } else {
                    await store.setInitResumeCard(remaining.first?.id, for: courseID)
                }
            }
        }
        advance()
    }

    private func retireFromPhase2(_ card: Card) async {
        isApplyingLocalAction = true
        defer { isApplyingLocalAction = false }
        let prevTier = card.poolTier
        let prevSuspended = card.suspended
        await store.setPoolTier(.fullCourseOnly, for: card)
        if let updated = store.card(id: card.id) {
            replace(updated)
        }
        undoStack.append(.poolTierChanged(card: card, previousTier: prevTier, previousSuspended: prevSuspended, newTier: .fullCourseOnly, index: index, wasInit: false))
        advance()
    }

    private func scheduleSpotRepeat(_ card: Card, days: Int) async {
        isApplyingLocalAction = true
        defer { isApplyingLocalAction = false }
        let ms = max(1, Int(Date().timeIntervalSince(shownAt) * 1000))
        let beforePass = store.masteryConfig(for: card.courseID).currentPass
        let entry = await store.scheduleSpotRepeat(card, days: days, ms: ms, session: session, reflips: reflips.count)
        done.append(entry)
        spotRepeatCount += 1
        checkPassCompletion(for: card.courseID, beforePass: beforePass)
        undoStack.append(.masteryLogged(card: card, entry: entry, index: index, wasCleared: false))
        advance()
    }

    private func clearForPass(_ card: Card) async {
        isApplyingLocalAction = true
        defer { isApplyingLocalAction = false }
        let ms = max(1, Int(Date().timeIntervalSince(shownAt) * 1000))
        let beforePass = store.masteryConfig(for: card.courseID).currentPass
        let entry = await store.clearCardForPass(card, ms: ms, session: session, reflips: reflips.count)
        done.append(entry)
        clearedCount += 1
        checkPassCompletion(for: card.courseID, beforePass: beforePass)
        undoStack.append(.masteryLogged(card: card, entry: entry, index: index, wasCleared: true))
        advance()
    }

    private func checkPassCompletion(for courseID: UUID, beforePass: Int) {
        let afterSummary = store.courseMasterySummary(for: courseID)
        let afterPass = store.masteryConfig(for: courseID).currentPass
        if afterPass > beforePass {
            completedPassNumber = beforePass
        } else if afterSummary.isPassComplete {
            completedPassNumber = afterSummary.currentPass
        }
    }

    private func skipCurrent(_ card: Card) {
        if isFreeStudy {
            let prev = freeProgress.mark(for: card.id)
            freeProgress.set(.skipped, for: card.id)
            undoStack.append(.skipped(card: card, index: index, movedToEnd: false, previousFreeMark: prev))
            advance()
        } else {
            // Never record completion, never advance pass progress, and never bury out of the pass.
            saveSnapshot(for: card)
            let result = ExamMastery.skipCardForNow(queue: queue, at: index)
            skippedCount += 1
            undoStack.append(.skipped(card: card, index: index, movedToEnd: result.movedToEnd, previousFreeMark: nil))
            if result.movedToEnd {
                queue = result.queue
                if let nextCard = current {
                    restoreSnapshot(for: nextCard)
                }
                showSyncBanner("Moved to end of session (still in pass)")
            } else {
                advance()
            }
        }
    }

    private func markFreeStudy(_ card: Card, mark: FreeStudyProgress.Mark) {
        let prev = freeProgress.mark(for: card.id)
        freeProgress.set(mark, for: card.id)
        undoStack.append(.freeMarked(card: card, previousMark: prev, index: index))
        advance()
    }

    private func stepCard(by delta: Int) {
        let target = index + delta
        guard target >= 0 && target < queue.count else { return }
        if let card = current {
            saveSnapshot(for: card)
        }
        index = target
        if let nextCard = current {
            restoreSnapshot(for: nextCard)
            if case .phase1Init(let courseID) = sessionKind {
                Task {
                    isApplyingLocalAction = true
                    defer { isApplyingLocalAction = false }
                    await store.setInitResumeCard(nextCard.id, for: courseID)
                }
            }
        }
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

    private func advance() {
        if let card = current {
            snapshots.removeValue(forKey: card.id)
        }
        index += 1
        if let nextCard = current {
            restoreSnapshot(for: nextCard)
        } else {
            revealed = false
            revealedStages = 0
            resetScratchpad(newCard: true)
            shownAt = Date()
            section = nil
        }
    }

    private func undoLast() async {
        guard let last = undoStack.popLast() else { return }
        isApplyingLocalAction = true
        defer { isApplyingLocalAction = false }

        revealed = false
        revealedStages = 0
        resetScratchpad(newCard: true)
        shownAt = Date()
        section = nil

        switch last {
        case .masteryLogged(_, let entry, let idx, let wasCleared):
            await store.undo(entry)
            done.removeAll { $0.id == entry.id }
            if wasCleared {
                clearedCount = max(0, clearedCount - 1)
            } else {
                spotRepeatCount = max(0, spotRepeatCount - 1)
            }
            index = min(idx, max(0, queue.count - 1))

        case .poolTierChanged(let card, let prevTier, let prevSuspended, let newTier, let idx, let wasInit):
            var restored = store.card(id: card.id) ?? card
            restored.poolTier = prevTier
            restored.suspended = prevSuspended
            await store.save(restored)
            replace(restored)
            if wasInit {
                if newTier == .mainPool {
                    phase1KeptCount = max(0, phase1KeptCount - 1)
                } else {
                    phase1RetiredCount = max(0, phase1RetiredCount - 1)
                }
            }
            index = min(idx, max(0, queue.count - 1))

        case .skipped(let card, let idx, let movedToEnd, let previousFreeMark):
            if isFreeStudy {
                freeProgress.set(previousFreeMark, for: card.id)
            } else {
                skippedCount = max(0, skippedCount - 1)
                if movedToEnd, let lastIdx = queue.lastIndex(where: { $0.id == card.id }) {
                    let item = queue.remove(at: lastIdx)
                    let clamped = min(max(0, idx), queue.count)
                    queue.insert(item, at: clamped)
                }
            }
            index = min(idx, max(0, queue.count - 1))
            if let restoredCard = current {
                restoreSnapshot(for: restoredCard)
            }

        case .freeMarked(let card, let previousMark, let idx):
            freeProgress.set(previousMark, for: card.id)
            index = min(idx, max(0, queue.count - 1))
        }
    }

    private func restartFreeStudy(cards newCards: [Card], shuffled: Bool) {
        var next = newCards
        if shuffled && next.count > 1 { next.shuffle() }
        queue = next
        index = 0
        revealed = false
        revealedStages = 0
        snapshots = [:]
        freeProgress = FreeStudyProgress()
        undoStack = []
        resetScratchpad(newCard: true)
        shownAt = Date()
        section = nil
    }

    private func continuePass(for courseID: UUID) {
        let nextBatch = store.continuePassQueue(courseID: courseID, count: 10)
        guard !nextBatch.isEmpty else { return }
        sessionKind = .phase2Mastery
        queue = nextBatch
        index = 0
        revealed = false
        revealedStages = 0
        snapshots = [:]
        completedPassNumber = nil
        resetScratchpad(newCard: true)
        shownAt = Date()
        section = nil
    }

    private func startTodayPlanAfterInit(for courseID: UUID) {
        let todayQ = store.todayMasteryQueue(scope: .course(courseID))
        guard !todayQ.isEmpty else { return }
        sessionKind = .phase2Mastery
        queue = todayQ
        index = 0
        revealed = false
        revealedStages = 0
        snapshots = [:]
        undoStack = []
        resetScratchpad(newCard: true)
        shownAt = Date()
        section = nil
    }

    // MARK: End card

    @ViewBuilder
    private var summary: some View {
        switch sessionKind {
        case .freeStudy:
            freeStudySummary
        case .phase1Init(let courseID):
            phase1Summary(courseID: courseID)
        case .phase2Mastery:
            phase2Summary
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
            Label("Exam Mastery schedule unchanged", systemImage: "pause.circle")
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

    private func phase1Summary(courseID: UUID) -> some View {
        let courseName = library.manifest.course(courseID)?.name ?? "Course"
        let courseSummary = store.courseMasterySummary(for: courseID)
        return VStack(spacing: 18) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 64))
                .foregroundStyle(Theme.good)
            Text("Initialisation complete").font(.largeTitle.bold())
            Text("\(courseName): \(phase1KeptCount) kept in Main Pool · \(phase1RetiredCount) Full-course only")
                .font(.title3)
                .foregroundStyle(Theme.ink2)
            if courseSummary.isInitialised {
                Text("Main Pool: \(courseSummary.mainPoolCount) cards · Pace: \(courseSummary.dailyPassTarget)/day toward \(courseSummary.targetPasses)× passes")
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink2)
            }
            HStack(spacing: 12) {
                if !courseSummary.todayQueue.isEmpty {
                    Button {
                        startTodayPlanAfterInit(for: courseID)
                    } label: {
                        Label("Start Today's Plan (\(courseSummary.todayQueue.count))", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var continueCourseID: UUID? {
        switch request.scope {
        case .course(let id):
            let s = store.courseMasterySummary(for: id)
            return s.unseenInPass.isEmpty ? nil : id
        case .all:
            return store.allCoursesMasterySummaries().first(where: { $0.isInitialised && !$0.unseenInPass.isEmpty })?.courseID
        }
    }

    private var phase2Summary: some View {
        let seconds = done.reduce(0) { $0 + $1.ms } / 1000
        let continueID = continueCourseID
        let continueUnseenCount = continueID.map { store.courseMasterySummary(for: $0).unseenInPass.count } ?? 0
        let continueBatchSize = min(10, continueUnseenCount)
        return VStack(spacing: 18) {
            if let passNum = completedPassNumber {
                Image(systemName: "trophy.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(Theme.hard)
                Text("Pass \(passNum) Complete!").font(.largeTitle.bold())
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(Theme.good)
                Text(done.isEmpty && skippedCount == 0 ? "All done for today" : "Session complete")
                    .font(.largeTitle.bold())
            }

            if !done.isEmpty {
                Text("\(clearedCount) cleared · \(spotRepeatCount) spot-repeat\(spotRepeatCount == 1 ? "" : "s") · \(seconds / 60) min \(seconds % 60) s")
                    .font(.title3)
                    .foregroundStyle(Theme.ink2)
            }
            if skippedCount > 0 {
                Text("\(skippedCount) card\(skippedCount == 1 ? "" : "s") skipped for now (kept in pass)")
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink2)
            }

            HStack(spacing: 12) {
                if let continueID, continueBatchSize > 0 {
                    Button {
                        continuePass(for: continueID)
                    } label: {
                        Label("Continue Pass (+\(continueBatchSize) in order)", systemImage: "forward.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
