import SwiftUI

/// "Gather cards by topic (AI)": asks the VPS `/v1/cards/gather-topic` endpoint to assemble a focused
/// Free Study pack from the student's existing cards (with offline local keyword/tag fallback).
struct TopicGatherSheet: View {
    let initialCourseID: UUID?
    let onStartStudy: (ReviewSessionRequest) -> Void

    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss

    @State private var topic = ""
    @State private var selectedCourseID: UUID?
    @State private var isRunning = false
    @State private var usedOfflineFallback = false
    @State private var statusNote: String?
    @State private var summaryText: String?
    @State private var matchedCards: [Card] = []
    @State private var missingConcepts: [String] = []
    @State private var expandedCardIDs: Set<UUID> = []
    @State private var hasSearched = false
    @State private var makeCardsCourse: Course?
    @State private var makeCardsInstructions = ""

    init(initialCourseID: UUID? = nil, onStartStudy: @escaping (ReviewSessionRequest) -> Void) {
        self.initialCourseID = initialCourseID
        self.onStartStudy = onStartStudy
        _selectedCourseID = State(initialValue: initialCourseID)
    }

    private var activeCourses: [Course] {
        library.manifest.courses.filter { !$0.archived }
    }

    private var candidateCards: [Card] {
        // v0.34 §5.1: Topic Gather excludes `.fullCourseOnly` cards by default.
        store.cards(in: selectedCourseID).filter { !$0.isFullCourseOnly }
    }

    private var selectedCourse: Course? {
        guard let selectedCourseID else { return nil }
        return library.manifest.course(selectedCourseID)
    }

