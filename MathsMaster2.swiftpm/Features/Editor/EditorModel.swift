import SwiftUI
import PencilKit
import PDFKit
import CryptoKit

/// State of one open document: its page list, the canvas, autosave, page edits and
/// example-sheet questions. One per open editor; the canvas controller lives as long as it does.
@MainActor
@Observable
final class EditorModel {
    enum Phase: Equatable {
        case loading, ready
        case failed(String)
    }

    let document: DocumentSummary
    private(set) var phase: Phase = .loading
    private(set) var manifest: DocumentManifest
    private(set) var currentPageIndex = 0
    private(set) var canUndo = false
    private(set) var canRedo = false
    private(set) var hasUnsavedInk = false

    // Reference pane (example sheets: the questions; otherwise any PDF of the course).
    var showReference = false
    private(set) var referenceTitle: String?
    private(set) var referencePDF: PDFDocument?
    /// Bumped to make the reference pane scroll to `referenceTarget`.
    private(set) var referenceTarget: ReferenceTarget?

    // Example sheets (design plan §3.7). `manifest.pages` is always the run being edited: the Print
    // format's continuous run, or the pages of the question being answered. `runs` holds all of them.
    private(set) var questionsPDF: PDFDocument?
    /// For `isMarkedWorkSheet`: optional parent `.exampleSheet` loaded lazily for 1-tap "Show Question" peek.
    private(set) var parentSheetPDF: PDFDocument?
    private(set) var parentSheetManifest: DocumentManifest?
    /// For `isMarkedWorkSheet`: toggles the cropped printed-question peek from the parent `.exampleSheet`.
    var showPrintedQuestionPeek = false
    /// Nil until the owner picks one (the chooser is on screen until then).
    private(set) var sheetFormat: AnswerFormat?
    /// The question shown in the header; in the per-question format also the one whose pages are on the canvas.
    private(set) var viewedQuestion: Int?
    /// Bumped when the question rectangles change, so views refresh their images.
    private(set) var layoutRevision = 0
    private(set) var isSwitching = false
    /// True while asking the VPS AI (or local fallback) to detect questions.
    private(set) var isDetectingQuestions = false
    /// Cached flag: whether any per-question answer page has ink (avoids `splitDrawing()` in `View.body`).
    private(set) var hasPerQuestionInk = false

    // Past paper exam timer (per-question elapsed seconds persisted in `manifest.pastPaperMeta`).
    private(set) var examTimerRunning = false
    private(set) var activeQuestionElapsedSeconds = 0

    // Full Mock (3-hour) exam timer when launched from Tripos Past Paper Bank.
    let triposContext: TriposEditorContext?
    private(set) var mockTimerRunning = false
    private(set) var mockElapsedSeconds = 0
    var mockTimerShowsCountdown = true
    private(set) var mockCompleted = false

    // Cached solutions.json status on VPS (hidden per-sheet solutions for fast Theory Cards & Socratic Hints).
    enum SolutionsCacheStatus: Equatable {
        case unknown
        case missing
        case preparing(jobId: String?)
        case ready(questionCount: Int)
        case failed(String)

        var isReady: Bool {
            if case .ready = self { return true }
            return false
        }

        var isPreparing: Bool {
            if case .preparing = self { return true }
            return false
        }
    }
    private(set) var solutionsStatus: SolutionsCacheStatus = .unknown
    private(set) var computedSheetHash: String?

    // PDF Lecture Outline (#7): local `PDFOutline` first, fallback to `/v1/docs/extract-outline` cached in `manifest.outline`.
    private(set) var outlineEntries: [DocumentOutlineEntry] = []
    private(set) var isLoadingOutline = false
    private(set) var outlineError: String?

    // Side-by-side Question AI Pane state (Example Sheets & untimed Past Papers / Tripos questions).
    enum QuestionAITab: String, CaseIterable, Sendable {
        case chat, theory
    }
    struct WorkingInkSummary: Equatable, Sendable {
        var strokeCount: Int
        var pageCount: Int
        static let empty = WorkingInkSummary(strokeCount: 0, pageCount: 0)
    }
    struct WorkingSnapshot {
        var jpegData: Data
        var fingerprint: String
        var strokeCount: Int
        var pageCount: Int
        var preview: UIImage
    }
    var showQuestionAI = false
    var questionAITab: QuestionAITab = .chat
    var aiPaneFraction: Double {
        didSet { UserDefaults.standard.set(aiPaneFraction, forKey: Self.aiPaneFractionKey) }
    }
    var aiPaneBottomFraction: Double {
        didSet { UserDefaults.standard.set(aiPaneBottomFraction, forKey: Self.aiPaneBottomFractionKey) }
    }
    /// Incremented on every drawing change, question switch, or format switch for live zero-bitmap stroke count.
    private(set) var workingRevision = 0
    /// `rawKey`s with saved chat history (scanned once on open; updated live on send/clear).
    private(set) var questionChatKeys: Set<String> = []
    /// Preloaded persistent Theory Mini-Decks keyed by `rawKey` (`0 ms` question switching).
    private(set) var cachedTheoryDecks: [String: QuestionTheoryDeck] = [:]

    // The question panel (slim header). Remembered per install.
    enum PanelPosition: String { case top, side }
    var panelCollapsed: Bool {
        didSet { UserDefaults.standard.set(panelCollapsed, forKey: Self.panelCollapsedKey) }
    }
    var panelPosition: PanelPosition {
        didSet { UserDefaults.standard.set(panelPosition.rawValue, forKey: Self.panelPositionKey) }
    }
    /// Top: the most of the screen height the question may take. Side: the share of the width.
    var panelTopFraction: Double {
        didSet { UserDefaults.standard.set(panelTopFraction, forKey: Self.panelTopFractionKey) }
    }
    var panelSideFraction: Double {
        didSet { UserDefaults.standard.set(panelSideFraction, forKey: Self.panelSideFractionKey) }
    }

    private var fingerDrawing: Bool
    var drawWithFinger: Bool {
        get { fingerDrawing }
        set {
            fingerDrawing = newValue
            canvasController.drawWithFinger = newValue
            UserDefaults.standard.set(newValue, forKey: Self.drawWithFingerKey)
        }
    }

    @ObservationIgnored let canvasController = InkCanvasController()
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private var sources: PDFSourceCache?
    /// What is on disk for each page, so autosave only writes pages that changed.
    @ObservationIgnored private var savedDrawings: [UUID: PKDrawing] = [:]
    /// `.drawing` filenames discovered in `pages/` when the document opened (for ±3 lazy loading).
    @ObservationIgnored private var existingInkFiles: Set<String> = []
    /// Page IDs whose disk `.drawing` has already been loaded (or is known absent on disk).
    @ObservationIgnored private var loadedDrawingPageIDs: Set<UUID> = []
    /// Page IDs whose disk `.drawing` failed to load (e.g. offline/evicted iCloud file): never overwrite on disk until a retry succeeds.
    @ObservationIgnored private var failedDrawingPageIDs: Set<UUID> = []
    @ObservationIgnored private var inFlightDrawingLoads: [UUID: Task<PKDrawing?, Never>] = [:]
    @ObservationIgnored private var prewarmDrawingsTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightSave: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherSave = false
    @ObservationIgnored private var manifestDirty = false
    @ObservationIgnored private var pendingDeletedPageIDs: Set<UUID> = []
    @ObservationIgnored private var autoAppendTask: Task<Void, Never>?
    @ObservationIgnored private var runs = SheetRuns()
    @ObservationIgnored private var questionImages: [Int: UIImage] = [:]
    @ObservationIgnored private var questionsPDFData: Data?
    @ObservationIgnored private var parentSheetDocument: DocumentSummary?
    @ObservationIgnored private var aiDetectTask: Task<Void, Never>?
    @ObservationIgnored private var pendingQuestion: Int?
    /// The question whose pages are on the canvas (per-question format). Differs from `viewedQuestion` for the
    /// moment between tapping another question and the canvas switching to it.
    @ObservationIgnored private var canvasQuestion: Int?
    @ObservationIgnored private let initialQuestion: Int?
    @ObservationIgnored private weak var triposBank: TriposBankStore?
    @ObservationIgnored private let initialPageID: UUID?
    @ObservationIgnored private let initialPageIndex: Int?
    @ObservationIgnored private var outlineTask: Task<Void, Never>?
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var timerStartedAt: Date?
    @ObservationIgnored private var timerBaseSeconds = 0
    @ObservationIgnored private var timerQuestion: Int?
    @ObservationIgnored private var mockTimerTask: Task<Void, Never>?
    @ObservationIgnored private var mockTimerStartedAt: Date?
    @ObservationIgnored private var mockTimerBaseSeconds = 0
    @ObservationIgnored private var solutionsTask: Task<Void, Never>?

    private static let drawWithFingerKey = "editor.drawWithFinger"
    private static let panelCollapsedKey = "editor.sheet.panelCollapsed"
    private static let panelPositionKey = "editor.sheet.panelPosition"
    private static let panelTopFractionKey = "editor.sheet.panelTopFraction"
    private static let panelSideFractionKey = "editor.sheet.panelSideFraction"
    private static let aiPaneFractionKey = "editor.sheet.aiPaneFraction"
    private static let aiPaneBottomFractionKey = "editor.sheet.aiPaneBottomFraction"
    static let autosaveDelay: Duration = .seconds(2)

    struct ReferenceTarget: Equatable {
        var token = UUID()
        var pageIndex: Int
        /// Points from the top of the page to scroll to.
        var topY: Double?
    }

    init(
        document: DocumentSummary,
        library: LibraryStore,
        initialQuestion: Int? = nil,
        initialPageID: UUID? = nil,
        initialPageIndex: Int? = nil,
        triposContext: TriposEditorContext? = nil,
        triposBank: TriposBankStore? = nil
    ) {
        self.document = document
        self.library = library
        self.initialQuestion = initialQuestion
        self.initialPageID = initialPageID
        self.initialPageIndex = initialPageIndex
        self.triposContext = triposContext
        self.triposBank = triposBank
        let now = Date()
        self.manifest = DocumentManifest(id: document.id, kind: document.kind, title: document.title, sourcePDF: nil,
                                         pages: [], createdAt: now, updatedAt: now)
        self.fingerDrawing = UserDefaults.standard.bool(forKey: Self.drawWithFingerKey)
        let defaults = UserDefaults.standard
        self.panelCollapsed = defaults.bool(forKey: Self.panelCollapsedKey)
        self.panelPosition = PanelPosition(rawValue: defaults.string(forKey: Self.panelPositionKey) ?? "") ?? .top
        let top = defaults.double(forKey: Self.panelTopFractionKey)
        self.panelTopFraction = top > 0 ? min(0.6, max(0.12, top)) : 0.3
        let side = defaults.double(forKey: Self.panelSideFractionKey)
        self.panelSideFraction = side > 0 ? min(0.6, max(0.2, side)) : 0.34
        let aiSide = defaults.double(forKey: Self.aiPaneFractionKey)
        self.aiPaneFraction = aiSide > 0 ? QuestionAILayout.clampSideFraction(aiSide) : QuestionAILayout.defaultSideFraction
        let aiBottom = defaults.double(forKey: Self.aiPaneBottomFractionKey)
        self.aiPaneBottomFraction = aiBottom > 0 ? QuestionAILayout.clampBottomFraction(aiBottom) : QuestionAILayout.defaultBottomFraction
        canvasController.drawWithFinger = fingerDrawing
        canvasController.delegate = self
    }

    /// True for example sheets and past papers (both share the cropped-question & answer-page workspace).
    var isExampleSheet: Bool { document.kind.isQuestionDocument }
    /// True for Marked & Corrected scripts / unmarked submissions (`.courseDocument` with `role == .markedWork`):
    /// full-page PDF directly on `InkCanvasView` + top `QuestionStrip` navigation & live Pencil corrections.
    var isMarkedWorkSheet: Bool { document.kind == .courseDocument && manifest.supoMeta?.role == .markedWork }
    /// True for documents with top `QuestionStrip` navigation (`.exampleSheet`, `.pastPaper`, and `.markedWork`).
    var hasQuestionNavigation: Bool { isExampleSheet || isMarkedWorkSheet }
    /// True when a marked script has a linked parent `.exampleSheet` PDF available for 1-tap "Show Question" peek.
    var hasParentSheet: Bool { parentSheetDocument != nil && parentSheetPDF != nil }
    var isPastPaper: Bool { document.kind == .pastPaper }
    var isFullMockMode: Bool { triposContext?.isFullMock ?? false }
    var mockDurationSeconds: Int { triposContext?.mockDurationSeconds ?? (3 * 3600) }
    var mockRemainingSeconds: Int { max(0, mockDurationSeconds - mockElapsedSeconds) }
    var mockOvertimeSeconds: Int { max(0, mockElapsedSeconds - mockDurationSeconds) }
    var pastPaperMeta: PastPaperMeta { manifest.pastPaperMeta ?? PastPaperMeta() }
    var pageCount: Int { manifest.pages.count }
    var course: Course? { library.course(of: document) }
    var libraryFileStore: FileStore? { library.fileStore }

