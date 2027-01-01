import Foundation
import Observation

/// A document as listed on a course page. Load the full page list with `LibraryStore.loadManifest(for:)`.
struct DocumentSummary: Identifiable, Hashable {
    let id: UUID
    let courseID: UUID
    let kind: DocumentKind
    let title: String
    /// The PDF (lecture notes, example sheet questions) or the `.mmnote` package (notebooks).
    let fileURL: URL
    /// `…/document.json`
    let manifestURL: URL
    let pageCount: Int
    let updatedAt: Date
    let sheet: ExampleSheetInfo?
    let pastPaperMeta: PastPaperMeta?
    var supoMeta: SupoDocumentMeta? = nil

    /// The sidecar/package folder; page ink lives in `pages/<pageID>.drawing` inside it.
    var packageURL: URL { manifestURL.deletingLastPathComponent() }
    var pagesURL: URL { packageURL.appendingPathComponent(LibraryLayout.pagesDir) }
}

/// Per-install list of recently opened documents (Today → Continue).
struct RecentLocation: Codable, Hashable, Identifiable {
    var id: UUID { documentID }
    var documentID: UUID
    var courseID: UUID
    var pageIndex: Int?
    var openedAt: Date
}

/// The app's view of the library folder. Owns the manifest and the document index;
/// all writes go through `fileStore`.
@MainActor
@Observable
final class LibraryStore {
    enum Phase: Equatable {
        case starting, needsFolder, loading, ready
        case failed(String)
    }

    private(set) var phase: Phase = .starting
    private(set) var manifest: LibraryManifest = .makeNew()
    private(set) var documentsByCourse: [UUID: [DocumentSummary]] = [:]
    /// Lightweight in-memory cache of page UUIDs per document (for instant "Open in notes (p. N)" labels).
    private(set) var pageIDsByDocument: [UUID: [UUID]] = [:]
    /// Lightweight in-memory cache of PDF outline headings per document (for Unified Search & Outline drawer).
    private(set) var outlinesByDocument: [UUID: [DocumentOutlineEntry]] = [:]
    private(set) var recents: [RecentLocation] = []
    private(set) var rootURL: URL?
    private(set) var fileStore: FileStore?
    /// Disposable local SQLite3 index cache (Application Support/MathsMasterCache/, never synced to iCloud).
    @ObservationIgnored private(set) var indexCache: LocalIndexCache?

    @ObservationIgnored private var pdfIndexTask: Task<Void, Never>?
    @ObservationIgnored private let location = LibraryLocation()
    @ObservationIgnored private let recentsKey = "recentLocations"
    @ObservationIgnored private var libraryManifestDiskMtime: Date?
    @ObservationIgnored private var documentDiskMtimes: [URL: Date] = [:]

    // MARK: Opening

    func start() async {
        // CI launch smoke test only: open a fixture library without the folder picker.
        if let path = ProcessInfo.processInfo.environment["MM_SMOKE_LIBRARY"], !path.isEmpty {
            await open(URL(fileURLWithPath: path, isDirectory: true))
            return
        }
        if let url = location.resolve() {
            await open(url)
        } else {
            phase = .needsFolder
        }
    }

    func useFolder(_ url: URL) async {
        do {
            try location.save(pickedFolder: url)
            await open(url)
        } catch {
            phase = .failed("Couldn't keep access to that folder: \(error.localizedDescription)")
        }
    }

    /// "Create a new library": makes `parent/name` (or reopens it if it already exists) under the
    /// parent's security-scoped access, verifies its bookmark resolves cleanly, then opens it.
    /// An existing library is opened, never overwritten.
    func createLibrary(named name: String, in parent: URL) async {
        let scoped = parent.startAccessingSecurityScopedResource()
        var keepParentScope = false
        defer { if scoped && !keepParentScope { parent.stopAccessingSecurityScopedResource() } }
        do {
            let made = try LibraryFolderCreator.createFolder(named: name, in: parent)
            AppLog.shared.info(made.existed ? "Library folder already existed: opening it" : "Created library folder")
            let saved = try location.saveCreatedFolder(made.url, scopedParent: scoped ? parent : nil)
            keepParentScope = saved.keepParentScope
            await open(saved.url)
        } catch {
            AppLog.shared.error("Creating library folder failed: \(error)")
            phase = .failed("Couldn't create the library folder: \(error.localizedDescription)")
        }
    }

    func forgetFolder() {
        location.forget()
        VPSConnection.shared.detachLibrary()
        pdfIndexTask?.cancel()
        indexCache?.close()
        indexCache = nil
        libraryManifestDiskMtime = nil
        documentDiskMtimes = [:]
        rootURL = nil
        fileStore = nil
        documentsByCourse = [:]
        pageIDsByDocument = [:]
        outlinesByDocument = [:]
        phase = .needsFolder
    }

    func open(_ root: URL) async {
        phase = .loading
        pdfIndexTask?.cancel()
        indexCache?.close()
        indexCache = nil
        documentDiskMtimes = [:]
        let store = FileStore(root: root)
        fileStore = store
        rootURL = root
        AppLog.shared.attach(store)
        AppLog.shared.info("Opening library at \(root.path)")
        do {
            let opened = try await store.openOrCreateLibrary()
            manifest = opened.manifest
            libraryManifestDiskMtime = await store.modificationDate(store.url(LibraryLayout.manifestFile))

            // Disposable local SQLite read cache for instant launch (plain iCloud files remain 100% truth).
            let cache = LocalIndexCache.open(libraryID: manifest.libraryID)
            indexCache = cache
            if let cache {
                let cachedDocs = cache.loadAllDocuments()
                if !cachedDocs.isEmpty {
                    let activeIDs = Set(manifest.courses.filter { !$0.archived }.map(\.id))
                    var grouped: [UUID: [DocumentSummary]] = [:]
                    for rec in cachedDocs where activeIDs.contains(rec.courseID) {
                        grouped[rec.courseID, default: []].append(summary(from: rec, store: store))
                    }
                    for (cid, list) in grouped {
                        documentsByCourse[cid] = list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                    }
                }
                cache.replaceCourses(manifest.courses)
            }

            if manifest.migrateCatalogue() {
                AppLog.shared.info("Updated course names/terms to the 2025–26 catalogue")
                await saveManifest()
            }
            if opened.created { AppLog.shared.info("Created a new library") }
            await VPSConnection.shared.syncWithLibrary(store)
            await registerDevice()
            loadRecents()
            phase = .ready
            await rescanAll()
        } catch {
            AppLog.shared.error("Opening library failed: \(error)")
            phase = .failed("Couldn't open the library: \(error.localizedDescription)")
        }
    }

