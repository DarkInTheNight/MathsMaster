import SwiftUI

/// Unified Instant Search (#1): replaces the placeholder Search screen in `MainSplitView`.
/// Queries Phase 1B's disposable SQLite3 FTS5 index (`search_index`) combined with live
/// LaTeX-normalized in-memory matching across flashcards, PDFs, notebooks, past papers,
/// and cached PDF outline headings — instant (<50 ms) with zero performance strain.
///
/// Playgrounds 4.7 rule: uses `TextEntryField` (NEVER `.searchable` or a bare `TextField`).
struct UnifiedSearchView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(CardStore.self) private var cardStore
    @Environment(\.openRoute) private var openRoute

    @State private var query = ""
    @State private var filter: UnifiedSearchFilter = .all
    @State private var selectedCard: Card?
    @State private var editingCard: Card?
    @State private var threadRequest: ThreadRequest?

    private var courseNames: [UUID: String] {
        Dictionary(uniqueKeysWithValues: library.manifest.courses.map { ($0.id, $0.name) })
    }

    private var searchableDocuments: [SearchableDocument] {
        let activeIDs = Set(library.manifest.courses.filter { !$0.archived }.map(\.id))
        return library.allDocuments.compactMap { doc in
            guard activeIDs.contains(doc.courseID) else { return nil }
            return SearchableDocument(
                id: doc.id,
                courseID: doc.courseID,
                kind: doc.kind,
                title: doc.title,
                updatedAt: doc.updatedAt,
                pastPaperBadge: doc.pastPaperMeta?.badgeText,
                outline: library.outlinesByDocument[doc.id] ?? []
            )
        }
    }

    private var allMatches: [UnifiedSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let ftsHits = library.indexCache?.search(trimmed, limit: 80) ?? []
        return UnifiedSearch.search(
            query: trimmed,
            filter: .all,
            cards: cardStore.cards,
            documents: searchableDocuments,
            courseNames: courseNames,
            ftsHits: ftsHits,
            limit: 80
        )
    }

    private var filteredMatches: [UnifiedSearchResult] {
        allMatches.filter { $0.matches(filter) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                searchBar
                filterBar
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    emptyQueryState
                } else if filteredMatches.isEmpty {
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

    // MARK: Search bar & filters

    private var searchBar: some View {
        Panel {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                    .padding(.top, 7)
                TextEntryField("Search cards, notes, sheets, past papers, or LaTeX terms…", text: $query)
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
        let hasQuery = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let matches = hasQuery ? allMatches : []

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(UnifiedSearchFilter.allCases, id: \.self) { option in
                    let selected = filter == option
                    let count = matches.filter { $0.matches(option) }.count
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
        Panel {
            VStack(alignment: .leading, spacing: 8) {
                Label("No matches for “\(query)”", systemImage: "magnifyingglass")
                    .font(.headline)
                Text(filter == .all
                     ? "Try a shorter stem (like “Cauchy” or “compact”) or check another spelling."
                     : "No matches in \(filter.rawValue). Try switching to All.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink2)
                if filter != .all {
                    Button("Show All (\(allMatches.count))") {
                        filter = .all
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: Results

    private var resultsList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(filteredMatches.count) RESULT\(filteredMatches.count == 1 ? "" : "S")")
                .font(.caption.weight(.bold))
                .tracking(0.8)
                .foregroundStyle(Theme.ink2)

            LazyVStack(spacing: 10) {
                ForEach(filteredMatches) { hit in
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
                            Label("Talk to Claude", systemImage: "bubble.left.and.bubble.right")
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
