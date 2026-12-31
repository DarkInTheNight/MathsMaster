import SwiftUI
import PDFKit
import UniformTypeIdentifiers

// WORKSTREAM B owns everything in Features/Editor.
//
// Contract with the rest of the app:
// - Entry point: `DocumentEditorView(document: DocumentSummary)`, pushed full screen by `AppRoute.document`.
// - Page list via `LibraryStore.loadManifest(for:)` / `saveManifest(_:for:)`; ink is one PKDrawing per
//   page at `document.pagesURL/<pageID>.drawing`, read and written through `library.fileStore`.
// - The original PDFs are never modified.
//
// Pieces: EditorModel (state, autosave, page edits) · InkCanvasController (the one PKCanvasView over
// a tiled page stack) · PageRenderer (templates, PDF pages) · PDFExporter (export, print) ·
// EditorPanels (reference pane, question bar) · PagesSheet · ExportSheet.

struct DocumentEditorView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(TriposBankStore.self) private var triposBank
    let document: DocumentSummary
    var initialQuestion: Int? = nil
    var triposContext: TriposEditorContext? = nil
    var initialPageID: UUID? = nil
    var initialPageIndex: Int? = nil
    @State private var activeDocument: DocumentSummary?
    @State private var model: EditorModel?

    var body: some View {
        Group {
            if let model {
                EditorScreen(model: model, onSwitchDocument: switchToSibling)
                    .id(model.document.id)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.background)
        .navigationTitle((activeDocument ?? document).title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard model == nil else { return }
            activeDocument = document
            let m = EditorModel(
                document: document,
                library: library,
                initialQuestion: initialQuestion,
                initialPageID: initialPageID,
                initialPageIndex: initialPageIndex,
                triposContext: triposContext,
                triposBank: triposBank
            )
            model = m
            await m.load()
        }
    }

    private func switchToSibling(_ target: DocumentSummary, preservedQuestion: Int?) {
        Task {
            if let current = model {
                await current.flush(rememberPosition: true)
                current.cancelBackgroundTasks()
            }
            activeDocument = target
            let next = EditorModel(
                document: target,
                library: library,
                initialQuestion: preservedQuestion,
                triposContext: nil,
                triposBank: triposBank
            )
            model = next
            await next.load()
        }
    }
}

private struct EditorScreen: View {
    @Bindable var model: EditorModel
    var onSwitchDocument: (DocumentSummary, Int?) -> Void = { _, _ in }
    @Environment(CardStore.self) private var cardStore
    @Environment(LibraryStore.self) private var library
    @Environment(\.openRoute) private var openRoute
    @Environment(\.scenePhase) private var scenePhase
    /// v0.25: the lectures of the Main Notes, when this document is it (drives the lecture bar).
    @State private var lectureSections: [LectureSection] = []
    @State private var showingPages = false
    @State private var showingExport = false
    @State private var exportHandIn = false
    @State private var showingQuestionEditor = false
    @State private var showingPastPaperMeta = false
    @State private var showingOutline = false
    @State private var showingCoverage = false
    @State private var theoryTarget: SheetTheoryTarget?
    @State private var confirmFinishMock = false
    @State private var confirmCopyAnswers = false
    @State private var pendingDelete: DeleteRequest?
    @State private var referenceFraction: CGFloat = 0.4
    @State private var referenceDragStart: CGFloat?
    @State private var topDragStart: Double?
    @State private var sideDragStart: Double?
    @State private var aiSideDragStart: Double?
    @State private var aiBottomDragStart: Double?
    @State private var showingSupoUploader = false
    @State private var supoUploadRole: SupoDocumentRole = .markedWork
    @State private var supoUploadReplaceTarget: DocumentSummary?