    private func registerDevice() async {
        guard let store = fileStore else { return }
        let url = store.url(LibraryLayout.devicesFile)
        var devices = (try? await store.readJSON(DevicesFile.self, at: url)) ?? DevicesFile()
        let name = InstallIdentity.displayName
        if devices.devices[InstallIdentity.id] != name {
            devices.devices[InstallIdentity.id] = name
            try? await store.writeJSON(devices, to: url)
        }
    }

    // MARK: Calendar

    var today: CalendarDate { CalendarDate(Date()) }

    var termPosition: CambridgeCalendar.Position? {
        CambridgeCalendar.position(of: today, in: CambridgeCalendar.allTerms(libraryYears: manifest.years))
    }

    var currentTerm: TermName {
        CambridgeCalendar.currentTerm(on: today)
    }

    var currentStartYear: Int {
        SidebarLayout.currentStartYear(in: manifest, today: today)
    }

    var currentPart: TriposPart {
        CambridgeCalendar.currentPart(on: today, manifest: manifest)
    }

    var orderedParts: [TriposPart] {
        CambridgeCalendar.orderedParts(currentPart: currentPart)
    }

    /// Non-archived courses sorted with the current Part first and the current Term first within the current Part.
    var activeCourses: [Course] {
        CambridgeCalendar.sortedCourses(manifest.courses.filter { !$0.archived }, in: manifest, on: today)
    }

    // MARK: Courses

    func saveManifest(excludingCourseIDs: Set<UUID> = []) async {
        guard let store = fileStore else { return }
        manifest.updatedAt = Date()
        do {
            let resolved = try await store.writeLibraryManifest(
                manifest,
                knownDiskModifiedAt: libraryManifestDiskMtime,
                excludingCourseIDs: excludingCourseIDs
            )
            manifest = resolved.value
            libraryManifestDiskMtime = resolved.diskModifiedAt
            if resolved.mergedConflictCount > 0 {
                AppLog.shared.info("Merged \(resolved.mergedConflictCount) iCloud conflict copy(ies) into library.json")
            }
            indexCache?.replaceCourses(manifest.courses)
        } catch {
            AppLog.shared.error("Saving library.json failed: \(error)")
        }
    }

    /// `startYear`: the academic year (Michaelmas start) to add into; nil = the current year.
    /// A course already in that year is skipped; the same course in another year doesn't count.
    func addCourses(from templates: [CourseTemplate], startYear: Int? = nil) async {
        let year = startYear ?? currentStartYear
        let added = manifest.addCourses(from: templates, startYear: year)
        let now = Date()
        for c in added {
            var stamped = c
            stamped.updatedAt = now
            manifest.updateCourse(stamped)
        }
        await saveManifest()
        for course in added { await createCourseFolder(course) }
        AppLog.shared.info("Added \(added.count) of \(templates.count) course(s)")
    }

    @discardableResult
    func addCourse(name: String, term: TermName, lectures: Int? = nil, colour: CourseColour? = nil, startYear: Int? = nil, part: TriposPart? = nil) async -> Course {
        var course = manifest.addCourse(name: name, term: term, lectures: lectures, colour: colour, startYear: startYear, part: part)
        course.updatedAt = Date()
        manifest.updateCourse(course)
        await saveManifest()
        await createCourseFolder(course)
        return course
    }

    /// Settings › "Which part are you doing in each year?"
    func setPart(_ part: TriposPart, forStartYear startYear: Int) async {
        manifest.setPart(part, forStartYear: startYear)
        await saveManifest()
    }

    func updateCourse(_ course: Course) async {
        var stamped = course
        stamped.updatedAt = Date()
        manifest.updateCourse(stamped)
        await saveManifest()
    }

    func courseFolderURL(_ course: Course) -> URL? {
        fileStore?.url(course.folder)
    }

    func shelfURL(_ course: Course, kind: DocumentKind) -> URL? {
        courseFolderURL(course)?.appendingPathComponent(LibraryLayout.Shelf(kind: kind).rawValue)
    }

    func supoDocsURL(_ course: Course) -> URL? {
        courseFolderURL(course)?.appendingPathComponent(LibraryLayout.supoDocsSubdir)
    }

    /// `Courses/<course>/cards.json` (workstream C).
    func deckURL(_ course: Course) -> URL? {
        courseFolderURL(course)?.appendingPathComponent(LibraryLayout.deckFile)
    }

    /// This install's review log for the month of `date` (workstream C).
    func reviewLogURL(for date: Date = Date()) -> URL? {
        fileStore?.url(LibraryLayout.reviewLogPath(installID: InstallIdentity.id, date: date))
    }

