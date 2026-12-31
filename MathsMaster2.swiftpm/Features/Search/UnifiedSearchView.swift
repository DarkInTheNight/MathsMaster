import SwiftUI

/// Unified Instant Search (#1): replaces the placeholder Search screen in `MainSplitView`.
///
/// Performance guarantees (v0.16):
/// - ZERO disk/PDF/SQLite/regex work on `@MainActor` when opening Search or typing.
/// - Lightweight pre-normalized in-memory index (`UnifiedSearchIndex`) is built once off `@MainActor`.
/// - Search queries are debounced by 250 ms in a cancellable `Task.detached` (previous task cancelled
///   immediately on every keystroke) and capped at the top 40 results.
/// - Queries already-indexed SQLite FTS5 entries off `@MainActor` (never opens PDFs on disk).
///
/// Playgrounds 4.7 rule: uses `TextEntryField` (NEVER `.searchable` or a bare `TextField`).
struct UnifiedSearchView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(CardStore.self) private var cardStore
    @Environment(TriposBankStore.self) private var triposBank
    @Environment(\.openRoute) private var openRoute

    private static let debounceMilliseconds: Int = 250
    private static let maxRenderedResults: Int = UnifiedSearch.defaultRenderLimit

    @State private var query = ""
    @State private var filter: UnifiedSearchFilter = .all
    @State private var results: [UnifiedSearchResult] = []
    @State private var countsByFilter: [UnifiedSearchFilter: Int] = [:]
    @State private var isSearching = false
    @State private var hasSearched = false
    @State private var preparedIndex: UnifiedSearchIndex?
    @State private var searchTask: Task<Void, Never>?
    @State private var indexTask: Task<Void, Never>?

    // v0.17 "Ask AI to find it"
    private enum AIState {
        case idle
        case loading
        case loaded(VPSSemanticSearchResponse)
        case failed(String)
    }
    @State private var aiState: AIState = .idle
    @State private var aiTask: Task<Void, Never>?
    @State private var includeLockedMocks = false
    @State private var reindexNote: String?
    @State private var isReindexing = false

    @State private var selectedCard: Card?
    @State private var editingCard: Card?
    @State private var threadRequest: ThreadRequest?

    private struct IndexSignature: Equatable {
        var cardCount: Int
        var docCount: Int
        var outlineCount: Int
        var courseCount: Int
    }

    private var indexSignature: IndexSignature {
        IndexSignature(
            cardCount: cardStore.cards.count,
            docCount: library.documentsByCourse.values.reduce(0) { $0 + $1.count },
            outlineCount: library.outlinesByDocument.count,
            courseCount: library.manifest.courses.count
        )
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                searchBar
                filterBar
                askAIBar
                aiResultsSection
                if trimmedQuery.isEmpty {
                    emptyQueryState
                } else if isSearching && results.isEmpty {
                    searchingState
                } else if results.isEmpty && hasSearched {
                    noResultsState
                } else {
                    resultsList
                }
            }
            .padding(24)
            .frame(maxWidth: 1080, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.background)
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: indexSignature) {
            rebuildIndexInBackground()
        }
        .onChange(of: query) { _, _ in
            scheduleDebouncedSearch(immediate: false)
            if trimmedQuery.isEmpty { resetAI() }
        }
        .onChange(of: filter) { _, _ in
            scheduleDebouncedSearch(immediate: true)
        }
        .onDisappear {
            searchTask?.cancel()
            searchTask = nil
            indexTask?.cancel()
            indexTask = nil
            aiTask?.cancel()
            aiTask = nil
        }
        .sheet(item: $selectedCard) { card in
            SearchCardPreviewSheet(
                card: card,
                onStudy: {
                    selectedCard = nil
                    openRoute(.study(.customCards([card.id], scope: .course(card.courseID), title: CardText.plainPreview(card.front, limit: 40))))
                },
                onEdit: {
                    selectedCard = nil
                    editingCard = card
                },
                onThread: {
                    selectedCard = nil
                    threadRequest = ThreadRequest(cardID: card.id)
                },
                onOpenSource: { doc, pageID in
                    selectedCard = nil
                    openRoute(.documentPage(doc, pageID: pageID, pageIndex: nil))
                }
            )
        }
        .sheet(item: $editingCard) { card in
            CardEditorView(card: card) { _ in }
        }
        .fullScreenCover(item: $threadRequest) { request in
            CardThreadView(request: request)
        }
    }

    // MARK: Non-blocking Background Indexing & Debounced Search

    private func makeInputSnapshots() -> (cards: [Card], documents: [SearchableDocument], courseNames: [UUID: String]) {
        let courseNames = Dictionary(safePairs: library.manifest.courses.map { ($0.id, $0.name) })
        let activeIDs = Set(library.manifest.courses.filter { !$0.archived }.map(\.id))
        var docs: [SearchableDocument] = []
        for (courseID, list) in library.documentsByCourse where activeIDs.contains(courseID) {
            for doc in list {
                docs.append(SearchableDocument(
                    id: doc.id,
                    courseID: doc.courseID,
                    kind: doc.kind,
                    title: doc.title,
                    updatedAt: doc.updatedAt,
                    pastPaperBadge: doc.pastPaperMeta?.badgeText,
                    outline: library.outlinesByDocument[doc.id] ?? []
                ))
            }
        }
        return (cardStore.cards, docs, courseNames)
    }

    private func rebuildIndexInBackground() {
        indexTask?.cancel()
        let snapshots = makeInputSnapshots()
        indexTask = Task.detached(priority: .userInitiated) {
            let built = UnifiedSearchIndex.build(
                cards: snapshots.cards,
                documents: snapshots.documents,
                courseNames: snapshots.courseNames
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.preparedIndex = built
                if !self.trimmedQuery.isEmpty {
                    self.scheduleDebouncedSearch(immediate: true)
                }
            }
        }
    }

    private func scheduleDebouncedSearch(immediate: Bool) {
        searchTask?.cancel()
        searchTask = nil

        let q = trimmedQuery
        guard !q.isEmpty else {
            results = []
            countsByFilter = [:]
            isSearching = false
            hasSearched = false
            return
        }

        let activeFilter = filter
        let existingIndex = preparedIndex
        let fallbackSnapshots = existingIndex == nil ? makeInputSnapshots() : nil
        let indexCache = library.indexCache
        let limit = Self.maxRenderedResults
        let delayMs = immediate ? 0 : Self.debounceMilliseconds

        isSearching = true
        searchTask = Task.detached(priority: .userInitiated) {
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled else { return }

            let index: UnifiedSearchIndex
            if let existingIndex {
                index = existingIndex
            } else if let snaps = fallbackSnapshots {
                index = UnifiedSearchIndex.build(
                    cards: snaps.cards,
                    documents: snaps.documents,
                    courseNames: snaps.courseNames
                )
            } else {
                index = UnifiedSearchIndex(cards: [], documents: [])
            }
            guard !Task.isCancelled else { return }

            // Query only already-indexed FTS5 entries off @MainActor (zero PDF opening on disk).
            let ftsHits = indexCache?.search(q, limit: limit) ?? []
            // Already-extracted PDF page text (v0.17); the PDFs themselves are never opened here.
            let pdfHits = indexCache?.searchPDFPages(q, limit: limit * 2) ?? []
            guard !Task.isCancelled else { return }

            let response = UnifiedSearch.search(
                query: q,
                filter: activeFilter,
                index: index,
                ftsHits: ftsHits,
                pdfPageHits: pdfHits,
                limit: limit
            )
            guard !Task.isCancelled else { return }

            await MainActor.run {
                if self.preparedIndex == nil {
                    self.preparedIndex = index
                }
                self.results = response.results
                self.countsByFilter = response.countsByFilter
                self.isSearching = false
                self.hasSearched = true
            }
        }
    }

    // MARK: Search bar & filters

    private var searchBar: some View {
        Panel {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                    .padding(.top, 7)
                TextEntryField(
                    "Search cards, notes, sheets, past papers, or LaTeX terms…",
                    text: $query,
                    voiceContextHint: "Search query for Cambridge mathematics theorems, courses, or flashcards"
                )
                if isSearching {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.top, 9)
                }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Theme.ink2)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 6)
                    .accessibilityLabel("Clear search")
                }
            }
        }
    }

    private var filterBar: some View {
        let hasQuery = !trimmedQuery.isEmpty && hasSearched

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(UnifiedSearchFilter.allCases, id: \.self) { option in
                    let selected = filter == option
                    let count = countsByFilter[option] ?? 0
                    Button {
                        filter = option
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: option.symbol)
                                .font(.caption)
                            Text(hasQuery ? "\(option.rawValue) (\(count))" : option.rawValue)
                                .font(.subheadline.weight(selected ? .semibold : .regular))
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(selected ? Theme.accent : Theme.surface, in: Capsule())
                        .foregroundStyle(selected ? Color.white : Theme.ink)
                        .shadow(color: .black.opacity(selected ? 0.08 : 0.03), radius: 4, y: 1)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: States

    private var searchingState: some View {
        Panel {
            HStack(spacing: 12) {
                ProgressView()
                Text("Searching…")
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink2)
            }
        }
    }

    private var emptyQueryState: some View {
        VStack(alignment: .leading, spacing: 18) {
            Panel {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Instant Search across your entire degree", systemImage: "bolt.fill")
                        .font(.headline)
                        .foregroundStyle(Theme.accent)
                    Text("Type any theorem, definition, tag, lecture heading, or past-paper year — e.g. “Cauchy”, “eigenvalue”, “Sylow”, “2024 Paper 2”, or “Lecture 8”. LaTeX delimiters and markup are normalised automatically.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink2)
                }
            }

            let recents = library.recentDocuments
            if !recents.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("RECENT DOCUMENTS")
                        .font(.caption.weight(.bold))
                        .tracking(0.8)
                        .foregroundStyle(Theme.ink2)
                    ForEach(recents.prefix(6)) { doc in
                        recentDocRow(doc)
                    }
                }
            }
        }
    }

    private func recentDocRow(_ doc: DocumentSummary) -> some View {
        let course = library.course(of: doc)
        return Button {
            openRoute(.document(doc))
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon(for: doc.kind))
                    .font(.body)
                    .foregroundStyle(course?.colour.color ?? Theme.accent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(doc.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    let sub = [doc.kind.displayName, course?.name, doc.pastPaperMeta?.badgeText].compactMap { $0 }.joined(separator: " · ")
                    Text(sub)
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.ink2.opacity(0.6))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var noResultsState: some View {
        let totalAll = countsByFilter[.all] ?? 0
        return Panel {
            VStack(alignment: .leading, spacing: 8) {
                Label("No matches for “\(trimmedQuery)”", systemImage: "magnifyingglass")
                    .font(.headline)
                Text(filter == .all
                     ? "Try a shorter stem (like “Cauchy” or “compact”) or check another spelling."
                     : "No matches in \(filter.rawValue). Try switching to All.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink2)
                if filter != .all && totalAll > 0 {
                    Button("Show All (\(totalAll))") {
                        filter = .all
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                if case .idle = aiState {
                    Text("Can't remember the exact wording?")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.ink)
                        .padding(.top, 4)
                    Button {
                        askAI()
                    } label: {
                        Label("Ask AI to find it", systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .disabled(!VPSConnection.shared.isConfigured)
                }
            }
        }
    }

    // MARK: Ask AI to find it (v0.17)

    private var aiIsLoading: Bool {
        if case .loading = aiState { return true }
        return false
    }

    private var askAIBar: some View {
        let configured = VPSConnection.shared.isConfigured
        return VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    Button {
                        askAI()
                    } label: {
                        HStack(spacing: 6) {
                            if aiIsLoading {
                                ProgressView().controlSize(.small).tint(.white)
                            } else {
                                Image(systemName: "sparkles")
                            }
                            Text(aiIsLoading ? "Asking AI…" : "Ask AI to find it")
                                .font(.subheadline.weight(.semibold))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(
                            LinearGradient(colors: [Theme.accent, Theme.accent.opacity(0.78)], startPoint: .leading, endPoint: .trailing),
                            in: Capsule()
                        )
                        .foregroundStyle(Color.white)
                        .opacity(trimmedQuery.isEmpty || !configured ? 0.45 : 1)
                    }
                    .buttonStyle(.plain)
                    .disabled(trimmedQuery.isEmpty || aiIsLoading || !configured)
                    .accessibilityLabel("Ask AI to find it")

                    if filter.includesPastPapers {
                        Button {
                            includeLockedMocks.toggle()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: includeLockedMocks ? "lock.open.fill" : "lock.fill")
                                    .font(.caption)
                                Text("Include locked 2024–2026 mocks")
                                    .font(.footnote.weight(includeLockedMocks ? .semibold : .regular))
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(includeLockedMocks ? Theme.accentSoft : Theme.surface, in: Capsule())
                            .foregroundStyle(includeLockedMocks ? Theme.accent : Theme.ink2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Include locked mocks")
                        .accessibilityValue(includeLockedMocks ? "On" : "Off")
                    }

                    if configured {
                        Button {
                            reindexAI()
                        } label: {
                            HStack(spacing: 5) {
                                if isReindexing {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .font(.caption)
                                }
                                Text("Reindex AI search")
                                    .font(.footnote)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .foregroundStyle(Theme.ink2)
                        }
                        .buttonStyle(.plain)
                        .disabled(isReindexing)
                    }
                }
                .padding(.vertical, 2)
            }
            if !configured {
                Text("Connect your server in Settings › Server to let AI find things by meaning.")
                    .font(.caption)
                    .foregroundStyle(Theme.ink2)
            } else if let reindexNote {
                Text(reindexNote)
                    .font(.caption)
                    .foregroundStyle(Theme.ink2)
            }
        }
    }

    @ViewBuilder
    private var aiResultsSection: some View {
        switch aiState {
        case .idle:
            EmptyView()
        case .loading:
            Panel {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("AI is searching your cards, notes, sheets and past papers…")
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink2)
                }
            }
        case .failed(let message):
            Panel {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink2)
            }
        case .loaded(let response):
            let hits = visibleAIHits(response.hits)
            VStack(alignment: .leading, spacing: 10) {
                Label("AI RESULTS", systemImage: "sparkles")
                    .font(.caption.weight(.bold))
                    .tracking(0.8)
                    .foregroundStyle(Theme.accent)
                if !response.summary.isEmpty {
                    Text(response.summary)
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                if !response.expandedTerms.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(response.expandedTerms, id: \.self) { term in
                                Text(term)
                                    .font(.caption)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Theme.surface2, in: Capsule())
                                    .foregroundStyle(Theme.ink2)
                            }
                        }
                    }
                }
                if hits.isEmpty {
                    Text("AI couldn't find a match. Try describing the idea in different words.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink2)
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(hits) { hit in
                            aiHitRow(hit)
                        }
                    }
                }
            }
        }
    }

    /// Defence in depth: even if a server misbehaves, locked mock questions never show unless opted in.
    private func visibleAIHits(_ hits: [VPSSemanticSearchHit]) -> [VPSSemanticSearchHit] {
        guard !includeLockedMocks else { return hits }
        return hits.filter { hit in
            guard hit.hitKind == .pastPaperQuestion, let qid = hit.questionId,
                  let located = locateQuestion(qid) else { return true }
            return !triposBank.isMockLocked(located.paper)
        }
    }

    private func locateQuestion(_ questionID: String) -> (paper: TriposPaper, question: TriposQuestion)? {
        for paper in triposBank.papers {
            if let q = paper.questions.first(where: { $0.id == questionID }) { return (paper, q) }
        }
        return nil
    }

    private func aiHitRow(_ hit: VPSSemanticSearchHit) -> some View {
        let course = hit.courseId.flatMap(UUID.init(uuidString:)).flatMap { library.manifest.course($0) }
        let tint = course?.colour.color ?? Theme.accent
        let symbol: String = {
            switch hit.hitKind {
            case .card: return "rectangle.on.rectangle.angled"
            case .documentPage: return "doc.text.magnifyingglass"
            case .pastPaperQuestion: return "graduationcap"
            case .unknown: return "sparkle.magnifyingglass"
            }
        }()
        return Button {
            activateAI(hit)
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(tint)
                    .frame(width: 28, alignment: .center)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(hit.title)
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        if let badge = hit.pageBadge {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Theme.surface2, in: Capsule())
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                    if let subtitle = hit.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(tint)
                            .lineLimit(1)
                    }
                    if let snippet = hit.snippet, !snippet.isEmpty {
                        Text(snippet)
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink2)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    if let why = hit.whyItMatches, !why.isEmpty {
                        Label {
                            Text(why)
                                .font(.footnote.weight(.medium))
                                .multilineTextAlignment(.leading)
                        } icon: {
                            Image(systemName: "sparkles").font(.caption)
                        }
                        .foregroundStyle(Theme.accent)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.ink2.opacity(0.6))
                    .padding(.top, 6)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.04), radius: 5, y: 2)
        }
        .buttonStyle(.plain)
    }

    private func resetAI() {
        aiTask?.cancel()
        aiTask = nil
        aiState = .idle
    }

    private func askAI() {
        let q = trimmedQuery
        guard !q.isEmpty, !aiIsLoading else { return }
        let client: VPSClient
        do {
            client = try VPSConnection.shared.makeClient()
        } catch {
            aiState = .failed("Connect your server in Settings › Server to use AI search.")
            return
        }
        let wireFilter = filter.semanticWireValue
        let locked = includeLockedMocks && filter.includesPastPapers
        aiState = .loading
        aiTask?.cancel()
        aiTask = Task {
            do {
                let response = try await client.semanticSearch(query: q, filter: wireFilter, includeLockedMocks: locked)
                guard !Task.isCancelled else { return }
                aiState = .loaded(response)
            } catch {
                guard !Task.isCancelled else { return }
                aiState = .failed("AI search isn't available right now. Local search still works. (\(error.localizedDescription))")
            }
        }
    }

    private func reindexAI() {
        guard !isReindexing, let client = try? VPSConnection.shared.makeClient() else { return }
        isReindexing = true
        reindexNote = nil
        Task {
            defer { isReindexing = false }
            do {
                let r = try await client.reindexSearch()
                reindexNote = "AI index updated: \(r.cards) cards · \(r.pdfPages) PDF pages · \(r.pastPaperQuestions) past-paper questions."
            } catch {
                reindexNote = "Couldn't reindex AI search: \(error.localizedDescription)"
            }
        }
    }

    private func activateAI(_ hit: VPSSemanticSearchHit) {
        switch hit.hitKind {
        case .card:
            if let id = hit.cardUUID, let card = cardStore.card(id: id) {
                selectedCard = card
            }
        case .documentPage, .unknown:
            guard let id = hit.documentUUID, let doc = library.document(id) else { return }
            if let pageIndex = hit.pageIndex {
                openRoute(.documentPage(doc, pageID: nil, pageIndex: pageIndex))
            } else {
                openRoute(.document(doc))
            }
        case .pastPaperQuestion:
            if let id = hit.documentUUID, let doc = library.document(id) {
                if let pageIndex = hit.pageIndex {
                    openRoute(.documentPage(doc, pageID: nil, pageIndex: pageIndex))
                } else {
                    openRoute(.document(doc))
                }
                return
            }
            guard let qid = hit.questionId, let located = locateQuestion(qid) else { return }
            Task {
                guard let doc = await triposBank.prepareDocument(for: located.paper, question: located.question, preferredCourseID: nil, library: library) else { return }
                let context = TriposEditorContext(
                    paperID: located.paper.id,
                    questionID: located.question.id,
                    initialPageIndex: located.question.pageStartZeroBased,
                    isFullMock: false
                )
                openRoute(.triposPaper(doc, initialQuestion: located.question.questionNumber, context: context))
            }
        }
    }

    // MARK: Results

    private var resultsList: some View {
        let totalInFilter = countsByFilter[filter] ?? results.count
        let capped = totalInFilter > results.count
        return VStack(alignment: .leading, spacing: 10) {
            Text(capped
                 ? "TOP \(results.count) OF \(totalInFilter) RESULTS"
                 : "\(results.count) RESULT\(results.count == 1 ? "" : "S")")
                .font(.caption.weight(.bold))
                .tracking(0.8)
                .foregroundStyle(Theme.ink2)

            LazyVStack(spacing: 10) {
                ForEach(results) { hit in
                    resultRow(hit)
                }
            }
        }
    }

    private func resultRow(_ hit: UnifiedSearchResult) -> some View {
        let course = hit.courseID.flatMap { library.manifest.course($0) }
        let tint = course?.colour.color ?? Theme.accent

        return Button {
            activate(hit)
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon(for: hit.kind))
                    .font(.title3)
                    .foregroundStyle(tint)
                    .frame(width: 28, alignment: .center)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(hit.title)
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        typeBadge(for: hit.kind)
                    }

                    Text(hit.subtitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(tint)
                        .lineLimit(1)

                    if !hit.snippet.isEmpty {
                        Text(hit.snippet)
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink2)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.ink2.opacity(0.6))
                    .padding(.top, 6)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.04), radius: 5, y: 2)
        }
        .buttonStyle(.plain)
    }

    private func activate(_ hit: UnifiedSearchResult) {
        switch hit.kind {
        case .card(let cardID, _, _):
            if let card = cardStore.card(id: cardID) {
                selectedCard = card
            }
        case .document(let documentID, _, let pageIndex, _):
            guard let doc = library.document(documentID) else { return }
            if let pageIndex {
                openRoute(.documentPage(doc, pageID: nil, pageIndex: pageIndex))
            } else {
                openRoute(.document(doc))
            }
        }
    }

    @ViewBuilder
    private func typeBadge(for kind: UnifiedSearchResult.Kind) -> some View {
        switch kind {
        case .card(_, let label, _):
            Text(label.displayName)
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Theme.accentSoft, in: Capsule())
                .foregroundStyle(Theme.accent)
        case .document(_, let docKind, let pageIndex, let badge):
            let text = pageIndex.map { "p. \($0 + 1)" } ?? badge ?? docKind.displayName
            Text(text)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Theme.surface2, in: Capsule())
                .foregroundStyle(Theme.ink2)
        }
    }

    private func icon(for kind: UnifiedSearchResult.Kind) -> String {
        switch kind {
        case .card: return "rectangle.on.rectangle.angled"
        case .document(_, let docKind, let pageIndex, _):
            if pageIndex != nil { return "list.bullet.indent" }
            return icon(for: docKind)
        }
    }

    private func icon(for kind: DocumentKind) -> String {
        switch kind {
        case .lectureNotes: return "doc.richtext"
        case .exampleSheet: return "list.number"
        case .pastPaper: return "graduationcap"
        case .notebook: return "book.closed"
        case .courseDocument: return "doc.text"
        }
    }
}

