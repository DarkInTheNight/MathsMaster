import Foundation
import PDFKit

// v0.25: lecture index, Main Notes, multi-PDF combine and per-page text, on top of LibraryStore.
// Everything is optional files in the course folder (`lectures.json`), so older libraries open unchanged.

/// One picked PDF waiting in the import sheet: a local copy of the file plus its page count.
struct PickedLecturePDF: Identifiable, Hashable {
    let id: UUID
    let url: URL
    let fileName: String
    let pageCount: Int
}

enum LectureNotesError: LocalizedError {
    case noLibrary, unreadable(String), writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .noLibrary: return "The library isn't open."
        case .unreadable(let name): return "Couldn't read \(name) as a PDF."
        case .writeFailed(let why): return "Couldn't save the combined PDF: \(why)"
        }
    }
}

extension LibraryStore {
    // MARK: lectures.json

    func lectureIndexURL(_ course: Course) -> URL? {
        courseFolderURL(course)?.appendingPathComponent(LectureIndexFile.fileName)
    }

    /// Reads `lectures.json` for `course`. Returns an empty index only when the file does not exist
    /// (neither locally nor as an evicted iCloud placeholder). Throws if an existing or evicted file
    /// fails to read or decode so writers never overwrite an unreadable index with an empty one.
    func readLectureIndex(_ course: Course) async throws -> LectureIndexFile {
        guard let store = fileStore, let url = lectureIndexURL(course) else {
            throw LectureNotesError.noLibrary
        }
        guard await store.existsOrEvicted(url) else {
            return LectureIndexFile()
        }
        let data = try await store.readData(at: url)
        return try LectureIndexFile.decodeStrict(data)
    }

    func loadLectureIndex(_ course: Course) async -> LectureIndexFile {
        do {
            return try await readLectureIndex(course)
        } catch {
            AppLog.shared.error("Couldn't read lectures.json for \(course.name): \(error.localizedDescription)")
            return LectureIndexFile()
        }
    }

    func saveLectureIndex(_ index: LectureIndexFile, for course: Course) async {
        guard let store = fileStore, let url = lectureIndexURL(course) else { return }
        if await store.isEvictedPlaceholder(url) {
            AppLog.shared.error("Refusing to overwrite evicted lectures.json for \(course.name).")
            return
        }
        do { try await store.writeJSON(index, to: url) } catch {
            AppLog.shared.error("Saving lectures.json for \(course.name) failed: \(error.localizedDescription)")
        }
    }

    /// Stamps the lectures as "cards generated" (when a generation job for them finishes).
    func markLecturesGenerated(courseID: UUID, numbers: [Int], at date: Date = Date()) async {
        guard let course = manifest.course(courseID) else { return }
        var index: LectureIndexFile
        do {
            index = try await readLectureIndex(course)
        } catch {
            AppLog.shared.error("Refusing to update lectures.json for \(course.name) (unreadable): \(error.localizedDescription)")
            return
        }
        var changed = false
        for i in index.sections.indices where numbers.contains(index.sections[i].number) {
            index.sections[i].cardsGeneratedAt = date
            changed = true
        }
        if changed { await saveLectureIndex(index, for: course) }
    }

    // MARK: Notes section and Main Notes

    /// Lecture-note PDFs and own notebooks, PDFs first.
    func notesDocuments(in course: Course) -> [DocumentSummary] {
        documents(in: course, kind: .lectureNotes) + documents(in: course, kind: .notebook)
    }

    func notesEntry(_ document: DocumentSummary) -> NotesEntry {
        NotesEntry(kind: document.kind == .notebook ? .notebook : .pdf, fileName: document.fileURL.lastPathComponent)
    }

    /// The Main Notes document of a course (nil if it has no notes yet).
    func mainNotes(in course: Course, index: LectureIndexFile) -> DocumentSummary? {
        let docs = notesDocuments(in: course)
        guard let entry = LectureLogic.resolveMain(index.mainNotes, entries: docs.map(notesEntry)) else { return nil }
        return docs.first { notesEntry($0) == entry }
    }

    func setMainNotes(_ document: DocumentSummary, in course: Course) async {
        var index: LectureIndexFile
        do {
            index = try await readLectureIndex(course)
        } catch {
            AppLog.shared.error("Refusing to update mainNotes in lectures.json for \(course.name) (unreadable): \(error.localizedDescription)")
            return
        }
        let entry = notesEntry(document)
        index.mainNotes = MainNotesRef(kind: entry.kind, fileName: entry.fileName)
        await saveLectureIndex(index, for: course)
    }

    // MARK: Per-page text

