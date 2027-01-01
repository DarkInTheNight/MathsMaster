import SwiftUI

/// v0.25: the course's single "Notes" section. Lecturer PDFs and your own notebooks sit side by side; one is the Main Notes
/// (badge, opens by default, target of Full Document | By Lecture, card generation and card linking).
struct CourseNotesSection: View {
    @Environment(LibraryStore.self) private var library
    @Environment(CardStore.self) private var cardStore
    @Environment(InboxStore.self) private var inbox
    @Environment(\.openRoute) private var openRoute

    let course: Course
    var importPDF: () -> Void
    var newNotebook: () -> Void
    var makeCards: (DocumentSummary) -> Void
    @Binding var showingMultiImport: Bool

    private enum Mode: String, CaseIterable, Identifiable {
        case full = "Full Document", byLecture = "By Lecture"
        var id: String { rawValue }
    }

    @State private var index = LectureIndexFile()
    @State private var mode: Mode = .full
    @State private var selected: Int?
    @State private var showingSplit = false
    @State private var showingDetect = false
    @State private var promptDocID: UUID?
    @State private var lastDocCount: Int?
    @State private var showingGenerate = false
    @State private var showingAllCards = false
    @State private var previewingLecture = false
    @State private var generatePreselected: [LectureSection] = []
    @State private var workingMessage: String?

    private var documents: [DocumentSummary] { library.notesDocuments(in: course) }
    private var main: DocumentSummary? { library.mainNotes(in: course, index: index) }
    private var cards: [Card] { cardStore.cards(in: course.id).filter { !$0.isDeleted } }

    /// Sections with ends recomputed from the document's current page count (handwriting adds pages at the end).
    private var sections: [LectureSection] {
        guard let main else { return [] }
        return LectureLogic.normalised(index.sections, totalPages: main.pageCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let main, promptDocID == main.id, main.kind == .lectureNotes, sections.count <= 1 { detectBanner }
            if documents.isEmpty { emptyState } else {
                DocumentGrid(documents: documents, colourFor: { _ in course.colour.color },
                             makeCards: { makeCards($0) }, mainID: main?.id, setMain: { doc in
                    Task { await library.setMainNotes(doc, in: course); await reload() }
                })
                if main != nil { lecturePanel }
            }
            if main != nil { LectureCardActions(course: course) }
        }
        .task(id: course.id) { await reload() }
        .onChange(of: library.documentsByCourse[course.id]?.count) { _, new in
            Task {
                await reload()
                // A single lecture PDF was just uploaded (no per-file lectures yet): offer one-tap detection.
                if let new, let old = lastDocCount, new > old, let main, main.kind == .lectureNotes, sections.count <= 1 { promptDocID = main.id }
                lastDocCount = new
            }
        }
        .sheet(isPresented: $showingDetect) {
            if let main {
                DetectLecturesSheet(course: course, notes: main) { Task { await reload(); mode = .byLecture } }
            }
        }
        .sheet(isPresented: $showingMultiImport, onDismiss: { Task { await reload() } }) {
            ImportLecturePDFsSheet(course: course, appendTo: mainPDF, existingSections: sections) { Task { await reload() } }
        }
        .sheet(isPresented: $showingSplit) {
            if let main { SplitLecturesSheet(course: course, notes: main, sections: sections) { Task { await reload() } } }
        }
        .sheet(isPresented: $showingGenerate) {
            if let main { GenerateLectureCardsSheet(course: course, notes: main, sections: sections, preselected: generatePreselected) }
        }
    }

    /// The Main Notes PDF, or the course's only/first lecture PDF (the one new lecture PDFs are appended to).
    private var mainPDF: DocumentSummary? {
        if let main, main.kind == .lectureNotes { return main }
        return library.documents(in: course, kind: .lectureNotes).first
    }

    private func reload() async {
        index = await library.loadLectureIndex(course)
        if lastDocCount == nil { lastDocCount = library.documentsByCourse[course.id]?.count }
        if selected == nil || !sections.contains(where: { $0.number == selected }) { selected = sections.first?.number }
    }

    // MARK: Header and add menu

