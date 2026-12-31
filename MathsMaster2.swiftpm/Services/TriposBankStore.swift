import Foundation
import Observation

/// Manages the Cambridge Tripos Past Paper Bank (`Past papers/tripos-bank.json`, read-only)
/// and the user's persistent mock-lock & attempt state (`Past papers/tripos-bank-state.json`).
///
/// iCloud safety:
/// - Never writes to `tripos-bank.json` (owned by `tools/fetch-tripos-papers.py`).
/// - Never overwrites an existing or evicted `tripos-bank-state.json` that failed to read.
/// - Merges any iCloud conflict copies of `tripos-bank-state.json` before trashing them.
@MainActor
@Observable
final class TriposBankStore {
    /// Deterministic sentinel course ID used when opening a Tripos paper that isn't linked to a user course yet.
    static let unassignedCourseID = UUID(uuidString: "00000000-0000-0000-0000-000000007719")!

    private(set) var bank: TriposBankFile? { didSet { revision &+= 1 } }
    private(set) var state: TriposBankState = TriposBankState() { didSet { revision &+= 1 } }
    /// Bumps whenever the bank or progress state changes (drives background re-filtering in the views).
    private(set) var revision = 0
    private(set) var loaded = false
    var lastError: String?

    @ObservationIgnored private weak var library: LibraryStore?
    @ObservationIgnored private var unreadableState = false

    var papers: [TriposPaper] { bank?.papers ?? [] }
    var hasBank: Bool { !(bank?.papers.isEmpty ?? true) }
    var allYears: [Int] { bank?.years.sorted(by: >) ?? [] }

    // MARK: Loading & Persistence

    func load(from library: LibraryStore) async {
        self.library = library
        guard let store = library.fileStore else { return }
        unreadableState = false
        lastError = nil

        // 1. Read `Past papers/tripos-bank.json` (read-only).
        let bankURL = store.url(LibraryLayout.triposBankFile)
        if await store.existsOrEvicted(bankURL) {
            do {
                bank = try await store.readJSON(TriposBankFile.self, at: bankURL)
            } catch {
                AppLog.shared.error("Couldn't read tripos-bank.json: \(error.localizedDescription)")
                lastError = "Couldn't read Past papers/tripos-bank.json yet. If it's in iCloud Drive, wait a moment and tap Reload."
                bank = nil
            }
        } else {
            bank = nil
        }

        // 2. Read `Past papers/tripos-bank-state.json` (user mock locks & attempt tracking).
        let stateURL = store.url(LibraryLayout.triposBankStateFile)
        var loadedState: TriposBankState
        if await store.existsOrEvicted(stateURL) {
            do {
                loadedState = try await store.readJSON(TriposBankState.self, at: stateURL)
            } catch {
                AppLog.shared.error("Couldn't read tripos-bank-state.json (refusing to overwrite): \(error.localizedDescription)")
                unreadableState = true
                lastError = "Couldn't read tripos-bank-state.json from iCloud yet. Wait a moment and try reloading."
                loaded = true
                return
            }
        } else {
            loadedState = TriposBankState()
        }

        // 3. Merge any iCloud conflict copies of `tripos-bank-state.json`, then trash them.
        var mergedConflict = false
        let pastPapersDir = store.url(LibraryLayout.triposPastPapersDir)
        let dirItems = (try? await store.listDirectory(pastPapersDir)) ?? []
        for item in dirItems where DeckMerge.isConflictCopy(fileName: item.lastPathComponent, of: LibraryLayout.triposBankStateFileName) {
            if let other = try? await store.readJSON(TriposBankState.self, at: item) {
                loadedState = TriposBankState.merge(loadedState, other)
                try? await store.moveToTrash(item)
                mergedConflict = true
            }
        }

        state = loadedState
        loaded = true
        if mergedConflict {
            await persistState()
        }
    }

    func reload() async {
        guard let library else { return }
        await load(from: library)
    }

