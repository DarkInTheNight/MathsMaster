import SwiftUI
import UIKit
import UniformTypeIdentifiers

// v0.25 sheets for the course Notes section: import + combine lecture PDFs, split into lectures,
// generate cards for chosen lectures, and link existing cards to the notes.

// MARK: Picker

/// `UIDocumentPickerViewController` with multi-select for PDFs. Files arrive as local copies.
struct MultiPDFPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.pdf], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick, onCancel: onCancel) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        let onCancel: () -> Void
        init(onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) { self.onPick = onPick; self.onCancel = onCancel }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onPick(urls) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onCancel() }
    }
}

// MARK: Import Lecture PDFs

struct ImportLecturePDFsSheet: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    let course: Course
    /// The Main Notes PDF the new lectures are appended to (nil: a new combined PDF is made).
    let appendTo: DocumentSummary?
    let existingSections: [LectureSection]
    var onDone: () -> Void = {}

    @State private var picked: [UUID: PickedLecturePDF] = [:]
    @State private var items: [LectureImportItem] = []
    @State private var reading = false
    @State private var working = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            Group {
                if items.isEmpty && !reading {
                    MultiPDFPicker(onPick: { urls in read(urls) }, onCancel: { dismiss() })
                } else if reading {
                    ProgressView("Reading PDFs…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    preview
                }
            }
            .navigationTitle("Import Lecture PDFs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(working) }
            }
        }
    }

    private var existingPages: Int { appendTo?.pageCount ?? 0 }
    private var totalNewPages: Int { items.reduce(0) { $0 + $1.pageCount } }

    private var preview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(appendTo.map { "These \(items.count) PDFs are added after the \($0.pageCount) pages already in “\($0.title)”. Nothing already there changes." }
                     ?? "These \(items.count) PDFs are combined, in this order, into one lecture-notes PDF for \(course.name). Your originals aren't changed.")
                    .foregroundStyle(Theme.ink2)
                Text("Sorted by number in the file name (lecture2 before lecture10). Reorder or renumber if needed.")
                    .font(.caption).foregroundStyle(Theme.ink2)
                ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                    let range = rangeLabel(index: i)
                    Panel {
                        HStack(spacing: 12) {
                            VStack(spacing: 2) {
                                Button { move(i, by: -1) } label: { Image(systemName: "chevron.up") }.disabled(i == 0)
                                Button { move(i, by: 1) } label: { Image(systemName: "chevron.down") }.disabled(i == items.count - 1)
                            }
                            .buttonStyle(.bordered).controlSize(.small)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.fileName).font(.subheadline).foregroundStyle(Theme.ink2).lineLimit(1)
                                Text("\(item.title) · \(range)").font(.headline)
                            }
                            Spacer()
                            Stepper("Lecture number", value: numberBinding(i), in: 0...999).labelsHidden()
                            Button(role: .destructive) { items.remove(at: i) } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(Theme.ink2)
                        }
                    }
                }
                if let errorText { Label(errorText, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.again).font(.callout) }
                Button {
                    Task { await combine() }
                } label: {
                    HStack {
                        if working { ProgressView().tint(.white) }
                        Text(working ? "Combining…" : "Combine \(items.count) PDF\(items.count == 1 ? "" : "s") · \(totalNewPages) pages")
                    }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(working || items.isEmpty)
            }
            .padding(24)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .background(Theme.background)
    }

    private func rangeLabel(index: Int) -> String {
        var start = existingPages + 1
        for j in 0..<index { start += items[j].pageCount }
        let end = start + items[index].pageCount - 1
        return start == end ? "p. \(start)" : "pp. \(start)–\(end)"
    }

    private func numberBinding(_ i: Int) -> Binding<Int> {
        Binding(get: { items.indices.contains(i) ? items[i].number : 0 }, set: { new in
            guard items.indices.contains(i) else { return }
            if items[i].title == "Lecture \(items[i].number)" { items[i].title = "Lecture \(new)" }
            items[i].number = new
        })
    }

    private func move(_ i: Int, by step: Int) {
        let j = i + step
        guard items.indices.contains(i), items.indices.contains(j) else { return }
        items.swapAt(i, j)
    }

    private func read(_ urls: [URL]) {
        reading = true
        Task {
            let files = await library.readPickedPDFs(urls)
            picked = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) })
            let first = (existingSections.map(\.number).max() ?? 0) + 1
            let made = LectureLogic.makeImportItems(files.map { (id: $0.id, name: $0.fileName, pageCount: $0.pageCount) }, firstNumber: first)
            items = made
            reading = false
            if made.isEmpty { errorText = "None of those files could be read as PDFs."; dismiss() }
        }
    }

    private func combine() async {
        working = true
        errorText = nil
        defer { working = false }
        do {
            try await library.combineLecturePDFs(items: items, picked: picked, into: course, appendTo: appendTo)
            onDone()
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: Split into lectures

struct SplitLecturesSheet: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    let course: Course
    let notes: DocumentSummary
    var onSaved: () -> Void = {}

    @State private var sections: [LectureSection]
    @State private var markerPage = 1
    @State private var detecting = false
    @State private var message: String?
    @State private var showingDetectAI = false

    init(course: Course, notes: DocumentSummary, sections: [LectureSection], onSaved: @escaping () -> Void = {}) {
        self.course = course
        self.notes = notes
        self.onSaved = onSaved
        _sections = State(initialValue: sections)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Mark where each lecture starts in “\(notes.title)” (\(notes.pageCount) pages). Lectures run until the next one starts.")
                        .foregroundStyle(Theme.ink2)
                    if notes.kind == .lectureNotes {
                        VStack(alignment: .leading, spacing: 4) {
                            Button { showingDetectAI = true } label: {
                                Label(sections.isEmpty ? "Detect lectures with Antigravity" : "Re-detect lectures with Antigravity (updates sub-page crops)", systemImage: "sparkles").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                            Text("Works on handwritten scans and typed PDFs").font(.caption).foregroundStyle(Theme.ink2)
                        }
                    }
                    HStack(spacing: 10) {
                        if notes.kind == .lectureNotes {
                            Button { Task { await detect() } } label: {
                                Label(detecting ? "Reading…" : "Quick text scan (offline)", systemImage: "text.magnifyingglass")
                            }
                            .buttonStyle(.bordered).disabled(detecting)
                        }
                        Stepper("Page \(markerPage)", value: $markerPage, in: 1...max(1, notes.pageCount)).frame(maxWidth: 190)
                        Button {
                            sections = LectureLogic.addingMarker(atPage: markerPage, totalPages: notes.pageCount, to: sections)
                        } label: { Label("Add lecture marker here", systemImage: "flag") }
                        .buttonStyle(.bordered)
                    }
                    if let message { Text(message).font(.caption).foregroundStyle(Theme.ink2) }
                    ForEach(LectureLogic.normalised(sections, totalPages: notes.pageCount), id: \.id) { section in
                        row(section)
                    }
                    if sections.isEmpty {
                        Panel { Text("No lectures yet. Detect headings or add a marker at page 1.").foregroundStyle(Theme.ink2) }
                    }
                }
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
            }
            .background(Theme.background)
            .navigationTitle("Split into lectures")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showingDetectAI) {
                DetectLecturesSheet(course: course, notes: notes) { onSaved(); dismiss() }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { Task { await save() } } }
            }
        }
    }

    private func row(_ section: LectureSection) -> some View {
        let binding = Binding<LectureSection>(
            get: { sections.first { $0.id == section.id } ?? section },
            set: { new in if let i = sections.firstIndex(where: { $0.id == new.id }) { sections[i] = new } })
        return Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Stepper("Lecture \(binding.wrappedValue.number)", value: Binding(get: { binding.wrappedValue.number },
                                                                                   set: { binding.wrappedValue.number = $0 }), in: 0...999)
                    Spacer()
                    Text(section.pageRangeLabel).foregroundStyle(Theme.ink2).monospacedDigit()
                    Button(role: .destructive) { sections = LectureLogic.removing(section.id, from: sections) } label: { Image(systemName: "trash") }
                        .buttonStyle(.bordered)
                }
                Stepper("Starts on page \(binding.wrappedValue.startPage)", value: Binding(get: { binding.wrappedValue.startPage },
                                                                                          set: { binding.wrappedValue.startPage = $0 }),
                        in: 1...max(1, notes.pageCount))
                Stepper("Starts \(Int((binding.wrappedValue.effectiveStartY * 100).rounded()))% down the page",
                        value: Binding(get: { Int((binding.wrappedValue.effectiveStartY * 100).rounded()) },
                                       set: { binding.wrappedValue.startY = $0 <= 0 ? nil : Double($0) / 100 }),
                        in: 0...95, step: 1)
                TextEntryField("Title", text: Binding(get: { binding.wrappedValue.title }, set: { binding.wrappedValue.title = $0 }))
            }
        }
    }

    private func detect() async {
        detecting = true
        defer { detecting = false }
        let texts = await library.pageTexts(of: notes.fileURL)
        let found = LectureLogic.detectSections(pageTexts: texts)
        if found.isEmpty {
            message = "No “Lecture N” headings found. This may be a scanned PDF: add markers by hand instead."
        } else {
            sections = found
            message = "Found \(found.count) lectures. Check the page numbers, then Save."
        }
    }

    private func save() async {
        var index: LectureIndexFile
        do {
            index = try await library.readLectureIndex(course)
        } catch {
            message = "Couldn't read existing lectures.json: \(error.localizedDescription)"
            return
        }
        let cleaned = LectureLogic.normalised(sections, totalPages: notes.pageCount)
        // Keep "cards generated" stamps for lectures whose number is unchanged.
        let stamps = Dictionary(index.sections.map { ($0.number, $0.cardsGeneratedAt) }, uniquingKeysWith: { a, _ in a })
        index.sections = cleaned.map { s in
            var s = s
            if s.cardsGeneratedAt == nil, let d = stamps[s.number] ?? nil { s.cardsGeneratedAt = d }
            return s
        }
        await library.saveLectureIndex(index, for: course)
        onSaved()
        dismiss()
    }
}