    /// Strict timed exam guard (`ExamPracticeAIPolicy`): hides/disables Question AI & Theory Cards
    /// during active timed exam practice or unsubmitted Full Mocks.
    var examAILockReason: ExamAILockReason? {
        ExamPracticeAIPolicy.lockReason(
            kind: document.kind,
            isFullMockMode: isFullMockMode,
            mockCompleted: mockCompleted,
            mockTimerRunning: mockTimerRunning,
            examTimerRunning: examTimerRunning
        )
    }

    var isQuestionAIAllowed: Bool {
        hasQuestionNavigation && examAILockReason == nil
    }

    /// Resolves the backing `TriposPaper` whether opened with `triposContext` OR via Recents/Search.
    var resolvedTriposPaper: TriposPaper? {
        guard isPastPaper, let bank = triposBank else { return nil }
        if let pid = triposContext?.paperID, let found = bank.paper(id: pid) {
            return found
        }
        if let store = library.fileStore {
            return bank.paper(matchingRelativePath: store.relativePath(of: document.fileURL))
        }
        return nil
    }

    func triposQuestion(for number: Int) -> TriposQuestion? {
        resolvedTriposPaper?.questions.first { $0.questionNumber == number }
    }

    /// Resolves the specific library `Course` for `questionNumber` (essential on multi-course Tripos papers).
    func effectiveCourse(forQuestion number: Int?) -> Course? {
        if let number, let tq = triposQuestion(for: number) {
            if let preferred = library.course(of: document),
               tq.matchesCourse(name: preferred.name, part: preferred.knownPart) {
                return preferred
            }
            if let matched = library.manifest.courses.first(where: {
                !$0.archived && tq.matchesCourse(name: $0.name, part: $0.knownPart)
            }) {
                return matched
            }
        }
        return library.course(of: document)
    }

    func storageKey(forQuestion number: Int) -> QuestionStorageKey {
        QuestionStorageKey.resolve(
            documentID: document.id,
            questionNumber: number,
            triposQuestion: triposQuestion(for: number)
        )
    }

    var questionWorkspaceStorage: QuestionWorkspaceStorage? {
        guard hasQuestionNavigation, let store = library.fileStore else { return nil }
        return QuestionWorkspaceStorage(store: store, packageURL: document.packageURL, installID: InstallIdentity.id)
    }

    func hasSavedChat(forQuestion number: Int) -> Bool {
        questionChatKeys.contains(storageKey(forQuestion: number).rawKey)
    }

    func savedTheoryCardCount(forQuestion number: Int) -> Int {
        cachedTheoryDecks[storageKey(forQuestion: number).rawKey]?.activeCards.count ?? 0
    }

    func cachedTheoryDeck(forKey rawKey: String) -> QuestionTheoryDeck? {
        guard let deck = cachedTheoryDecks[rawKey], !deck.activeCards.isEmpty else { return nil }
        return deck
    }

    func updateCachedTheoryDeck(_ deck: QuestionTheoryDeck) {
        if deck.activeCards.isEmpty {
            cachedTheoryDecks[deck.storageKey] = nil
        } else {
            cachedTheoryDecks[deck.storageKey] = deck
        }
    }

    func markQuestionHasChat(rawKey: String, hasChat: Bool) {
        if hasChat {
            questionChatKeys.insert(rawKey)
        } else {
            questionChatKeys.remove(rawKey)
        }
    }

    func openQuestionAI(tab: QuestionAITab) {
        guard isQuestionAIAllowed else { return }
        questionAITab = tab
        showQuestionAI = true
    }

    func toggleQuestionAI(tab: QuestionAITab) {
        guard isQuestionAIAllowed else {
            showQuestionAI = false
            return
        }
        if showQuestionAI && questionAITab == tab {
            showQuestionAI = false
            canvasController.yieldsFirstResponderToTextEntry = false
            canvasController.activateToolPicker()
        } else {
            questionAITab = tab
            showQuestionAI = true
        }
    }

