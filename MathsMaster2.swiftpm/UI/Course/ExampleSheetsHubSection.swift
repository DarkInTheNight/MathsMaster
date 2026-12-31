import SwiftUI
import PDFKit
import UniformTypeIdentifiers
import UIKit

/// Course-level Example Sheets & Supervision Hub section (`supo-hub-and-ia-import-spec.md` §3.3.1).
/// Unites primary `.exampleSheet` documents and standalone sheetless supervisions (`Revision Supo`,
/// pre-sheet submissions) with their inline 30 pt companion slot pills (`Marked & Corrected`,
/// `Supo Notes`, and extra sheet attachments).
struct ExampleSheetsHubSection: View {
    @Environment(LibraryStore.self) private var library
    @Environment(DeleteActions.self) private var actions
    @Environment(\.openRoute) private var openRoute

    let course: Course
    @Binding var showingMineSheets: Bool
    let makeCards: (DocumentSummary) -> Void

    private struct CustomSupoSlot: Identifiable, Hashable {
        let id = UUID()
        var title: String
        var supoKey: String
        var sheetNumber: Int?
    }

    private enum ImportIntent {
        case primarySheet
        case newCompanion(SupoDocumentMeta, suggestedStem: String)
        case replaceMarked(DocumentSummary, newStage: MarkedWorkStage)
        case appendSupoNotes(DocumentSummary)
        case multiSupoNotes(SupoDocumentMeta, suggestedStem: String)
    }

    private struct ScanRequest: Identifiable {
        let id = UUID()
        var fileName: String
        var meta: SupoDocumentMeta
        var replacing: DocumentSummary? = nil
        var newStage: MarkedWorkStage? = nil
    }

    private struct PendingMultiSupoNotes {
        var urls: [URL]
        var meta: SupoDocumentMeta
        var suggestedStem: String
    }

    @State private var customSlots: [CustomSupoSlot] = []
    @State private var showingNewSupoGroup = false
    @State private var importIntent: ImportIntent?
    @State private var showingImporter = false
    @State private var allowsMultiSelect = false
    @State private var scanRequest: ScanRequest?
    @State private var pendingMultiSupo: PendingMultiSupoNotes?
    @State private var renamingDocument: DocumentSummary?

    private var exampleSheets: [DocumentSummary] {
        library.documents(in: course, kind: .exampleSheet)
    }

    private var supoCompanions: [DocumentSummary] {
        library.documents(in: course, kind: .courseDocument).filter { doc in
            guard let role = doc.supoMeta?.role else { return false }
            return role != .courseHandout
        }
    }

    private var docsByID: [UUID: DocumentSummary] {
        Dictionary(safePairs: (exampleSheets + supoCompanions).map { ($0.id, $0) })
    }