// MARK: Generate cards for chosen lectures

struct GenerateLectureCardsSheet: View {
    @Environment(InboxStore.self) private var inbox
    @Environment(CardStore.self) private var cardStore
    @Environment(\.dismiss) private var dismiss
    let course: Course
    let notes: DocumentSummary
    let sections: [LectureSection]
    @State var chosen: Set<UUID>
    @State private var sending = false
    @State private var sent = 0

    init(course: Course, notes: DocumentSummary, sections: [LectureSection], preselected: [LectureSection]) {
        self.course = course
        self.notes = notes
        self.sections = LectureLogic.sorted(sections)
        _chosen = State(initialValue: Set(preselected.map(\.id)))
    }

    private var counts: [Int: Int] { LectureLogic.cardCounts(cardStore.cards(in: course.id)) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if sent > 0 {
                        Panel {
                            VStack(alignment: .leading, spacing: 8) {
                                Label("Sent \(sent) lecture\(sent == 1 ? "" : "s") to Antigravity", systemImage: "paperplane.fill").font(.headline)
                                Text("Cards arrive in the Inbox for you to accept. Your earlier cards and their review history aren't touched.")
                                    .foregroundStyle(Theme.ink2)
                            }
                        }
                        Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
                    } else {
                        Text("Tick the lectures to make cards from. Antigravity reads only those pages and skips things your deck already covers.")
                            .foregroundStyle(Theme.ink2)
                        AIReadinessBanner(readiness: inbox.readiness) { Task { await inbox.refreshReadiness() } }
                        ForEach(sections) { section in
                            Button {
                                if chosen.contains(section.id) { chosen.remove(section.id) } else { chosen.insert(section.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: chosen.contains(section.id) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(chosen.contains(section.id) ? Theme.accent : Theme.ink2)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(section.title).foregroundStyle(Theme.ink)
                                        Text(statusLine(section)).font(.caption).foregroundStyle(Theme.ink2)
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        if let message = inbox.errorMessage {
                            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.again).font(.callout)
                        }
                        Button {
                            Task { await send() }
                        } label: {
                            HStack {
                                if sending { ProgressView().tint(.white) }
                                Text(sending ? "Backing up and sending…" : "Send \(chosen.count) lecture\(chosen.count == 1 ? "" : "s") to Antigravity")
                            }.frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(sending || chosen.isEmpty)
                    }
                }
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
            }
            .background(Theme.background)
            .navigationTitle("Generate for specific lectures")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(sent > 0 ? "Close" : "Cancel") { dismiss() } } }
        }
        .task { await inbox.refreshReadiness() }
    }

    private func statusLine(_ s: LectureSection) -> String {
        let n = counts[s.number] ?? 0
        let state = n > 0 ? "\(n) card\(n == 1 ? "" : "s")" : (s.cardsGeneratedAt != nil ? "cards generated" : "new")
        return "\(s.pageRangeLabel) · \(state)"
    }

    private func send() async {
        sending = true
        defer { sending = false }
        let fronts = LectureCards.existingFronts(cardStore.cards(in: course.id))
        let path = notes.kind == .lectureNotes ? "\(LibraryLayout.Shelf.lectureNotes.rawValue)/\(notes.fileURL.lastPathComponent)" : nil
        for section in sections where chosen.contains(section.id) {
            let options = InboxJobOptions(documents: path.map { [$0] }, lectureNumber: section.number, lectureTitle: section.title,
                                          pageStart: section.startPage, pageEnd: section.endPage)
            guard await inbox.submit(course: course, options: options, existingCardFronts: fronts) != nil else { return }
            sent += 1
        }
    }
}