    /// Stable hash sent to VPS `prepare-solutions`, `solutions-status`, `theory-cards`, and `hint`.
    var sheetHash: String {
        if let computedSheetHash { return computedSheetHash }
        let fallback = "\(document.fileURL.lastPathComponent)|\(document.courseID.uuidString)"
        let digest = SHA256.hash(data: Data(fallback.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Loading

    func load() async {
        guard let store = library.fileStore else {
            phase = .failed("The library folder isn't open.")
            return
        }
        do {
            manifest = try await library.loadManifest(for: document)
        } catch {
            AppLog.shared.error("Opening \(document.title) failed: \(error)")
            phase = .failed("Couldn't open \(document.title): \(error.localizedDescription)")
            return
        }
        var initialTopY: Double = 0
        var initialQuestionCanvasPage: Int? = nil
        if isExampleSheet {
            if isPastPaper && manifest.pastPaperMeta == nil {
                manifest.pastPaperMeta = PastPaperMeta.parse(fromFilename: document.fileURL.lastPathComponent)
                manifestDirty = true
            }
            await loadQuestions(store: store)
            prepareSheetRuns()
            if let ctx = triposContext {
                let pageCount = questionsPDF?.pageCount ?? 1
                let safePage = min(max(0, ctx.initialPageIndex), max(0, pageCount - 1))
                referenceTarget = ReferenceTarget(pageIndex: safePage, topY: nil)
                if ctx.isFullMock {
                    let savedMock = triposBank?.state.mockElapsedSecondsByPaper[ctx.paperID] ?? 0
                    mockElapsedSeconds = savedMock
                    mockTimerBaseSeconds = savedMock
                    mockCompleted = triposBank?.state.isMockCompleted(ctx.paperID) ?? false
                    if questionsPDF != nil {
                        showReference = true
                    }
                }
            }
            if isPastPaper {
                syncTimerForQuestion(viewedQuestion)
            }
        } else if isMarkedWorkSheet {
            if manifest.pages.isEmpty {
                manifest.insertTemplatePage(at: 0)
                manifestDirty = true
            }
            await loadMarkedWorkQuestions(store: store)
            if let q = viewedQuestion, initialQuestion != nil, let target = canvasTarget(forMarkedQuestion: q) {
                initialQuestionCanvasPage = target.pageIndex
                initialTopY = target.topY
            }
        } else if manifest.pages.isEmpty {
            manifest.insertTemplatePage(at: 0)
            manifestDirty = true
        }

        let sources = PDFSourceCache(store: store, fallbackPDF: (document.kind == .lectureNotes || document.kind == .courseDocument) ? document.fileURL : nil)
        self.sources = sources
        await sources.load(paths: pdfPaths())

        // Ink: one file per page; lazily load only visible pages ±3 at open so 66–120 page PDFs open near-instantly.
        existingInkFiles = Set(((try? await store.listDirectory(document.pagesURL)) ?? []).map(\.lastPathComponent))
        savedDrawings = [:]
        loadedDrawingPageIDs = []
        failedDrawingPageIDs = []
        inFlightDrawingLoads = [:]
        for page in allPages {
            let name = LibraryLayout.pageInkFileName(pageID: page.id)
            if !existingInkFiles.contains(name) {
                loadedDrawingPageIDs.insert(page.id)
            }
        }

        let startPage: Int = {
            if let initialQuestionCanvasPage {
                return initialQuestionCanvasPage
            }
            if let initialPageID, let idx = manifest.pages.firstIndex(where: { $0.id == initialPageID }) {
                return idx
            }
            if let initialPageIndex, !manifest.pages.isEmpty {
                if let pdfIdx = manifest.pages.firstIndex(where: {
                    if case .pdf(_, let p) = $0.background { return p == initialPageIndex }
                    return false
                }) {
                    return pdfIdx
                }
                return min(max(0, initialPageIndex), manifest.pages.count - 1)
            }
            return manifest.lastPosition.flatMap { pos in manifest.pages.firstIndex { $0.id == pos.pageID } } ?? 0
        }()
        let zoom = (initialPageID != nil || initialPageIndex != nil || initialQuestionCanvasPage != nil) ? 1 : (manifest.lastPosition.map { CGFloat($0.zoom) } ?? 1)
        if let cachedOutline = manifest.outline {
            outlineEntries = cachedOutline
        }
        if let initialWindow = DirtyPageTracker.lazyWindow(around: startPage, totalPages: manifest.pages.count) {
            let initialIDs = initialWindow.map { manifest.pages[$0].id }
            await loadDrawingsFromDisk(forPageIDs: initialIDs, mergeOntoCanvas: false)
        }
        currentPageIndex = startPage
        reloadCanvas(drawings: shownDrawings(), scrollTo: startPage, scrollTopY: initialTopY, relativeZoom: zoom)
        updateHasPerQuestionInk()
        phase = .ready
        library.noteOpened(document, pageIndex: startPage)
        if manifestDirty { await saveManifest() }
        startPrewarmDrawings()
        if hasQuestionNavigation {
            scheduleBackgroundAIDetectionIfEligible()
            if isExampleSheet {
                scheduleSolutionsStatusCheck()
            }
            Task { [weak self] in
                await self?.preloadQuestionWorkspaceIndex()
            }
        }
    }

    /// Scans `threads/` and `theory/` once on open so `QuestionStrip` badges and `Theory Cards` switches are `0 ms`.
    private func preloadQuestionWorkspaceIndex() async {
        guard let storage = questionWorkspaceStorage else { return }
        async let chatKeys = storage.scanChatKeys()
        async let decks = storage.scanTheoryDecks()
        questionChatKeys = await chatKeys
        cachedTheoryDecks = await decks.filter { !$0.value.activeCards.isEmpty }
    }

    /// Loads `.drawing` files from disk for the given page IDs (deduplicating in-flight reads) and optionally
    /// merges newly loaded strokes onto the live canvas without disturbing existing ink or undo state.
    private func loadDrawingsFromDisk(forPageIDs ids: [UUID], mergeOntoCanvas: Bool) async {
        guard let store = library.fileStore else { return }
        var seen = Set<UUID>()
        let needed = ids.filter { !loadedDrawingPageIDs.contains($0) && seen.insert($0).inserted }
        guard !needed.isEmpty else { return }

        var tasks: [(UUID, Task<PKDrawing?, Never>)] = []
        tasks.reserveCapacity(needed.count)
        for id in needed {
            if let existing = inFlightDrawingLoads[id] {
                tasks.append((id, existing))
            } else {
                let name = LibraryLayout.pageInkFileName(pageID: id)
                guard existingInkFiles.contains(name) else {
                    loadedDrawingPageIDs.insert(id)
                    continue
                }
                let url = document.pagesURL.appendingPathComponent(name)
                let docTitle = document.title
                let task = Task<PKDrawing?, Never> {
                    do {
                        let data = try await store.readData(at: url)
                        return try PKDrawing(data: data)
                    } catch {
                        AppLog.shared.error("Couldn't read ink for a page of \(docTitle): \(error.localizedDescription)")
                        return nil
                    }
                }
                inFlightDrawingLoads[id] = task
                tasks.append((id, task))
            }
        }

        let shownIDs = Set(manifest.pages.map(\.id))
        var toMerge: [UUID: PKDrawing] = [:]
        for (id, task) in tasks {
            let drawing = await task.value
            inFlightDrawingLoads[id] = nil
            guard !loadedDrawingPageIDs.contains(id) else { continue }
            if let drawing {
                failedDrawingPageIDs.remove(id)
                loadedDrawingPageIDs.insert(id)
                if savedDrawings[id] == nil {
                    savedDrawings[id] = drawing
                }
                if mergeOntoCanvas, shownIDs.contains(id), !drawing.strokes.isEmpty {
                    toMerge[id] = drawing
                }
            } else {
                // Do not mark as loaded: track failure so saves retry loading first and never overwrite prior disk ink.
                failedDrawingPageIDs.insert(id)
            }
        }
        if mergeOntoCanvas, !toMerge.isEmpty {
            canvasController.mergeLoadedDrawings(toMerge)
            updateHasPerQuestionInk()
        }
    }

    /// Ensures `.drawing` files for `range ± 3` are loaded as the user scrolls through a large PDF.
    func ensureDrawingsLoaded(forVisibleRange range: ClosedRange<Int>) {
        guard phase == .ready,
              let window = DirtyPageTracker.lazyWindow(around: range, totalPages: manifest.pages.count) else { return }
        let unloaded = window.map { manifest.pages[$0].id }.filter { !loadedDrawingPageIDs.contains($0) }
        guard !unloaded.isEmpty else { return }
        Task { [weak self] in
            await self?.loadDrawingsFromDisk(forPageIDs: unloaded, mergeOntoCanvas: true)
        }
    }

    /// Loads every remaining unloaded `.drawing` file on demand (before export, print, thumbnails, or copy-to-print).
    func ensureAllDrawingsLoaded() async {
        let unloaded = allPages.map(\.id).filter { !loadedDrawingPageIDs.contains($0) }
        guard !unloaded.isEmpty else { return }
        await loadDrawingsFromDisk(forPageIDs: unloaded, mergeOntoCanvas: true)
    }

    /// Gently pre-warms remaining `.drawing` files in small background batches outward from the current page.
    private func startPrewarmDrawings() {
        prewarmDrawingsTask?.cancel()
        let center = currentPageIndex
        let shownOrdered = manifest.pages.enumerated()
            .sorted { abs($0.offset - center) < abs($1.offset - center) }
            .map(\.element.id)
        let shownSet = Set(shownOrdered)
        let extra = allPages.map(\.id).filter { !shownSet.contains($0) }
        let queue = (shownOrdered + extra).filter { !loadedDrawingPageIDs.contains($0) }
        guard !queue.isEmpty else { return }

        prewarmDrawingsTask = Task(priority: .utility) { [weak self] in
            let batchSize = 4
            var cursor = 0
            while cursor < queue.count {
                guard !Task.isCancelled, let self else { return }
                let end = min(cursor + batchSize, queue.count)
                let batch = Array(queue[cursor..<end]).filter { !self.loadedDrawingPageIDs.contains($0) }
                cursor = end
                if !batch.isEmpty {
                    await self.loadDrawingsFromDisk(forPageIDs: batch, mergeOntoCanvas: true)
                }
                await Task.yield()
            }
        }
    }

    /// Every page of the document, whichever run it belongs to.
    private var allPages: [Page] {
        isExampleSheet ? runs.printPages + runs.questionPages : manifest.pages
    }

    /// The saved ink of the pages on the canvas.
    private func shownDrawings() -> [UUID: PKDrawing] {
        var result: [UUID: PKDrawing] = [:]
        for page in manifest.pages { if let d = savedDrawings[page.id] { result[page.id] = d } }
        return result
    }

    private func pdfPaths() -> Set<String> {
        Set(manifest.pages.compactMap { page in
            if case .pdf(let path, _) = page.background { return path }
            return nil
        })
    }

    private func reloadCanvas(drawings: [UUID: PKDrawing], scrollTo page: Int?, scrollTopY: Double = 0, relativeZoom: CGFloat? = nil) {
        guard let sources else { return }
        let pageSources = manifest.pages.map { sources.source(for: $0) }
        let dark = !pageSources.isEmpty && pageSources.allSatisfy(\.isDarkPaper)
        // Print-format sheets: a wide gap and safe-margin guides, so the edge of the paper is unmistakable.
        let printing = isExampleSheet && sheetFormat == .print
        canvasController.configure(pageGap: printing ? PrintGuides.pageGap : PageStackLayout.gap,
                                   printGuides: printing ? .standard : nil)
        canvasController.load(pageIDs: manifest.pages.map(\.id), sources: pageSources, drawings: drawings,
                              darkPaper: dark, scrollToPage: page, scrollTopY: scrollTopY, relativeZoom: relativeZoom)
        refreshUndoState()
    }

    func backgroundSource(for page: Page) -> PageBackgroundSource? {
        sources?.source(for: page)
    }

    // MARK: Autosave (design plan §3.10, §7.4)

    private func scheduleSave() {
        hasUnsavedInk = true
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: EditorModel.autosaveDelay)
            guard !Task.isCancelled else { return }
            await self?.saveInk()
        }
    }

    /// Writes the pages whose ink changed, serialized so overlapping autosave / `flush()` calls
    /// never race and overwrite newer strokes with older ones.
    func saveInk() async {
        guard library.fileStore != nil, phase == .ready else { return }
        if let active = inFlightSave {
            needsAnotherSave = true
            await active.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runSerializedSaveInk()
        }
        inFlightSave = task
        await task.value
    }

    private func runSerializedSaveInk() async {
        defer { inFlightSave = nil }
        repeat {
            needsAnotherSave = false
            guard let store = library.fileStore, phase == .ready else { return }
            let dirty = canvasController.takeDirtyPageIDs()
            if dirty.isEmpty {
                hasUnsavedInk = false
                continue
            }
            // If the user drew on a page whose existing disk `.drawing` hadn't finished lazy-loading
            // (or previously failed to load), load/retry and merge its prior strokes first so we never
            // clobber existing ink on disk.
            let unloadedDirty = Array(dirty.subtracting(loadedDrawingPageIDs))
            if !unloadedDirty.isEmpty {
                await loadDrawingsFromDisk(forPageIDs: unloadedDirty, mergeOntoCanvas: true)
            }
            // Refuse to overwrite any page whose prior disk `.drawing` is still unreadable.
            let blockedDirty = dirty.filter { failedDrawingPageIDs.contains($0) || !loadedDrawingPageIDs.contains($0) }
            if !blockedDirty.isEmpty {
                canvasController.markPagesDirty(blockedDirty)
                hasUnsavedInk = true
                AppLog.shared.error("Refusing to overwrite ink on \(blockedDirty.count) page(s) of \(document.title) because prior ink on disk could not be read.")
            }
            let safeDirty = dirty.subtracting(blockedDirty)
            guard !safeDirty.isEmpty else {
                hasUnsavedInk = canvasController.hasDirtyPages
                continue
            }
            let current = canvasController.splitDrawing(forPageIDs: safeDirty)
            var writes: [(UUID, PKDrawing, Data)] = []
            for (id, drawing) in current where drawing != (savedDrawings[id] ?? PKDrawing()) {
                writes.append((id, drawing, drawing.dataRepresentation()))
                savedDrawings[id] = drawing
                loadedDrawingPageIDs.insert(id)
                existingInkFiles.insert(LibraryLayout.pageInkFileName(pageID: id))
            }
            updateHasPerQuestionInk()
            hasUnsavedInk = canvasController.hasDirtyPages
            for (id, drawing, data) in writes {
                let url = document.pagesURL.appendingPathComponent(LibraryLayout.pageInkFileName(pageID: id))
                do {
                    try await store.writeData(data, to: url)
                } catch {
                    if savedDrawings[id] == drawing { savedDrawings[id] = nil }
                    canvasController.markPagesDirty([id])
                    hasUnsavedInk = true
                    AppLog.shared.error("Saving ink in \(document.title) failed: \(error.localizedDescription)")
                }
            }
        } while needsAnotherSave
    }

    /// Cancels in-flight background work (such as AI question detection and ink pre-warming) when the editor dismisses.
    func cancelBackgroundTasks() {
        aiDetectTask?.cancel()
        aiDetectTask = nil
        outlineTask?.cancel()
        outlineTask = nil
        autoAppendTask?.cancel()
        autoAppendTask = nil
        prewarmDrawingsTask?.cancel()
        prewarmDrawingsTask = nil
        for task in inFlightDrawingLoads.values { task.cancel() }
        inFlightDrawingLoads = [:]
        timerTask?.cancel()
        timerTask = nil
        examTimerRunning = false
        timerStartedAt = nil
        mockTimerTask?.cancel()
        mockTimerTask = nil
        mockTimerRunning = false
        mockTimerStartedAt = nil
        solutionsTask?.cancel()
        solutionsTask = nil
    }

    /// Saves everything now (page change, backgrounding, closing).
    func flush(rememberPosition: Bool = false) async {
        saveTask?.cancel()
        guard phase == .ready else { return }
        if isPastPaper && examTimerRunning {
            commitActiveTimerElapsed(to: timerQuestion)
        }
        if isFullMockMode && mockTimerRunning {
            commitMockTimerElapsed()
        }
        await saveInk()
        if rememberPosition, manifest.pages.indices.contains(currentPageIndex) {
            let position = PagePosition(pageID: manifest.pages[currentPageIndex].id, zoom: Double(canvasController.relativeZoom))
            if manifest.lastPosition != position {
                manifest.lastPosition = position
                manifestDirty = true
            }
            library.noteOpened(document, pageIndex: currentPageIndex)
        }
        if manifestDirty { await saveManifest() }
    }

    private func saveManifest() async {
        manifestDirty = false
        let excluded = pendingDeletedPageIDs
        do {
            try await library.saveManifest(manifestForDisk(), for: document, excludingPageIDs: excluded)
            pendingDeletedPageIDs.subtract(excluded)
        } catch {
            manifestDirty = true
            AppLog.shared.error("Saving \(document.title) failed: \(error.localizedDescription)")
        }
    }

    /// What goes into `document.json`. For an example sheet `manifest.pages` is only the run on the canvas, so the
    /// pages of both runs come from `runs` (the per-question pages as `pages`, the print run in `sheet.printPages`).
    private func manifestForDisk() -> DocumentManifest {
        guard isExampleSheet else { return manifest }
        commitShownRun()
        var disk = manifest
        runs.write(into: &disk)
        return disk
    }

    // MARK: Undo

    func undo() { canvasController.undo(); refreshUndoState() }
    func redo() { canvasController.redo(); refreshUndoState() }

    private func refreshUndoState() {
        canUndo = canvasController.canUndo
        canRedo = canvasController.canRedo
    }

    // MARK: Pages (design plan §3.5)

    /// Applies a page-list edit: the ink is cut by page first, so it follows its page wherever it moves.
    private func editPages(scrollTo target: ((DocumentManifest) -> Int?)? = nil,
                           _ edit: (inout DocumentManifest, inout [UUID: PKDrawing]) -> Void) {
        let prevDirty = canvasController.takeDirtyPageIDs()
        let loadedShownIDs = Set(manifest.pages.map(\.id)).intersection(loadedDrawingPageIDs)
        var drawings = shownDrawings()
        for (id, d) in canvasController.splitDrawing(forPageIDs: loadedShownIDs) { drawings[id] = d }
        let before = Set(manifest.pages.map(\.id))
        let currentID = manifest.pages.indices.contains(currentPageIndex) ? manifest.pages[currentPageIndex].id : nil
        edit(&manifest, &drawings)
        let after = Set(manifest.pages.map(\.id))

        // Newly added/duplicated pages are already represented in `drawings` (no unloaded disk file).
        let added = after.subtracting(before)
        loadedDrawingPageIDs.formUnion(added)
        failedDrawingPageIDs.subtract(added)

        // Pages that are gone: their ink file goes to the library's .trash.
        let removedPages = before.subtracting(after)
        pendingDeletedPageIDs.formUnion(removedPages)
        for removed in removedPages {
            savedDrawings[removed] = nil
            loadedDrawingPageIDs.remove(removed)
            failedDrawingPageIDs.remove(removed)
            let name = LibraryLayout.pageInkFileName(pageID: removed)
            existingInkFiles.remove(name)
            let url = document.pagesURL.appendingPathComponent(name)
            if let store = library.fileStore {
                Task { if await store.exists(url) { try? await store.moveToTrash(url) } }
            }
        }
        let scrollIndex = target?(manifest) ?? currentID.flatMap { id in manifest.pages.firstIndex { $0.id == id } } ?? 0
        currentPageIndex = min(scrollIndex, max(0, manifest.pages.count - 1))
        reloadCanvas(drawings: drawings, scrollTo: currentPageIndex)
        let survivingDirty = prevDirty.subtracting(removedPages)
        let addedWithInk = added.filter { !(drawings[$0]?.strokes.isEmpty ?? true) }
        let dirtyAfterReload = survivingDirty.union(addedWithInk)
        if !dirtyAfterReload.isEmpty {
            canvasController.markPagesDirty(dirtyAfterReload)
            hasUnsavedInk = true
        }
        updateHasPerQuestionInk()
        manifestDirty = true
        Task {
            await sources?.load(paths: pdfPaths())
            await flush()
        }
    }

    // MARK: Growing notebooks and answer pages

    /// Waits for a pause in the writing (so nothing happens between two strokes), then looks at
    /// the last page. Notebooks and example-sheet answer pages grow; lecture notes follow their PDF.
    private func scheduleAutoAppend() {
        guard AutoPagePolicy.grows(document.kind), phase == .ready, !needsFormatChoice else { return }
        autoAppendTask?.cancel()
        autoAppendTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.appendPageIfNeeded()
            self?.markAttemptedIfWriting()
        }
    }