    private var blueprints: [SupoGroupBlueprint] {
        let descriptors = (exampleSheets + supoCompanions).map {
            SupoDocDescriptor(id: $0.id, kind: $0.kind, title: $0.title, supoMeta: $0.supoMeta)
        }
        var built = SupoGrouping.buildGroups(from: descriptors)
        let existingKeys = Set(built.compactMap { $0.supoKey?.lowercased() })
        for slot in customSlots where !existingKeys.contains(slot.supoKey.lowercased()) {
            built.append(SupoGroupBlueprint(
                id: "custom:\(slot.id.uuidString)",
                title: slot.title,
                supoKey: slot.supoKey,
                sheetNumber: slot.sheetNumber,
                primarySheetID: nil,
                markedWorkID: nil,
                supoNotesIDs: [],
                attachmentIDs: []
            ))
        }
        return built.sorted { lhs, rhs in
            let lNum = lhs.sheetNumber ?? 50
            let rNum = rhs.sheetNumber ?? 50
            if lNum != rNum { return lNum < rNum }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text("Example sheets").font(.title2.bold())
                Spacer()
                Button {
                    showingNewSupoGroup = true
                } label: {
                    Label("Revision / Supo", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !exampleSheets.isEmpty {
                    Button {
                        showingMineSheets = true
                    } label: {
                        Label("Mine sheets (Antigravity)", systemImage: "sparkles")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if blueprints.isEmpty {
                Button {
                    beginImport(.primarySheet, multiSelect: true)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "square.and.arrow.down")
                            .font(.title2)
                        Text("Import example sheet PDFs. Each gets an answers notebook and supervision companion slots.")
                            .multilineTextAlignment(.leading)
                        Spacer()
                    }
                    .foregroundStyle(Theme.ink2)
                    .padding(20)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1.5, dash: [6, 6]))
                    )
                }
                .buttonStyle(.plain)
            } else {
                VStack(spacing: 12) {
                    ForEach(blueprints) { group in
                        ExampleSheetHubRow(
                            course: course,
                            group: group,
                            docsByID: docsByID,
                            onOpen: { doc in openRoute(.document(doc)) },
                            onRename: { doc in renamingDocument = doc },
                            onMakeCards: makeCards,
                            onImportSheet: {
                                beginImport(.primarySheet, multiSelect: false)
                            },
                            onImportMarked: { stage in
                                let meta = companionMeta(for: group, role: .markedWork, markedStage: stage)
                                let suffix = stage == .unmarkedSubmission ? "Submission" : "Marked"
                                beginImport(.newCompanion(meta, suggestedStem: "\(group.title) \(suffix)"), multiSelect: false)
                            },
                            onScanMarked: { existing in
                                let meta = companionMeta(for: group, role: .markedWork, markedStage: .markedAndCorrected)
                                scanRequest = ScanRequest(
                                    fileName: "\(group.title) Marked",
                                    meta: meta,
                                    replacing: existing,
                                    newStage: .markedAndCorrected
                                )
                            },
                            onReplaceMarked: { existing in
                                beginImport(.replaceMarked(existing, newStage: .markedAndCorrected), multiSelect: false)
                            },
                            onImportSupoNotes: {
                                let meta = companionMeta(for: group, role: .supoNotes)
                                beginImport(.multiSupoNotes(meta, suggestedStem: "\(group.title) Supo Notes"), multiSelect: true)
                            },
                            onScanSupoNotes: {
                                let meta = companionMeta(for: group, role: .supoNotes)
                                scanRequest = ScanRequest(fileName: "\(group.title) Supo Notes", meta: meta)
                            },
                            onNewSupoNotebook: {
                                Task { await createHandwrittenSupoNotebook(for: group) }
                            },
                            onAppendSupoNotes: { existing in
                                beginImport(.appendSupoNotes(existing), multiSelect: true)
                            },
                            onImportAttachment: {
                                let meta = companionMeta(for: group, role: .sheetAttachment)
                                beginImport(.newCompanion(meta, suggestedStem: "\(group.title) Attachment"), multiSelect: true)
                            },
                            onScanAttachment: {
                                let meta = companionMeta(for: group, role: .sheetAttachment)
                                scanRequest = ScanRequest(fileName: "\(group.title) Attachment", meta: meta)
                            }
                        )
                    }
                }
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.pdf], allowsMultipleSelection: allowsMultiSelect) { result in
            switch result {
            case .success(let urls):
                handlePickedPDFs(urls)
            case .failure(let error):
                AppLog.shared.error("Supo PDF picker failed: \(error.localizedDescription)")
            }
        }
        .sheet(isPresented: $showingNewSupoGroup) {
            NameEntrySheet(
                title: "New supervision group",
                placeholder: "e.g. Revision Supo",
                confirmLabel: "Create",
                initialText: "Revision Supo"
            ) { title in
                let trimmed = title.isEmpty ? "Revision Supo" : title
                let inferred = SupoDocumentMeta.inferSupoKey(from: trimmed)
                let key = inferred?.key ?? SupoGrouping.slugifySupoKey(from: trimmed)
                let num = inferred?.number ?? (key == "revision" ? 90 : nil)
                if !customSlots.contains(where: { $0.supoKey.lowercased() == key.lowercased() }) {
                    customSlots.append(CustomSupoSlot(title: trimmed, supoKey: key, sheetNumber: num))
                }
            }
        }
        .sheet(item: $renamingDocument) { doc in
            NameEntrySheet(
                title: "Rename document",
                placeholder: "Document title",
                confirmLabel: "Rename",
                initialText: doc.title
            ) { newTitle in
                guard !newTitle.isEmpty, newTitle != doc.title else { return }
                Task { await renameDocument(doc, to: newTitle) }
            }
        }
        .sheet(item: $scanRequest) { req in
            DocumentScannerView(
                onComplete: { pdfData in
                    scanRequest = nil
                    Task {
                        if let existing = req.replacing {
                            await replaceWithScannedPDFData(pdfData, existing: existing, newStage: req.newStage)
                        } else if let doc = await library.importSupoPDFData(pdfData, fileName: req.fileName, into: course, meta: req.meta) {
                            openRoute(.document(doc))
                        }
                    }
                },
                onCancel: { scanRequest = nil }
            )
            .ignoresSafeArea()
        }
        .confirmationDialog(
            "Import \(pendingMultiSupo?.urls.count ?? 0) Supo Notes PDFs",
            isPresented: Binding(get: { pendingMultiSupo != nil }, set: { if !$0 { pendingMultiSupo = nil } }),
            titleVisibility: .visible
        ) {
            Button("Combine into one PDF") {
                if let pending = pendingMultiSupo {
                    pendingMultiSupo = nil
                    Task { await combineAndImportSupoNotes(pending) }
                }
            }
            Button("Keep separate") {
                if let pending = pendingMultiSupo {
                    pendingMultiSupo = nil
                    Task {
                        for url in pending.urls {
                            _ = await library.importSupoDocument(from: url, into: course, meta: pending.meta)
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) { pendingMultiSupo = nil }
        } message: {
            Text("Combine merges all picked PDFs in order into one Supo Notes document. Keep separate creates one pill per PDF.")
        }
    }

    // MARK: Actions

    private func beginImport(_ intent: ImportIntent, multiSelect: Bool) {
        importIntent = intent
        allowsMultiSelect = multiSelect
        showingImporter = true
    }

    private func companionMeta(for group: SupoGroupBlueprint, role: SupoDocumentRole, markedStage: MarkedWorkStage? = nil) -> SupoDocumentMeta {
        SupoDocumentMeta(
            role: role,
            parentSheetID: group.primarySheetID,
            supoKey: group.supoKey ?? SupoGrouping.slugifySupoKey(from: group.title),
            supoTitle: group.title,
            sheetNumber: group.sheetNumber,
            markedStage: markedStage
        )
    }

    private func handlePickedPDFs(_ urls: [URL]) {
        guard !urls.isEmpty, let intent = importIntent else { return }
        importIntent = nil
        switch intent {
        case .primarySheet:
            Task { await library.importPDFs(urls, into: course, kind: .exampleSheet) }
        case .newCompanion(let meta, _):
            Task {
                for url in urls {
                    _ = await library.importSupoDocument(from: url, into: course, meta: meta)
                }
            }
        case .replaceMarked(let existing, let stage):
            if let first = urls.first {
                Task { _ = await library.replaceSupoDocumentPDF(existing, with: first, updatingStage: stage) }
            }
        case .appendSupoNotes(let existing):
            Task { await appendPDFs(urls, to: existing) }
        case .multiSupoNotes(let meta, let stem):
            if urls.count >= 2 {
                pendingMultiSupo = PendingMultiSupoNotes(urls: urls, meta: meta, suggestedStem: stem)
            } else if let first = urls.first {
                Task { _ = await library.importSupoDocument(from: first, into: course, meta: meta) }
            }
        }
    }

    private func combineAndImportSupoNotes(_ pending: PendingMultiSupoNotes) async {
        let urls = pending.urls
        let mergedData: Data? = await Task.detached(priority: .userInitiated) {
            let output = PDFDocument()
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let doc = PDFDocument(url: url) else { continue }
                for i in 0..<doc.pageCount {
                    if let page = doc.page(at: i) {
                        output.insert(page, at: output.pageCount)
                    }
                }
            }
            return output.pageCount > 0 ? output.dataRepresentation() : nil
        }.value
        guard let mergedData else { return }
        _ = await library.importSupoPDFData(mergedData, fileName: pending.suggestedStem, into: course, meta: pending.meta)
    }

    /// Appends picked PDFs onto an existing Supo Notes PDF in place, preserving existing page UUIDs & ink.
    private func appendPDFs(_ urls: [URL], to existing: DocumentSummary) async {
        guard let store = library.fileStore else { return }
        let existingURL = existing.fileURL
        let merged: (data: Data, previousCount: Int, addedCount: Int)? = await Task.detached(priority: .userInitiated) {
            guard let output = PDFDocument(url: existingURL) else { return nil }
            let before = output.pageCount
            var added = 0
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let doc = PDFDocument(url: url) else { continue }
                for i in 0..<doc.pageCount {
                    if let page = doc.page(at: i) {
                        output.insert(page, at: output.pageCount)
                        added += 1
                    }
                }
            }
            guard added > 0, let data = output.dataRepresentation() else { return nil }
            return (data, before, added)
        }.value
        guard let merged else { return }
        do {
            try await store.writeData(merged.data, to: existingURL)
            var manifest = try await library.loadManifest(for: existing)
            let sizes = try await store.pdfPageSizes(existingURL)
            let relative = store.relativePath(of: existingURL)
            for p in merged.previousCount..<(merged.previousCount + merged.addedCount) {
                let size = sizes.indices.contains(p) ? sizes[p] : PageSize.a4Portrait
                manifest.pages.append(Page(size: size, background: .pdf(path: relative, pageIndex: p)))
            }
            try await library.saveManifest(manifest, for: existing)
            await library.rescan(course)
        } catch {
            AppLog.shared.error("Appending PDFs to \(existing.title) failed: \(error.localizedDescription)")
        }
    }