    private func persistState() async {
        guard let store = library?.fileStore else { return }
        let stateURL = store.url(LibraryLayout.triposBankStateFile)

        if unreadableState {
            AppLog.shared.error("Refusing to overwrite tripos-bank-state.json: existing file failed to read")
            return
        }
        if !loaded, await store.existsOrEvicted(stateURL) {
            AppLog.shared.error("Refusing to overwrite tripos-bank-state.json before it has loaded")
            return
        }

        var payload = state
        payload.updatedAt = Date()
        state = payload
        do {
            try await store.ensureDirectory(store.url(LibraryLayout.triposPastPapersDir))
            try await store.writeJSON(payload, to: stateURL)
        } catch {
            AppLog.shared.error("Saving tripos-bank-state.json failed: \(error.localizedDescription)")
            lastError = "Couldn't save Past Papers progress: \(error.localizedDescription)"
        }
    }

    // MARK: Queries

    func paper(id: String) -> TriposPaper? {
        papers.first { $0.id == id }
    }

    /// Resolves a `TriposPaper` by its library-relative PDF path (case-insensitive, normalised slashes),
    /// so Tripos Bank questions retain their stable `TriposQuestion.id` even if reopened via Recents or Search without `triposContext`.
    func paper(matchingRelativePath relativePath: String) -> TriposPaper? {
        let target = relativePath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .lowercased()
        guard !target.isEmpty else { return nil }
        if let exact = papers.first(where: {
            $0.libraryRelativePath.replacingOccurrences(of: "\\", with: "/").lowercased() == target
        }) {
            return exact
        }
        let targetName = (target as NSString).lastPathComponent
        return papers.first {
            ($0.libraryRelativePath as NSString).lastPathComponent.lowercased() == targetName
        }
    }

    func isMockLocked(_ paper: TriposPaper) -> Bool {
        state.isMockLocked(paper)
    }

    func isMockCompleted(_ paper: TriposPaper) -> Bool {
        state.isMockCompleted(paper.id)
    }

    func progress(for questionID: String) -> TriposQuestionProgress {
        state.progress(for: questionID)
    }

    func unattemptedQuestions(in paper: TriposPaper) -> [TriposQuestion] {
        state.unattemptedQuestions(in: paper)
    }

    var lockedPapersNote: String? {
        state.lockedPapersNote(in: papers)
    }

    func questions(matching filter: TriposBankFilter) -> [TriposQuestion] {
        filter.filter(papers: papers, state: state)
    }

    func questions(
        forCourse course: Course,
        year: Int? = nil,
        section: TriposSection? = nil,
        attemptStatus: TriposAttemptFilter = .all
    ) -> [TriposQuestion] {
        let filter = TriposBankFilter(
            part: nil,
            courseName: course.name,
            coursePart: course.knownPart,
            minYear: year,
            maxYear: year,
            section: section,
            attemptStatus: attemptStatus,
            excludeMockLocked: true
        )
        return filter.filter(papers: papers, state: state)
    }

    func hiddenMockLockedCount(forCourse course: Course) -> Int {
        TriposBankFilter.hiddenMockLockedCount(
            papers: papers,
            state: state,
            courseName: course.name,
            coursePart: course.knownPart
        )
    }

    func availableCourses(part: String? = nil) -> [String] {
        TriposBankFilter.availableCourses(papers: papers, state: state, part: part, excludeMockLocked: true)
    }

    // MARK: Mutations

    func setMockLocked(_ locked: Bool, for paper: TriposPaper) {
        state.setMockLocked(locked, for: paper.id)
        Task { await persistState() }
    }

    func markMockCompleted(paperID: String, elapsedSeconds: Int, unlockPaper: Bool) {
        state.markMockCompleted(paperID: paperID, elapsedSeconds: elapsedSeconds, unlockPaper: unlockPaper)
        Task { await persistState() }
    }

    func updateMockElapsedSeconds(_ seconds: Int, for paperID: String) {
        guard seconds > 0 else { return }
        if (state.mockElapsedSecondsByPaper[paperID] ?? 0) != seconds {
            state.mockElapsedSecondsByPaper[paperID] = seconds
            Task { await persistState() }
        }
    }

    /// Syncs a question's status, α/β grade, or elapsed timer from `EditorModel` back into `tripos-bank-state.json`.
    func syncQuestionFromEditor(
        paperID: String,
        questionNumber: Int,
        status: QuestionStatus? = nil,
        grade: TriposGrade?? = nil,
        elapsedSeconds: Int? = nil
    ) {
        guard let paper = paper(id: paperID) else { return }
        let matching = paper.questions.filter { $0.questionNumber == questionNumber }
        guard !matching.isEmpty else { return }
        for q in matching {
            state.updateQuestion(
                q.id,
                status: status,
                grade: grade,
                elapsedSeconds: elapsedSeconds
            )
        }
        Task { await persistState() }
    }