    private func createCourseFolder(_ course: Course) async {
        guard let store = fileStore, let folder = courseFolderURL(course) else { return }
        do {
            for shelf in LibraryLayout.Shelf.allCases {
                try await store.ensureDirectory(folder.appendingPathComponent(shelf.rawValue))
            }
            let file = CourseFile(id: course.id, name: course.name)
            try await store.writeJSON(file, to: folder.appendingPathComponent(LibraryLayout.courseFile))
        } catch {
            AppLog.shared.error("Creating folder for \(course.name) failed: \(error)")
        }
    }

    // MARK: Documents

    var allDocuments: [DocumentSummary] {
        documentsByCourse.values.flatMap { $0 }.sorted { $0.updatedAt > $1.updatedAt }
    }

    func documents(in course: Course, kind: DocumentKind) -> [DocumentSummary] {
        let filtered = (documentsByCourse[course.id] ?? []).filter { $0.kind == kind }
        if kind == .pastPaper {
            return filtered.sorted {
                PastPaperRevision.isOrderedBefore(
                    lhsYear: $0.pastPaperMeta?.year, lhsTitle: $0.title,
                    rhsYear: $1.pastPaperMeta?.year, rhsTitle: $1.title
                )
            }
        }
        return filtered
    }

    /// All past papers across active courses, newest year first.
    var allPastPapers: [DocumentSummary] {
        let activeCourseIDs = Set(manifest.courses.filter { !$0.archived }.map(\.id))
        return documentsByCourse
            .filter { activeCourseIDs.contains($0.key) }
            .values
            .flatMap { $0 }
            .filter { $0.kind == .pastPaper }
            .sorted {
                PastPaperRevision.isOrderedBefore(
                    lhsYear: $0.pastPaperMeta?.year, lhsTitle: $0.title,
                    rhsYear: $1.pastPaperMeta?.year, rhsTitle: $1.title
                )
            }
    }