/// Clean card preview opened from Unified Search with MathJax rendering, Free Study, Edit,
/// Talk to Claude, and 1-tap Jump to Source Proof ("Open in notes (p. N)").
private struct SearchCardPreviewSheet: View {
    let card: Card
    let onStudy: () -> Void
    let onEdit: () -> Void
    let onThread: () -> Void
    let onOpenSource: (DocumentSummary, UUID) -> Void

    @Environment(LibraryStore.self) private var library
    @Environment(CardStore.self) private var cardStore
    @Environment(\.dismiss) private var dismiss
    @State private var resolvedPageNumber: Int?

    var body: some View {
        let media = cardStore.mediaFolder(for: card.courseID)
        let course = library.manifest.course(card.courseID)
        let sourceDoc = card.source.flatMap { library.document($0.documentID) }

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 8) {
                        Text(card.label.displayName)
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Theme.accentSoft, in: Capsule())
                            .foregroundStyle(Theme.accent)
                        if let course {
                            Text(course.name)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Theme.ink2)
                        }
                        if let lec = card.lecture {
                            Text("· Lecture \(lec)")
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                        }
                        Spacer()
                    }

                    Panel {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("FRONT")
                                .font(.caption2.weight(.bold))
                                .tracking(0.8)
                                .foregroundStyle(Theme.ink2)
                            RichMathView(content: card.front, mode: .cardHTML, style: .card, mediaFolder: media, fontSize: 19, minHeight: 36)
                        }
                    }

                    Panel {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("BACK")
                                .font(.caption2.weight(.bold))
                                .tracking(0.8)
                                .foregroundStyle(Theme.ink2)
                            RichMathView(content: card.back, mode: .cardHTML, style: .card, mediaFolder: media, fontSize: 17, minHeight: 48)
                        }
                    }

                    FlowActionBar {
                        Button(action: onStudy) {
                            Label("Study card", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)

                        Button(action: onThread) {
                            Label("Talk to Antigravity", systemImage: "bubble.left.and.bubble.right")
                        }
                        .buttonStyle(.bordered)

                        Button(action: onEdit) {
                            Label("Edit", systemImage: "pencil")
                        }
                        .buttonStyle(.bordered)

                        if let anchor = card.source, let sourceDoc {
                            let label = resolvedPageNumber.map { "Open in notes (p. \($0))" } ?? "Open in notes"
                            Button {
                                onOpenSource(sourceDoc, anchor.pageID)
                            } label: {
                                Label(label, systemImage: "doc.text.magnifyingglass")
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.accent)
                        }
                    }
                }
                .padding(20)
            }
            .background(Theme.background)
            .navigationTitle("Card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: card.id) {
                if let anchor = card.source {
                    resolvedPageNumber = await library.resolveSourcePageNumber(for: anchor)
                }
            }
        }
    }
}

private struct FlowActionBar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                content
            }
        }
    }
}