    // MARK: Opening a Bank Paper / Question in DocumentEditorView

    /// Ensures the PDF's sidecar `.sheet/document.json` exists alongside the paper in `Past papers/`
    /// and returns a `DocumentSummary` ready to push into `DocumentEditorView`.
    func prepareDocument(
        for paper: TriposPaper,
        question: TriposQuestion? = nil,
        preferredCourseID: UUID? = nil,
        library: LibraryStore
    ) async -> DocumentSummary? {
        guard let store = library.fileStore else { return nil }
        let pdfURL = store.url(paper.libraryRelativePath)
        guard await store.existsOrEvicted(pdfURL) else {
            lastError = "PDF not found at \(paper.libraryRelativePath). Make sure the Past papers folder has finished syncing in iCloud Drive."
            return nil
        }

        let sidecarName = LibraryLayout.manifestFolderName(kind: .pastPaper, fileName: pdfURL.lastPathComponent)
        let packageURL = pdfURL.deletingLastPathComponent().appendingPathComponent(sidecarName)
        let manifestURL = packageURL.appendingPathComponent(LibraryLayout.documentManifestFile)

        let resolvedCourseID: UUID = {
            if let preferredCourseID { return preferredCourseID }
            if let q = question, let match = library.manifest.courses.first(where: { !$0.archived && q.matchesCourse(name: $0.name, part: $0.knownPart) }) {
                return match.id
            }
            return Self.unassignedCourseID
        }()

        let manifest: DocumentManifest
        let exists = await store.existsOrEvicted(manifestURL)
        let hasConflicts = await store.hasConflictCopies(for: manifestURL)

        if exists || hasConflicts {
            do {
                let resolved = try await store.readDocumentManifest(at: manifestURL)
                var existing = resolved.value
                // Upgrade untouched page-level fallback regions to tight per-question crops.
                if await Self.upgradeToCroppedRegions(&existing, paper: paper, pdfURL: pdfURL, store: store) {
                    if let written = try? await store.writeDocumentManifest(existing, to: manifestURL, knownDiskModifiedAt: resolved.diskModifiedAt) {
                        existing = written.value
                    }
                }
                manifest = existing
            } catch {
                AppLog.shared.error("Couldn't read Tripos sidecar for \(paper.displayTitle): \(error.localizedDescription)")
                lastError = "Couldn't open \(paper.displayTitle): \(error.localizedDescription)"
                return nil
            }
        } else {
            do {
                try await store.ensureDirectory(packageURL)
                let created = await makeInitialManifest(for: paper, pdfURL: pdfURL, store: store)
                let written = try await store.writeDocumentManifest(created, to: manifestURL, knownDiskModifiedAt: nil)
                manifest = written.value
            } catch {
                AppLog.shared.error("Couldn't create Tripos sidecar for \(paper.displayTitle): \(error.localizedDescription)")
                lastError = "Couldn't prepare \(paper.displayTitle): \(error.localizedDescription)"
                return nil
            }
        }

        return DocumentSummary(
            id: manifest.id,
            courseID: resolvedCourseID,
            kind: .pastPaper,
            title: paper.displayTitle,
            fileURL: pdfURL,
            manifestURL: manifestURL,
            pageCount: manifest.pages.count,
            updatedAt: manifest.updatedAt,
            sheet: manifest.sheet,
            pastPaperMeta: manifest.pastPaperMeta
        )
    }

    /// Extracts page text off the main thread and crops every question of `paper` to its exact bounds.
    nonisolated private static func croppedRegions(paper: TriposPaper, pdfURL: URL, store: FileStore) async -> [String: [QuestionRegion]] {
        guard let data = try? await store.readData(at: pdfURL) else { return [:] }
        return await Task.detached(priority: .userInitiated) {
            guard let texts = SheetPDFReader.pageTexts(data: data), !texts.isEmpty else { return [:] }
            return PastPaperQuestionCropLogic.regionsByQuestionID(paper: paper, pages: PastPaperQuestionCropLogic.cropPages(from: texts))
        }.value
    }