    private var header: some View {
        HStack(spacing: 12) {
            Text("Notes").font(.title2.bold())
            Spacer()
            if let main, main.kind == .lectureNotes {
                Button { showingDetect = true } label: {
                    Label(sections.isEmpty ? "Detect lectures" : "Re-detect", systemImage: "sparkles")
                }
                .buttonStyle(.bordered).controlSize(.small)
                Button { showingSplit = true } label: {
                    Label(sections.isEmpty ? "Split" : "Edit lectures", systemImage: "scissors")
                }
                .buttonStyle(.bordered).controlSize(.small)
            }
            Menu {
                Button { importPDF() } label: { Label("Import lecture notes PDF…", systemImage: "doc.richtext") }
                Button { showingMultiImport = true } label: { Label("Import Lecture PDFs (combine)…", systemImage: "doc.on.doc") }
                Button { newNotebook() } label: { Label("New notebook", systemImage: "square.and.pencil") }
                if main != nil {
                    Divider()
                    if main?.kind == .lectureNotes {
                        Button { showingDetect = true } label: { Label(sections.isEmpty ? "Detect lectures (Antigravity)" : "Re-detect lectures (Antigravity)", systemImage: "sparkles") }
                    }
                    Button { showingSplit = true } label: { Label("Split into lectures…", systemImage: "scissors") }
                }
            } label: {
                Label("Add notes", systemImage: "plus")
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
    }

    private var detectBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles").foregroundStyle(Theme.accent)
            Text("Detect lectures automatically with Antigravity?").font(.subheadline.weight(.semibold))
            Spacer()
            Button("Dismiss") { promptDocID = nil }.buttonStyle(.bordered).controlSize(.small)
            Button("Detect") { promptDocID = nil; showingDetect = true }.buttonStyle(.borderedProminent).controlSize(.small)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.accent.opacity(0.12)))
    }

    private var emptyState: some View {
        HStack(spacing: 14) {
            Button(action: importPDF) {
                notesPrompt("square.and.arrow.down", "Import the lecture notes PDF, or Import Lecture PDFs to combine lecture1.pdf, lecture2.pdf…")
            }
            .buttonStyle(.plain)
            Button(action: newNotebook) {
                notesPrompt("square.and.pencil", "Or start your own notebook (blank, dotted, squared or ruled pages) for handwritten notes.")
            }
            .buttonStyle(.plain)
        }
    }

    private func notesPrompt(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title2)
            Text(text).multilineTextAlignment(.leading)
            Spacer()
        }
        .foregroundStyle(Theme.ink2)
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1.5, dash: [6, 6])))
    }

    // MARK: Full Document | By Lecture

    @ViewBuilder
    private var lecturePanel: some View {
        if let main {
            Panel {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Label(main.title, systemImage: main.kind == .notebook ? "pencil.and.scribble" : "doc.richtext").font(.headline)
                        Text("Main").font(.caption2.weight(.bold)).padding(.horizontal, 7).padding(.vertical, 2)
                            .foregroundStyle(.white).background(Theme.accent, in: Capsule())
                        Spacer()
                        if documents.count > 1 {
                            Text("Long-press a tile to change the Main Notes").font(.caption).foregroundStyle(Theme.ink2)
                        }
                    }
                    Picker("View", selection: $mode) {
                        ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    switch mode {
                    case .full: fullDocument(main)
                    case .byLecture: byLecture(main)
                    }
                    if let workingMessage { Text(workingMessage).font(.caption).foregroundStyle(Theme.ink2) }
                }
            }
        }
    }

    private func fullDocument(_ main: DocumentSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("The whole document, page by page: \(main.pageCount) page\(main.pageCount == 1 ? "" : "s")\(sections.isEmpty ? "" : " · \(sections.count) lectures").")
                .foregroundStyle(Theme.ink2)
            HStack(spacing: 10) {
                Button { openRoute(.document(main)) } label: { Label("Open Full Document", systemImage: "book") }
                    .buttonStyle(.borderedProminent)
                if sections.isEmpty {
                    if main.kind == .lectureNotes {
                        Button { showingDetect = true } label: { Label("Detect lectures (Antigravity)", systemImage: "sparkles") }
                            .buttonStyle(.bordered)
                    }
                    Button { showingSplit = true } label: { Label("Split into lectures…", systemImage: "scissors") }
                        .buttonStyle(.bordered)
                }
            }
        }
    }

    private func byLecture(_ main: DocumentSummary) -> some View {
        let counts = LectureLogic.cardCounts(cards)
        let current = sections.first { $0.number == selected } ?? sections.first
        return VStack(alignment: .leading, spacing: 12) {
            if sections.isEmpty {
                Text("No lectures marked yet. Split this document, or import each lecture's PDF.").foregroundStyle(Theme.ink2)
                HStack(spacing: 10) {
                    if main.kind == .lectureNotes {
                        Button { showingDetect = true } label: { Label("Detect lectures (Antigravity)", systemImage: "sparkles") }.buttonStyle(.borderedProminent)
                    }
                    if main.kind == .lectureNotes {
                        Button { showingSplit = true } label: { Label("Split into lectures…", systemImage: "scissors") }.buttonStyle(.bordered)
                    } else {
                        Button { showingSplit = true } label: { Label("Split into lectures…", systemImage: "scissors") }.buttonStyle(.borderedProminent)
                    }
                    Button { showingMultiImport = true } label: { Label("Import Lecture PDFs…", systemImage: "doc.on.doc") }.buttonStyle(.bordered)
                }
            } else {
                strip(counts: counts, current: current)
                if let current { lectureDetail(current, main: main, count: counts[current.number] ?? 0) }
            }
        }
    }

    private func strip(counts: [Int: Int], current: LectureSection?) -> some View {
        HStack(spacing: 8) {
            Button { step(-1, from: current) } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.bordered).disabled(current.flatMap { LectureLogic.neighbour(of: $0, in: sections, step: -1) } == nil)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(LectureLogic.sorted(sections)) { section in
                        let n = counts[section.number] ?? 0
                        let isCurrent = section.number == current?.number
                        Button { selected = section.number } label: {
                            HStack(spacing: 5) {
                                Text("Lecture \(section.number)").font(.subheadline.weight(isCurrent ? .bold : .medium))
                                if n > 0 {
                                    Text("\(n)").font(.caption2.weight(.bold)).padding(.horizontal, 5).padding(.vertical, 1)
                                        .background((isCurrent ? Color.white : Theme.accent).opacity(0.25), in: Capsule())
                                    Image(systemName: "checkmark.circle.fill").font(.caption)
                                } else if section.cardsGeneratedAt != nil {
                                    Image(systemName: "checkmark.circle").font(.caption)
                                } else {
                                    Circle().fill(Theme.hard).frame(width: 6, height: 6)
                                }
                            }
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .foregroundStyle(isCurrent ? Color.white : Theme.ink)
                            .background(isCurrent ? Theme.accent : Theme.surface2, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Menu {
                        Button { Task { await addHandwrittenLecture() } } label: { Label("Handwritten lecture (blank page)", systemImage: "pencil.and.scribble") }
                        Button { showingMultiImport = true } label: { Label("Lecture PDF(s)…", systemImage: "doc.badge.plus") }
                    } label: {
                        Label("New Lecture", systemImage: "plus").font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Theme.accentSoft, in: Capsule())
                    }
                }
            }
            Button { step(1, from: current) } label: { Image(systemName: "chevron.right") }
                .buttonStyle(.bordered).disabled(current.flatMap { LectureLogic.neighbour(of: $0, in: sections, step: 1) } == nil)
        }
    }

    private func step(_ delta: Int, from current: LectureSection?) {
        guard let current, let next = LectureLogic.neighbour(of: current, in: sections, step: delta) else { return }
        selected = next.number
    }

    private func lectureDetail(_ lecture: LectureSection, main: DocumentSummary, count: Int) -> some View {
        let linked = LectureCards.cards(forLecture: lecture.number, in: cards)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(lecture.title).font(.title3.bold())
                Text(lecture.pageRangeLabel).foregroundStyle(Theme.ink2)
                Spacer()
                Text(count > 0 ? "\(count) card\(count == 1 ? "" : "s")" : "No cards yet").foregroundStyle(Theme.ink2)
            }
            HStack(spacing: 10) {
                Button { openRoute(.documentPage(main, pageID: nil, pageIndex: lecture.startPage - 1)) } label: {
                    Label("Open \(lecture.title)", systemImage: "book")
                }.buttonStyle(.borderedProminent)
                if !linked.isEmpty {
                    Button {
                        openRoute(.study(.customCards(linked.map(\.id), scope: .course(course.id), title: lecture.title)))
                    } label: { Label("Study this lecture's cards", systemImage: "rectangle.on.rectangle.angled") }
                        .buttonStyle(.bordered)
                }
                if main.kind == .lectureNotes {
                    Button { previewingLecture.toggle() } label: {
                        Label(previewingLecture ? "Hide preview" : "Preview", systemImage: "eye")
                    }.buttonStyle(.bordered)
                    Button { generatePreselected = [lecture]; showingGenerate = true } label: {
                        Label(count > 0 ? "Generate more" : "Generate cards", systemImage: "sparkles")
                    }.buttonStyle(.bordered)
                }
            }
            if previewingLecture, main.kind == .lectureNotes {
                LectureCropPreview(lecture: lecture, pdfURL: main.fileURL).id(lecture.id)
            }
            if !linked.isEmpty {
                ForEach(linked.prefix(showingAllCards ? linked.count : 6)) { card in
                    HStack(spacing: 10) {
                        Button {
                            openRoute(.study(.singleCard(card, courseName: course.name)))
                        } label: {
                            HStack(spacing: 8) {
                                if let order = card.courseOrder {
                                    CourseOrderBadge(order: order)
                                }
                                Text(CardText.plainPreview(card.front, limit: 90))
                                    .lineLimit(1)
                                    .foregroundStyle(Theme.ink)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 4)
                                if let section = card.section {
                                    Text(section)
                                        .font(.caption)
                                        .foregroundStyle(Theme.ink2)
                                        .lineLimit(1)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Theme.ink2.opacity(0.6))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open card \(CardText.plainPreview(card.front, limit: 60))")
                        if let page = LectureCards.notePage(of: card) {
                            Button { openRoute(.documentPage(main, pageID: nil, pageIndex: page - 1)) } label: {
                                Label("p. \(page)", systemImage: "link").font(.caption.weight(.semibold))
                            }.buttonStyle(.bordered).controlSize(.mini)
                        }
                    }
                    .padding(.vertical, 2)
                }
                if linked.count > 6 {
                    Button { showingAllCards.toggle() } label: { Text(showingAllCards ? "Show fewer" : "Show all \(linked.count)") }
                        .font(.caption.weight(.semibold))
                }
            }
        }
    }

    private func addHandwrittenLecture() async {
        guard let main else { return }
        do {
            try await library.addHandwrittenLecture(to: main, in: course)
            await reload()
            selected = sections.last?.number
        } catch {
            workingMessage = "Couldn't add a lecture: \(error.localizedDescription)"
        }
    }
}