// MARK: Link existing cards to notes

struct LinkCardsSheet: View {
    @Environment(LibraryStore.self) private var library
    @Environment(CardStore.self) private var cardStore
    @Environment(\.dismiss) private var dismiss
    let course: Course
    let notes: DocumentSummary
    let sections: [LectureSection]
    var onApplied: () -> Void = {}

    private enum Phase: Equatable { case idle, working(String), preview, applying, done(Int), failed(String) }
    @State private var phase: Phase = .idle
    @State private var links: [VPSLinkNotesLink] = []
    @State private var updateOrder = true

    private var cards: [Card] { cardStore.cards(in: course.id).filter { !$0.isDeleted } }
    private var summary: LectureCards.LinkSummary { LectureCards.summary(links: links, cardIDs: cards.map(\.id)) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Antigravity reads your lecture notes and works out which lecture, page and section each of your \(cards.count) cards came from. Card text and review history are never changed. Only the link is added.")
                        .foregroundStyle(Theme.ink2)
                    switch phase {
                    case .idle:
                        Button { Task { await run() } } label: { Label("Find matches", systemImage: "link").frame(maxWidth: .infinity) }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    case .working(let text):
                        HStack(spacing: 10) { ProgressView(); Text(text) }
                    case .preview:
                        Panel {
                            VStack(alignment: .leading, spacing: 12) {
                                Label(summary.text, systemImage: "checkmark.seal").font(.headline)
                                Toggle("Also update chronological card order to match lecture progression", isOn: $updateOrder)
                            }
                        }
                        Button { Task { await apply() } } label: { Text("Apply links").frame(maxWidth: .infinity) }
                            .buttonStyle(.borderedProminent).controlSize(.large).disabled(summary.matched == 0)
                    case .applying:
                        HStack(spacing: 10) { ProgressView(); Text("Saving links…") }
                    case .done(let n):
                        Panel { Label("Linked \(n) card\(n == 1 ? "" : "s") to your notes.", systemImage: "checkmark.circle.fill").font(.headline) }
                        Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
                    case .failed(let message):
                        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.again)
                        Button("Try again") { phase = .idle }.buttonStyle(.bordered)
                    }
                }
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
            }
            .background(Theme.background)
            .navigationTitle("Link cards to notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }

    private func run() async {
        phase = .working("Reading the notes…")
        let texts = await library.pageTexts(of: notes.fileURL)
        guard texts.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            phase = .failed("These notes have no readable text (a scanned PDF?), so cards can't be matched to pages.")
            return
        }
        phase = .working("Asking Antigravity to match \(cards.count) cards…")
        do {
            let client = try VPSConnection.shared.makeClient()
            let response = try await client.linkCardsToNotes(
                courseName: course.name,
                cards: cards.map { VPSLinkNotesCard(id: $0.id.uuidString, front: $0.front, back: $0.back) },
                pages: LectureCards.linkPages(pageTexts: texts, sections: sections))
            links = response.links
            phase = .preview
        } catch {
            phase = .failed(VPSError.from(error).userMessage)
        }
    }

    private func apply() async {
        phase = .applying
        var pageIDs: [UUID] = []
        if let manifest = try? await library.loadManifest(for: notes) { pageIDs = manifest.pages.map(\.id) }
        let documentID = notes.id
        var updated = cards
        let linked = LectureCards.applyLinks(links, to: &updated, updateOrder: updateOrder) { page in
            pageIDs.indices.contains(page - 1) ? Anchor(documentID: documentID, pageID: pageIDs[page - 1], rect: nil) : nil
        }
        let before = Dictionary(cards.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let changed = updated.filter { before[$0.id] != $0 }
        await cardStore.saveMany(changed)
        onApplied()
        phase = .done(linked)
    }
}

