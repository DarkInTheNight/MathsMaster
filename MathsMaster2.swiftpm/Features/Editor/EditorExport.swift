import UIKit
import PencilKit

/// UserDefaults key (per install) for the name printed on hand-ins.
let editorHandInNameKey = "editor.handInName"

/// Export, print and hand-in for the open document (design plan §3.7, §3.8).
extension EditorModel {

    struct ExportResult {
        var data: Data
        var fileName: String
        /// A copy in the app's temporary folder, for the share sheet.
        var shareURL: URL
        /// Where it was saved in the library (`Exports/`), if that worked.
        var libraryURL: URL?
    }

    func pageIndices(for options: ExportOptions) -> [Int] {
        var indices: [Int]
        switch options.scope {
        case .all:
            indices = Array(manifest.pages.indices)
        case .current:
            indices = manifest.pages.indices.contains(currentPageIndex) ? [currentPageIndex] : []
        case .currentQuestion:
            let q = currentQuestion
            indices = manifest.pages.indices.filter { manifest.effectiveQuestion(ofPageAt: $0) == q }
        }
        // A notebook's last page(s) that were never written on (the page that grew automatically)
        // aren't exported or printed.
        if options.scope == .all {
            let withInk = canvasController.pagesWithInk()
            indices = AutoPagePolicy.droppingTrailingBlankPages(indices, kind: manifest.kind) { withInk.contains($0) }
        }
        if options.handIn {
            let order = manifest.handInPageOrder()
            let wanted = Set(indices)
            indices = order.filter { wanted.contains($0) }
        }
        return indices
    }

    /// What an example sheet exports, in order: the Print run without its unused trailing pages, or each question's
    /// pages in question order without theirs (design plan §3.7). A page counts as blank when its drawing has no strokes.
    func sheetEntries(for options: ExportOptions) -> [SheetExportPlanner.Entry] {
        commitShownRun()
        let drawings = currentDrawings()
        let hasInk: (UUID) -> Bool = { !(drawings[$0]?.strokes.isEmpty ?? true) }
        func current() -> [SheetExportPlanner.Entry] {
            guard manifest.pages.indices.contains(currentPageIndex) else { return [] }
            let page = manifest.pages[currentPageIndex]
            return [SheetExportPlanner.Entry(page: page, question: page.question, firstOfQuestion: false)]
        }
        switch sheetFormat {
        case .print:
            if options.scope == .current { return current() }
            return SheetExportPlanner.printRun(sheetRuns.printPages, hasInk: hasInk)
                .map { SheetExportPlanner.Entry(page: $0, question: nil, firstOfQuestion: false) }
        case .perQuestion:
            if options.scope == .current { return current() }
            let order = SheetExportPlanner.order(questions: questions.map(\.number), pages: sheetRuns.questionPages)
            if options.scope == .currentQuestion, let q = currentQuestion {
                return SheetExportPlanner.perQuestion(order: [q], pages: sheetRuns.questionPages, hasInk: hasInk, includeUnanswered: true)
            }
            return SheetExportPlanner.perQuestion(order: order, pages: sheetRuns.questionPages, hasInk: hasInk,
                                                  includeUnanswered: options.includeUnanswered)
        case nil:
            return []
        }
    }

    func exportFileName(options: ExportOptions) -> String {
        let courseName = course?.name ?? ""
        if options.handIn {
            let name = (UserDefaults.standard.string(forKey: editorHandInNameKey) ?? "").trimmingCharacters(in: .whitespaces)
            let surname = name.split(separator: " ").last.map(String.init) ?? ""
            let core = [courseName, manifest.title].filter { !$0.isEmpty }.joined(separator: " ")
            return LibraryLayout.safeFileName(surname.isEmpty ? core : "\(surname), \(core)") + ".pdf"
        }
        let base = manifest.title.localizedCaseInsensitiveContains(courseName) || courseName.isEmpty
            ? manifest.title : "\(courseName) – \(manifest.title)"
        return LibraryLayout.safeFileName(base) + ".pdf"
    }