    /// Appends one blank page after the last when there is real writing on the last page
    /// (`AutoPagePolicy`). The decision depends only on what is on the canvas now, so undo,
    /// erasing and a quick burst of strokes can't add more than one page per page written on.
    /// In the per-question format the canvas holds one question's pages, so the page is that question's.
    func appendPageIfNeeded() {
        guard phase == .ready, !manifest.pages.isEmpty, !needsFormatChoice else { return }
        let last = manifest.pages.count - 1
        let ink = canvasController.inkSummary(ofPage: last)
        guard AutoPagePolicy.shouldAppendPage(kind: manifest.kind, pageCount: manifest.pages.count,
                                              lastPageIsTemplate: manifest.lastPageIsTemplate, lastPageInk: ink) else { return }
        var updated = manifest
        let page = updated.appendBlankPage(question: shownQuestion)
        guard let source = sources?.source(for: page) else { return }
        if canvasController.appendPages(ids: [page.id], sources: [source]) {
            manifest = updated
            loadedDrawingPageIDs.insert(page.id)
            manifestDirty = true
            Task { [weak self] in await self?.saveManifest() }
        } else {
            insertPage(at: manifest.pages.count)  // the page didn't fit the stack: reload it
        }
    }

    /// Writing on a question's page marks it Attempted (unless the owner already set a status).
    private func markAttemptedIfWriting() {
        guard sheetFormat == .perQuestion, let q = shownQuestion, status(of: q) == .notStarted,
              !canvasController.pagesWithInk().isEmpty else { return }
        setStatus(.attempted, for: q)
    }

    /// The question whose pages are on the canvas (per-question format only).
    private var shownQuestion: Int? { sheetFormat == .perQuestion ? canvasQuestion : nil }

    func insertPage(at index: Int, template: PageTemplate? = nil) {
        editPages(scrollTo: { _ in index }) { m, _ in
            let question = isMarkedWorkSheet ? viewedQuestion : shownQuestion
            m.insertTemplatePage(at: index, template: template, question: question)
        }
    }

    /// Inserts a blank/template correction page immediately after the current page, tagged with the active question.
    func insertCorrectionPage() {
        insertPage(at: currentPageIndex + 1)
    }

    /// Adds `count` blank pages after the last one in one go (the "Add pages" menu).
    func addPagesAtEnd(count: Int) {
        guard count > 0 else { return }
        let question = shownQuestion
        editPages { m, _ in
            for _ in 0..<min(count, max(0, AutoPagePolicy.maximumPages - m.pages.count)) { m.appendBlankPage(question: question) }
        }
    }

    func duplicatePage(at index: Int) {
        guard manifest.pages.indices.contains(index) else { return }
        let originalID = manifest.pages[index].id
        if loadedDrawingPageIDs.contains(originalID) {
            performDuplicatePage(at: index, expectedID: originalID)
        } else {
            Task { [weak self] in
                guard let self else { return }
                await self.loadDrawingsFromDisk(forPageIDs: [originalID], mergeOntoCanvas: true)
                if let currentIndex = self.manifest.pages.firstIndex(where: { $0.id == originalID }) {
                    self.performDuplicatePage(at: currentIndex, expectedID: originalID)
                }
            }
        }
    }

    private func performDuplicatePage(at index: Int, expectedID: UUID) {
        editPages(scrollTo: { _ in index + 1 }) { m, drawings in
            guard m.pages.indices.contains(index), m.pages[index].id == expectedID else { return }
            if let copy = m.duplicatePage(at: index) {
                drawings[copy.id] = drawings[expectedID]
            }
        }
    }

    func deletePages(at offsets: IndexSet) {
        editPages { m, _ in
            for i in offsets.sorted(by: >) { m.removePage(at: i) }
        }
    }

    func movePages(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        editPages { m, _ in m.movePages(fromOffsets: offsets, toOffset: destination) }
    }

    func setTemplate(_ template: PageTemplate, forPageAt index: Int?) {
        editPages { m, _ in
            m.setTemplate(template, at: index.map { [$0] } ?? Array(m.pages.indices))
        }
    }

    /// The template of the current page, if it's a template page (for menus).
    var currentTemplate: PageTemplate? {
        guard manifest.pages.indices.contains(currentPageIndex),
              case .template(let t) = manifest.pages[currentPageIndex].background else { return nil }
        return t
    }

    /// Deletes the page on screen (its ink file goes to the library's .trash). A document keeps
    /// at least one page.
    func deleteCurrentPage() {
        guard pageCount > 1 else { return }
        deletePages(at: IndexSet(integer: currentPageIndex))
    }

    func goToPage(_ index: Int) {
        canvasController.scrollTo(pageIndex: index, animated: true)
    }

    /// Ink per page as it is now (for export, thumbnails): the loaded pages on the canvas as drawn,
    /// the rest as last saved. Call `ensureAllDrawingsLoaded()` beforehand when exporting all pages.
    func currentDrawings() -> [UUID: PKDrawing] {
        var all = savedDrawings
        let loadedShownIDs = Set(manifest.pages.map(\.id)).intersection(loadedDrawingPageIDs)
        for (id, drawing) in canvasController.splitDrawing(forPageIDs: loadedShownIDs) { all[id] = drawing }
        return all
    }

    // MARK: Example sheets (design plan §3.7)

    var needsFormatChoice: Bool { isExampleSheet && sheetFormat == nil && phase == .ready }

    /// Opens the question PDF and, the first time (or when an unedited layout had 0 detected questions),
    /// runs the fast local detector immediately (<50 ms). A background VPS AI upgrade may refine it afterwards.
    private func loadQuestions(store: FileStore) async {
        do {
            let data = try await store.readData(at: document.fileURL)
            guard let pdf = PDFDocument(data: data) else { return }
            questionsPDF = pdf
            questionsPDFData = data
            let digest = SHA256.hash(data: data)
            computedSheetHash = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
            referencePDF = pdf
            referenceTitle = "Questions"
            let existing = manifest.sheet?.layout
            let needsLocalDetect = existing == nil || (existing?.edited != true && existing?.source != .manual && (existing?.resolvedBands.isEmpty ?? true))
            if needsLocalDetect {
                manifest.applyDetectedLayout(SheetQuestionDetector.detect(pages: SheetPDFReader.pageTexts(of: pdf)))
                manifestDirty = true
            }
            var sheet = manifest.sheet ?? ExampleSheetInfo()
            if sheet.questions.isEmpty {
                sheet.ensureQuestions(count: 1)
                manifestDirty = true
            }
            manifest.sheet = sheet
        } catch {
            AppLog.shared.error("Couldn't read the questions of \(document.title): \(error.localizedDescription)")
        }
    }

    /// Loads the Marked PDF for `QuestionEditorSheet` & AI detection, resolves any linked parent `.exampleSheet`
    /// for 1-tap "Show Question" peek & ReferencePane, and seeds `viewedQuestion` without touching `manifest.pages`.
    private func loadMarkedWorkQuestions(store: FileStore) async {
        do {
            let data = try await store.readData(at: document.fileURL)
            if let pdf = PDFDocument(data: data) {
                questionsPDF = pdf
                questionsPDFData = data
                let digest = SHA256.hash(data: data)
                computedSheetHash = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
            }
        } catch {
            AppLog.shared.error("Couldn't read marked PDF of \(document.title): \(error.localizedDescription)")
        }

        // Resolve linked parent `.exampleSheet` lazily for printed-question peek and ReferencePane.
        if let course {
            let sheets = library.documents(in: course, kind: .exampleSheet)
            let matchedSheet: DocumentSummary? = {
                if let parentID = manifest.supoMeta?.parentSheetID,
                   let direct = sheets.first(where: { $0.id == parentID }) {
                    return direct
                }
                if let key = manifest.supoMeta?.supoKey?.lowercased() {
                    return sheets.first(where: { SupoDocumentMeta.inferSupoKey(from: $0.title)?.key == key })
                }
                return nil
            }()
            if let matchedSheet {
                parentSheetDocument = matchedSheet
                if let parentManifest = try? await library.loadManifest(for: matchedSheet) {
                    parentSheetManifest = parentManifest
                }
                if let parentData = try? await store.readData(at: matchedSheet.fileURL),
                   let parentPDF = PDFDocument(data: parentData) {
                    parentSheetPDF = parentPDF
                    referencePDF = parentPDF
                    referenceTitle = matchedSheet.title
                }
            }
        }

        let numbers = manifest.sheet?.questionOrder ?? []
        if let initialQuestion, numbers.contains(initialQuestion) {
            viewedQuestion = initialQuestion
        } else if let last = manifest.sheet?.lastQuestion, numbers.contains(last) {
            viewedQuestion = last
        } else {
            viewedQuestion = numbers.first
        }
    }

    /// Resolves the canvas `(pageIndex, topY)` in `manifest.pages` for question `number` on a Marked & Corrected script.
    private func canvasTarget(forMarkedQuestion number: Int) -> (pageIndex: Int, topY: Double)? {
        if let start = layout?.start(of: number) {
            if let idx = manifest.pages.firstIndex(where: {
                if case .pdf(_, let p) = $0.background { return p == start.page }
                return false
            }) {
                return (idx, start.y)
            }
        }
        if let idx = manifest.pages.firstIndex(where: { $0.question == number }) {
            return (idx, 0)
        }
        return nil
    }

    /// Expected question hints from the linked parent `.exampleSheet` (for `mode: "handwritten_script"` AI splitting).
    private var expectedQuestionsHint: [VPSExpectedQuestion]? {
        guard isMarkedWorkSheet, let qs = parentSheetManifest?.sheet?.questions, !qs.isEmpty else { return nil }
        return qs.map { VPSExpectedQuestion(number: $0.number, label: $0.label) }
    }

    /// Builds normalized `SheetPageBand`s for `questionsPDF` when `layout?.pages` is not yet populated.
    private func normalizedPageBandsForQuestionsPDF() -> [SheetPageBand] {
        if let existing = manifest.sheet?.layout?.pages, !existing.isEmpty {
            return existing
        }
        guard let pdf = questionsPDF else { return [] }
        return (0..<pdf.pageCount).map { idx in
            let raw = pdf.page(at: idx)?.bounds(for: .mediaBox) ?? CGRect(x: 0, y: 0, width: 595.276, height: 841.89)
            let norm = PageSize.normalizedForCanvas(rawWidth: Double(raw.width), rawHeight: Double(raw.height))
            return SheetPageBand(width: norm.width, height: norm.height, left: 0, right: norm.width, top: 0, bottom: norm.height)
        }
    }

    /// Tier 2 background upgrade: if the VPS is configured and the owner hasn't edited this sheet manually
    /// (and hasn't already run AI detection on it), refine the question bands via `/v1/sheets/detect-questions`.
    /// Falls back silently to the local layout if offline, 404, or timed out.
    private func scheduleBackgroundAIDetectionIfEligible() {
        guard VPSConnection.shared.isConfigured,
              let pdfData = questionsPDFData,
              let client = try? VPSConnection.shared.makeClient() else { return }

        if let existing = manifest.sheet?.layout {
            if existing.edited || existing.source == .manual || existing.source == .ai { return }
        } else if !isMarkedWorkSheet {
            return
        }

        let filename = document.fileURL.lastPathComponent
        let pageBands = normalizedPageBandsForQuestionsPDF()
        let mode: String? = isMarkedWorkSheet ? "handwritten_script" : nil
        let expected = expectedQuestionsHint
        let timeout: TimeInterval = isMarkedWorkSheet ? 90 : 45
        aiDetectTask?.cancel()
        aiDetectTask = Task { [weak self] in
            guard let self else { return }
            self.isDetectingQuestions = true
            defer { self.isDetectingQuestions = false }

            let rendered = await Task.detached(priority: .userInitiated) {
                QuestionImageRenderer.renderPagesForDetection(pdfData: pdfData)
            }.value
            guard !Task.isCancelled, !rendered.isEmpty else { return }

            do {
                let response = try await client.detectSheetQuestions(
                    filename: filename,
                    pages: rendered,
                    mode: mode,
                    expectedQuestions: expected,
                    timeout: timeout
                )
                guard !Task.isCancelled else { return }
                let aiLayout = response.toSheetLayout(pageBands: pageBands)
                guard !aiLayout.resolvedBands.isEmpty else { return }
                // Never overwrite manual edits made while the network request was in flight.
                if let current = self.manifest.sheet?.layout, current.edited || current.source == .manual { return }
                await self.applySheetEdit { $0.applyDetectedLayout(aiLayout) }
                AppLog.shared.info("\(self.document.title): AI detected \(aiLayout.resolvedBands.count) questions")
            } catch {
                guard !Task.isCancelled else { return }
                AppLog.shared.info("\(self.document.title): AI sheet detection unavailable (\(error.localizedDescription)); keeping local layout")
            }
        }
    }

