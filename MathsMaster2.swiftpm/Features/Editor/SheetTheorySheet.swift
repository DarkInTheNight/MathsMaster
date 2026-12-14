import SwiftUI

/// Whether the student asked for theory flashcards for one example-sheet question or the whole sheet.
enum SheetTheoryTarget: Identifiable, Hashable {
    case question(Int)
    case wholeSheet

    var id: String {
        switch self {
        case .question(let n): return "q-\(n)"
        case .wholeSheet: return "whole-sheet"
        }
    }

    var questionNumber: Int? {
        if case .question(let n) = self { return n }
        return nil
    }
}

/// Example Sheet → Theory Flashcards: calls `POST /v1/sheets/theory-cards` with the cropped question
/// or up to 8 sheet pages, shows AI summary, matched theory cards (previewable + 1-tap Free Study),
/// and missing concepts (with 1-tap Make cards).
struct SheetTheorySheet: View {
    let model: EditorModel
    let target: SheetTheoryTarget

    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss

    @State private var thisCourseOnly = true
    @State private var isLoading = false
    @State private var usedOfflineFallback = false
    @State private var statusNote: String?
    @State private var summaryText: String?
    @State private var matchedCards: [Card] = []
    @State private var missingConcepts: [String] = []
    private struct StudyLaunch: Identifiable {
        let id = UUID()
        let request: ReviewSessionRequest
    }

    @State private var expandedCardIDs: Set<UUID> = []
    @State private var studyLaunch: StudyLaunch?
    @State private var showingMakeCards = false
    @State private var makeCardsInstructions = ""
    @State private var didChooseInitialScope = false

    private var sheetCourse: Course? {
        library.manifest.course(model.document.courseID)
    }

    private var candidateCards: [Card] {
        store.cards(in: thisCourseOnly ? model.document.courseID : nil)
    }