    func renderPDF(options: ExportOptions) -> Data {
        if isExampleSheet, sheetFormat != nil { return renderSheetPDF(options: options) }
        let drawings = currentDrawings()
        let indices = pageIndices(for: options)
        let name = (UserDefaults.standard.string(forKey: editorHandInNameKey) ?? "").trimmingCharacters(in: .whitespaces)
        let items: [PDFExporter.Item] = indices.enumerated().compactMap { position, index in
            let page = manifest.pages[index]
            guard let source = backgroundSource(for: page) else { return nil }
            var parts: [String] = []
            if options.handIn, !name.isEmpty { parts.append(name) }
            if let course { parts.append(course.name) }
            parts.append(manifest.title)
            parts.append("\(position + 1) / \(indices.count)")
            return PDFExporter.Item(source: source, drawing: drawings[page.id] ?? PKDrawing(), footer: parts.joined(separator: "  ·  "))
        }
        return PDFExporter.render(items, title: manifest.title, options: options)
    }

    /// An example sheet: clean A4 pages with ink only (Print), or the questions joined in order with a small
    /// label and a bookmark on each question's first page (per-question PDF).
    private func renderSheetPDF(options: ExportOptions) -> Data {
        let drawings = currentDrawings()
        let entries = sheetEntries(for: options)
        let name = (UserDefaults.standard.string(forKey: editorHandInNameKey) ?? "").trimmingCharacters(in: .whitespaces)
        var items: [PDFExporter.Item] = []
        var bookmarks: [PDFExporter.Bookmark] = []
        for entry in entries {
            guard let source = backgroundSource(for: entry.page) else { continue }
            var parts: [String] = []
            if !name.isEmpty { parts.append(name) }
            if let course { parts.append(course.name) }
            parts.append(manifest.title)
            if let q = entry.question { parts.append("Q\(q)") }
            parts.append("\(items.count + 1) / \(entries.count)")
            var label: String?
            if sheetFormat == .perQuestion, entry.firstOfQuestion, let q = entry.question {
                if options.questionLabels { label = "Question \(q)" }
                if options.bookmarks { bookmarks.append(PDFExporter.Bookmark(title: "Question \(q)", pageIndex: items.count)) }
            }
            items.append(PDFExporter.Item(source: source, drawing: drawings[entry.page.id] ?? PKDrawing(),
                                          footer: parts.joined(separator: "  ·  "), label: label))
        }
        let data = PDFExporter.render(items, title: manifest.title, options: options)
        return PDFExporter.addBookmarks(bookmarks, to: data)
    }

    /// Renders, saves to `Exports/` in the library (so it also reaches the PC through iCloud)
    /// and to a temporary file for sharing.
    func export(options: ExportOptions) async -> ExportResult? {
        await ensureAllDrawingsLoaded()
        let data = renderPDF(options: options)
        let fileName = exportFileName(options: options)
        let shareURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do {
            try data.write(to: shareURL, options: .atomic)
        } catch {
            AppLog.shared.error("Couldn't write the export: \(error.localizedDescription)")
            return nil
        }
        var libraryURL: URL?
        if let store = libraryFileStore {
            let url = store.url(LibraryLayout.exportsDir).appendingPathComponent(fileName)
            do {
                try await store.writeData(data, to: url)
                libraryURL = url
            } catch {
                AppLog.shared.error("Couldn't save \(fileName) to Exports: \(error.localizedDescription)")
            }
        }
        AppLog.shared.info("Exported \(fileName) (\(data.count / 1024) KB)")
        return ExportResult(data: data, fileName: fileName, shareURL: shareURL, libraryURL: libraryURL)
    }

    func printPDF(options: ExportOptions) {
        Task { [weak self] in
            guard let self else { return }
            await self.ensureAllDrawingsLoaded()
            let data = self.renderPDF(options: options)
            PrintService.print(data, jobName: LibraryLayout.stripExtension(self.exportFileName(options: options)))
        }
    }
}