// MARK: Detect lectures (Antigravity)

/// Runs `POST /v1/notes/detect-lectures` on the Main Notes PDF, shows the result for a quick tweak, and applies it in one tap.
struct DetectLecturesSheet: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    let course: Course
    let notes: DocumentSummary
    var onApplied: () -> Void = {}

    private enum Phase: Equatable { case running, review, failed(String) }
    @State private var phase: Phase = .running
    @State private var sections: [LectureSection] = []
    @State private var method = "text"
    @State private var saving = false
    @State private var progressText = "Starting…"
    @State private var pagesDone = 0
    @State private var pageTotal = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch phase {
                    case .running:
                        HStack(spacing: 10) { ProgressView(); Text("Antigravity: \(progressText)") }
                        if pageTotal > 0 { ProgressView(value: Double(min(pagesDone, pageTotal)), total: Double(pageTotal)) }
                        Text("Long handwritten scans can take a few minutes. You can keep this open.").font(.caption).foregroundStyle(Theme.ink2)
                    case .failed(let message):
                        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.again)
                        Button("Try again") { Task { await run() } }.buttonStyle(.borderedProminent)
                    case .review:
                        HStack {
                            Text("Found \(sections.count) lecture\(sections.count == 1 ? "" : "s")").font(.headline)
                            Text(method == "vision" ? "Vision" : (method == "hybrid" ? "Hybrid" : "Text"))
                                .font(.caption2.weight(.bold)).padding(.horizontal, 7).padding(.vertical, 2)
                                .foregroundStyle(.white).background(Theme.accent, in: Capsule())
                        }
                        Text("Check the titles and pages, then Apply. Lectures that already have cards keep them.").foregroundStyle(Theme.ink2)
                        ForEach(sections) { section in row(section) }
                        Button { Task { await apply() } } label: {
                            Text(saving ? "Saving…" : "Apply").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large).disabled(saving || sections.isEmpty)
                    }
                }
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
            }
            .background(Theme.background)
            .navigationTitle("Detect lectures (Antigravity)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .task { await run() }
    }

    private func row(_ section: LectureSection) -> some View {
        let binding = Binding<LectureSection>(
            get: { sections.first { $0.id == section.id } ?? section },
            set: { new in
                if let i = sections.firstIndex(where: { $0.id == new.id }) { sections[i] = new }
            })
        return Panel {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("\(section.title) · \(section.pageRangeLabel)").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button(role: .destructive) { sections = LectureLogic.removing(section.id, from: sections) } label: { Image(systemName: "trash") }
                        .buttonStyle(.bordered)
                }
                Stepper("Starts on page \(binding.wrappedValue.startPage)",
                        value: Binding(get: { binding.wrappedValue.startPage },
                                       set: { binding.wrappedValue.startPage = $0
                                              sections = LectureLogic.normalised(sections, totalPages: notes.pageCount) }),
                        in: 1...max(1, notes.pageCount))
                TextEntryField("Title", text: Binding(get: { binding.wrappedValue.title }, set: { binding.wrappedValue.title = $0 }))
            }
        }
    }

    private func run() async {
        phase = .running
        progressText = "Starting…"; pagesDone = 0; pageTotal = 0
        do {
            let client = try VPSConnection.shared.makeClient()
            let response = try await client.detectLectures(pdfURL: notes.fileURL, courseName: course.name) { text, done, total in
                Task { @MainActor in
                    if !text.isEmpty { progressText = text }
                    pagesDone = done; pageTotal = total
                }
            }
            let existing = await library.loadLectureIndex(course).sections
            let found = LectureLogic.sections(from: response.lectures, totalPages: notes.pageCount, merging: existing)
            guard !found.isEmpty else {
                phase = .failed("Antigravity couldn't find any lecture headings. Add markers by hand instead.")
                return
            }
            sections = found
            method = response.method
            phase = .review
        } catch {
            phase = .failed(VPSError.from(error).userMessage)
        }
    }

    private func apply() async {
        saving = true
        defer { saving = false }
        var index: LectureIndexFile
        do {
            index = try await library.readLectureIndex(course)
        } catch {
            phase = .failed("Couldn't read existing lectures.json: \(error.localizedDescription)")
            return
        }
        index.sections = LectureLogic.normalised(sections, totalPages: notes.pageCount)
        await library.saveLectureIndex(index, for: course)
        onApplied()
        dismiss()
    }
}