/// "Generate cards for Lecture 13" / "Generate for specific lectures…" / "Link existing cards to notes (Antigravity)".
/// Shown under the Notes section and in the course's Cards section. Works on the Main Notes.
struct LectureCardActions: View {
    @Environment(LibraryStore.self) private var library
    @Environment(CardStore.self) private var cardStore
    let course: Course

    @State private var index = LectureIndexFile()
    @State private var showingGenerate = false
    @State private var showingLink = false
    @State private var preselected: [LectureSection] = []

    private var main: DocumentSummary? { library.mainNotes(in: course, index: index) }
    private var cards: [Card] { cardStore.cards(in: course.id).filter { !$0.isDeleted } }
    private var sections: [LectureSection] {
        guard let main else { return [] }
        return LectureLogic.normalised(index.sections, totalPages: main.pageCount)
    }

    var body: some View {
        let uncovered = LectureLogic.uncovered(sections, cards: cards)
        Group {
            if let main, main.kind == .lectureNotes {
                HStack(spacing: 10) {
                    if let title = LectureLogic.generateButtonTitle(for: uncovered) {
                        Button { preselected = uncovered; showingGenerate = true } label: { Label(title, systemImage: "sparkles") }
                            .buttonStyle(.borderedProminent)
                    }
                    if !sections.isEmpty {
                        Button { preselected = []; showingGenerate = true } label: { Label("Generate for specific lectures…", systemImage: "checklist") }
                            .buttonStyle(.bordered)
                    }
                    if !cards.isEmpty {
                        Button { showingLink = true } label: { Label("Link existing cards to notes (Antigravity)", systemImage: "link") }
                            .buttonStyle(.bordered)
                    }
                }
                .controlSize(.small)
            }
        }
        .task(id: course.id) { index = await library.loadLectureIndex(course) }
        .sheet(isPresented: $showingGenerate, onDismiss: { Task { index = await library.loadLectureIndex(course) } }) {
            if let main { GenerateLectureCardsSheet(course: course, notes: main, sections: sections, preselected: preselected) }
        }
        .sheet(isPresented: $showingLink, onDismiss: { Task { index = await library.loadLectureIndex(course) } }) {
            if let main { LinkCardsSheet(course: course, notes: main, sections: sections) }
        }
    }
}