    /// Replaces full-page fallback bands of an unedited, locally generated layout with cropped ones. Returns true if changed.
    private static func upgradeToCroppedRegions(_ manifest: inout DocumentManifest, paper: TriposPaper, pdfURL: URL, store: FileStore) async -> Bool {
        guard let layout = manifest.sheet?.layout, !layout.edited, layout.source == .local else { return false }
        let bands = layout.resolvedBands
        let needsCrop = bands.contains { band in
            band.regions.contains { PastPaperQuestionCropLogic.isFullPage($0, pageHeight: layout.pages.indices.contains($0.page) ? layout.pages[$0.page].height : nil) }
        }
        guard needsCrop else { return false }
        let cropped = await croppedRegions(paper: paper, pdfURL: pdfURL, store: store)
        guard !cropped.isEmpty else { return false }
        var newBands = bands
        var changed = false
        for i in newBands.indices {
            guard let q = paper.questions.first(where: { $0.questionNumber == newBands[i].number }),
                  let r = cropped[q.id], r != newBands[i].regions else { continue }
            newBands[i].regions = r
            changed = true
        }
        guard changed else { return false }
        var newLayout = layout
        newLayout.bands = newBands
        manifest.applyDetectedLayout(newLayout)
        return true
    }

    private func makeInitialManifest(for paper: TriposPaper, pdfURL: URL, store: FileStore) async -> DocumentManifest {
        let now = Date()
        let pageSizes = (try? await store.pdfPageSizes(pdfURL)) ?? []
        let pageBands: [SheetPageBand] = pageSizes.map { size in
            SheetPageBand(width: size.width, height: size.height, left: 0, right: size.width, top: 0, bottom: size.height)
        }

        var meta = PastPaperMeta(year: paper.year, paper: paper.paper)
        var sheetQuestions: [SheetQuestion] = []
        var bands: [QuestionBand] = []
        var seenNumbers = Set<Int>()
        let cropped = await Self.croppedRegions(paper: paper, pdfURL: pdfURL, store: store)

        for q in paper.questions {
            guard seenNumbers.insert(q.questionNumber).inserted else { continue }
            let prog = state.progress(for: q.id)
            if let grade = prog.grade {
                meta.setGrade(grade, for: q.questionNumber)
            }
            if prog.elapsedSeconds > 0 {
                meta.setElapsedSeconds(prog.elapsedSeconds, for: q.questionNumber)
            }

            // Build clean page-level fallback regions for `pageStart...pageEnd` so the question panel
            // immediately shows the exact page of this question (and the student can refine crops anytime).
            var regions: [QuestionRegion] = []
            if let tight = cropped[q.id] {
                regions = tight
            } else if !pageBands.isEmpty {
                let startIdx = min(q.pageStartZeroBased, pageBands.count - 1)
                let endIdx = min(max(startIdx, q.pageEndZeroBased), pageBands.count - 1)
                for p in startIdx...endIdx {
                    let b = pageBands[p]
                    regions.append(QuestionRegion(page: p, rect: Rect(x: 0, y: 0, width: b.width, height: b.height)))
                }
            }

            let label = q.number == "\(q.questionNumber)" ? nil : q.number
            sheetQuestions.append(SheetQuestion(number: q.questionNumber, status: prog.attemptStatus, regions: regions, label: label))
            if !regions.isEmpty {
                bands.append(QuestionBand(number: q.questionNumber, label: label, regions: regions))
            }
        }

        let layout = pageBands.isEmpty ? nil : SheetLayout(pages: pageBands, bands: bands, edited: false, source: .local)
        let sheet = ExampleSheetInfo(
            questions: sheetQuestions,
            format: .perQuestion,
            layout: layout,
            lastQuestion: sheetQuestions.first?.number
        )
        return DocumentManifest(
            id: UUID(),
            kind: .pastPaper,
            title: paper.displayTitle,
            sourcePDF: pdfURL.lastPathComponent,
            pages: [],
            sheet: sheet,
            pastPaperMeta: meta,
            createdAt: now,
            updatedAt: now
        )
    }
}