    private var scope: ReviewScope {
        selectedCourseID.map { .course($0) } ?? .all
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    searchPanel
                    if isRunning {
                        Panel {
                            HStack(spacing: 12) {
                                ProgressView()
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Gathering cards for \"\(topic.trimmingCharacters(in: .whitespacesAndNewlines))\"…")
                                        .font(.headline)
                                    Text("Scanning \(min(candidateCards.count, 1000)) flashcards in study order.")
                                        .font(.caption)
                                        .foregroundStyle(Theme.ink2)
                                }
                            }
                        }
                    } else if hasSearched {
                        resultsSection
                    }
                }
                .padding(22)
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.background)
            .navigationTitle("Gather cards by topic")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .sheet(item: $makeCardsCourse) { course in
            GenerateCardsSheet(course: course, initialInstructions: makeCardsInstructions)
        }
    }

    private var searchPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                Text("Describe a topic, theorem, or exam theme")
                    .font(.headline)
                // Always TextEntryField (Playgrounds 4.7 keyboard rule).
                TextEntryField("e.g. Markov chains hitting times, Cauchy's residue theorem", text: $topic)

                HStack(spacing: 12) {
                    Picker("Scope", selection: $selectedCourseID) {
                        Text("All courses").tag(UUID?.none)
                        ForEach(activeCourses) { course in
                            Text(course.name).tag(UUID?.some(course.id))
                        }
                    }
                    .pickerStyle(.menu)

                    Spacer()

                    Text("\(candidateCards.count) cards")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)

                    Button {
                        Task { await runGather() }
                    } label: {
                        Label("Gather", systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isRunning || topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || candidateCards.isEmpty)
                }

                if candidateCards.isEmpty {
                    Text("No flashcards in this scope yet. Add cards or pick All courses.")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                }
            }
        }
    }

    @ViewBuilder
    private var resultsSection: some View {
        if let statusNote {
            HStack(spacing: 10) {
                Image(systemName: usedOfflineFallback ? "wifi.slash" : "sparkles")
                    .foregroundStyle(usedOfflineFallback ? Theme.hard : Theme.accent)
                Text(statusNote)
                    .font(.callout)
                    .foregroundStyle(Theme.ink2)
                Spacer()
                if usedOfflineFallback && VPSConnection.shared.isConfigured {
                    Button("Retry AI") { Task { await runGather() } }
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
                    Label(usedOfflineFallback ? "Offline match summary" : "AI study summary", systemImage: usedOfflineFallback ? "magnifyingglass" : "sparkles")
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
                    launchStudy(shuffled: false, inOrder: true)
                } label: {
                    Label("Study \(matchedCards.count) cards in Course Order", systemImage: "list.number")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button {
                    launchStudy(shuffled: false, inOrder: false)
                } label: {
                    Label("By relevance", systemImage: "sparkles")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button {
                    launchStudy(shuffled: true, inOrder: false)
                } label: {
                    Label("Shuffle", systemImage: "shuffle")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Matched flashcards (\(matchedCards.count))")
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
        } else {
            Panel {
                ContentUnavailableView(
                    "No matching cards found",
                    systemImage: "rectangle.stack.badge.minus",
                    description: Text("Try broader wording, switch to All courses, or generate cards for the missing concepts below.")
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
                        if let course = selectedCourse ?? activeCourses.first {
                            Button {
                                makeCardsInstructions = "Create flashcards covering these missing concepts for \"\(topic.trimmingCharacters(in: .whitespacesAndNewlines))\": " + missingConcepts.joined(separator: ", ")
                                makeCardsCourse = course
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

    private func launchStudy(shuffled: Bool, inOrder: Bool = true) {
        let title = "Topic: \(topic.trimmingCharacters(in: .whitespacesAndNewlines))"
        let request = ReviewSessionRequest.customCards(
            matchedCards.map(\.id),
            scope: scope,
            title: title,
            shuffled: shuffled,
            inOrder: inOrder
        )
        dismiss()
        onStartStudy(request)
    }

    private func runGather() async {
        let query = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        isRunning = true
        defer { isRunning = false }

        let pool = candidateCards
        let byID = Dictionary(pool.map { ($0.id.uuidString.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })

        if VPSConnection.shared.isConfigured, let client = try? VPSConnection.shared.makeClient() {
            do {
                let summaries = pool.prefix(1000).map { VPSStudyCardSummary(card: $0) }
                let response = try await client.gatherTopicCards(
                    topic: query,
                    courseName: selectedCourse?.name,
                    cards: summaries
                )
                matchedCards = response.cardIds.compactMap { byID[$0.lowercased()] }
                summaryText = response.summary
                missingConcepts = response.missingConcepts
                usedOfflineFallback = false
                statusNote = nil
                hasSearched = true
                expandedCardIDs = []
                return
            } catch {
                AppLog.shared.info("Topic gather AI fell back to local search: \(error.localizedDescription)")
                let local = LocalCardGatherer.search(query: query, in: pool)
                matchedCards = local.cards
                summaryText = local.summary
                missingConcepts = []
                usedOfflineFallback = true
                statusNote = "Server unavailable — showing offline keyword matches."
                hasSearched = true
                expandedCardIDs = []
                return
            }
        }

        let local = LocalCardGatherer.search(query: query, in: pool)
        matchedCards = local.cards
        summaryText = local.summary
        missingConcepts = []
        usedOfflineFallback = true
        statusNote = "VPS not configured — using offline keyword & tag search."
        hasSearched = true
        expandedCardIDs = []
    }
}

/// Reusable card preview row used by both `TopicGatherSheet` and `SheetTheorySheet`.
struct StudyMatchedCardRow: View {
    let card: Card
    let courseName: String
    let mediaFolder: URL?
    let expanded: Bool
    let onToggleExpand: () -> Void
    let onToggleStar: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Button(action: onToggleExpand) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(card.label.displayName)
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Theme.accentSoft, in: Capsule())
                                .foregroundStyle(Theme.accent)
                            if !courseName.isEmpty {
                                Text(courseName).font(.caption).foregroundStyle(Theme.ink2)
                            }
                            if let lec = card.lecture {
                                Text("L\(lec)").font(.caption).foregroundStyle(Theme.ink2)
                            }
                        }
                        Text(CardText.plainPreview(card.front))
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                            .multilineTextAlignment(.leading)
                            .lineLimit(expanded ? nil : 2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)

                Button(action: onToggleStar) {
                    Image(systemName: card.starred ? "star.fill" : "star")
                        .foregroundStyle(card.starred ? Theme.hard : Theme.ink2)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(card.starred ? "Remove star" : "Star card")

                Button(action: onToggleExpand) {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .foregroundStyle(Theme.ink2)
                }
                .buttonStyle(.borderless)
            }

            if expanded {
                Divider()
                RichMathView(
                    content: card.back,
                    mode: .cardHTML,
                    style: .card,
                    mediaFolder: mediaFolder,
                    fontSize: 16,
                    minHeight: 40
                )
            }
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