    /// Past-paper questions with a Tripos grade or stuck status, ordered highest revision priority first.
    func pastPaperRevisionEntries(in courseID: UUID? = nil) -> [PastPaperRevision.QuestionEntry] {
        let papers: [DocumentSummary]
        if let courseID, let course = manifest.course(courseID) {
            papers = documents(in: course, kind: .pastPaper)
        } else {
            papers = allPastPapers
        }
        let paperByID = Dictionary(safePairs: papers.map { ($0.id, $0) })
        return papers.flatMap { doc in
            PastPaperRevision.entries(documentID: doc.id, courseID: doc.courseID, sheet: doc.sheet, meta: doc.pastPaperMeta)
        }
        .sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            let lhsDoc = paperByID[lhs.documentID]
            let rhsDoc = paperByID[rhs.documentID]
            if lhs.documentID != rhs.documentID {
                return PastPaperRevision.isOrderedBefore(
                    lhsYear: lhsDoc?.pastPaperMeta?.year, lhsTitle: lhsDoc?.title ?? "",
                    rhsYear: rhsDoc?.pastPaperMeta?.year, rhsTitle: rhsDoc?.title ?? ""
                )
            }
            return lhs.questionNumber < rhs.questionNumber
        }
    }

    func document(_ id: UUID) -> DocumentSummary? {
        documentsByCourse.values.lazy.flatMap { $0 }.first { $0.id == id }
    }

    func course(of document: DocumentSummary) -> Course? {
        manifest.course(document.courseID)
    }

    func rescanAll() async {
        for course in manifest.courses where !course.archived {
            await rescan(course)
        }
    }

    /// v0.17: (re)starts the low-priority background PDF full-text indexer. Debounced so a library-wide rescan
    /// (or several imports in a row) coalesces into one pass; unchanged PDFs are skipped via (mtime, size) stamps.
    func schedulePDFIndexing() {
        guard let cache = indexCache else { return }
        pdfIndexTask?.cancel()
        let jobs = PDFPageIndexer.jobs(from: documentsByCourse.values.flatMap { $0 })
        guard !jobs.isEmpty else { return }
        pdfIndexTask = Task.detached(priority: .utility) {
            // v0.18: wait until launch and the library rescan have fully settled before opening any PDF.
            try? await Task.sleep(for: .milliseconds(PDFIndexPolicy.startupDelayMilliseconds))
            guard !Task.isCancelled else { return }
            await PDFPageIndexer.indexPending(jobs, cache: cache)
        }
    }

    /// Re-reads one course folder. PDFs without a sidecar (e.g. added in the Files app) get one.
    /// Reuses cached `LocalIndexCache` rows when `document.json`'s mtime/size is unchanged and no conflict copies exist.
    func rescan(_ course: Course) async {
        guard let store = fileStore, let folder = courseFolderURL(course) else { return }
        let cachedByManifest = Dictionary(
            (indexCache?.loadDocuments(forCourse: course.id) ?? []).map { ($0.manifestRelativePath, $0) },
            uniquingKeysWith: { a, _ in a }
        )
        var found: [DocumentSummary] = []
        var cacheRecords: [CachedDocumentRecord] = []
        for shelf in LibraryLayout.Shelf.allCases {
            let dir = folder.appendingPathComponent(shelf.rawValue)
            let items = (try? await store.listDirectory(dir)) ?? []
            switch shelf.kind {
            case .lectureNotes, .exampleSheet, .pastPaper, .courseDocument:
                for pdf in items where pdf.pathExtension.lowercased() == "pdf" {
                    if let (doc, rec) = await summaryForPDF(pdf, kind: shelf.kind, course: course, store: store, cachedByManifest: cachedByManifest, inSupoDocsDir: false) {
                        found.append(doc)
                        if let rec { cacheRecords.append(rec) }
                    }
                }
            case .notebook:
                for package in items where package.pathExtension == LibraryLayout.notebookExtension {
                    let manifestURL = package.appendingPathComponent(LibraryLayout.documentManifestFile)
                    let manifestRel = store.relativePath(of: manifestURL)
                    let fileRel = store.relativePath(of: package)
                    if let cached = cachedByManifest[manifestRel],
                       cached.fileRelativePath == fileRel,
                       !(await store.hasConflictCopies(for: manifestURL)),
                       let stamp = await store.fileStamp(manifestURL),
                       abs(cached.manifestMtime - stamp.mtime.timeIntervalSince1970) < 0.001,
                       cached.manifestSize == stamp.size {
                        found.append(summary(from: cached, store: store))
                        cacheRecords.append(cached)
                        continue
                    }
                    _ = await store.existsOrEvicted(manifestURL)
                    do {
                        let resolved = try await store.readDocumentManifest(at: manifestURL)
                        if resolved.mergedConflictCount > 0 {
                            AppLog.shared.info("Merged \(resolved.mergedConflictCount) iCloud conflict copy(ies) for notebook \(package.lastPathComponent)")
                        }
                        documentDiskMtimes[manifestURL] = resolved.diskModifiedAt
                        let doc = summary(resolved.value, course: course, fileURL: package, manifestURL: manifestURL)
                        found.append(doc)
                        if let rec = await makeCacheRecord(for: doc, store: store) {
                            cacheRecords.append(rec)
                        }
                    } catch {
                        AppLog.shared.error("Couldn't read notebook \(package.lastPathComponent): \(error.localizedDescription)")
                    }
                }
            }
        }
        // Scan `Example sheets/Supo docs/` for supervision companion PDFs (Marked & Corrected, Supo Notes, Attachments).
        let supoDir = folder.appendingPathComponent(LibraryLayout.supoDocsSubdir)
        let supoItems = (try? await store.listDirectory(supoDir)) ?? []
        for pdf in supoItems where pdf.pathExtension.lowercased() == "pdf" {
            if let (doc, rec) = await summaryForPDF(pdf, kind: .courseDocument, course: course, store: store, cachedByManifest: cachedByManifest, inSupoDocsDir: true) {
                found.append(doc)
                if let rec { cacheRecords.append(rec) }
            }
        }

        // Auto-link rule: whenever a course has both an `.exampleSheet` with inferred `supoKey`
        // and a companion `.courseDocument` with matching `supoKey` and `parentSheetID == nil`,
        // link `parentSheetID = sheet.id` in memory and in cacheRecords.
        var sheetIDByKey: [String: UUID] = [:]
        for doc in found where doc.kind == .exampleSheet {
            if let key = SupoDocumentMeta.inferSupoKey(from: doc.fileURL.lastPathComponent)?.key
                ?? SupoDocumentMeta.inferSupoKey(from: doc.title)?.key {
                if sheetIDByKey[key] == nil {
                    sheetIDByKey[key] = doc.id
                }
            }
        }
        if !sheetIDByKey.isEmpty {
            for i in found.indices where found[i].kind == .courseDocument {
                if var meta = found[i].supoMeta, meta.parentSheetID == nil {
                    let key = meta.supoKey ?? SupoDocumentMeta.inferSupoKey(from: found[i].fileURL.lastPathComponent)?.key
                    if let key, let sheetID = sheetIDByKey[key] {
                        meta.parentSheetID = sheetID
                        meta.supoKey = key
                        found[i].supoMeta = meta
                        if let ci = cacheRecords.firstIndex(where: { $0.id == found[i].id }) {
                            cacheRecords[ci].supoMeta = meta
                        }
                    }
                }
            }
        }

        documentsByCourse[course.id] = found.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        indexCache?.replaceDocuments(cacheRecords, forCourse: course.id)
        schedulePDFIndexing()
    }

    private func summaryForPDF(
        _ pdf: URL,
        kind: DocumentKind,
        course: Course,
        store: FileStore,
        cachedByManifest: [String: CachedDocumentRecord],
        inSupoDocsDir: Bool = false
    ) async -> (DocumentSummary, CachedDocumentRecord?)? {
        let folderName = LibraryLayout.manifestFolderName(kind: kind, fileName: pdf.lastPathComponent)
        let packageURL = pdf.deletingLastPathComponent().appendingPathComponent(folderName)
        let manifestURL = packageURL.appendingPathComponent(LibraryLayout.documentManifestFile)
        let manifestRel = store.relativePath(of: manifestURL)
        let fileRel = store.relativePath(of: pdf)

        if let cached = cachedByManifest[manifestRel],
           cached.fileRelativePath == fileRel,
           !(await store.hasConflictCopies(for: manifestURL)),
           let stamp = await store.fileStamp(manifestURL),
           abs(cached.manifestMtime - stamp.mtime.timeIntervalSince1970) < 0.001,
           cached.manifestSize == stamp.size {
            return (summary(from: cached, store: store), cached)
        }

        // Never overwrite an existing or iCloud-evicted document.json with a fresh UUID/manifest:
        // that would orphan every pages/<pageID>.drawing file and wipe example-sheet bands.
        let manifestExists = await store.existsOrEvicted(manifestURL)
        let packageEvicted = await store.isEvictedPlaceholder(packageURL)
        let hasConflicts = await store.hasConflictCopies(for: manifestURL)
        if manifestExists || packageEvicted || hasConflicts {
            do {
                let resolved = try await store.readDocumentManifest(at: manifestURL)
                if resolved.mergedConflictCount > 0 {
                    AppLog.shared.info("Merged \(resolved.mergedConflictCount) iCloud conflict copy(ies) for \(pdf.lastPathComponent)")
                }
                documentDiskMtimes[manifestURL] = resolved.diskModifiedAt
                let doc = summary(resolved.value, course: course, fileURL: pdf, manifestURL: manifestURL)
                return (doc, await makeCacheRecord(for: doc, store: store))
            } catch {
                AppLog.shared.error("Couldn't read manifest for \(pdf.lastPathComponent) (skipping instead of overwriting): \(error.localizedDescription)")
                return nil
            }
        }
        do {
            let m = try await makeManifest(forPDF: pdf, kind: kind, store: store, inSupoDocsDir: inSupoDocsDir)
            let resolved = try await store.writeDocumentManifest(m, to: manifestURL, knownDiskModifiedAt: nil)
            documentDiskMtimes[manifestURL] = resolved.diskModifiedAt
            let doc = summary(resolved.value, course: course, fileURL: pdf, manifestURL: manifestURL)
            return (doc, await makeCacheRecord(for: doc, store: store))
        } catch {
            AppLog.shared.error("Couldn't index \(pdf.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    private func makeManifest(
        forPDF pdf: URL,
        kind: DocumentKind,
        store: FileStore,
        inSupoDocsDir: Bool = false,
        supoMetaOverride: SupoDocumentMeta? = nil
    ) async throws -> DocumentManifest {
        let now = Date()
        let title = LibraryLayout.stripExtension(pdf.lastPathComponent)
        switch kind {
        case .exampleSheet, .pastPaper:
            // The questions PDF stays as the source of the questions. Where each question starts is detected now
            // (and can be corrected in the editor); the answer pages are made when the owner picks an answer format.
            let pastPaperMeta = kind == .pastPaper ? PastPaperMeta.parse(fromFilename: pdf.lastPathComponent) : nil
            var manifest = DocumentManifest(
                id: UUID(), kind: kind, title: title, sourcePDF: pdf.lastPathComponent,
                pages: [], sheet: ExampleSheetInfo(), pastPaperMeta: pastPaperMeta,
                createdAt: now, updatedAt: now
            )
            if let texts = try? await store.sheetPageTexts(pdf) {
                manifest.applyDetectedLayout(SheetQuestionDetector.detect(pages: texts))
                AppLog.shared.info("\(title): found \(manifest.sheet?.layout?.starts.count ?? 0) questions")
            }
            return manifest
        case .courseDocument:
            let sizes = try await store.pdfPageSizes(pdf)
            let relative = store.relativePath(of: pdf)
            let pages = sizes.enumerated().map { index, size in
                Page(size: size, background: .pdf(path: relative, pageIndex: index))
            }
            let meta = supoMetaOverride ?? SupoDocumentMeta.infer(fromFilename: pdf.lastPathComponent, inSupoDocsDir: inSupoDocsDir)
            let sheetInfo: ExampleSheetInfo? = meta.role == .markedWork ? ExampleSheetInfo() : nil
            return DocumentManifest(
                id: UUID(), kind: .courseDocument, title: title, sourcePDF: pdf.lastPathComponent,
                pages: pages, sheet: sheetInfo, supoMeta: meta, createdAt: now, updatedAt: now
            )
        case .lectureNotes, .notebook:
            let sizes = try await store.pdfPageSizes(pdf)
            let relative = store.relativePath(of: pdf)
            let pages = sizes.enumerated().map { index, size in
                Page(size: size, background: .pdf(path: relative, pageIndex: index))
            }
            return DocumentManifest(
                id: UUID(), kind: .lectureNotes, title: title, sourcePDF: pdf.lastPathComponent,
                pages: pages, createdAt: now, updatedAt: now
            )
        }
    }

    private func summary(_ m: DocumentManifest, course: Course, fileURL: URL, manifestURL: URL) -> DocumentSummary {
        pageIDsByDocument[m.id] = m.pages.map(\.id)
        if let outline = m.outline {
            outlinesByDocument[m.id] = outline
        }
        return DocumentSummary(id: m.id, courseID: course.id, kind: m.kind, title: m.title, fileURL: fileURL,
                               manifestURL: manifestURL, pageCount: m.pages.count, updatedAt: m.updatedAt,
                               sheet: m.sheet, pastPaperMeta: m.pastPaperMeta, supoMeta: m.supoMeta)
    }

    /// Synchronous 1-based page number lookup if this document's page IDs are already cached in memory.
    func cachedSourcePageNumber(for anchor: Anchor) -> Int? {
        guard let pageIDs = pageIDsByDocument[anchor.documentID],
              let idx = pageIDs.firstIndex(of: anchor.pageID) else { return nil }
        return idx + 1
    }

    /// Resolves the 1-based page number of a card's source `Anchor`, loading `document.json` once if needed.
    func resolveSourcePageNumber(for anchor: Anchor) async -> Int? {
        if let cached = cachedSourcePageNumber(for: anchor) { return cached }
        guard let doc = document(anchor.documentID),
              let manifest = try? await loadManifest(for: doc) else { return nil }
        pageIDsByDocument[manifest.id] = manifest.pages.map(\.id)
        if let outline = manifest.outline {
            outlinesByDocument[manifest.id] = outline
        }
        guard let idx = manifest.pages.firstIndex(where: { $0.id == anchor.pageID }) else { return nil }
        return idx + 1
    }

    private func summary(from record: CachedDocumentRecord, store: FileStore) -> DocumentSummary {
        DocumentSummary(
            id: record.id,
            courseID: record.courseID,
            kind: record.kind,
            title: record.title,
            fileURL: store.url(record.fileRelativePath),
            manifestURL: store.url(record.manifestRelativePath),
            pageCount: record.pageCount,
            updatedAt: record.updatedAt,
            sheet: record.sheet,
            pastPaperMeta: record.pastPaperMeta,
            supoMeta: record.supoMeta
        )
    }

    private func makeCacheRecord(for doc: DocumentSummary, store: FileStore) async -> CachedDocumentRecord? {
        guard let stamp = await store.fileStamp(doc.manifestURL) else { return nil }
        return CachedDocumentRecord(
            id: doc.id,
            courseID: doc.courseID,
            kind: doc.kind,
            title: doc.title,
            fileRelativePath: store.relativePath(of: doc.fileURL),
            manifestRelativePath: store.relativePath(of: doc.manifestURL),
            pageCount: doc.pageCount,
            updatedAt: doc.updatedAt,
            sheet: doc.sheet,
            pastPaperMeta: doc.pastPaperMeta,
            supoMeta: doc.supoMeta,
            manifestMtime: stamp.mtime.timeIntervalSince1970,
            manifestSize: stamp.size
        )
    }

    func loadManifest(for document: DocumentSummary) async throws -> DocumentManifest {
        guard let store = fileStore else { throw CocoaError(.fileNoSuchFile) }
        let resolved = try await store.readDocumentManifest(at: document.manifestURL)
        documentDiskMtimes[document.manifestURL] = resolved.diskModifiedAt
        pageIDsByDocument[resolved.value.id] = resolved.value.pages.map(\.id)
        if let outline = resolved.value.outline {
            outlinesByDocument[resolved.value.id] = outline
        }
        if resolved.mergedConflictCount > 0 {
            AppLog.shared.info("Merged \(resolved.mergedConflictCount) iCloud conflict copy(ies) for \(document.title)")
        }
        return resolved.value
    }

    func saveManifest(_ manifest: DocumentManifest, for document: DocumentSummary, excludingPageIDs: Set<UUID> = []) async throws {
        guard let store = fileStore else { throw CocoaError(.fileNoSuchFile) }
        var m = manifest
        m.updatedAt = Date()
        let resolved = try await store.writeDocumentManifest(
            m,
            to: document.manifestURL,
            knownDiskModifiedAt: documentDiskMtimes[document.manifestURL],
            excludingPageIDs: excludingPageIDs
        )
        documentDiskMtimes[document.manifestURL] = resolved.diskModifiedAt
        if resolved.mergedConflictCount > 0 {
            AppLog.shared.info("Merged \(resolved.mergedConflictCount) iCloud conflict copy(ies) while saving \(document.title)")
        }
        if let course = self.manifest.course(document.courseID),
           let courseDir = courseFolderURL(course) {
            let coursePrefix = courseDir.standardizedFileURL.path + "/"
            let docPath = document.manifestURL.standardizedFileURL.path
            // Only index into the course's shelf if the document actually lives inside that course folder
            // (so shared Tripos Bank papers under `Past papers/` don't duplicate into the course's imported list).
            if docPath.hasPrefix(coursePrefix) {
                let updatedDoc = summary(resolved.value, course: course, fileURL: document.fileURL, manifestURL: document.manifestURL)
                var list = documentsByCourse[course.id] ?? []
                if let i = list.firstIndex(where: { $0.id == updatedDoc.id || $0.manifestURL == updatedDoc.manifestURL }) {
                    list[i] = updatedDoc
                } else {
                    list.append(updatedDoc)
                }
                documentsByCourse[course.id] = list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                if let rec = await makeCacheRecord(for: updatedDoc, store: store) {
                    indexCache?.upsertDocument(rec)
                }
            }
        }
    }

    /// Copies PDFs (from the document picker or a drop) into a course shelf and indexes them.
    func importPDFs(_ urls: [URL], into course: Course, kind: DocumentKind) async {
        guard let store = fileStore, let shelf = shelfURL(course, kind: kind == .notebook ? .lectureNotes : kind) else { return }
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let destination = try await store.importFile(from: url, into: shelf)
                AppLog.shared.info("Imported \(destination.lastPathComponent) into \(course.name)")
            } catch {
                AppLog.shared.error("Import of \(url.lastPathComponent) failed: \(error.localizedDescription)")
            }
        }
        await rescan(course)
    }

    /// Imports a PDF as a supervision companion (`Example sheets/Supo docs/`) or course handout (`Other documents/`),
    /// pre-populating its `SupoDocumentMeta` before rescanning.
    @discardableResult
    func importSupoDocument(
        from url: URL,
        into course: Course,
        meta: SupoDocumentMeta,
        preferredName: String? = nil
    ) async -> DocumentSummary? {
        let targetDir = meta.role == .courseHandout ? shelfURL(course, kind: .courseDocument) : supoDocsURL(course)
        guard let store = fileStore, let dir = targetDir else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let destination = try await store.importFile(from: url, into: dir, preferredName: preferredName)
            let manifest = try await makeManifest(
                forPDF: destination,
                kind: .courseDocument,
                store: store,
                inSupoDocsDir: meta.role != .courseHandout,
                supoMetaOverride: meta
            )
            let folderName = LibraryLayout.manifestFolderName(kind: .courseDocument, fileName: destination.lastPathComponent)
            let manifestURL = dir.appendingPathComponent(folderName).appendingPathComponent(LibraryLayout.documentManifestFile)
            _ = try await store.writeDocumentManifest(manifest, to: manifestURL, knownDiskModifiedAt: nil)
            AppLog.shared.info("Imported \(destination.lastPathComponent) (\(meta.role.displayName)) into \(course.name)")
            await rescan(course)
            return document(manifest.id)
        } catch {
            AppLog.shared.error("Import of \(url.lastPathComponent) failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Saves in-memory PDF `Data` (e.g. from the iPad document scanner or combined Supo Notes PDFs) into
    /// `Example sheets/Supo docs/` or `Other documents/` with `meta`.
    @discardableResult
    func importSupoPDFData(
        _ data: Data,
        fileName: String,
        into course: Course,
        meta: SupoDocumentMeta
    ) async -> DocumentSummary? {
        let targetDir = meta.role == .courseHandout ? shelfURL(course, kind: .courseDocument) : supoDocsURL(course)
        guard let store = fileStore, let dir = targetDir else { return nil }
        let safeBase = LibraryLayout.safeFileName(LibraryLayout.stripExtension(fileName))
        let pdfName = safeBase + ".pdf"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(pdfName)")
        do {
            try data.write(to: tempURL, options: .atomic)
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let destination = try await store.importFile(from: tempURL, into: dir, preferredName: pdfName)
            let manifest = try await makeManifest(
                forPDF: destination,
                kind: .courseDocument,
                store: store,
                inSupoDocsDir: meta.role != .courseHandout,
                supoMetaOverride: meta
            )
            let folderName = LibraryLayout.manifestFolderName(kind: .courseDocument, fileName: destination.lastPathComponent)
            let manifestURL = dir.appendingPathComponent(folderName).appendingPathComponent(LibraryLayout.documentManifestFile)
            _ = try await store.writeDocumentManifest(manifest, to: manifestURL, knownDiskModifiedAt: nil)
            AppLog.shared.info("Saved \(destination.lastPathComponent) (\(meta.role.displayName)) into \(course.name)")
            await rescan(course)
            return document(manifest.id)
        } catch {
            AppLog.shared.error("Saving \(pdfName) failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Replaces the backing PDF of an existing supervision companion (e.g. upgrading an unmarked submission
    /// to a marked & corrected PDF in place): moves the old PDF to Recently Deleted, keeps existing
    /// inserted correction pages, sheet metadata, and question statuses, and refreshes PDF pages.
    @discardableResult
    func replaceSupoDocumentPDF(
        _ existing: DocumentSummary,
        with sourceURL: URL,
        updatingStage newStage: MarkedWorkStage? = nil
    ) async -> DocumentSummary? {
        guard let store = fileStore, let course = manifest.course(existing.courseID) else { return nil }
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        do {
            var current = try await loadManifest(for: existing)
            let oldRelPath = store.relativePath(of: existing.fileURL)
            let dir = existing.fileURL.deletingLastPathComponent()
            let preferredName = existing.fileURL.lastPathComponent
            // Move old PDF to Recently Deleted before writing the replacement at the same path so the sidecar stays aligned.
            if await store.exists(existing.fileURL) {
                try await store.trashEntry(
                    kind: .document,
                    title: "\(existing.title) (previous PDF)",
                    detail: "Replaced PDF in \(course.name)",
                    relativePaths: [oldRelPath],
                    courseID: course.id,
                    courseName: course.name
                )
            }
            let destination = try await store.importFile(from: sourceURL, into: dir, preferredName: preferredName)
            let newRelPath = store.relativePath(of: destination)
            let newSizes = try await store.pdfPageSizes(destination)
            let existingTemplatePages = current.pages.filter {
                if case .template = $0.background { return true }
                return false
            }
            var rebuiltPages = newSizes.enumerated().map { index, size in
                Page(size: size, background: .pdf(path: newRelPath, pageIndex: index))
            }
            rebuiltPages.append(contentsOf: existingTemplatePages)
            current.sourcePDF = destination.lastPathComponent
            current.pages = rebuiltPages
            if let newStage {
                var meta = current.supoMeta ?? SupoDocumentMeta(role: .markedWork)
                meta.markedStage = newStage
                current.supoMeta = meta
            }
            // Clear stale question layout bounds so the replaced PDF can be re-detected cleanly.
            if var sheet = current.sheet {
                sheet.layout = nil
                current.sheet = sheet
            }
            try await saveManifest(current, for: existing)
            await rescan(course)
            return document(current.id)
        } catch {
            AppLog.shared.error("Replacing PDF for \(existing.title) failed: \(error.localizedDescription)")
            return nil
        }
    }

    @discardableResult
    func createNotebook(in course: Course, title: String, template: PageTemplate = .default) async -> DocumentSummary? {
        guard let store = fileStore, let shelf = shelfURL(course, kind: .notebook) else { return nil }
        let name = LibraryLayout.safeFileName(title.isEmpty ? "Untitled notebook" : title)
        var package = shelf.appendingPathComponent(LibraryLayout.manifestFolderName(kind: .notebook, fileName: name))
        var n = 2
        while await store.exists(package) {
            package = shelf.appendingPathComponent(LibraryLayout.manifestFolderName(kind: .notebook, fileName: "\(name) \(n)"))
            n += 1
        }
        let manifest = DocumentManifest.notebook(title: title.isEmpty ? "Untitled notebook" : title, template: template)
        let manifestURL = package.appendingPathComponent(LibraryLayout.documentManifestFile)
        do {
            try await store.ensureDirectory(package.appendingPathComponent(LibraryLayout.pagesDir))
            try await store.writeJSON(manifest, to: manifestURL)
            await rescan(course)
            return document(manifest.id)
        } catch {
            AppLog.shared.error("Creating notebook failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: Deleting and restoring (Settings › Recently Deleted)

    /// What a course holds, for the delete confirmation. `cards`: live cards in its deck (from `CardStore`).
    func contents(of course: Course, cards: Int) -> CourseContents {
        let docs = documentsByCourse[course.id] ?? []
        return CourseContents(lectureNotes: docs.filter { $0.kind == .lectureNotes }.count,
                              exampleSheets: docs.filter { $0.kind == .exampleSheet }.count,
                              pastPapers: docs.filter { $0.kind == .pastPaper }.count,
                              notebooks: docs.filter { $0.kind == .notebook }.count,
                              courseDocuments: docs.filter { $0.kind == .courseDocument }.count,
                              cards: cards)
    }

    /// Moves the course folder (notes, sheets, notebooks, deck) to Recently Deleted and takes the course out of the
    /// library. Review logs and the Inbox are not touched. Returns an error message, or nil on success.
    func deleteCourse(_ course: Course, cards: Int) async -> String? {
        guard let store = fileStore else { return "The library isn't open." }
        let detail = contents(of: course, cards: cards).summary.map { "With \($0)." } ?? "Nothing in it yet."
        do {
            try await store.trashEntry(kind: .course, title: course.name, detail: detail, relativePaths: [course.folder],
                                       course: course, courseID: course.id, courseName: course.name)
        } catch {
            AppLog.shared.error("Deleting course \(course.name) failed: \(error.localizedDescription)")
            return "Couldn't delete “\(course.name)”: \(error.localizedDescription)"
        }
        manifest.removeCourse(course.id)
        documentsByCourse[course.id] = nil
        indexCache?.removeDocuments(forCourse: course.id)
        recents.removeAll { $0.courseID == course.id }
        await saveManifest(excludingCourseIDs: [course.id])
        AppLog.shared.info("Deleted course \(course.name) (moved to Recently Deleted)")
        return nil
    }

    /// Moves a document's files (the PDF and its annotations, or the notebook package) to Recently Deleted.
    func deleteDocument(_ document: DocumentSummary) async -> String? {
        guard let store = fileStore else { return "The library isn't open." }
        var paths = [store.relativePath(of: document.fileURL)]
        if document.kind != .notebook { paths.append(store.relativePath(of: document.packageURL)) }
        let course = manifest.course(document.courseID)
        do {
            try await store.trashEntry(kind: .document, title: document.title, detail: "\(document.kind.displayName) in \(course?.name ?? "a deleted course")",
                                       relativePaths: paths, courseID: document.courseID, courseName: course?.name)
        } catch {
            AppLog.shared.error("Deleting \(document.title) failed: \(error.localizedDescription)")
            return "Couldn't delete “\(document.title)”: \(error.localizedDescription)"
        }
        recents.removeAll { $0.documentID == document.id }
        if let course { await rescan(course) }
        return nil
    }

    /// Moves a loose library file (an Inbox job) to Recently Deleted.
    func trashFile(_ relativePath: String, kind: TrashKind, title: String, detail: String, courseID: UUID?) async -> String? {
        guard let store = fileStore else { return "The library isn't open." }
        do {
            try await store.trashEntry(kind: kind, title: title, detail: detail, relativePaths: [relativePath],
                                       courseID: courseID, courseName: courseID.flatMap { manifest.course($0)?.name })
            return nil
        } catch {
            return "Couldn't delete “\(title)”: \(error.localizedDescription)"
        }
    }

    func recentlyDeleted() async -> [TrashRecord] {
        await fileStore?.trashRecords() ?? []
    }

    /// Puts a Recently Deleted entry back. Returns an error message, or nil on success.
    func restore(_ record: TrashRecord) async -> String? {
        guard let store = fileStore else { return "The library isn't open." }
        if record.kind == .document, let id = record.courseID, manifest.course(id) == nil {
            return "“\(record.title)” belonged to the course “\(record.courseName ?? "?")”, which is also deleted. Restore the course first."
        }
        do {
            let paths = try await store.restoreEntry(record)
            switch record.kind {
            case .course:
                if let course = record.course {
                    manifest.restoreCourse(course, folder: paths.first ?? course.folder)
                    await saveManifest()
                    if paths.isEmpty { await createCourseFolder(course) }
                    if let restored = manifest.course(course.id) { await rescan(restored) }
                }
            case .document:
                if let id = record.courseID, let course = manifest.course(id) { await rescan(course) }
            case .inboxJob, .conflictCopy:
                break  // the Inbox reloads when it is shown; conflict copies stay archived until manually opened or purged
            }
            return nil
        } catch {
            AppLog.shared.error("Restoring \(record.title) failed: \(error.localizedDescription)")
            return "Couldn't restore “\(record.title)”: \(error.localizedDescription)"
        }
    }

    func purge(_ record: TrashRecord) async { await fileStore?.purgeEntry(record) }
    func purgeAllRecentlyDeleted() async { await fileStore?.purgeAllEntries() }

    // MARK: Recents (per install)

    func noteOpened(_ document: DocumentSummary, pageIndex: Int? = nil) {
        recents.removeAll { $0.documentID == document.id }
        recents.insert(RecentLocation(documentID: document.id, courseID: document.courseID, pageIndex: pageIndex, openedAt: Date()), at: 0)
        if recents.count > 20 { recents.removeLast(recents.count - 20) }
        if let data = try? JSONCoding.encode(recents, pretty: false) {
            UserDefaults.standard.set(data, forKey: recentsKey)
        }
    }

    private func loadRecents() {
        guard let data = UserDefaults.standard.data(forKey: recentsKey),
              let list = try? JSONCoding.decode([RecentLocation].self, from: data) else { return }
        recents = list
    }

    /// Recents that still resolve to a document.
    var recentDocuments: [DocumentSummary] {
        recents.compactMap { document($0.documentID) }
    }

    /// Example sheets with an upcoming supervision or hand-in date, soonest first.
    var upcomingSheets: [UpcomingSheet] {
        let today = self.today
        return allDocuments.compactMap { doc -> UpcomingSheet? in
            guard doc.kind == .exampleSheet, let sheet = doc.sheet else { return nil }
            let dates = [sheet.supervisionDate, sheet.handInDate].compactMap { $0 }.filter { $0 >= today }
            guard let soonest = dates.min() else { return nil }
            return UpcomingSheet(document: doc, date: soonest, isSupervision: soonest == sheet.supervisionDate)
        }
        .sorted { $0.date < $1.date }
    }
}

struct UpcomingSheet: Identifiable, Hashable {
    var id: UUID { document.id }
    let document: DocumentSummary
    let date: CalendarDate
    let isSupervision: Bool
}
