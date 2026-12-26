import SwiftUI
import PDFKit

/// "Mine example sheets for flashcards (Antigravity)": sends each chosen sheet's questions (unsolved ones are solved on the
/// server) to `POST /v1/cards/from-sheet`, then previews the few genuinely exam-worthy concepts it found. Nothing is added
/// until the student taps "Add Selected Cards", which only appends new cards after the deck's last `courseOrder`.
struct MineSheetsSheet: View {
    let course: Course
    var preselected: Set<UUID> = []

    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss

    private struct MinedDraft: Identifiable {
        let id = UUID()
        var draft: ProposalDraft
        let sheetTitle: String
        let question: String
    }

    @State private var chosen: Set<UUID> = []
    @State private var didInit = false
    @State private var isRunning = false
    @State private var progress = ""
    @State private var errorMessage: String?
    @State private var summaries: [String] = []
    @State private var mined: [MinedDraft] = []
    @State private var hasMined = false
    @State private var addedCount: Int?
    @State private var isApplying = false

    private var sheets: [DocumentSummary] { library.documents(in: course, kind: .exampleSheet) }
    private var selectedCount: Int { mined.filter(\.draft.selected).count }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Panel {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Antigravity reads each question, solves it if needed, and keeps only the concepts worth knowing cold for the exam: equivalent characterisations, key criteria, lemmas proven on the sheet, definitions and standard techniques. A purely computational sheet may give none.", systemImage: "sparkles")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                            if sheets.isEmpty {
                                Text("No example sheets in this course yet.").foregroundStyle(Theme.ink2)
                            }
                            ForEach(sheets) { sheet in
                                Button {
                                    if chosen.contains(sheet.id) { chosen.remove(sheet.id) } else { chosen.insert(sheet.id) }
                                } label: {
                                    HStack {
                                        Image(systemName: chosen.contains(sheet.id) ? "checkmark.square.fill" : "square")
                                            .foregroundStyle(chosen.contains(sheet.id) ? Theme.accent : Theme.ink2)
                                        Text(sheet.title).foregroundStyle(Theme.ink)
                                        Spacer()
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                            Button {
                                Task { await mine() }
                            } label: {
                                Label(hasMined ? "Mine again" : "Mine selected sheets", systemImage: "sparkles")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isRunning || chosen.isEmpty)
                        }
                    }

                    if isRunning {
                        Panel {
                            HStack(spacing: 12) {
                                ProgressView()
                                Text(progress).font(.subheadline)
                            }
                        }
                    }
                    if let errorMessage {
                        Text(errorMessage).font(.subheadline).foregroundStyle(Theme.again)
                    }
                    if hasMined && !isRunning { results }
                }
                .padding(22)
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.background)
            .navigationTitle("Mine example sheets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(false) }
            }
        }
        .onAppear {
            guard !didInit else { return }
            didInit = true
            chosen = preselected.isEmpty ? [] : preselected.intersection(Set(sheets.map(\.id)))
        }
    }

    @ViewBuilder private var results: some View {
        if mined.isEmpty {
            Panel {
                VStack(alignment: .leading, spacing: 6) {
                    Label("No new cards worth adding", systemImage: "checkmark.circle").font(.headline)
                    ForEach(summaries, id: \.self) { Text($0).font(.subheadline).foregroundStyle(Theme.ink2) }
                }
            }
        } else {
            Panel {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(summaries, id: \.self) { Text($0).font(.subheadline).foregroundStyle(Theme.ink2) }
                    ProposalCardList(drafts: Binding(
                        get: { mined.map(\.draft) },
                        set: { new in
                            for i in mined.indices where i < new.count { mined[i].draft.selected = new[i].selected }
                        }
                    ))
                    if let addedCount {
                        Label("Added \(addedCount) card\(addedCount == 1 ? "" : "s") to \(course.name)", systemImage: "checkmark.seal.fill")
                            .font(.headline).foregroundStyle(Theme.good)
                    } else {
                        Button {
                            Task { await addSelected() }
                        } label: {
                            Label("Add Selected Cards (\(selectedCount))", systemImage: "plus.circle.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedCount == 0 || isApplying)
                    }
                }
            }
        }
    }

    // MARK: Mining

    private func mine() async {
        errorMessage = nil
        isRunning = true
        mined = []
        summaries = []
        addedCount = nil
        defer { isRunning = false; hasMined = true }
        let client: VPSClient
        do { client = try VPSConnection.shared.makeClient() } catch {
            errorMessage = VPSError.from(error).userMessage
            return
        }
        let fronts = LectureCards.existingFronts(store.cards(in: course.id))
        for sheet in sheets where chosen.contains(sheet.id) {
            progress = "Reading \(sheet.title)…"
            guard let request = await makeRequest(for: sheet, existingFronts: fronts) else {
                errorMessage = "Couldn't read the questions of \(sheet.title)."
                continue
            }
            progress = "Antigravity is analysing \(sheet.title)…"
            do {
                let response = try await client.mineSheetForCards(request)
                if !response.summary.isEmpty { summaries.append("\(sheet.title): \(response.summary)") }
                for c in response.cards {
                    var tags = c.tags
                    if !tags.contains("example-sheet") { tags.append("example-sheet") }
                    let q = c.sourceQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
                    let d = ProposalDraft(front: c.front, back: c.back, tags: tags, lecture: nil,
                                          badge: q.isEmpty ? sheet.title : "\(sheet.title) · \(q)", note: c.whyImportant)
                    mined.append(MinedDraft(draft: d, sheetTitle: sheet.title, question: q))
                }
            } catch {
                errorMessage = "Couldn't mine \(sheet.title): \(VPSError.from(error).userMessage)"
            }
        }
    }

    private func makeRequest(for sheet: DocumentSummary, existingFronts: [String]) async -> VPSSheetMiningRequest? {
        guard let fileStore = library.fileStore, let data = try? await fileStore.readData(at: sheet.fileURL) else { return nil }
        let courseName = course.name
        let sheetTitle = sheet.title
        let savedLayout = sheet.sheet?.layout
        return await Task.detached(priority: .userInitiated) {
            guard let pdf = PDFDocument(data: data) else { return nil }
            let pages = SheetPDFReader.pageTexts(of: pdf)
            let layout = savedLayout ?? SheetQuestionDetector.detect(pages: pages)
            let texts = DeckAssistant.questionTexts(layout: layout, pages: pages)
            // Solutions are cached on the server (`solutions.json`): sending nil lets it reuse them or solve on the fly.
            let questions = texts.map { VPSSheetMiningQuestion(number: $0.number, promptText: $0.text, solutionText: nil) }
            let fallbackPDF: String? = questions.isEmpty && data.count <= 12_000_000 ? data.base64EncodedString() : nil
            if questions.isEmpty && fallbackPDF == nil { return nil }
            return VPSSheetMiningRequest(courseName: courseName, sheetName: sheetTitle, questions: questions,
                                         existingCardFronts: existingFronts, sheetPDFBase64: fallbackPDF)
        }.value
    }

    private func addSelected() async {
        guard !isApplying else { return }
        isApplying = true
        defer { isApplying = false }
        let chosenDrafts = mined.filter(\.draft.selected)
        var cards: [Card] = []
        // One batch per sheet+question keeps the source tag exact; numbering stays sequential via saveMany.
        let existing = store.cards(in: course.id)
        var seen = existing
        for item in chosenDrafts {
            let tag = item.question.isEmpty ? item.sheetTitle : "\(item.sheetTitle) Q\(item.question)"
            let made = DeckAssistant.makeCards(
                courseID: course.id,
                proposals: [(front: item.draft.front, back: item.draft.back, tags: item.draft.tags, lecture: nil)],
                existing: seen, extraTags: [tag]
            )
            cards += made
            seen += made
        }
        if !cards.isEmpty { await store.saveMany(cards) }
        addedCount = cards.count
    }
}