    /// Text of every page of a PDF (index 0 = page 1), read off the main thread.
    func pageTexts(of pdfURL: URL) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            guard let doc = PDFDocument(url: pdfURL) else { return [String]() }
            return (0..<doc.pageCount).map { doc.page(at: $0)?.string ?? "" }
        }.value
    }

    // MARK: Multi-PDF combine

    /// Reads the picked files (document picker copies) into `PickedLecturePDF`s, skipping ones that aren't PDFs.
    func readPickedPDFs(_ urls: [URL]) async -> [PickedLecturePDF] {
        await Task.detached(priority: .userInitiated) {
            urls.compactMap { url -> PickedLecturePDF? in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let doc = PDFDocument(url: url), doc.pageCount > 0 else { return nil }
                return PickedLecturePDF(id: UUID(), url: url, fileName: url.lastPathComponent, pageCount: doc.pageCount)
            }
        }.value
    }

    /// Combines the PDFs, in `items` order, into the course's unified lecture-notes PDF and records each file's page range in
    /// `lectures.json`. With `appendTo`, the new pages go after the existing ones (existing pages and their ink are untouched);
    /// otherwise a new PDF is made and becomes the Main Notes if the course had none. Returns the number of lectures added.
    @discardableResult
    func combineLecturePDFs(items: [LectureImportItem], picked: [UUID: PickedLecturePDF], into course: Course,
                            appendTo existing: DocumentSummary?) async throws -> Int {
        guard let store = fileStore, let shelf = shelfURL(course, kind: .lectureNotes) else { throw LectureNotesError.noLibrary }
        let ordered = items.filter { picked[$0.id] != nil }
        let sources = ordered.compactMap { picked[$0.id]?.url }
        let existingURL = existing?.fileURL

        // Merge off the main thread; the PDFKit objects never leave the closure.
        let merged = try await Task.detached(priority: .userInitiated) { () throws -> (data: Data, existingPages: Int, counts: [Int]) in
            let output: PDFDocument
            if let existingURL {
                guard let doc = PDFDocument(url: existingURL) else { throw LectureNotesError.unreadable(existingURL.lastPathComponent) }
                output = doc
            } else {
                output = PDFDocument()
            }
            let before = output.pageCount
            var counts: [Int] = []
            for url in sources {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let doc = PDFDocument(url: url) else { throw LectureNotesError.unreadable(url.lastPathComponent) }
                for i in 0..<doc.pageCount {
                    if let page = doc.page(at: i) { output.insert(page, at: output.pageCount) }
                }
                counts.append(doc.pageCount)
            }
            guard let data = output.dataRepresentation() else { throw LectureNotesError.writeFailed("PDF export failed") }
            return (data, before, counts)
        }.value

        // Page counts as actually read (they may differ from the preview if a file changed).
        var real = ordered
        for i in real.indices where i < merged.counts.count { real[i].pageCount = merged.counts[i] }
        let added = LectureLogic.sections(for: real, existingPages: merged.existingPages)

        var index: LectureIndexFile
        do {
            index = try await readLectureIndex(course)
        } catch {
            throw LectureNotesError.writeFailed("Couldn't read existing lectures.json: \(error.localizedDescription)")
        }
        let target: URL
        if let existingURL {
            target = existingURL
            // Re-base: the old file's pages stay where they were, so existing sections keep their ranges.
            do { try await store.writeData(merged.data, to: target) } catch { throw LectureNotesError.writeFailed(error.localizedDescription) }
            if let existing, var m = try? await loadManifest(for: existing) {
                let sizes = (try? await store.pdfPageSizes(target)) ?? []
                let relative = store.relativePath(of: target)
                for p in merged.existingPages..<(merged.existingPages + merged.counts.reduce(0, +)) {
                    let size = sizes.indices.contains(p) ? sizes[p] : PageSize.a4Portrait
                    m.pages.append(Page(size: size, background: .pdf(path: relative, pageIndex: p)))
                }
                try? await saveManifest(m, for: existing)
            }
            if index.sections.isEmpty && merged.existingPages > 0 {
                // The earlier pages weren't split yet: keep them as one lecture so numbering stays honest.
                index.sections = [LectureSection(number: 1, startPage: 1, endPage: merged.existingPages)]
            }
        } else {
            let base = LibraryLayout.safeFileName("\(course.name) lecture notes")
            var url = shelf.appendingPathComponent(base + ".pdf")
            var n = 2
            while await store.exists(url) { url = shelf.appendingPathComponent("\(base) \(n).pdf"); n += 1 }
            try await store.ensureDirectory(shelf)
            do { try await store.writeData(merged.data, to: url) } catch { throw LectureNotesError.writeFailed(error.localizedDescription) }
            target = url
            if documents(in: course, kind: .lectureNotes).isEmpty {
                // The first lecture PDF of the course becomes the Main Notes and starts a fresh page space.
                index.mainNotes = MainNotesRef(kind: .pdf, fileName: url.lastPathComponent)
                index.sections = []
            }
        }
        index.sections = LectureLogic.appending(added, to: index.sections)
        await saveLectureIndex(index, for: course)
        await rescan(course)
        return added.count
    }

    /// Adds a handwritten lecture: one blank page at the end of the Main Notes (PDF or notebook); the editor adds more as you write.
    func addHandwrittenLecture(to document: DocumentSummary, in course: Course) async throws {
        var index = try await readLectureIndex(course)
        var m = try await loadManifest(for: document)
        let total = m.pages.count
        let first = total + 1
        _ = m.insertTemplatePage(at: m.pages.count)
        try await saveManifest(m, for: document)
        var sections = index.sections
        if sections.isEmpty && total > 0 { sections = [LectureSection(number: 1, startPage: 1, endPage: total)] }
        let number = (sections.map(\.number).max() ?? 0) + 1
        sections.append(LectureSection(number: number, startPage: first, endPage: first))
        index.sections = sections
        await saveLectureIndex(index, for: course)
        await rescan(course)
    }
}