    private func replaceWithScannedPDFData(_ data: Data, existing: DocumentSummary, newStage: MarkedWorkStage?) async {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-scan.pdf")
        do {
            try data.write(to: tempURL, options: .atomic)
            defer { try? FileManager.default.removeItem(at: tempURL) }
            if let updated = await library.replaceSupoDocumentPDF(existing, with: tempURL, updatingStage: newStage) {
                openRoute(.document(updated))
            }
        } catch {
            AppLog.shared.error("Saving scanned replacement PDF failed: \(error.localizedDescription)")
        }
    }

    private func createHandwrittenSupoNotebook(for group: SupoGroupBlueprint) async {
        let a4 = CGRect(x: 0, y: 0, width: PageSize.a4Portrait.width, height: PageSize.a4Portrait.height)
        let pdfData = UIGraphicsPDFRenderer(bounds: a4).pdfData { ctx in
            ctx.beginPage()
            UIColor.white.setFill()
            ctx.fill(a4)
        }
        let meta = companionMeta(for: group, role: .supoNotes)
        let name = "\(group.title) Supo Notes"
        if let doc = await library.importSupoPDFData(pdfData, fileName: name, into: course, meta: meta) {
            openRoute(.document(doc))
        }
    }

    private func renameDocument(_ doc: DocumentSummary, to newTitle: String) async {
        do {
            var manifest = try await library.loadManifest(for: doc)
            manifest.title = newTitle
            try await library.saveManifest(manifest, for: doc)
        } catch {
            AppLog.shared.error("Renaming \(doc.title) failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - ExampleSheetHubRow

private struct ExampleSheetHubRow: View {
    @Environment(DeleteActions.self) private var actions

    let course: Course
    let group: SupoGroupBlueprint
    let docsByID: [UUID: DocumentSummary]

    let onOpen: (DocumentSummary) -> Void
    let onRename: (DocumentSummary) -> Void
    let onMakeCards: (DocumentSummary) -> Void
    let onImportSheet: () -> Void
    let onImportMarked: (MarkedWorkStage) -> Void
    let onScanMarked: (DocumentSummary?) -> Void
    let onReplaceMarked: (DocumentSummary) -> Void
    let onImportSupoNotes: () -> Void
    let onScanSupoNotes: () -> Void
    let onNewSupoNotebook: () -> Void
    let onAppendSupoNotes: (DocumentSummary) -> Void
    let onImportAttachment: () -> Void
    let onScanAttachment: () -> Void

    private var primarySheet: DocumentSummary? { group.primarySheetID.flatMap { docsByID[$0] } }
    private var markedWork: DocumentSummary? { group.markedWorkID.flatMap { docsByID[$0] } }
    private var supoNotes: [DocumentSummary] { group.supoNotesIDs.compactMap { docsByID[$0] } }
    private var attachments: [DocumentSummary] { group.attachmentIDs.compactMap { docsByID[$0] } }
    private var defaultOpenDoc: DocumentSummary? { primarySheet ?? markedWork ?? supoNotes.first ?? attachments.first }

    var body: some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 3)
                .fill(course.colour.color)
                .frame(width: 5)
                .padding(.vertical, 10)
                .padding(.leading, 10)

            VStack(alignment: .leading, spacing: 10) {
                headerRow
                Divider()
                companionPillsRow
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
    }

    @ViewBuilder
    private var headerRow: some View {
        let content = HStack(spacing: 10) {
            Text(group.title)
                .font(.headline)
                .foregroundStyle(Theme.ink)
                .lineLimit(1)

            if primarySheet == nil {
                Text("Standalone")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .foregroundStyle(Theme.ink2)
                    .background(Theme.surface2, in: Capsule())
            }

            Spacer(minLength: 8)

            if let summary = progressSummary {
                Text(summary)
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink2)
                    .lineLimit(1)
            }

            if defaultOpenDoc != nil {
                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.ink2.opacity(0.6))
            }
        }
        .contentShape(Rectangle())

        if let doc = defaultOpenDoc {
            let button = Button { onOpen(doc) } label: { content }.buttonStyle(.plain)
            if let sheet = primarySheet {
                button.longPressDelete(actions.request(for: sheet)) {
                    Button { onRename(sheet) } label: { Label("Rename…", systemImage: "pencil") }
                    Button { onMakeCards(sheet) } label: { Label("Make cards with Antigravity", systemImage: "sparkles") }
                }
            } else {
                button
            }
        } else {
            content
        }
    }

    private var progressSummary: String? {
        if let sheet = primarySheet?.sheet, !sheet.questions.isEmpty {
            var parts = ["\(sheet.doneCount)/\(sheet.questions.count) done"]
            if sheet.stuckCount > 0 { parts.append("\(sheet.stuckCount) stuck") }
            return parts.joined(separator: " · ")
        }
        if let markedSheet = markedWork?.sheet, !markedSheet.questions.isEmpty {
            return "\(markedSheet.questions.count) question\(markedSheet.questions.count == 1 ? "" : "s")"
        }
        if primarySheet != nil {
            return "Tap to open"
        }
        return nil
    }

    private var companionPillsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                markedSlotPill
                supoNotesPills
                ForEach(attachments) { doc in
                    attachmentPill(doc)
                }
                if primarySheet == nil {
                    Button(action: onImportSheet) {
                        dashedPillLabel("Sheet PDF", systemImage: "plus")
                    }
                    .buttonStyle(.plain)
                }
                attachMenuPill
            }
            .padding(.vertical, 1)
        }
    }

    @ViewBuilder
    private var markedSlotPill: some View {
        if let marked = markedWork {
            let stage = marked.supoMeta?.markedStage ?? .markedAndCorrected
            let isUnmarked = stage == .unmarkedSubmission
            let qCount = marked.sheet?.questions.count ?? 0
            let countBadge = qCount > 0 ? "\(qCount) Q" : "\(marked.pageCount)p"
            let label = isUnmarked ? "Submission · \(countBadge)" : "Marked & Corrected · \(countBadge)"
            let symbol = isUnmarked ? "arrow.up.circle.fill" : "checkmark.circle.fill"
            let tint = isUnmarked ? Theme.hard : Theme.good

            Button { onOpen(marked) } label: {
                filledPillLabel(label, systemImage: symbol, tint: tint)
            }
            .buttonStyle(.plain)
            .longPressDelete(actions.request(for: marked)) {
                Button {
                    onReplaceMarked(marked)
                } label: {
                    Label(isUnmarked ? "Upload Marked PDF…" : "Replace Marked PDF…", systemImage: "arrow.triangle.2.circlepath")
                }
                if DocumentScannerView.isSupported {
                    Button {
                        onScanMarked(marked)
                    } label: {
                        Label("Scan Marked Paper…", systemImage: "camera.viewfinder")
                    }
                }
                Button { onRename(marked) } label: { Label("Rename…", systemImage: "pencil") }
                Button { onMakeCards(marked) } label: { Label("Make cards with Antigravity", systemImage: "sparkles") }
            }
        } else {
            Menu {
                Button { onImportMarked(.markedAndCorrected) } label: {
                    Label("Import Marked PDF…", systemImage: "doc.badge.plus")
                }
                if DocumentScannerView.isSupported {
                    Button { onScanMarked(nil) } label: {
                        Label("Scan Marked Paper…", systemImage: "camera.viewfinder")
                    }
                }
                Button { onImportMarked(.unmarkedSubmission) } label: {
                    Label("Import Unmarked Submission…", systemImage: "arrow.up.doc")
                }
            } label: {
                dashedPillLabel("Marked / Scan", systemImage: "plus")
            }
        }
    }

    @ViewBuilder
    private var supoNotesPills: some View {
        if supoNotes.isEmpty {
            Menu {
                Button(action: onImportSupoNotes) {
                    Label("Import PDF(s)…", systemImage: "doc.on.doc")
                }
                if DocumentScannerView.isSupported {
                    Button(action: onScanSupoNotes) {
                        Label("Scan Paper…", systemImage: "camera.viewfinder")
                    }
                }
                Button(action: onNewSupoNotebook) {
                    Label("New Handwritten Notebook…", systemImage: "pencil.and.scribble")
                }
            } label: {
                dashedPillLabel("Supo Notes", systemImage: "plus")
            }
        } else {
            ForEach(Array(supoNotes.enumerated()), id: \.element.id) { idx, note in
                let base = supoNotes.count > 1 ? "Supo Notes \(idx + 1)" : "Supo Notes"
                let label = "\(base) · \(note.pageCount)p"
                Button { onOpen(note) } label: {
                    filledPillLabel(label, systemImage: "doc.text.fill", tint: Theme.accent)
                }
                .buttonStyle(.plain)
                .longPressDelete(actions.request(for: note)) {
                    Button { onAppendSupoNotes(note) } label: {
                        Label("Append / Combine PDF…", systemImage: "doc.badge.plus")
                    }
                    Button(action: onImportSupoNotes) {
                        Label("Add 2nd Supo Notes…", systemImage: "plus.rectangle.on.rectangle")
                    }
                    Button { onRename(note) } label: { Label("Rename…", systemImage: "pencil") }
                    Button { onMakeCards(note) } label: { Label("Make cards with Antigravity", systemImage: "sparkles") }
                }
            }
        }
    }

    private func attachmentPill(_ doc: DocumentSummary) -> some View {
        let shortTitle = SupoGrouping.trimmedAttachmentLabel(
            title: doc.title,
            groupTitle: group.title,
            courseName: course.name
        )
        let label = "\(shortTitle) · \(doc.pageCount)p"
        return Button { onOpen(doc) } label: {
            filledPillLabel(label, systemImage: "paperclip", tint: Theme.ink2)
        }
        .buttonStyle(.plain)
        .longPressDelete(actions.request(for: doc)) {
            Button { onRename(doc) } label: { Label("Rename…", systemImage: "pencil") }
            Button { onMakeCards(doc) } label: { Label("Make cards with Antigravity", systemImage: "sparkles") }
        }
    }

    private var attachMenuPill: some View {
        Menu {
            Button(action: onImportAttachment) {
                Label("Import PDF…", systemImage: "paperclip")
            }
            if DocumentScannerView.isSupported {
                Button(action: onScanAttachment) {
                    Label("Scan Document…", systemImage: "camera.viewfinder")
                }
            }
        } label: {
            dashedPillLabel("Attach", systemImage: "paperclip")
        }
    }

    private func filledPillLabel(_ title: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .frame(height: 30)
        .foregroundStyle(tint)
        .background(tint.opacity(0.12), in: Capsule())
    }

    private func dashedPillLabel(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .frame(height: 30)
        .foregroundStyle(Theme.ink2)
        .background(
            Capsule()
                .strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
        )
    }
}