    /// Splits the stored pages into the two runs and puts the right one on the canvas.
    private func prepareSheetRuns() {
        var sheet = manifest.sheet ?? ExampleSheetInfo()
        if sheet.questions.isEmpty { sheet.ensureQuestions(count: 1) }
        manifest.sheet = sheet
        runs = SheetRuns(manifest: manifest)
        runs.normalise(order: sheet.questionOrder)
        sheetFormat = sheet.format
        let numbers = sheet.questionOrder
        if let initialQuestion, numbers.contains(initialQuestion) {
            viewedQuestion = initialQuestion
        } else {
            viewedQuestion = sheet.lastQuestion.flatMap { numbers.contains($0) ? $0 : nil } ?? numbers.first
        }
        installShownRun()
    }

    /// Puts the run for the current format into `manifest.pages` (making a first blank page if it has none).
    private func installShownRun() {
        switch sheetFormat {
        case .print:
            canvasQuestion = nil
            if runs.printPages.isEmpty {
                runs.printPages = [Page(background: .template(.default))]
                manifestDirty = true
            }
            manifest.pages = runs.printPages
        case .perQuestion:
            let order = manifest.sheet?.questionOrder ?? []
            if viewedQuestion == nil || !order.contains(viewedQuestion ?? 0) { viewedQuestion = order.first }
            canvasQuestion = viewedQuestion
            guard let q = viewedQuestion else { manifest.pages = [Page(background: .template(.default))]; return }
            var group = runs.pages(forQuestion: q)
            if group.isEmpty {
                group = [Page(background: .template(.default), question: q)]
                runs.setPages(group, forQuestion: q, order: order)
                manifestDirty = true
            }
            manifest.pages = group
        case nil:
            // Nothing is written until the owner picks a format; the chooser covers this blank page.
            canvasQuestion = nil
            manifest.pages = [Page(background: .template(.default))]
        }
    }

    /// Copies the pages on the canvas back into the run they came from.
    func commitShownRun() {
        guard isExampleSheet, let format = sheetFormat else { return }
        switch format {
        case .print:
            runs.printPages = manifest.pages
        case .perQuestion:
            if let q = canvasQuestion { runs.setPages(manifest.pages, forQuestion: q, order: manifest.sheet?.questionOrder ?? [q]) }
        }
    }

    /// Both runs of answer pages as of the last `commitShownRun()`.
    var sheetRuns: SheetRuns { runs }

    var questions: [SheetQuestion] { manifest.sheet?.questions ?? [] }
    var layout: SheetLayout? { manifest.sheet?.layout }

    /// The question being worked on (the header's question).
    var currentQuestion: Int? { hasQuestionNavigation ? viewedQuestion : nil }

    func status(of question: Int) -> QuestionStatus {
        manifest.sheet?.status(of: question) ?? .notStarted
    }

    func setStatus(_ status: QuestionStatus, for question: Int) {
        var sheet = manifest.sheet ?? ExampleSheetInfo()
        sheet.setStatus(status, for: question)
        manifest.sheet = sheet
        manifestDirty = true
        if let paperID = triposContext?.paperID {
            triposBank?.syncQuestionFromEditor(paperID: paperID, questionNumber: question, status: status)
        }
        Task { await flush() }
    }