    private var titleText: String {
        switch target {
        case .question(let n): return "Theory for Q\(n)"
        case .wholeSheet: return "Theory for \(model.manifest.title)"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    scopeBar
                    if isLoading {
                        Panel {
                            HStack(spacing: 12) {
                                ProgressView()
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(target.questionNumber.map { "Analysing Q\($0) for required theory…" } ?? "Analysing \(model.manifest.title) for required theory…")
                                        .font(.headline)
                                    Text("Matching against \(min(candidateCards.count, 1000)) flashcards (no solution spoilers).")
                                        .font(.caption)
                                        .foregroundStyle(Theme.ink2)
                                }
                            }
                        }
                    } else {
                        resultsContent
                    }
                }
                .padding(22)
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.background)
            .navigationTitle(titleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await runLookup() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(isLoading)
                }
            }
        }
        .task {
            if !didChooseInitialScope {
                didChooseInitialScope = true
                // Default to this course if it has cards; otherwise search across all courses.
                thisCourseOnly = !store.cards(in: model.document.courseID).isEmpty
            }
            await runLookup()
        }
        .onChange(of: thisCourseOnly) { _, _ in
            guard didChooseInitialScope else { return }
            Task { await runLookup() }
        }
        .fullScreenCover(item: $studyLaunch) { launch in
            ReviewSessionView(request: launch.request)
        }
        .sheet(isPresented: $showingMakeCards) {
            if let course = sheetCourse {
                GenerateCardsSheet(course: course, initialInstructions: makeCardsInstructions)
            }
        }
    }

    private var scopeBar: some View {
        Panel {
            HStack(spacing: 12) {
                Picker("Deck scope", selection: $thisCourseOnly) {
                    Text(sheetCourse?.name ?? "This course").tag(true)
                    Text("All courses").tag(false)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 360)

                Spacer()

                Text("\(candidateCards.count) cards")
                    .font(.caption)
                    .foregroundStyle(Theme.ink2)
            }
        }
    }

    @ViewBuilder
    private var resultsContent: some View {
        if let statusNote {
            HStack(spacing: 10) {
                Image(systemName: usedOfflineFallback ? "wifi.slash" : "info.circle")
                    .foregroundStyle(usedOfflineFallback ? Theme.hard : Theme.accent)
                Text(statusNote)
                    .font(.callout)
                    .foregroundStyle(Theme.ink2)
                Spacer()
                if usedOfflineFallback && VPSConnection.shared.isConfigured {
                    Button("Retry AI") { Task { await runLookup() } }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .padding(12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }

        if let summaryText, !summaryText.isEmpty {
            Panel {
                VStack(alignment: .leading, spacing: 8) {
                    Label(usedOfflineFallback ? "Offline match summary" : "Key theory needed", systemImage: usedOfflineFallback ? "magnifyingglass" : "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(usedOfflineFallback ? Theme.hard : Theme.accent)
                    if RichMathHTML.containsRichContent(summaryText) {
                        RichMathView(content: summaryText, mode: .markdown, style: .chat, fontSize: 16, minHeight: 24)
                    } else {
                        Text(summaryText)
                            .font(.body)
                    }
                }
            }
        }

        if !matchedCards.isEmpty {
            HStack(spacing: 12) {
                Button {
                    launchFreeStudy(shuffled: false, inOrder: true)
                } label: {
                    Label("Study all \(matchedCards.count) cards in Course Order", systemImage: "list.number")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button {
                    launchFreeStudy(shuffled: false)
                } label: {
                    Label("By relevance", systemImage: "sparkles")
                }

                Button {
                    launchFreeStudy(shuffled: true)
                } label: {
                    Label("Shuffle", systemImage: "shuffle")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Matching theory flashcards (\(matchedCards.count))")
                    .font(.headline)
                ForEach(matchedCards) { card in
                    StudyMatchedCardRow(
                        card: card,
                        courseName: library.manifest.course(card.courseID)?.name ?? "",
                        mediaFolder: store.mediaFolder(for: card.courseID),
                        expanded: expandedCardIDs.contains(card.id),
                        onToggleExpand: {
                            if expandedCardIDs.contains(card.id) {
                                expandedCardIDs.remove(card.id)
                            } else {
                                expandedCardIDs.insert(card.id)
                            }
                        },
                        onToggleStar: {
                            Task {
                                var updated = card
                                updated.starred.toggle()
                                await store.save(updated)
                                if let i = matchedCards.firstIndex(where: { $0.id == card.id }) {
                                    matchedCards[i] = updated
                                }
                            }
                        }
                    )
                }
            }
        } else if summaryText != nil || statusNote != nil {
            Panel {
                ContentUnavailableView(
                    "No matching flashcards yet",
                    systemImage: "rectangle.stack.badge.minus",
                    description: Text(thisCourseOnly ? "Try switching to All courses, or create cards for the missing concepts below." : "Create flashcards for the concepts listed below to build coverage.")
                )
            }
        }

        if !missingConcepts.isEmpty {
            Panel {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("Missing concepts not yet in your deck", systemImage: "exclamationmark.bubble")
                            .font(.headline)
                            .foregroundStyle(Theme.hard)
                        Spacer()
                        if sheetCourse != nil {
                            Button {
                                let ref = target.questionNumber.map { "\(model.manifest.title) Q\($0)" } ?? model.manifest.title
                                makeCardsInstructions = "Create theory flashcards needed for \(ref), covering these missing concepts: " + missingConcepts.joined(separator: ", ")
                                showingMakeCards = true
                            } label: {
                                Label("Make cards", systemImage: "sparkles")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    ForEach(missingConcepts, id: \.self) { concept in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "plus.circle")
                                .font(.caption)
                                .foregroundStyle(Theme.hard)
                                .padding(.top, 3)
                            Text(concept)
                                .font(.subheadline)
                        }
                    }
                }
            }
        }
    }

    private func launchFreeStudy(shuffled: Bool, inOrder: Bool = false) {
        let scope: ReviewScope = thisCourseOnly ? .course(model.document.courseID) : .all
        studyLaunch = StudyLaunch(request: ReviewSessionRequest.customCards(
            matchedCards.map(\.id),
            scope: scope,
            title: titleText,
            shuffled: shuffled,
            inOrder: inOrder
        ))
    }

    private func runLookup() async {
        isLoading = true
        defer { isLoading = false }

        let pool = candidateCards
        let byID = Dictionary(pool.map { ($0.id.uuidString.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        let payload = await model.theoryRequestPayload(forQuestion: target.questionNumber)

        if payload.pages.isEmpty && (payload.extractedText?.isEmpty ?? true) {
            matchedCards = []
            missingConcepts = []
            summaryText = nil
            usedOfflineFallback = true
            statusNote = "Could not render this \(model.isPastPaper ? "past paper" : "example sheet")'s PDF yet."
            return
        }

        if VPSConnection.shared.isConfigured, let client = try? VPSConnection.shared.makeClient() {
            do {
                let summaries = pool.prefix(1000).map { VPSStudyCardSummary(card: $0) }
                let response = try await client.sheetTheoryCards(
                    filename: model.document.fileURL.lastPathComponent,
                    questionNumber: target.questionNumber,
                    questionText: payload.extractedText,
                    pages: payload.pages,
                    cards: summaries,
                    sheetHash: model.sheetHash,
                    courseId: model.course?.id.uuidString
                )
                matchedCards = response.cardIds.compactMap { byID[$0.lowercased()] }
                summaryText = response.summary
                missingConcepts = response.missingConcepts
                usedOfflineFallback = false
                statusNote = nil
                expandedCardIDs = []
                return
            } catch {
                AppLog.shared.info("Sheet theory AI fell back to local search: \(error.localizedDescription)")
                let query = payload.extractedText ?? model.manifest.title
                let local = LocalCardGatherer.search(query: query, in: pool)
                matchedCards = local.cards
                summaryText = local.summary
                missingConcepts = []
                usedOfflineFallback = true
                statusNote = "Server unavailable — showing offline keyword matches from the \(model.isPastPaper ? "paper" : "sheet") text."
                expandedCardIDs = []
                return
            }
        }

        let query = payload.extractedText ?? model.manifest.title
        let local = LocalCardGatherer.search(query: query, in: pool)
        matchedCards = local.cards
        summaryText = local.summary
        missingConcepts = []
        usedOfflineFallback = true
        statusNote = "VPS not configured — using offline keyword search over the \(model.isPastPaper ? "paper" : "sheet") text."
        expandedCardIDs = []
    }
}