    var body: some View {
        content
            .toolbar { toolbar }
            .task(id: model.document.id) { await loadLectureBar() }
            .fileImporter(isPresented: $showingSupoUploader, allowedContentTypes: [.pdf], allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first {
                    handleSupoUpload(url)
                }
            }
            .sheet(isPresented: $showingPages, onDismiss: { model.canvasController.activateToolPicker() }) {
                PagesSheet(model: model)
            }
            .sheet(isPresented: $showingExport, onDismiss: { model.canvasController.activateToolPicker() }) {
                ExportSheet(model: model, handIn: exportHandIn)
            }
            .sheet(isPresented: $showingQuestionEditor, onDismiss: { model.canvasController.activateToolPicker() }) {
                QuestionEditorSheet(model: model)
            }
            .sheet(item: $theoryTarget, onDismiss: { model.canvasController.activateToolPicker() }) { target in
                SheetTheorySheet(model: model, target: target)
            }
            .sheet(isPresented: $showingPastPaperMeta, onDismiss: { model.canvasController.activateToolPicker() }) {
                PastPaperMetaSheet(model: model)
            }
            .confirmationDialog("Finish 3-hour Full Mock?", isPresented: $confirmFinishMock, titleVisibility: .visible) {
                Button("Finish Mock & Unlock Paper") {
                    model.finishFullMock(unlockPaper: true)
                }
                Button("Finish Mock (Keep Locked)") {
                    model.finishFullMock(unlockPaper: false)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Unlocking reveals this paper's questions in your Course Question Bank and surfaces any skipped questions in the Unattempted strip.")
            }
            .confirmationDialog("Copy your per-question answers into the Print pages?", isPresented: $confirmCopyAnswers, titleVisibility: .visible) {
                Button("Copy them across") { model.copyAnswersToPrint() }
            } message: {
                Text("They're added to the Print pages in question order, without unused pages. The per-question pages stay as they are.")
            }
            .deleteConfirmation($pendingDelete)
            .onChange(of: model.isQuestionAIAllowed) { _, allowed in
                if !allowed {
                    model.showQuestionAI = false
                    theoryTarget = nil
                    model.canvasController.yieldsFirstResponderToTextEntry = false
                }
            }
            .onChange(of: model.needsFormatChoice, initial: true) { _, needs in
                model.canvasController.toolPickerEnabled = !needs
                if needs { model.canvasController.hideToolPicker() } else { model.canvasController.activateToolPicker() }
            }
            .onChange(of: showingOutline) { _, open in
                if !open && !model.needsFormatChoice { model.canvasController.activateToolPicker() }
            }
            .onChange(of: showingCoverage) { _, open in
                if !open && !model.needsFormatChoice { model.canvasController.activateToolPicker() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    model.pauseExamTimer(persist: false)
                    model.pauseMockTimer(persist: false)
                    flushInBackground()
                }
            }
            .onDisappear {
                model.pauseExamTimer(persist: false)
                model.pauseMockTimer(persist: false)
                model.cancelBackgroundTasks()
                model.canvasController.hideToolPicker()
                flushInBackground(rememberPosition: true)
            }
            .persistentSystemOverlays(.hidden)
            .defersSystemGestures(on: .all)
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView("Opening…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView("Couldn't open", systemImage: "exclamationmark.triangle", description: Text(message))
        case .ready:
            VStack(spacing: 0) {
                if !lectureSections.isEmpty {
                    EditorLectureBar(model: model, sections: lectureSections)
                    Divider()
                }
                if showsQuestionPanel {
                    QuestionStrip(
                        model: model,
                        onEdit: { showingQuestionEditor = true },
                        onTheory: { theoryTarget = $0 },
                        onOpenAI: { tab in
                            withAnimation(.snappy(duration: 0.22)) {
                                model.toggleQuestionAI(tab: tab)
                            }
                        }
                    )
                    Divider()
                }
                GeometryReader { geo in
                    let showAI = model.showQuestionAI && model.isQuestionAIAllowed && (model.sheetFormat != nil || model.isMarkedWorkSheet) && model.currentQuestion != nil
                    let layout = QuestionAILayout.solve(
                        QuestionAILayout.Input(
                            totalWidth: Double(geo.size.width),
                            totalHeight: Double(geo.size.height),
                            showQuestionImage: showsQuestionImage,
                            prefersSideQuestion: model.panelPosition == .side,
                            questionSideFraction: model.panelSideFraction,
                            showReference: model.showReference && model.referencePDF != nil,
                            referenceFraction: Double(referenceFraction),
                            showAI: showAI,
                            aiSideFraction: model.aiPaneFraction,
                            aiBottomFraction: model.aiPaneBottomFraction
                        )
                    )
                    VStack(spacing: 0) {
                        if showsQuestionImage, !layout.showsQuestionOnSide, let q = model.currentQuestion {
                            QuestionImageArea(model: model, number: q, availableWidth: geo.size.width,
                                              maxHeight: geo.size.height * model.panelTopFraction) { showingQuestionEditor = true }
                            topGrabber(totalHeight: geo.size.height)
                        }
                        if showAI && layout.dockMode == .bottom {
                            VStack(spacing: 0) {
                                HStack(spacing: 0) {
                                    if model.showReference, let pdf = model.referencePDF {
                                        ReferencePane(model: model, pdf: pdf)
                                            .frame(width: CGFloat(layout.referenceWidth))
                                        divider(totalWidth: geo.size.width)
                                    }
                                    InkCanvasView(controller: model.canvasController)
                                }
                                horizontalAISplitDivider(totalHeight: geo.size.height)
                                QuestionAIPane(model: model, onWholeSheetTheory: { theoryTarget = .wholeSheet })
                                    .frame(height: CGFloat(layout.aiHeight))
                            }
                        } else {
                            HStack(spacing: 0) {
                                if showsQuestionImage, layout.showsQuestionOnSide, let q = model.currentQuestion {
                                    QuestionImageArea(model: model, number: q, availableWidth: CGFloat(layout.questionSideWidth),
                                                      maxHeight: geo.size.height, fillsHeight: true) { showingQuestionEditor = true }
                                        .frame(width: CGFloat(layout.questionSideWidth))
                                    sideGrabber(totalWidth: geo.size.width)
                                }
                                if model.showReference, let pdf = model.referencePDF {
                                    ReferencePane(model: model, pdf: pdf)
                                        .frame(width: CGFloat(layout.referenceWidth))
                                    divider(totalWidth: geo.size.width)
                                }
                                InkCanvasView(controller: model.canvasController)
                                if showAI {
                                    aiSplitDivider(totalWidth: geo.size.width)
                                    QuestionAIPane(model: model, onWholeSheetTheory: { theoryTarget = .wholeSheet })
                                        .frame(width: CGFloat(layout.aiWidth))
                                }
                            }
                        }
                    }
                }
            }
            .ignoresSafeArea(.container, edges: .bottom)
            .overlay {
                if model.needsFormatChoice { AnswerFormatChooser(model: model) }
            }
        }
    }

    /// Lecture bar: only for the course's Main Notes (lecture-notes PDF or notebook) with a lecture index.
    private func loadLectureBar() async {
        let doc = model.document
        guard doc.kind == .lectureNotes || doc.kind == .notebook, let course = library.manifest.course(doc.courseID) else { return }
        let index = await library.loadLectureIndex(course)
        guard !index.sections.isEmpty, library.mainNotes(in: course, index: index)?.id == doc.id else { lectureSections = []; return }
        lectureSections = LectureLogic.normalised(index.sections, totalPages: max(1, model.manifest.pages.count))
    }

    private var showsQuestionPanel: Bool { (model.isExampleSheet && model.sheetFormat != nil) || model.isMarkedWorkSheet }
    private var showsQuestionImage: Bool {
        if model.isMarkedWorkSheet {
            return model.showPrintedQuestionPeek && model.hasParentSheet && model.currentQuestion != nil
        }
        return showsQuestionPanel && !model.panelCollapsed && model.currentQuestion != nil
    }

    /// Drag the bar under the question image to change how much of the screen it may take.
    private func topGrabber(totalHeight: CGFloat) -> some View {
        Rectangle()
            .fill(Theme.line)
            .frame(height: 6)
            .overlay(Capsule().fill(Theme.ink2.opacity(0.5)).frame(width: 36, height: 3))
            .contentShape(Rectangle().inset(by: -10))
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in
                        guard totalHeight > 0 else { return }
                        if topDragStart == nil { topDragStart = model.panelTopFraction }
                        let fraction = (topDragStart ?? model.panelTopFraction) + Double(value.translation.height / totalHeight)
                        model.panelTopFraction = min(0.6, max(0.12, fraction))
                    }
                    .onEnded { _ in topDragStart = nil }
            )
    }

    private func sideGrabber(totalWidth: CGFloat) -> some View {
        Rectangle()
            .fill(Theme.line)
            .frame(width: 6)
            .overlay(Capsule().fill(Theme.ink2.opacity(0.5)).frame(width: 3, height: 36))
            .contentShape(Rectangle().inset(by: -8))
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in
                        guard totalWidth > 0 else { return }
                        if sideDragStart == nil { sideDragStart = model.panelSideFraction }
                        let fraction = (sideDragStart ?? model.panelSideFraction) + Double(value.translation.width / totalWidth)
                        model.panelSideFraction = min(0.6, max(0.2, fraction))
                    }
                    .onEnded { _ in sideDragStart = nil }
            )
    }

    private func divider(totalWidth: CGFloat) -> some View {
        Rectangle()
            .fill(Theme.line)
            .frame(width: 6)
            .overlay(Capsule().fill(Theme.ink2.opacity(0.5)).frame(width: 3, height: 36))
            .contentShape(Rectangle().inset(by: -8))
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in
                        guard totalWidth > 0 else { return }
                        if referenceDragStart == nil { referenceDragStart = referenceFraction }
                        let fraction = (referenceDragStart ?? referenceFraction) + value.translation.width / totalWidth
                        referenceFraction = min(0.6, max(0.25, fraction))
                    }
                    .onEnded { _ in referenceDragStart = nil }
            )
    }

    /// 24 pt draggable split handle between `InkCanvasView` and `QuestionAIPane` (double-tap resets to 0.38, chevron tucks/restores).
    private func aiSplitDivider(totalWidth: CGFloat) -> some View {
        let isTucked = model.aiPaneFraction <= QuestionAILayout.tuckedSideFraction + 0.015
        return VStack(spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    model.aiPaneFraction = isTucked
                        ? QuestionAILayout.defaultSideFraction
                        : QuestionAILayout.tuckedSideFraction
                }
            } label: {
                Image(systemName: isTucked ? "chevron.left" : "chevron.right")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Theme.ink2)
                    .frame(width: 24, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isTucked ? "Expand Question AI pane" : "Tuck Question AI pane")

            Spacer()
            Capsule()
                .fill(Theme.ink2.opacity(0.45))
                .frame(width: 4, height: 42)
            Spacer()
        }
        .frame(width: CGFloat(QuestionAILayout.aiDividerWidth))
        .background(Theme.surface)
        .overlay(alignment: .leading) { Divider() }
        .overlay(alignment: .trailing) { Divider() }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            withAnimation(.snappy(duration: 0.2)) {
                model.aiPaneFraction = QuestionAILayout.defaultSideFraction
            }
        }
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { value in
                    guard totalWidth > 0 else { return }
                    if aiSideDragStart == nil { aiSideDragStart = model.aiPaneFraction }
                    let delta = -Double(value.translation.width / totalWidth)
                    model.aiPaneFraction = QuestionAILayout.clampSideFraction((aiSideDragStart ?? model.aiPaneFraction) + delta)
                }
                .onEnded { _ in aiSideDragStart = nil }
        )
    }

    private func horizontalAISplitDivider(totalHeight: CGFloat) -> some View {
        Rectangle()
            .fill(Theme.surface)
            .frame(height: 18)
            .overlay(Capsule().fill(Theme.ink2.opacity(0.45)).frame(width: 42, height: 4))
            .overlay(alignment: .top) { Divider() }
            .overlay(alignment: .bottom) { Divider() }
            .contentShape(Rectangle().inset(by: -6))
            .onTapGesture(count: 2) {
                withAnimation(.snappy(duration: 0.2)) {
                    model.aiPaneBottomFraction = QuestionAILayout.defaultBottomFraction
                }
            }
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in
                        guard totalHeight > 0 else { return }
                        if aiBottomDragStart == nil { aiBottomDragStart = model.aiPaneBottomFraction }
                        let delta = -Double(value.translation.height / totalHeight)
                        model.aiPaneBottomFraction = QuestionAILayout.clampBottomFraction((aiBottomDragStart ?? model.aiPaneBottomFraction) + delta)
                    }
                    .onEnded { _ in aiBottomDragStart = nil }
            )
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            VStack(spacing: 0) {
                Text(model.manifest.title).font(.headline).lineLimit(1)
                Text(pageLine).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button { model.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .disabled(!model.canUndo)
                .keyboardShortcut("z", modifiers: .command)
            Button { model.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                .disabled(!model.canRedo)
                .keyboardShortcut("z", modifiers: [.command, .shift])
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if model.document.kind == .lectureNotes && model.phase == .ready {
                coveragePill
            }
            if model.supportsPDFOutline && model.phase == .ready {
                Button {
                    showingOutline = true
                } label: {
                    Label("Outline", systemImage: "list.bullet.indent")
                }
                .popover(isPresented: $showingOutline) {
                    PDFOutlinePopover(model: model) { pdfPage in
                        showingOutline = false
                        model.jumpToPDFPage(pdfPage)
                    }
                }
            }
            if model.isFullMockMode {
                fullMockTimerPill
            } else if model.isPastPaper && model.sheetFormat != nil && model.currentQuestion != nil {
                examTimerPill
            }
            if model.isQuestionAIAllowed && (model.sheetFormat != nil || model.isMarkedWorkSheet) && model.currentQuestion != nil {
                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        model.toggleQuestionAI(tab: .chat)
                    }
                } label: {
                    Label("Antigravity", systemImage: model.showQuestionAI ? "sparkles.rectangle.stack.fill" : "sparkles")
                }
            }
            if model.isExampleSheet { sheetMenu }
            if let family = model.supoFamily, model.phase == .ready {
                supoHubSwitcherMenu(family: family)
            }
            referenceMenu
            Button { showingPages = true } label: { Label("Pages", systemImage: "square.grid.2x2") }
            shareMenu
            moreMenu
        }
    }

    private var pageLine: String {
        var line = "p. \(model.currentPageIndex + 1) / \(model.pageCount)"
        if model.isExampleSheet, model.sheetFormat == .perQuestion, let q = model.currentQuestion { line = "Q\(q) · " + line }
        if model.isMarkedWorkSheet, let q = model.currentQuestion { line = "Q\(q) · " + line }
        if model.isExampleSheet, let format = model.sheetFormat, format == .print { line = "Print · " + line }
        if model.isPastPaper, let badge = model.pastPaperMeta.badgeText { line = badge + " · " + line }
        return line
    }

    /// 3-hour Full Mock countdown/elapsed timer pill with Finish Mock action.
    private var fullMockTimerPill: some View {
        let overtime = model.mockOvertimeSeconds > 0
        let displayText: String = {
            if model.mockTimerShowsCountdown {
                return overtime
                    ? "+\(PastPaperMeta.formatTimer(model.mockOvertimeSeconds))"
                    : PastPaperMeta.formatTimer(model.mockRemainingSeconds)
            } else {
                return PastPaperMeta.formatTimer(model.mockElapsedSeconds)
            }
        }()
        let pillTint: Color = {
            if overtime { return Theme.again }
            if model.mockTimerShowsCountdown && model.mockRemainingSeconds <= 15 * 60 { return Theme.hard }
            return model.mockTimerRunning ? Theme.accent : Theme.surface2
        }()

        return HStack(spacing: 6) {
            Button {
                model.toggleMockTimer()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: model.mockTimerRunning ? "pause.fill" : "play.fill")
                        .font(.caption.weight(.semibold))
                    Text("Mock \(displayText)")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .foregroundStyle((model.mockTimerRunning || overtime) ? Color.white : Theme.ink)
                .background(pillTint, in: Capsule())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button(model.mockTimerRunning ? "Pause 3h mock" : "Start 3h mock",
                       systemImage: model.mockTimerRunning ? "pause" : "play") {
                    model.toggleMockTimer()
                }
                Button(model.mockTimerShowsCountdown ? "Show elapsed time" : "Show 3h countdown",
                       systemImage: "arrow.triangle.2.circlepath") {
                    model.mockTimerShowsCountdown.toggle()
                }
                Button("Reset mock timer", systemImage: "arrow.counterclockwise", role: .destructive) {
                    model.resetMockTimer()
                }
            }

            if !model.mockCompleted {
                Button("Finish Mock") {
                    confirmFinishMock = true
                }
                .font(.caption.weight(.bold))
                .buttonStyle(.bordered)
                .tint(Theme.good)
                .controlSize(.small)
            } else {
                Label("Done", systemImage: "checkmark.seal.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.good)
            }
        }
    }

    /// Lecture Card-Coverage Gutter pill (#3): compact `Cards on this PDF: N` pill opening
    /// a lightweight popover showing per-page card counts and FSRS health.
    private var coveragePill: some View {
        let entries = DocumentCoverage.compute(
            pages: model.manifest.pages,
            documentID: model.document.id,
            cards: cardStore.cards,
            states: cardStore.states,
            fsrs: cardStore.fsrs(forCourse: model.document.courseID)
        )
        let summary = DocumentCoverage.summarize(entries)
        let dotTint = DocumentCoveragePopover.healthTint(summary.overallHealth)

        return Button {
            showingCoverage = true
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotTint)
                    .frame(width: 8, height: 8)
                Text("Cards on this PDF: \(summary.totalCards)")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.ink)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Theme.surface2, in: Capsule())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingCoverage) {
            DocumentCoveragePopover(
                model: model,
                entries: entries,
                summary: summary,
                onJumpToPage: { pageIndex in
                    showingCoverage = false
                    model.goToPage(pageIndex)
                },
                onStudyCards: { pageCards, pageNumber in
                    showingCoverage = false
                    openRoute(.study(.customCards(
                        pageCards.map(\.id),
                        scope: .course(model.document.courseID),
                        title: "\(model.manifest.title) · p. \(pageNumber)"
                    )))
                }
            )
        }
    }

    /// Past paper exam timer pill: tap to start/pause; reset button appears when paused with elapsed time.
    private var examTimerPill: some View {
        HStack(spacing: 4) {
            Button {
                model.toggleExamTimer()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: model.examTimerRunning ? "pause.fill" : (model.activeQuestionElapsedSeconds > 0 ? "play.fill" : "timer"))
                        .font(.caption.weight(.semibold))
                    Text(PastPaperMeta.formatTimer(model.activeQuestionElapsedSeconds))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .foregroundStyle(model.examTimerRunning ? Color.white : Theme.ink)
                .background(model.examTimerRunning ? Theme.accent : Theme.surface2, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.examTimerRunning ? "Pause exam timer" : "Start exam timer")
            .contextMenu {
                Button(model.examTimerRunning ? "Pause timer" : "Start timer", systemImage: model.examTimerRunning ? "pause" : "play") {
                    model.toggleExamTimer()
                }
                if model.activeQuestionElapsedSeconds > 0 {
                    Button("Reset timer for Q\(model.currentQuestion ?? 1)", systemImage: "arrow.counterclockwise", role: .destructive) {
                        model.resetExamTimer()
                    }
                }
                Divider()
                Button("Edit paper details…", systemImage: "tag") {
                    showingPastPaperMeta = true
                }
            }

            if !model.examTimerRunning && model.activeQuestionElapsedSeconds > 0 {
                Button {
                    model.resetExamTimer()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.ink2)
                        .frame(width: 26, height: 26)
                        .background(Theme.surface2, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset timer")
            }
        }
    }

    /// Example sheets and past papers: answer format, theory cards, question cropping, and paper details.
    private var sheetMenu: some View {
        let noun = model.isPastPaper ? "paper" : "sheet"
        return Menu {
            Section("Answer format") {
                ForEach(AnswerFormat.allCases, id: \.self) { format in
                    Button {
                        model.setFormat(format)
                    } label: {
                        if model.sheetFormat == format {
                            Label(format.displayName, systemImage: "checkmark")
                        } else {
                            Text(format.displayName)
                        }
                    }
                }
            }
            if model.sheetFormat == .print, model.canCopyAnswersToPrint {
                Button("Copy my per-question answers into these pages…", systemImage: "doc.on.doc") { confirmCopyAnswers = true }
            }
            if model.isQuestionAIAllowed {
                Divider()
                Section("Theory flashcards") {
                    Button("For this question", systemImage: "sparkles") {
                        model.openQuestionAI(tab: .theory)
                    }
                    .disabled(model.currentQuestion == nil)
                    Button("For whole \(noun)", systemImage: "rectangle.stack") {
                        theoryTarget = .wholeSheet
                    }
                }
            }
            if model.isPastPaper {
                Divider()
                Section("Exam practice") {
                    Button(model.examTimerRunning ? "Pause timer" : "Start timer", systemImage: model.examTimerRunning ? "pause.circle" : "timer") {
                        model.toggleExamTimer()
                    }
                    .disabled(model.currentQuestion == nil)
                    if model.activeQuestionElapsedSeconds > 0 {
                        Button("Reset question timer", systemImage: "arrow.counterclockwise") {
                            model.resetExamTimer()
                        }
                    }
                    Button("Edit paper details…", systemImage: "tag") {
                        showingPastPaperMeta = true
                    }
                }
            }
            Divider()
            Button("Select or edit questions…", systemImage: "scissors") { showingQuestionEditor = true }
        } label: {
            Label(model.isPastPaper ? "Paper" : "Sheet", systemImage: model.isPastPaper ? "graduationcap" : "list.number")
        }
    }

    private func supoHubSwitcherMenu(family: EditorModel.SupoFamilyInfo) -> some View {
        let otherSiblings = family.members.filter { $0.document.id != model.document.id }
        return Menu {
            Section(family.groupTitle) {
                ForEach(family.members) { member in
                    if member.document.id == model.document.id {
                        Label(member.shortLabel, systemImage: "checkmark")
                    } else {
                        Button {
                            let isQuestionJump = (model.isExampleSheet && member.document.supoMeta?.role == .markedWork)
                                || (model.isMarkedWorkSheet && member.document.kind == .exampleSheet)
                            let preservedQ = isQuestionJump ? model.currentQuestion : nil
                            onSwitchDocument(member.document, preservedQ)
                        } label: {
                            Label(member.shortLabel, systemImage: member.icon)
                        }
                    }
                }
            }
            if !otherSiblings.isEmpty {
                Section("Open beside canvas") {
                    ForEach(otherSiblings) { member in
                        Button {
                            Task { await model.openReference(member.document) }
                        } label: {
                            Label(member.shortLabel, systemImage: "rectangle.split.2x1")
                        }
                    }
                }
            }
            Divider()
            Button {
                supoUploadRole = .markedWork
                supoUploadReplaceTarget = family.existingMarkedWork
                showingSupoUploader = true
            } label: {
                Label(family.existingMarkedWork == nil ? "Upload Marked PDF…" : "Replace Marked PDF…", systemImage: "checkmark.seal")
            }
            Button {
                supoUploadRole = .supoNotes
                supoUploadReplaceTarget = nil
                showingSupoUploader = true
            } label: {
                Label("Upload Supo Notes…", systemImage: "note.text")
            }
            Button {
                supoUploadRole = .sheetAttachment
                supoUploadReplaceTarget = nil
                showingSupoUploader = true
            } label: {
                Label("Attach Sheet PDF…", systemImage: "paperclip")
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: family.currentIcon)
                    .font(.caption.weight(.semibold))
                Text(family.currentBadge)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .foregroundStyle(Theme.ink)
            .background(Theme.surface2, in: Capsule())
        }
        .accessibilityLabel("Supo Hub switcher: \(family.currentBadge)")
    }

    private func handleSupoUpload(_ url: URL) {
        guard let course = model.course, let family = model.supoFamily else { return }
        let role = supoUploadRole
        let replaceTarget = supoUploadReplaceTarget
        supoUploadReplaceTarget = nil
        Task {
            if let replaceTarget, role == .markedWork {
                if let updated = await library.replaceSupoDocumentPDF(replaceTarget, with: url, updatingStage: .markedAndCorrected) {
                    let preservedQ = model.hasQuestionNavigation ? model.currentQuestion : nil
                    onSwitchDocument(updated, preservedQ)
                }
            } else {
                let meta = SupoDocumentMeta(
                    role: role,
                    parentSheetID: family.blueprint.primarySheetID,
                    supoKey: family.blueprint.supoKey ?? SupoGrouping.slugifySupoKey(from: family.groupTitle),
                    supoTitle: family.groupTitle,
                    sheetNumber: family.blueprint.sheetNumber,
                    markedStage: role == .markedWork ? .markedAndCorrected : nil
                )
                if let imported = await library.importSupoDocument(from: url, into: course, meta: meta) {
                    let preservedQ = (role == .markedWork && model.hasQuestionNavigation) ? model.currentQuestion : nil
                    onSwitchDocument(imported, preservedQ)
                }
            }
        }
    }

    private var referenceMenu: some View {
        Menu {
            if model.showReference {
                Button("Hide reference pane", systemImage: "sidebar.left") { model.showReference = false }
            }
            ForEach(model.referenceCandidates) { candidate in
                Button(candidate.id == model.document.id ? "Questions" : candidate.title) {
                    Task { await model.openReference(candidate) }
                }
            }
        } label: {
            Label("Reference pane", systemImage: model.showReference ? "rectangle.lefthalf.inset.filled" : "rectangle.split.2x1")
        } primaryAction: {
            if model.showReference || model.referencePDF != nil {
                model.showReference.toggle()
            } else if let first = model.referenceCandidates.first {
                Task { await model.openReference(first) }
            }
        }
    }

    private var shareMenu: some View {
        Menu {
            Button("Export PDF…", systemImage: "square.and.arrow.up") {
                exportHandIn = false
                showingExport = true
            }
            Button("Print…", systemImage: "printer") {
                var options = ExportOptions()
                if model.isExampleSheet {
                    options.templateLines = false
                    options.footer = false
                    options.handIn = model.sheetFormat == .perQuestion
                } else {
                    options.templateLines = model.document.kind != .notebook
                }
                model.printPDF(options: options)
            }
        } label: {
            Label("Share or print", systemImage: "square.and.arrow.up")
        }
    }

    private var moreMenu: some View {
        Menu {
            Toggle(isOn: $model.drawWithFinger) {
                Label("Draw with finger", systemImage: "hand.point.up.left")
            }
            Button("Insert page after this one", systemImage: "doc.badge.plus") {
                model.insertPage(at: model.currentPageIndex + 1)
            }
            Menu("Add pages at the end", systemImage: "plus.rectangle.on.rectangle") {
                ForEach([1, 5, 10, 20], id: \.self) { count in
                    Button(count == 1 ? "1 page" : "\(count) pages") { model.addPagesAtEnd(count: count) }
                }
            }
            if model.pageCount > 1 {
                Button("Delete this page", systemImage: "trash", role: .destructive) {
                    let index = model.currentPageIndex
                    guard model.manifest.pages.indices.contains(index) else { return }
                    let pageID = model.manifest.pages[index].id
                    pendingDelete = DeleteRequest(name: "Page \(index + 1)", message: DeleteCopy.page) {
                        guard model.pageCount > 1,
                              let current = model.manifest.pages.firstIndex(where: { $0.id == pageID }) else { return }
                        model.deletePages(at: IndexSet(integer: current))
                    }
                }
            }
            TemplateMenu(title: "Paper for all pages", current: model.currentTemplate) { template in
                model.setTemplate(template, forPageAt: nil)
            }
            if model.isMarkedWorkSheet {
                Divider()
                Button("Insert correction page", systemImage: "doc.badge.plus") {
                    model.insertCorrectionPage()
                }
                Button("Select or edit questions…", systemImage: "scissors") {
                    showingQuestionEditor = true
                }
            }
            if model.isExampleSheet {
                Divider()
                prepareSolutionsMenuButton
            }
        } label: {
            Label("More", systemImage: "ellipsis.circle")
        }
    }

    @ViewBuilder
    private var prepareSolutionsMenuButton: some View {
        switch model.solutionsStatus {
        case .preparing:
            Button {
            } label: {
                Label("Preparing solutions in background…", systemImage: "hourglass")
            }
            .disabled(true)
        case .ready(let count):
            Button {
                model.prepareSolutionsInBackground(force: true)
            } label: {
                Label("Solutions ready (\(count) Q) · Refresh", systemImage: "bolt.badge.checkmark")
            }
        case .failed(let reason):
            Button {
                model.prepareSolutionsInBackground(force: false)
            } label: {
                Label("Prepare solutions (retry)", systemImage: "exclamationmark.arrow.circlepath")
            }
            Text(reason)
        case .unknown, .missing:
            Button {
                model.prepareSolutionsInBackground(force: false)
            } label: {
                Label("Prepare solutions in background", systemImage: "bolt.circle")
            }
        }
    }

    /// Saves with a background-task grace period, so closing the app mid-stroke loses nothing.
    private func flushInBackground(rememberPosition: Bool = false) {
        let task = InkSaveBackgroundTask(name: "Save ink")
        Task {
            await model.flush(rememberPosition: rememberPosition)
            task.end()
        }
    }
}