    /// Bounded cache of rendered question crops, shared across editors so flipping questions is instant.
    private static let cropCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 48
        return c
    }()

    /// The whole PDF page(s) the question sits on (the "Show full page" peek), or nil if it has no regions.
    func fullPageQuestionImage(for number: Int) -> UIImage? {
        let sourcePDF = isMarkedWorkSheet ? parentSheetPDF : questionsPDF
        let sourceSheet = isMarkedWorkSheet ? parentSheetManifest?.sheet : manifest.sheet
        let cacheOwnerID = isMarkedWorkSheet ? (parentSheetDocument?.id ?? document.id) : document.id
        guard let sourcePDF, let regions = sourceSheet?.questions.first(where: { $0.number == number })?.regions,
              !regions.isEmpty else { return nil }
        let key = "\(cacheOwnerID.uuidString)|\(number)|full|\(regions.map(\.page))" as NSString
        if let cached = Self.cropCache.object(forKey: key) { return cached }
        let pages = Array(Set(regions.map(\.page))).sorted()
        let full = pages.compactMap { p -> QuestionRegion? in
            guard let page = sourcePDF.page(at: p) else { return nil }
            let b = page.bounds(for: .mediaBox)
            return QuestionRegion(page: p, rect: Rect(x: 0, y: 0, width: b.width, height: b.height))
        }
        guard let image = QuestionImageRenderer.render(regions: full, from: sourcePDF) else { return nil }
        Self.cropCache.setObject(image, forKey: key)
        return image
    }

    /// The question as an image cropped from the sheet (or from the parent `.exampleSheet` when peeking on a Marked script).
    func questionImage(for number: Int) -> UIImage? {
        _ = layoutRevision
        if let cached = questionImages[number] { return cached }
        let sourcePDF = isMarkedWorkSheet ? parentSheetPDF : questionsPDF
        let sourceSheet = isMarkedWorkSheet ? parentSheetManifest?.sheet : manifest.sheet
        let cacheOwnerID = isMarkedWorkSheet ? (parentSheetDocument?.id ?? document.id) : document.id
        guard let sourcePDF,
              let regions = sourceSheet?.questions.first(where: { $0.number == number })?.regions,
              !regions.isEmpty else { return nil }
        let key = "\(cacheOwnerID.uuidString)|\(number)|crop|\(regions.hashValue)" as NSString
        if let cached = Self.cropCache.object(forKey: key) {
            questionImages[number] = cached
            return cached
        }
        guard let image = QuestionImageRenderer.render(regions: regions, from: sourcePDF) else { return nil }
        Self.cropCache.setObject(image, forKey: key)
        questionImages[number] = image
        return image
    }

    var viewedQuestionIndex: Int? {
        guard let q = viewedQuestion else { return nil }
        return questions.firstIndex { $0.number == q }
    }

    func nextQuestion() { stepQuestion(by: 1) }
    func previousQuestion() { stepQuestion(by: -1) }

    private func stepQuestion(by delta: Int) {
        guard let index = viewedQuestionIndex, questions.indices.contains(index + delta) else { return }
        goToQuestion(questions[index + delta].number)
    }

    /// Shows question `number` in the header, and scrolls the canvas (for Marked scripts) or reference pane to it.
    /// In the per-question format the canvas switches to that question's pages; in Print format the pages stay.
    func goToQuestion(_ number: Int) {
        guard hasQuestionNavigation, questions.contains(where: { $0.number == number }) else { return }
        if isMarkedWorkSheet {
            viewedQuestion = number
            if let target = canvasTarget(forMarkedQuestion: number) {
                canvasController.scrollTo(pageIndex: target.pageIndex, topY: target.topY, animated: true)
            }
            if let parentPDF = parentSheetPDF, referencePDF === parentPDF,
               let parentStart = parentSheetManifest?.sheet?.layout?.start(of: number) {
                referenceTarget = ReferenceTarget(pageIndex: parentStart.page, topY: parentStart.y)
            }
            workingRevision &+= 1
            var sheet = manifest.sheet ?? ExampleSheetInfo()
            sheet.lastQuestion = number
            manifest.sheet = sheet
            manifestDirty = true
            Task { await flush() }
            return
        }
        if isPastPaper { syncTimerForQuestion(number) }
        viewedQuestion = number
        if let start = layout?.start(of: number) {
            referenceTarget = ReferenceTarget(pageIndex: start.page, topY: start.y)
        }
        switch sheetFormat {
        case .perQuestion:
            pendingQuestion = number
            guard !isSwitching else { return }
            isSwitching = true
            Task { await drainQuestionSwitches() }
        case .print:
            var sheet = manifest.sheet ?? ExampleSheetInfo()
            sheet.lastQuestion = number
            manifest.sheet = sheet
            manifestDirty = true
            Task { await flush() }
        case nil:
            break
        }
    }

    /// Switches the canvas to the question asked for last (taps made while a switch runs are folded into one).
    private func drainQuestionSwitches() async {
        while let number = pendingQuestion {
            pendingQuestion = nil
            await saveInk()
            commitShownRun()
            viewedQuestion = number
            installShownRun()
            if let window = DirtyPageTracker.lazyWindow(around: 0, totalPages: manifest.pages.count) {
                await loadDrawingsFromDisk(forPageIDs: window.map { manifest.pages[$0].id }, mergeOntoCanvas: false)
            }
            currentPageIndex = 0
            reloadCanvas(drawings: shownDrawings(), scrollTo: 0)
            updateHasPerQuestionInk()
            workingRevision &+= 1
            var sheet = manifest.sheet ?? ExampleSheetInfo()
            sheet.lastQuestion = number
            manifest.sheet = sheet
            manifestDirty = true
            await flush()
        }
        isSwitching = false
    }

    /// Chooses (or changes) how this sheet is answered. Each format keeps its own pages, so nothing is lost.
    func setFormat(_ format: AnswerFormat) {
        guard isExampleSheet, phase == .ready, format != sheetFormat else { return }
        Task { await switchFormat(format) }
    }

    private func switchFormat(_ format: AnswerFormat) async {
        if sheetFormat != nil {
            await saveInk()
            commitShownRun()
        }
        sheetFormat = format
        var sheet = manifest.sheet ?? ExampleSheetInfo()
        sheet.format = format
        manifest.sheet = sheet
        installShownRun()
        if let window = DirtyPageTracker.lazyWindow(around: 0, totalPages: manifest.pages.count) {
            await loadDrawingsFromDisk(forPageIDs: window.map { manifest.pages[$0].id }, mergeOntoCanvas: false)
        }
        currentPageIndex = 0
        reloadCanvas(drawings: shownDrawings(), scrollTo: 0)
        updateHasPerQuestionInk()
        workingRevision &+= 1
        manifestDirty = true
        await flush()
    }

    /// True when per-question answers exist that the Print run could start from.
    /// Pure read of cached state: zero `splitDrawing()` and zero state mutation inside `View.body`.
    var canCopyAnswersToPrint: Bool {
        guard isExampleSheet, sheetFormat != nil else { return false }
        return hasPerQuestionInk
    }

    private func updateHasPerQuestionInk() {
        guard isExampleSheet else {
            hasPerQuestionInk = false
            return
        }
        if sheetFormat == .perQuestion, !canvasController.pagesWithInk().isEmpty {
            hasPerQuestionInk = true
            return
        }
        let shownIDs: Set<UUID> = sheetFormat == .perQuestion ? Set(manifest.pages.map(\.id)) : []
        hasPerQuestionInk = runs.questionPages.contains { page in
            if shownIDs.contains(page.id) { return false }
            if loadedDrawingPageIDs.contains(page.id) {
                return !(savedDrawings[page.id]?.strokes.isEmpty ?? true)
            }
            return existingInkFiles.contains(LibraryLayout.pageInkFileName(pageID: page.id))
        }
    }

    /// Copies the per-question answers, in question order without their unused trailing pages, into the Print
    /// run (after anything already written there). The per-question pages are left as they are.
    func copyAnswersToPrint() {
        guard isExampleSheet, phase == .ready else { return }
        Task { await performCopyAnswersToPrint() }
    }

    private func performCopyAnswersToPrint() async {
        await saveInk()
        await ensureAllDrawingsLoaded()
        commitShownRun()
        let drawings = savedDrawings
        let order = SheetExportPlanner.order(questions: manifest.sheet?.questionOrder ?? [], pages: runs.questionPages)
        let result = runs.concatenatedForPrint(order: order) { !(drawings[$0]?.strokes.isEmpty ?? true) }
        var writes: [(UUID, Data)] = []
        for page in result.pages {
            loadedDrawingPageIDs.insert(page.id)
            if let source = result.sources[page.id], let drawing = drawings[source] {
                savedDrawings[page.id] = drawing
                existingInkFiles.insert(LibraryLayout.pageInkFileName(pageID: page.id))
                writes.append((page.id, drawing.dataRepresentation()))
            }
        }
        let printHasInk = runs.printPages.contains { !(drawings[$0.id]?.strokes.isEmpty ?? true) }
        runs.printPages = printHasInk ? runs.printPages + result.pages : result.pages
        if let store = library.fileStore {
            for (id, data) in writes {
                let url = document.pagesURL.appendingPathComponent(LibraryLayout.pageInkFileName(pageID: id))
                do { try await store.writeData(data, to: url) } catch {
                    AppLog.shared.error("Copying answers into the print pages failed: \(error.localizedDescription)")
                }
            }
        }
        if sheetFormat == .print {
            installShownRun()
            reloadCanvas(drawings: shownDrawings(), scrollTo: 0)
        }
        manifestDirty = true
        await flush()
    }

    // MARK: Correcting the questions by hand

    /// Applies an edit to the sheet's questions (add, move or remove a split, detect again) to the whole document,
    /// then puts the canvas back as it was. Statuses and written answers follow their questions.
    private func applySheetEdit(_ edit: (inout DocumentManifest) -> Void) async {
        guard hasQuestionNavigation, phase == .ready else { return }
        if isMarkedWorkSheet {
            await saveInk()
            var updated = manifest
            var info = updated.sheet ?? ExampleSheetInfo()
            info.lastQuestion = viewedQuestion
            updated.sheet = info
            edit(&updated)
            manifest.sheet = updated.sheet
            // Keep `manifest.pages` intact (full Marked PDF + any inserted correction pages); never run SheetRuns!
            let order = manifest.sheet?.questionOrder ?? []
            if let last = manifest.sheet?.lastQuestion, order.contains(last) {
                viewedQuestion = last
            } else {
                viewedQuestion = order.first
            }
            questionImages = [:]
            layoutRevision += 1
            manifestDirty = true
            await flush()
            return
        }
        await saveInk()
        var disk = manifestForDisk()
        var info = disk.sheet ?? ExampleSheetInfo()
        info.lastQuestion = viewedQuestion
        disk.sheet = info
        edit(&disk)
        manifest.sheet = disk.sheet
        runs = SheetRuns(manifest: disk)
        runs.normalise(order: disk.sheet?.questionOrder ?? [])
        viewedQuestion = disk.sheet?.lastQuestion
        manifest.pastPaperMeta = disk.pastPaperMeta
        if isPastPaper {
            syncTimerForQuestion(viewedQuestion)
        }
        questionImages = [:]
        layoutRevision += 1
        if sheetFormat != nil {
            installShownRun()
            if let window = DirtyPageTracker.lazyWindow(around: 0, totalPages: manifest.pages.count) {
                await loadDrawingsFromDisk(forPageIDs: window.map { manifest.pages[$0].id }, mergeOntoCanvas: false)
            }
            currentPageIndex = 0
            reloadCanvas(drawings: shownDrawings(), scrollTo: 0)
        }
        updateHasPerQuestionInk()
        manifestDirty = true
        await flush()
    }

    func addQuestionStart(page: Int, y: Double) async -> Int? {
        var added: Int?
        await applySheetEdit { added = $0.insertQuestionStart(page: page, y: y) }
        return added
    }

    func moveQuestionStart(number: Int, toY y: Double) async {
        await applySheetEdit { _ = $0.moveQuestionStart(number: number, toY: y) }
    }

    func removeQuestionStart(number: Int) async {
        await applySheetEdit { _ = $0.removeQuestionStart(number: number) }
    }

    /// True if the owner has written any strokes on answer pages for `question`.
    func hasInk(forQuestion number: Int) -> Bool {
        let drawings = currentDrawings()
        var candidatePages = runs.pages(forQuestion: number)
        if sheetFormat == .perQuestion, canvasQuestion == number {
            candidatePages += manifest.pages
        }
        return candidatePages.contains { !(drawings[$0.id]?.strokes.isEmpty ?? true) }
    }

    /// Commits explicit question bands from `QuestionEditorSheet` in one batch.
    func commitBands(_ bands: [QuestionBand],
                     source: DetectionSource,
                     renumberMap: [Int: Int] = [:],
                     deletedMergeTargets: [Int: Int] = [:],
                     deletedNumbers: Set<Int> = []) async {
        aiDetectTask?.cancel()
        await applySheetEdit {
            $0.applyBands(bands, source: source, renumberMap: renumberMap,
                          deletedMergeTargets: deletedMergeTargets, deletedNumbers: deletedNumbers)
        }
        // Remap non-Tripos `q<N>` chat/attempt/theory files safely with two-phase staging.
        if resolvedTriposPaper == nil, let storage = questionWorkspaceStorage {
            await storage.remapSheetQuestions(renumberMap: renumberMap, deletedNumbers: deletedNumbers)
            await preloadQuestionWorkspaceIndex()
        }
    }

    /// Runs AI auto-detection on the VPS when configured, falling back gracefully to the improved local detector.
    /// Returns draft bands for `QuestionEditorSheet` so the owner can review or undo before tapping Done.
    func autoDetectDraftBands() async -> (bands: [QuestionBand], source: DetectionSource, message: String) {
        guard let questionsPDF else { return ([], .local, "The sheet PDF isn't available.") }
        aiDetectTask?.cancel()
        isDetectingQuestions = true
        defer { isDetectingQuestions = false }

        let localLayout = SheetQuestionDetector.detect(pages: SheetPDFReader.pageTexts(of: questionsPDF))
        let pageBands = isMarkedWorkSheet
            ? normalizedPageBandsForQuestionsPDF()
            : (localLayout.pages.isEmpty ? (layout?.pages ?? []) : localLayout.pages)

        if VPSConnection.shared.isConfigured,
           let pdfData = questionsPDFData,
           let client = try? VPSConnection.shared.makeClient() {
            let filename = document.fileURL.lastPathComponent
            let mode: String? = isMarkedWorkSheet ? "handwritten_script" : nil
            let expected = expectedQuestionsHint
            let timeout: TimeInterval = isMarkedWorkSheet ? 90 : 45
            let rendered = await Task.detached(priority: .userInitiated) {
                QuestionImageRenderer.renderPagesForDetection(pdfData: pdfData)
            }.value
            if !rendered.isEmpty {
                do {
                    let response = try await client.detectSheetQuestions(
                        filename: filename,
                        pages: rendered,
                        mode: mode,
                        expectedQuestions: expected,
                        timeout: timeout
                    )
                    let aiLayout = response.toSheetLayout(pageBands: pageBands)
                    let aiBands = aiLayout.resolvedBands
                    if !aiBands.isEmpty {
                        return (aiBands, .ai, "Found \(aiBands.count) question\(aiBands.count == 1 ? "" : "s") with Antigravity.")
                    }
                } catch {
                    AppLog.shared.info("\(document.title): AI auto-detect fell back to local (\(error.localizedDescription))")
                }
            }
        }

        let localBands = localLayout.resolvedBands
        if localBands.isEmpty {
            return ([], .local, "No questions found automatically — drag on the page to select them.")
        }
        return (localBands, .local, "Found \(localBands.count) question\(localBands.count == 1 ? "" : "s").")
    }

    /// Detects the questions again from the PDF's text (or AI). Statuses and answers of questions with the same number stay.
    func findQuestionsAgain() async {
        guard let questionsPDF else { return }
        let layout = SheetQuestionDetector.detect(pages: SheetPDFReader.pageTexts(of: questionsPDF))
        await applySheetEdit { $0.applyDetectedLayout(layout) }
    }

    /// For a sheet whose text couldn't be read: adds the next question without a place on the PDF.
    func addQuestionWithoutRegion() async {
        await applySheetEdit { m in
            var sheet = m.sheet ?? ExampleSheetInfo()
            let next = (sheet.questions.map(\.number).max() ?? 0) + 1
            sheet.ensureQuestions(count: next)
            m.sheet = sheet
        }
    }

    // MARK: Theory flashcards payload

    /// Prepares cropped question image (for one question) or up to 8 sheet pages (for the whole sheet)
    /// plus extracted text fallback for `POST /v1/sheets/theory-cards` and offline matching.
    func theoryRequestPayload(forQuestion questionNumber: Int?) async -> (pages: [VPSSheetTheoryPage], extractedText: String?) {
        let fallbackText: String? = {
            guard let pdf = questionsPDF else { return nil }
            if let q = questionNumber,
               let regions = manifest.sheet?.questions.first(where: { $0.number == q })?.regions,
               !regions.isEmpty {
                let pageIndices = Array(Set(regions.map(\.page))).sorted()
                let joined = pageIndices.compactMap { pdf.page(at: $0)?.string }.joined(separator: "\n")
                let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : String(trimmed.prefix(4000))
            }
            let maxPages = min(pdf.pageCount, QuestionImageRenderer.maxTheoryPages)
            let joined = (0..<maxPages).compactMap { pdf.page(at: $0)?.string }.joined(separator: "\n")
            let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(8000))
        }()

        if let q = questionNumber, let crop = questionImage(for: q),
           let page = QuestionImageRenderer.jpegTheoryPage(from: crop) {
            return ([page], fallbackText)
        }

        if let pdfData = questionsPDFData {
            let pages = await Task.detached(priority: .userInitiated) {
                QuestionImageRenderer.renderPagesForTheory(pdfData: pdfData)
            }.value
            return (pages, fallbackText)
        }
        return ([], fallbackText)
    }

    // MARK: Past paper exam timer, Tripos grading & metadata

    func toggleExamTimer() {
        guard isPastPaper, let q = currentQuestion else { return }
        if examTimerRunning {
            pauseExamTimer(persist: true)
        } else {
            startExamTimer(for: q)
        }
    }

    private func startExamTimer(for question: Int) {
        timerQuestion = question
        let saved = manifest.pastPaperMeta?.elapsedSeconds(for: question) ?? 0
        timerBaseSeconds = saved
        activeQuestionElapsedSeconds = saved
        timerStartedAt = Date()
        examTimerRunning = true
        // Strict timed exam guard: immediately close Question AI and restore distraction-free Pencil mode.
        showQuestionAI = false
        canvasController.yieldsFirstResponderToTextEntry = false
        canvasController.activateToolPicker()
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.examTimerRunning, let start = self.timerStartedAt else { break }
                self.activeQuestionElapsedSeconds = self.timerBaseSeconds + max(0, Int(Date().timeIntervalSince(start)))
                ticks += 1
                if ticks % 15 == 0 {
                    self.commitActiveTimerElapsed(to: self.timerQuestion)
                    await self.saveManifest()
                }
            }
        }
    }

    func pauseExamTimer(persist: Bool = true) {
        guard isPastPaper else { return }
        if examTimerRunning {
            commitActiveTimerElapsed(to: timerQuestion)
        }
        timerTask?.cancel()
        timerTask = nil
        examTimerRunning = false
        timerStartedAt = nil
        if let q = timerQuestion {
            let saved = manifest.pastPaperMeta?.elapsedSeconds(for: q) ?? 0
            timerBaseSeconds = saved
            activeQuestionElapsedSeconds = saved
        }
        if persist && manifestDirty {
            Task { await flush() }
        }
    }

    func resetExamTimer() {
        guard isPastPaper, let q = currentQuestion else { return }
        timerTask?.cancel()
        timerTask = nil
        examTimerRunning = false
        timerStartedAt = nil
        timerQuestion = q
        timerBaseSeconds = 0
        activeQuestionElapsedSeconds = 0
        var meta = manifest.pastPaperMeta ?? PastPaperMeta()
        meta.setElapsedSeconds(0, for: q)
        manifest.pastPaperMeta = meta
        manifestDirty = true
        Task { await flush() }
    }

    private func commitActiveTimerElapsed(to question: Int?) {
        guard isPastPaper, let q = question else { return }
        let liveSeconds: Int
        if examTimerRunning, let start = timerStartedAt {
            liveSeconds = timerBaseSeconds + max(0, Int(Date().timeIntervalSince(start)))
        } else {
            liveSeconds = activeQuestionElapsedSeconds
        }
        activeQuestionElapsedSeconds = liveSeconds
        var meta = manifest.pastPaperMeta ?? PastPaperMeta()
        if meta.elapsedSeconds(for: q) != liveSeconds {
            meta.setElapsedSeconds(liveSeconds, for: q)
            manifest.pastPaperMeta = meta
            manifestDirty = true
            if let paperID = triposContext?.paperID {
                triposBank?.syncQuestionFromEditor(paperID: paperID, questionNumber: q, elapsedSeconds: liveSeconds)
            }
        }
    }

    private func syncTimerForQuestion(_ newQuestion: Int?) {
        guard isPastPaper else { return }
        if timerQuestion == newQuestion {
            if !examTimerRunning {
                let saved = newQuestion.map { manifest.pastPaperMeta?.elapsedSeconds(for: $0) ?? 0 } ?? 0
                timerBaseSeconds = saved
                activeQuestionElapsedSeconds = saved
            }
            return
        }
        let wasRunning = examTimerRunning
        if wasRunning {
            commitActiveTimerElapsed(to: timerQuestion)
        }
        timerQuestion = newQuestion
        let saved = newQuestion.map { manifest.pastPaperMeta?.elapsedSeconds(for: $0) ?? 0 } ?? 0
        timerBaseSeconds = saved
        activeQuestionElapsedSeconds = saved
        if wasRunning, let q = newQuestion {
            startExamTimer(for: q)
        } else {
            timerTask?.cancel()
            timerTask = nil
            examTimerRunning = false
            timerStartedAt = nil
        }
    }

    func triposGrade(of question: Int) -> TriposGrade? {
        manifest.pastPaperMeta?.grade(for: question)
    }

    func setTriposGrade(_ grade: TriposGrade?, for question: Int) {
        guard isPastPaper else { return }
        // Self-grading a question naturally stops an active per-question exam timer and unlocks AI debriefing.
        if grade != nil && examTimerRunning {
            pauseExamTimer(persist: false)
        }
        var meta = manifest.pastPaperMeta ?? PastPaperMeta()
        meta.setGrade(grade, for: question)
        manifest.pastPaperMeta = meta

        // Keep question completion status naturally in sync with Tripos self-grading.
        var sheet = manifest.sheet ?? ExampleSheetInfo()
        if let grade {
            switch grade {
            case .alpha:
                sheet.setStatus(.done, for: question)
            case .stuck:
                sheet.setStatus(.stuck, for: question)
            case .beta, .partial:
                if sheet.status(of: question) == .notStarted {
                    sheet.setStatus(.attempted, for: question)
                }
            }
            manifest.sheet = sheet
        }
        manifestDirty = true
        if let paperID = triposContext?.paperID {
            triposBank?.syncQuestionFromEditor(
                paperID: paperID,
                questionNumber: question,
                status: manifest.sheet?.status(of: question),
                grade: .some(grade)
            )
        }
        Task { await flush() }
    }

    // MARK: Full Mock 3-hour exam timer (Tripos Bank)

    func toggleMockTimer() {
        guard isFullMockMode else { return }
        if mockTimerRunning {
            pauseMockTimer(persist: true)
        } else {
            startMockTimer()
        }
    }

    func startMockTimer() {
        guard isFullMockMode else { return }
        mockTimerBaseSeconds = mockElapsedSeconds
        mockTimerStartedAt = Date()
        mockTimerRunning = true
        showQuestionAI = false
        canvasController.yieldsFirstResponderToTextEntry = false
        mockTimerTask?.cancel()
        mockTimerTask = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.mockTimerRunning, let start = self.mockTimerStartedAt else { break }
                self.mockElapsedSeconds = self.mockTimerBaseSeconds + max(0, Int(Date().timeIntervalSince(start)))
                ticks += 1
                if ticks % 15 == 0 {
                    self.commitMockTimerElapsed()
                }
            }
        }
    }

    func pauseMockTimer(persist: Bool = true) {
        guard isFullMockMode else { return }
        if mockTimerRunning {
            commitMockTimerElapsed()
        }
        mockTimerTask?.cancel()
        mockTimerTask = nil
        mockTimerRunning = false
        mockTimerStartedAt = nil
        if persist {
            Task { await flush() }
        }
    }

    func resetMockTimer() {
        guard isFullMockMode else { return }
        mockTimerTask?.cancel()
        mockTimerTask = nil
        mockTimerRunning = false
        mockTimerStartedAt = nil
        mockTimerBaseSeconds = 0
        mockElapsedSeconds = 0
        mockCompleted = false
        showQuestionAI = false
    }

    private func commitMockTimerElapsed() {
        guard let paperID = triposContext?.paperID else { return }
        if mockTimerRunning, let start = mockTimerStartedAt {
            mockElapsedSeconds = mockTimerBaseSeconds + max(0, Int(Date().timeIntervalSince(start)))
        }
        triposBank?.updateMockElapsedSeconds(mockElapsedSeconds, for: paperID)
    }

    func finishFullMock(unlockPaper: Bool) {
        guard let paperID = triposContext?.paperID else { return }
        pauseMockTimer(persist: false)
        commitMockTimerElapsed()
        mockCompleted = true
        triposBank?.markMockCompleted(paperID: paperID, elapsedSeconds: mockElapsedSeconds, unlockPaper: unlockPaper)
        Task { await flush() }
    }

    // MARK: Live Handwritten Working Summary & Deduplicated Snapshot Capture

    /// Zero-bitmap `< 0.1 ms` stroke & inked-page count for the live working pill above the AI composer.
    func workingInkSummary(forQuestion questionNumber: Int) -> WorkingInkSummary {
        _ = workingRevision
        let pages = workingPages(forQuestion: questionNumber)
        guard !pages.isEmpty else { return .empty }
        let drawings = currentDrawings()
        var strokes = 0
        var inkedPages = 0
        for page in pages {
            if let d = drawings[page.id], !d.strokes.isEmpty {
                strokes += d.strokes.count
                inkedPages += 1
            }
        }
        return WorkingInkSummary(strokeCount: strokes, pageCount: inkedPages)
    }

    private func workingPages(forQuestion questionNumber: Int) -> [Page] {
        if isMarkedWorkSheet {
            if let regions = manifest.sheet?.questions.first(where: { $0.number == questionNumber })?.regions, !regions.isEmpty {
                let pdfPageIndices = Set(regions.map(\.page))
                let matched = manifest.pages.filter { page in
                    if case .pdf(_, let p) = page.background, pdfPageIndices.contains(p) { return true }
                    return page.question == questionNumber
                }
                if !matched.isEmpty { return matched }
            }
            let tagged = manifest.pages.filter { $0.question == questionNumber }
            if !tagged.isEmpty { return tagged }
            if manifest.pages.indices.contains(currentPageIndex) {
                let lo = max(0, currentPageIndex - 1)
                let hi = min(manifest.pages.count - 1, currentPageIndex + 1)
                return Array(manifest.pages[lo...hi])
            }
            return manifest.pages
        }
        if sheetFormat == .perQuestion {
            if canvasQuestion == questionNumber {
                return manifest.pages
            }
            return runs.pages(forQuestion: questionNumber)
        }
        if manifest.pages.indices.contains(currentPageIndex) {
            let lo = max(0, currentPageIndex - 1)
            let hi = min(manifest.pages.count - 1, currentPageIndex + 1)
            return Array(manifest.pages[lo...hi])
        }
        return manifest.pages
    }

    /// Computes SHA-256 fingerprint of the student's inked pages for `questionNumber` and renders a
    /// white-paper light-mode JPEG (`maxSide = 1800 px`, quality `0.84`) for `POST /v1/sheets/question-chat`.
    func captureWorkingSnapshot(forQuestion questionNumber: Int) -> WorkingSnapshot? {
        let drawings = currentDrawings()
        let pagesToInspect = workingPages(forQuestion: questionNumber)

        var hasher = SHA256()
        var pageImages: [UIImage] = []
        var totalStrokes = 0
        let maxSide: CGFloat = 1800

        for page in pagesToInspect {
            guard let drawing = drawings[page.id], !drawing.strokes.isEmpty else { continue }
            hasher.update(data: drawing.dataRepresentation())
            let pageRect = CGRect(x: 0, y: 0, width: page.size.width, height: page.size.height)
            let bounds = pageRect.union(drawing.bounds.insetBy(dx: -28, dy: -28))
            guard bounds.width > 1, bounds.height > 1 else { continue }
            totalStrokes += drawing.strokes.count
            let scale = min(2.0, max(0.35, maxSide / max(bounds.width, bounds.height)))
            var rendered = UIImage()
            UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                rendered = drawing.image(from: bounds, scale: scale)
            }
            pageImages.append(rendered)
            if pageImages.count >= 4 { break }
        }

        guard !pageImages.isEmpty else { return nil }
        let fingerprint = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let gap: CGFloat = 16
        let width = pageImages.map(\.size.width).max() ?? 1
        let height = pageImages.reduce(CGFloat(0)) { $0 + $1.size.height } + gap * CGFloat(max(0, pageImages.count - 1))
        let scaleDown = min(1.0, maxSide / max(width, height))
        let targetSize = CGSize(width: max(1, (width * scaleDown).rounded()), height: max(1, (height * scaleDown).rounded()))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let composite = UIGraphicsImageRenderer(size: targetSize, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))
            var y: CGFloat = 0
            for img in pageImages {
                let w = img.size.width * scaleDown
                let h = img.size.height * scaleDown
                img.draw(in: CGRect(x: (targetSize.width - w) / 2, y: y, width: w, height: h))
                y += h + gap * scaleDown
            }
        }

        guard let jpeg = composite.jpegData(compressionQuality: 0.84) else { return nil }
        return WorkingSnapshot(
            jpegData: jpeg,
            fingerprint: fingerprint,
            strokeCount: totalStrokes,
            pageCount: pageImages.count,
            preview: composite
        )
    }

    // MARK: Socratic Hint Canvas Snapshot & Prepare Solutions

    /// Renders the student's current handwritten partial working for the active question/page onto white paper
    /// as PNG data (light-mode ink, full pages stacked across inked pages, capped to ~1800 px max dimension).
    func captureCurrentWorkingPNG() -> (data: Data, mediaType: String, strokeCount: Int, pageCount: Int)? {
        let drawings = currentDrawings()
        let pagesToInspect: [Page]
        if sheetFormat == .perQuestion {
            pagesToInspect = manifest.pages
        } else if manifest.pages.indices.contains(currentPageIndex) {
            let lo = max(0, currentPageIndex - 1)
            let hi = min(manifest.pages.count - 1, currentPageIndex + 1)
            pagesToInspect = Array(manifest.pages[lo...hi])
        } else {
            pagesToInspect = manifest.pages
        }

        var pageImages: [UIImage] = []
        var totalStrokes = 0
        let maxSide: CGFloat = 1800

        for page in pagesToInspect {
            guard let drawing = drawings[page.id], !drawing.strokes.isEmpty else { continue }
            // Full page (never tight-cropped to the ink) plus any ink that strays outside it.
            let pageRect = CGRect(x: 0, y: 0, width: page.size.width, height: page.size.height)
            let bounds = pageRect.union(drawing.bounds.insetBy(dx: -28, dy: -28))
            guard bounds.width > 1, bounds.height > 1 else { continue }
            totalStrokes += drawing.strokes.count
            let scale = min(2.0, max(0.35, maxSide / max(bounds.width, bounds.height)))
            var rendered = UIImage()
            UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                rendered = drawing.image(from: bounds, scale: scale)
            }
            pageImages.append(rendered)
            if pageImages.count >= 4 { break }
        }

        guard !pageImages.isEmpty else { return nil }
        let gap: CGFloat = 16
        let width = pageImages.map(\.size.width).max() ?? 1
        let height = pageImages.reduce(CGFloat(0)) { $0 + $1.size.height } + gap * CGFloat(max(0, pageImages.count - 1))
        let scaleDown = min(1.0, maxSide / max(width, height))
        let targetSize = CGSize(width: max(1, (width * scaleDown).rounded()), height: max(1, (height * scaleDown).rounded()))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let composite = UIGraphicsImageRenderer(size: targetSize, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))
            var y: CGFloat = 0
            for img in pageImages {
                let w = img.size.width * scaleDown
                let h = img.size.height * scaleDown
                img.draw(in: CGRect(x: (targetSize.width - w) / 2, y: y, width: w, height: h))
                y += h + gap * scaleDown
            }
        }

        if let png = composite.pngData(), png.count <= 4 * 1024 * 1024 {
            return (png, "image/png", totalStrokes, pageImages.count)
        }
        if let jpeg = composite.jpegData(compressionQuality: 0.85) {
            return (jpeg, "image/jpeg", totalStrokes, pageImages.count)
        }
        return nil
    }

    /// Quietly checks `GET /v1/sheets/solutions-status` so the toolbar/menu can show whether cached solutions exist.
    private func scheduleSolutionsStatusCheck() {
        guard VPSConnection.shared.isConfigured,
              let client = try? VPSConnection.shared.makeClient() else { return }
        let filename = document.fileURL.lastPathComponent
        let hash = sheetHash
        let courseIDStr = course?.id.uuidString

        solutionsTask?.cancel()
        solutionsTask = Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await client.sheetSolutionsStatus(filename: filename, sheetHash: hash, courseId: courseIDStr)
                guard !Task.isCancelled else { return }
                if res.isReady {
                    self.solutionsStatus = .ready(questionCount: res.questionCount)
                } else if res.isRunning {
                    self.solutionsStatus = .preparing(jobId: res.jobId)
                    await self.pollSolutionsUntilReady(client: client, filename: filename, hash: hash, courseId: courseIDStr)
                } else {
                    self.solutionsStatus = .missing
                }
            } catch {
                // Silent if offline or server predates Phase 2A.
            }
        }
    }

    /// Triggers `POST /v1/sheets/prepare-solutions` in the background so future Theory Cards, Hints, and Attempt Checks are fast.
    func prepareSolutionsInBackground(force: Bool = false) {
        guard isExampleSheet else { return }
        guard VPSConnection.shared.isConfigured,
              let client = try? VPSConnection.shared.makeClient() else {
            solutionsStatus = .failed("Configure the VPS server in Settings first.")
            return
        }

        let filename = document.fileURL.lastPathComponent
        let hash = sheetHash
        let courseIDStr = course?.id.uuidString
        let docRelPath: String? = library.fileStore.map { store in
            let fullRel = store.relativePath(of: document.fileURL)
            if let course = course, fullRel.hasPrefix(course.folder + "/") {
                return String(fullRel.dropFirst(course.folder.count + 1))
            }
            return fullRel
        }
        let pdfData = questionsPDFData
        let qNumbers = questions.map(\.number)
        let extractedText: String? = {
            guard let pdf = questionsPDF else { return nil }
            let count = min(pdf.pageCount, 12)
            let text = (0..<count).compactMap { pdf.page(at: $0)?.string }.joined(separator: "\n")
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(35_000))
        }()

        solutionsStatus = .preparing(jobId: nil)
        solutionsTask?.cancel()
        solutionsTask = Task { [weak self] in
            guard let self else { return }
            var renderedPages: [VPSSheetTheoryPage] = []
            if let pdfData {
                renderedPages = await Task.detached(priority: .userInitiated) {
                    QuestionImageRenderer.renderPagesForTheory(pdfData: pdfData, maxPages: 12)
                }.value
            }
            guard !Task.isCancelled else { return }
            do {
                let res = try await client.prepareSheetSolutions(
                    filename: filename,
                    pages: renderedPages,
                    sheetHash: hash,
                    courseId: courseIDStr,
                    documentPath: docRelPath,
                    questionText: extractedText,
                    questionNumbers: qNumbers.isEmpty ? nil : qNumbers,
                    force: force
                )
                guard !Task.isCancelled else { return }
                if res.isReady {
                    self.solutionsStatus = .ready(questionCount: res.questionCount ?? qNumbers.count)
                } else {
                    self.solutionsStatus = .preparing(jobId: res.jobId)
                    await self.pollSolutionsUntilReady(client: client, filename: filename, hash: hash, courseId: courseIDStr)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.solutionsStatus = .failed(error.localizedDescription)
                AppLog.shared.info("Prepare solutions failed for \(filename): \(error.localizedDescription)")
            }
        }
    }

    private func pollSolutionsUntilReady(client: VPSClient, filename: String, hash: String, courseId: String?) async {
        for _ in 0..<40 {
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            do {
                let res = try await client.sheetSolutionsStatus(filename: filename, sheetHash: hash, courseId: courseId)
                guard !Task.isCancelled else { return }
                if res.isReady {
                    solutionsStatus = .ready(questionCount: res.questionCount)
                    return
                } else if res.status == "failed" || res.status == "cancelled" {
                    solutionsStatus = .failed("Background preparation stopped (\(res.status)).")
                    return
                }
            } catch {
                // Keep waiting gently on transient errors.
            }
        }
    }

    func updatePastPaperMeta(year: Int?, paper: String?, section: String?) {
        guard isPastPaper else { return }
        var meta = manifest.pastPaperMeta ?? PastPaperMeta()
        meta.year = year
        let cleanPaper = paper?.trimmingCharacters(in: .whitespacesAndNewlines)
        meta.paper = (cleanPaper?.isEmpty ?? true) ? nil : cleanPaper
        let cleanSection = section?.trimmingCharacters(in: .whitespacesAndNewlines)
        meta.section = (cleanSection?.isEmpty ?? true) ? nil : cleanSection
        manifest.pastPaperMeta = meta
        manifestDirty = true
        Task { await flush() }
    }

    // MARK: Supo Hub Switcher & Reference pane

    struct SupoFamilyMember: Identifiable {
        var id: UUID { document.id }
        let document: DocumentSummary
        let shortLabel: String
        let icon: String
    }

    struct SupoFamilyInfo {
        let groupTitle: String
        let currentBadge: String
        let currentIcon: String
        let blueprint: SupoGroupBlueprint
        let members: [SupoFamilyMember]
        let existingMarkedWork: DocumentSummary?
    }

    /// Resolves the supervision family (`Sheet ↔ Marked ↔ Supo Notes ↔ Attachments`) for the open document,
    /// when it is an `.exampleSheet` or a supervision companion `.courseDocument`.
    var supoFamily: SupoFamilyInfo? {
        guard let course else { return nil }
        let isSheet = document.kind == .exampleSheet
        let isCompanion = document.kind == .courseDocument && document.supoMeta != nil && document.supoMeta?.role != .courseHandout
        guard isSheet || isCompanion else { return nil }

        let sheets = library.documents(in: course, kind: .exampleSheet)
        let companions = library.documents(in: course, kind: .courseDocument).filter {
            guard let role = $0.supoMeta?.role else { return false }
            return role != .courseHandout
        }
        let all = sheets + companions
        let byID = Dictionary(safePairs: all.map { ($0.id, $0) })
        let descriptors = all.map { SupoDocDescriptor(id: $0.id, kind: $0.kind, title: $0.title, supoMeta: $0.supoMeta) }
        let groups = SupoGrouping.buildGroups(from: descriptors)
        guard let group = groups.first(where: { $0.allDocumentIDs.contains(document.id) }) else { return nil }

        var members: [SupoFamilyMember] = []
        if let sid = group.primarySheetID, let doc = byID[sid] {
            let label = group.sheetNumber.map { "Sheet \($0)" } ?? "Sheet"
            members.append(SupoFamilyMember(document: doc, shortLabel: label, icon: "list.number"))
        }
        let markedDoc = group.markedWorkID.flatMap { byID[$0] }
        if let doc = markedDoc {
            let isUnmarked = doc.supoMeta?.markedStage == .unmarkedSubmission
            members.append(SupoFamilyMember(
                document: doc,
                shortLabel: isUnmarked ? "Submission" : "Marked",
                icon: isUnmarked ? "arrow.up.circle" : "checkmark.seal"
            ))
        }
        let notesDocs = group.supoNotesIDs.compactMap { byID[$0] }
        for (idx, doc) in notesDocs.enumerated() {
            let label = notesDocs.count > 1 ? "Supo Notes \(idx + 1)" : "Supo Notes"
            members.append(SupoFamilyMember(document: doc, shortLabel: label, icon: "note.text"))
        }
        for aid in group.attachmentIDs {
            if let doc = byID[aid] {
                let label = SupoGrouping.trimmedAttachmentLabel(title: doc.title, groupTitle: group.title, courseName: course.name)
                members.append(SupoFamilyMember(document: doc, shortLabel: label, icon: "paperclip"))
            }
        }

        let currentMember = members.first(where: { $0.document.id == document.id })
        return SupoFamilyInfo(
            groupTitle: group.title,
            currentBadge: currentMember?.shortLabel ?? document.title,
            currentIcon: currentMember?.icon ?? "doc.text",
            blueprint: group,
            members: members,
            existingMarkedWork: markedDoc
        )
    }

    /// PDFs in the same course that can be shown beside the canvas (Supo siblings first, then notes/sheets/handouts/papers).
    var referenceCandidates: [DocumentSummary] {
        guard let course else { return [] }
        let siblingDocs = (supoFamily?.members.map(\.document) ?? []).filter { $0.id != document.id }
        let siblingIDs = Set(siblingDocs.map(\.id))
        let rest = (library.documents(in: course, kind: .lectureNotes)
                    + library.documents(in: course, kind: .exampleSheet)
                    + library.documents(in: course, kind: .courseDocument)
                    + library.documents(in: course, kind: .pastPaper))
            .filter { ($0.id != document.id || isExampleSheet) && !siblingIDs.contains($0.id) }
        return siblingDocs + rest
    }

    func openReference(_ candidate: DocumentSummary) async {
        if isExampleSheet, candidate.id == document.id, let questionsPDF {
            referencePDF = questionsPDF
            referenceTitle = "Questions"
            showReference = true
            return
        }
        guard let store = library.fileStore else { return }
        do {
            let data = try await store.readData(at: candidate.fileURL)
            referencePDF = PDFDocument(data: data)
            referenceTitle = candidate.title
            showReference = referencePDF != nil
        } catch {
            AppLog.shared.error("Couldn't open \(candidate.title) as a reference: \(error.localizedDescription)")
        }
    }

    // MARK: PDF Outline (#7)

    var supportsPDFOutline: Bool {
        document.kind == .lectureNotes || isExampleSheet || document.kind == .courseDocument
    }

    /// 0-based PDF page index of the currently visible page (if backed by a PDF).
    var currentPDFPageIndex: Int? {
        guard manifest.pages.indices.contains(currentPageIndex) else { return nil }
        if case .pdf(_, let pageIndex) = manifest.pages[currentPageIndex].background {
            return pageIndex
        }
        return nil
    }

    /// Jumps straight to a 0-based PDF page index (used by the PDF Outline drawer & Unified Search).
    func jumpToPDFPage(_ pdfPageIndex: Int) {
        if isExampleSheet {
            if let questionsPDF {
                referencePDF = questionsPDF
                referenceTitle = "Questions"
                showReference = true
                referenceTarget = ReferenceTarget(pageIndex: max(0, min(pdfPageIndex, max(0, questionsPDF.pageCount - 1))), topY: nil)
            }
            return
        }
        if let idx = manifest.pages.firstIndex(where: {
            if case .pdf(_, let p) = $0.background { return p == pdfPageIndex }
            return false
        }) {
            goToPage(idx)
            return
        }
        guard !manifest.pages.isEmpty else { return }
        goToPage(min(max(0, pdfPageIndex), manifest.pages.count - 1))
    }

    /// Loads the PDF's outline: checks cached `manifest.outline`, then local `PDFOutline` (instant!),
    /// then falls back to `POST /v1/docs/extract-outline` and caches the entries in `document.json`.
    func loadOutline(forceRefresh: Bool = false) async {
        guard supportsPDFOutline else { return }
        if !forceRefresh {
            if !outlineEntries.isEmpty { return }
            if let cached = manifest.outline, !cached.isEmpty {
                outlineEntries = cached
                return
            }
        }

        isLoadingOutline = true
        outlineError = nil
        defer { isLoadingOutline = false }

        // 1. Instant local PDFKit bookmark extraction.
        let localPDF: PDFDocument?
        if isExampleSheet {
            localPDF = questionsPDF
        } else if let store = library.fileStore, let data = try? await store.readData(at: document.fileURL) {
            localPDF = PDFDocument(data: data)
        } else {
            localPDF = nil
        }

        if !forceRefresh, let localPDF {
            let localEntries = Self.extractLocalPDFOutline(from: localPDF)
            if !localEntries.isEmpty {
                outlineEntries = localEntries
                if manifest.outline != localEntries {
                    manifest.outline = localEntries
                    manifestDirty = true
                    await saveManifest()
                }
                return
            }
        }

        // 2. Fallback to `POST /v1/docs/extract-outline` (caches in `manifest.outline` so it's one-time).
        do {
            let client = try VPSConnection.shared.makeClient()
            let relPath = "\(LibraryLayout.Shelf(kind: document.kind).rawValue)/\(document.fileURL.lastPathComponent)"
            let pageTexts: [String]? = localPDF.map { pdf in
                (0..<min(pdf.pageCount, 400)).map { pdf.page(at: $0)?.string ?? "" }
            }
            let response = try await client.extractDocumentOutline(
                courseId: document.courseID.uuidString,
                relativePath: relPath,
                pages: pageTexts,
                timeout: 30
            )
            outlineEntries = response.entries
            manifest.outline = response.entries
            manifestDirty = true
            await saveManifest()
        } catch {
            // If refresh failed but local bookmarks exist, still keep local bookmarks.
            if let localPDF {
                let localEntries = Self.extractLocalPDFOutline(from: localPDF)
                if !localEntries.isEmpty {
                    outlineEntries = localEntries
                    return
                }
            }
            outlineError = VPSError.from(error).userMessage
        }
    }

    private static func extractLocalPDFOutline(from pdf: PDFDocument) -> [DocumentOutlineEntry] {
        guard let root = pdf.outlineRoot else { return [] }
        var entries: [DocumentOutlineEntry] = []

        func walk(_ node: PDFOutline, level: Int) {
            for i in 0..<node.numberOfChildren {
                guard entries.count < 500, let child = node.child(at: i) else { continue }
                let rawTitle = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawTitle.isEmpty, let destPage = child.destination?.page {
                    let pageIdx = pdf.index(for: destPage)
                    if pageIdx != NSNotFound && pageIdx >= 0 {
                        entries.append(DocumentOutlineEntry(title: rawTitle, page: pageIdx, level: level))
                    }
                }
                if child.numberOfChildren > 0 {
                    walk(child, level: level + 1)
                }
            }
        }

        walk(root, level: 0)
        return entries
    }
}

extension EditorModel: InkCanvasControllerDelegate {
    func inkCanvasDrawingDidChange() {
        workingRevision &+= 1
        refreshUndoState()
        scheduleSave()
        scheduleAutoAppend()
    }

    func inkCanvasCurrentPageDidChange(_ index: Int) {
        currentPageIndex = index
    }

    func inkCanvasVisiblePagesDidChange(_ range: ClosedRange<Int>) {
        ensureDrawingsLoaded(forVisibleRange: range)
    }
}