/// `beginBackgroundTask` wrapper: about 30 s to finish saving after the app goes to the background.
@MainActor
final class InkSaveBackgroundTask {
    private var id: UIBackgroundTaskIdentifier = .invalid

    init(name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// Wraps the canvas controller once; SwiftUI updates never touch the canvas (design plan §3.10).
/// By-lecture navigation inside the viewer: the lecture you're in, Previous / Next lecture, and a menu of every lecture.
private struct EditorLectureBar: View {
    var model: EditorModel
    let sections: [LectureSection]

    private var ordered: [LectureSection] { LectureLogic.sorted(sections) }
    private var page: Int { model.currentPageIndex + 1 }
    private var current: LectureSection? { LectureLogic.lecture(forPage: page, in: sections) }

    var body: some View {
        HStack(spacing: 10) {
            Button { go(-1) } label: { Image(systemName: "chevron.left") }
                .disabled(target(-1) == nil)
            Menu {
                ForEach(ordered) { section in
                    Button { model.goToPage(section.startPage - 1) } label: {
                        Label("\(section.title) · \(section.pageRangeLabel)", systemImage: section.id == current?.id ? "checkmark" : "doc.text")
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(current.map { "\($0.title)" } ?? "Lectures").font(.subheadline.weight(.semibold))
                    if let current { Text("p. \(page - current.startPage + 1) of \(current.pageCount)").font(.caption).foregroundStyle(Theme.ink2) }
                    Image(systemName: "chevron.down").font(.caption2)
                }
            }
            Button { go(1) } label: { Image(systemName: "chevron.right") }
                .disabled(target(1) == nil)
            Spacer()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(Theme.surface)
    }

    /// The lecture to jump to: the neighbour of the current one (or the first one after / last one before the current page).
    private func target(_ step: Int) -> LectureSection? {
        if let current { return LectureLogic.neighbour(of: current, in: sections, step: step) }
        return step > 0 ? ordered.first { $0.startPage > page } : ordered.last { $0.endPage < page }
    }

    private func go(_ step: Int) {
        if let t = target(step) { model.goToPage(t.startPage - 1) }
    }
}

struct InkCanvasView: UIViewControllerRepresentable {
    let controller: InkCanvasController

    func makeUIViewController(context: Context) -> InkCanvasController { controller }
    func updateUIViewController(_ controller: InkCanvasController, context: Context) {}
}

/// Template kinds × paper colours, as a menu.
struct TemplateMenu: View {
    let title: String
    let current: PageTemplate?
    let choose: (PageTemplate) -> Void

    var body: some View {
        Menu(title) {
            ForEach(TemplateKind.allCases, id: \.self) { kind in
                Button {
                    choose(Self.template(kind, paper: current?.paper ?? .white))
                } label: {
                    if current?.kind == kind { Label(kind.displayName, systemImage: "checkmark") } else { Text(kind.displayName) }
                }
            }
            Divider()
            ForEach(PaperColour.allCases, id: \.self) { paper in
                Button {
                    var t = current ?? .default
                    t.paper = paper
                    choose(t)
                } label: {
                    if current?.paper == paper { Label(paper.displayName, systemImage: "checkmark") } else { Text(paper.displayName) }
                }
            }
        }
    }

    static func template(_ kind: TemplateKind, paper: PaperColour) -> PageTemplate {
        switch kind {
        case .ruled: return PageTemplate(kind: .ruled, spacingMM: 7, paper: paper)
        default: return PageTemplate(kind: kind, spacingMM: 5, paper: paper)
        }
    }
}

extension PaperColour {
    var displayName: String {
        switch self {
        case .white: return "White paper"
        case .cream: return "Cream paper"
        case .dark: return "Dark paper"
        }
    }
}
