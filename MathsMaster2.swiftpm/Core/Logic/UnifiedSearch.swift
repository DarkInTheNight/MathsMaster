import Foundation

/// Filter chips for Unified Instant Search (#1).
enum UnifiedSearchFilter: String, CaseIterable, Hashable, Sendable {
    case all = "All"
    case cards = "Cards"
    case notesAndSheets = "Notes & Sheets"
    case pastPapers = "Past Papers"

    var symbol: String {
        switch self {
        case .all: return "magnifyingglass"
        case .cards: return "rectangle.on.rectangle.angled"
        case .notesAndSheets: return "doc.richtext"
        case .pastPapers: return "graduationcap"
        }
    }
}

/// Lightweight document snapshot for pure Core unified search (no SwiftUI/UIKit dependency).
struct SearchableDocument: Hashable, Sendable {
    var id: UUID
    var courseID: UUID
    var kind: DocumentKind
    var title: String
    var updatedAt: Date
    var pastPaperBadge: String?
    var outline: [DocumentOutlineEntry]

    init(
        id: UUID,
        courseID: UUID,
        kind: DocumentKind,
        title: String,
        updatedAt: Date = Date(),
        pastPaperBadge: String? = nil,
        outline: [DocumentOutlineEntry] = []
    ) {
        self.id = id
        self.courseID = courseID
        self.kind = kind
        self.title = title
        self.updatedAt = updatedAt
        self.pastPaperBadge = pastPaperBadge
        self.outline = outline
    }
}

/// One ranked hit returned by Unified Instant Search.
struct UnifiedSearchResult: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case card(cardID: UUID, label: CardLabel, lecture: Int?)
        case document(documentID: UUID, documentKind: DocumentKind, pageIndex: Int?, badge: String?)
    }

    var id: String
    var kind: Kind
    var courseID: UUID?
    var courseName: String
    var title: String
    var subtitle: String
    var snippet: String
    var score: Double

    func matches(_ filter: UnifiedSearchFilter) -> Bool {
        switch filter {
        case .all:
            return true
        case .cards:
            if case .card = kind { return true }
            return false
        case .notesAndSheets:
            if case .document(_, let docKind, _, _) = kind {
                return docKind == .lectureNotes || docKind == .exampleSheet || docKind == .notebook || docKind == .courseDocument
            }
            return false
        case .pastPapers:
            if case .document(_, let docKind, _, _) = kind {
                return docKind == .pastPaper
            }
            return false
        }
    }
}

/// Pre-normalized in-memory index built once off `@MainActor` so every keystroke runs pure
/// substring/prefix matching with zero regex compilation and zero disk/PDF access.
struct UnifiedSearchIndex: Sendable {
    struct IndexedCard: Sendable {
        var id: UUID
        var courseID: UUID
        var courseName: String
        var label: CardLabel
        var lecture: Int?
        var starred: Bool
        var rawFront: String
        var rawBack: String
        var frontNorm: String
        var backNorm: String
        var tagsNorm: String
        var combined: String
    }

    struct IndexedOutline: Sendable {
        var title: String
        var page: Int
        var headingNorm: String
        var combined: String
    }

    struct IndexedDocument: Sendable {
        var id: UUID
        var courseID: UUID
        var courseName: String
        var kind: DocumentKind
        var title: String
        var pastPaperBadge: String?
        var titleNorm: String
        var metaNorm: String
        var combined: String
        var outlines: [IndexedOutline]
    }

    let cards: [IndexedCard]
    let documents: [IndexedDocument]

    static func build(
        cards: [Card],
        documents: [SearchableDocument],
        courseNames: [UUID: String]
    ) -> UnifiedSearchIndex {
        let indexedCards: [IndexedCard] = cards.compactMap { card in
            guard !card.isDeleted else { return nil }
            let courseName = courseNames[card.courseID] ?? ""
            let frontNorm = UnifiedSearch.normalizeForSearch(card.front)
            let backNorm = UnifiedSearch.normalizeForSearch(card.back)
            var tagParts = [card.label.displayName, courseName]
            tagParts.append(contentsOf: card.tags)
            if let lec = card.lecture { tagParts.append("lecture \(lec)") }
            let tagsNorm = UnifiedSearch.normalizeForSearch(tagParts.joined(separator: " "))
            let combined = "\(frontNorm) \(backNorm) \(tagsNorm)"
            return IndexedCard(
                id: card.id,
                courseID: card.courseID,
                courseName: courseName,
                label: card.label,
                lecture: card.lecture,
                starred: card.starred,
                rawFront: card.front,
                rawBack: card.back,
                frontNorm: frontNorm,
                backNorm: backNorm,
                tagsNorm: tagsNorm,
                combined: combined
            )
        }

        let indexedDocs: [IndexedDocument] = documents.map { doc in
            let courseName = courseNames[doc.courseID] ?? ""
            let courseLower = courseName.lowercased()
            let titleNorm = UnifiedSearch.normalizeForSearch(doc.title)
            let metaNorm = UnifiedSearch.normalizeForSearch(
                [doc.kind.displayName, doc.pastPaperBadge ?? "", courseName].joined(separator: " ")
            )
            let combined = "\(titleNorm) \(metaNorm)"
            let outlines: [IndexedOutline] = doc.outline.map { entry in
                let headingNorm = UnifiedSearch.normalizeForSearch(entry.title)
                return IndexedOutline(
                    title: entry.title,
                    page: entry.page,
                    headingNorm: headingNorm,
                    combined: "\(headingNorm) \(titleNorm) \(courseLower)"
                )
            }
            return IndexedDocument(
                id: doc.id,
                courseID: doc.courseID,
                courseName: courseName,
                kind: doc.kind,
                title: doc.title,
                pastPaperBadge: doc.pastPaperBadge,
                titleNorm: titleNorm,
                metaNorm: metaNorm,
                combined: combined,
                outlines: outlines
            )
        }

        return UnifiedSearchIndex(cards: indexedCards, documents: indexedDocs)
    }
}

/// Output of one debounced off-main-thread search pass: capped top results plus per-filter totals.
struct UnifiedSearchResponse: Hashable, Sendable {
    var results: [UnifiedSearchResult]
    var countsByFilter: [UnifiedSearchFilter: Int]

    static let empty = UnifiedSearchResponse(results: [], countsByFilter: [:])
}

/// Fast (<20 ms) Unified Instant Search combining SQLite3 FTS5 hits with LaTeX-normalized
/// in-memory matching across flashcards, documents, and cached PDF outline headings.
enum UnifiedSearch {
    /// Default UI cap so SwiftUI never renders hundreds of rows on a short query.
    static let defaultRenderLimit = 40

    // Pre-compiled static regexes (NSRegularExpression is thread-safe once constructed).
    private static let svgRegex = try? NSRegularExpression(pattern: #"<svg\b[\s\S]*?</svg>"#, options: [.caseInsensitive])
    private static let brRegex = try? NSRegularExpression(pattern: #"<br\s*/?>"#, options: [.caseInsensitive])
    private static let tagRegex = try? NSRegularExpression(pattern: #"<[^>]+>"#, options: [])
    private static let envRegex = try? NSRegularExpression(pattern: #"\\(?:begin|end)\{[^}]*\}"#, options: [])
    private static let latexCmdRegex = try? NSRegularExpression(
        pattern: #"\\(?:text|textrm|textit|textbf|mathrm|mathbf|mathit|mathbb|mathcal|mathsf|mathfrak|mathscr|operatorname|boldsymbol|bm|overline|underline|widehat|widetilde|hat|bar|tilde|vec|dot|ddot)\s*\{"#,
        options: []
    )
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Normalizes HTML + LaTeX into clean lowercase searchable text so queries like
    /// `"Cauchy"`, `"eigenvalue"`, `"rank nullity"`, or `"alpha"` match `Cauchy\(-\)Schwarz`,
    /// `\text{eigenvalue}`, `\mathbb{R}`, `\alpha`, and plain prose alike.
    static func normalizeForSearch(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var s = raw

        // 1. Strip inline SVGs and HTML tags (fast-path when no '<' is present).
        if s.contains("<") {
            if s.range(of: "<svg", options: .caseInsensitive) != nil, let svgRegex {
                s = replaceAll(svgRegex, in: s, with: " ")
            }
            if let brRegex {
                s = replaceAll(brRegex, in: s, with: " ")
            }
            if let tagRegex {
                s = replaceAll(tagRegex, in: s, with: " ")
            }
        }
        if s.contains("&") {
            for (entity, rep) in [("&nbsp;", " "), ("&amp;", " "), ("&lt;", " "), ("&gt;", " "), ("&quot;", " "), ("&#39;", " "), ("&apos;", " ")] {
                if s.contains(entity) {
                    s = s.replacingOccurrences(of: entity, with: rep)
                }
            }
        }

        // 2. Strip math delimiters and LaTeX formatting commands while keeping their arguments and symbol names.
        if s.contains("\\") || s.contains("$") {
            for delim in ["\\\\(", "\\\\)", "\\(", "\\)", "\\\\[", "\\\\]", "\\[", "\\]", "$$", "$"] {
                if s.contains(delim) {
                    s = s.replacingOccurrences(of: delim, with: " ")
                }
            }
            if s.contains("\\") {
                if let envRegex { s = replaceAll(envRegex, in: s, with: " ") }
                if let latexCmdRegex { s = replaceAll(latexCmdRegex, in: s, with: " ") }
                // Drop remaining backslashes so `\alpha` -> `alpha`, `\lambda` -> `lambda`, `\ker` -> `ker`.
                s = s.replacingOccurrences(of: "\\", with: " ")
            }
        }

        // 3. Fold case + diacritics and normalize separators/punctuation to single spaces.
        s = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: posixLocale)
        let tokens = s.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return tokens.joined(separator: " ")
    }

    private static func replaceAll(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    /// Splits a raw user query into normalized search tokens.
    static func queryTokens(from rawQuery: String) -> [String] {
        let normalized = normalizeForSearch(rawQuery)
        guard !normalized.isEmpty else { return [] }
        return normalized.split(separator: " ").map(String.init)
    }

    /// Executes a unified search using a pre-built `UnifiedSearchIndex` (zero regex work during typing).
    /// Defers expensive HTML/LaTeX preview formatting until AFTER ranking and slicing to `limit`.
    static func search(
        query: String,
        filter: UnifiedSearchFilter = .all,
        index: UnifiedSearchIndex,
        ftsHits: [SearchIndexHit] = [],
        pdfPageHits: [PDFPageHit] = [],
        limit: Int = defaultRenderLimit
    ) -> UnifiedSearchResponse {
        let tokens = queryTokens(from: query)
        guard !tokens.isEmpty else { return .empty }
        let normalizedQuery = tokens.joined(separator: " ")

        var ftsBonusByCard: [UUID: Double] = [:]
        var ftsBonusByDoc: [UUID: Double] = [:]
        for hit in ftsHits {
            let bonus = 18.0 + min(25.0, abs(hit.rank) * 2.5)
            switch hit.entityType {
            case .card:
                ftsBonusByCard[hit.entityID] = max(ftsBonusByCard[hit.entityID] ?? 0, bonus)
            case .document:
                ftsBonusByDoc[hit.entityID] = max(ftsBonusByDoc[hit.entityID] ?? 0, bonus)
            case .course:
                break
            }
        }

        enum CandidatePayload {
            case card(UnifiedSearchIndex.IndexedCard)
            case document(UnifiedSearchIndex.IndexedDocument)
            case outline(UnifiedSearchIndex.IndexedDocument, UnifiedSearchIndex.IndexedOutline)
            case pdfPage(UnifiedSearchIndex.IndexedDocument, PDFPageHit)
        }

        struct Candidate {
            var payload: CandidatePayload
            var filterBucket: UnifiedSearchFilter
            var sortTitle: String
            var score: Double
        }

        var candidates: [Candidate] = []
        var outlinePages = Set<String>()
        var counts: [UnifiedSearchFilter: Int] = [
            .all: 0,
            .cards: 0,
            .notesAndSheets: 0,
            .pastPapers: 0,
        ]

        // 1. Cards
        for card in index.cards {
            let ftsBonus = ftsBonusByCard[card.id] ?? 0
            guard ftsBonus > 0 || matchesAllTokens(tokens, in: card.combined) else { continue }

            counts[.all, default: 0] += 1
            counts[.cards, default: 0] += 1
            guard filter == .all || filter == .cards else { continue }

            var score = ftsBonus
            score += fieldScore(normalizedQuery: normalizedQuery, tokens: tokens, field: card.frontNorm, exactWeight: 120, prefixWeight: 85, tokenWeight: 26)
            score += fieldScore(normalizedQuery: normalizedQuery, tokens: tokens, field: card.tagsNorm, exactWeight: 55, prefixWeight: 35, tokenWeight: 14)
            score += fieldScore(normalizedQuery: normalizedQuery, tokens: tokens, field: card.backNorm, exactWeight: 40, prefixWeight: 25, tokenWeight: 10)
            if card.starred { score += 4 }

            candidates.append(Candidate(
                payload: .card(card),
                filterBucket: .cards,
                sortTitle: card.frontNorm,
                score: score
            ))
        }

        // 2. Documents + cached PDF outline headings
        for doc in index.documents {
            let bucket: UnifiedSearchFilter = (doc.kind == .pastPaper) ? .pastPapers : .notesAndSheets
            let includeInFilter = (filter == .all || filter == bucket)
            let ftsBonus = ftsBonusByDoc[doc.id] ?? 0

            if ftsBonus > 0 || matchesAllTokens(tokens, in: doc.combined) {
                counts[.all, default: 0] += 1
                counts[bucket, default: 0] += 1
                if includeInFilter {
                    var score = ftsBonus
                    score += fieldScore(normalizedQuery: normalizedQuery, tokens: tokens, field: doc.titleNorm, exactWeight: 130, prefixWeight: 90, tokenWeight: 28)
                    score += fieldScore(normalizedQuery: normalizedQuery, tokens: tokens, field: doc.metaNorm, exactWeight: 45, prefixWeight: 30, tokenWeight: 12)
                    candidates.append(Candidate(
                        payload: .document(doc),
                        filterBucket: bucket,
                        sortTitle: doc.title,
                        score: score
                    ))
                }
            }

            for entry in doc.outlines {
                guard matchesAllTokens(tokens, in: entry.combined),
                      tokens.contains(where: { entry.headingNorm.contains($0) }) else { continue }
                counts[.all, default: 0] += 1
                counts[bucket, default: 0] += 1
                outlinePages.insert("\(doc.id.uuidString)-\(entry.page)")
                if includeInFilter {
                    let score = 20.0 + fieldScore(normalizedQuery: normalizedQuery, tokens: tokens, field: entry.headingNorm, exactWeight: 110, prefixWeight: 75, tokenWeight: 24)
                    candidates.append(Candidate(
                        payload: .outline(doc, entry),
                        filterBucket: bucket,
                        sortTitle: entry.title,
                        score: score
                    ))
                }
            }
        }

        // 3. Full-text PDF page hits from the local `pdf_pages` FTS5 table (already ranked/deduped here).
        if !pdfPageHits.isEmpty {
            let docsByID = Dictionary(index.documents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for hit in rankPDFPageHits(pdfPageHits) {
                guard let doc = docsByID[hit.documentID],
                      !outlinePages.contains("\(doc.id.uuidString)-\(hit.pageIndex)") else { continue }
                let bucket: UnifiedSearchFilter = (doc.kind == .pastPaper) ? .pastPapers : .notesAndSheets
                counts[.all, default: 0] += 1
                counts[bucket, default: 0] += 1
                guard filter == .all || filter == bucket else { continue }
                candidates.append(Candidate(
                    payload: .pdfPage(doc, hit),
                    filterBucket: bucket,
                    sortTitle: "\(doc.title) \(hit.pageIndex)",
                    score: 22.0 + min(25.0, abs(hit.rank) * 2.5)
                ))
            }
        }

        candidates.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 {
                return lhs.score > rhs.score
            }
            return lhs.sortTitle.localizedStandardCompare(rhs.sortTitle) == .orderedAscending
        }

        let topSlice = candidates.prefix(max(1, limit))
        let rendered: [UnifiedSearchResult] = topSlice.map { cand in
            switch cand.payload {
            case .card(let card):
                var subtitleParts = [card.label.displayName]
                if !card.courseName.isEmpty { subtitleParts.append(card.courseName) }
                if let lec = card.lecture { subtitleParts.append("Lecture \(lec)") }
                return UnifiedSearchResult(
                    id: "card-\(card.id.uuidString)",
                    kind: .card(cardID: card.id, label: card.label, lecture: card.lecture),
                    courseID: card.courseID,
                    courseName: card.courseName,
                    title: CardText.plainPreview(card.rawFront, limit: 120),
                    subtitle: subtitleParts.joined(separator: " · "),
                    snippet: CardText.plainPreview(card.rawBack, limit: 140),
                    score: cand.score
                )
            case .document(let doc):
                let subtitleParts = [doc.kind.displayName, doc.courseName, doc.pastPaperBadge]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                return UnifiedSearchResult(
                    id: "doc-\(doc.id.uuidString)",
                    kind: .document(documentID: doc.id, documentKind: doc.kind, pageIndex: nil, badge: doc.pastPaperBadge),
                    courseID: doc.courseID,
                    courseName: doc.courseName,
                    title: doc.title,
                    subtitle: subtitleParts.joined(separator: " · "),
                    snippet: doc.pastPaperBadge ?? doc.kind.displayName,
                    score: cand.score
                )
            case .outline(let doc, let entry):
                return UnifiedSearchResult(
                    id: "outline-\(doc.id.uuidString)-\(entry.page)-\(entry.title)",
                    kind: .document(documentID: doc.id, documentKind: doc.kind, pageIndex: entry.page, badge: "p. \(entry.page + 1)"),
                    courseID: doc.courseID,
                    courseName: doc.courseName,
                    title: entry.title,
                    subtitle: "\(doc.title) · p. \(entry.page + 1)" + (doc.courseName.isEmpty ? "" : " · \(doc.courseName)"),
                    snippet: "Jump directly to page \(entry.page + 1) in \(doc.title)",
                    score: cand.score
                )
            case .pdfPage(let doc, let hit):
                let snippet = hit.snippet.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                return UnifiedSearchResult(
                    id: "pdf-\(doc.id.uuidString)-\(hit.pageIndex)",
                    kind: .document(documentID: doc.id, documentKind: doc.kind, pageIndex: hit.pageIndex, badge: "p. \(hit.pageIndex + 1)"),
                    courseID: doc.courseID,
                    courseName: doc.courseName,
                    title: doc.title,
                    subtitle: "p. \(hit.pageIndex + 1) · \(doc.kind.displayName)" + (doc.courseName.isEmpty ? "" : " · \(doc.courseName)"),
                    snippet: snippet,
                    score: cand.score
                )
            }
        }

        // SwiftUI `ForEach` needs unique ids: two outline entries with the same title on one page would collide.
        var seenIDs = Set<String>()
        let uniqueRendered = rendered.filter { seenIDs.insert($0.id).inserted }
        return UnifiedSearchResponse(results: uniqueRendered, countsByFilter: counts)
    }

    /// Executes a unified search combining FTS5 hits (if available) with live in-memory LaTeX-normalized
    /// matching over cards, documents, and PDF outline headings.
    static func search(
        query: String,
        filter: UnifiedSearchFilter = .all,
        cards: [Card],
        documents: [SearchableDocument],
        courseNames: [UUID: String],
        ftsHits: [SearchIndexHit] = [],
        limit: Int = 60
    ) -> [UnifiedSearchResult] {
        let index = UnifiedSearchIndex.build(cards: cards, documents: documents, courseNames: courseNames)
        return search(query: query, filter: filter, index: index, ftsHits: ftsHits, limit: limit).results
    }

    /// Dedupes PDF page hits by (document, page) keeping the best bm25 rank, sorts best-first, and caps
    /// the number of pages surfaced per document so one long PDF cannot flood the results.
    static func rankPDFPageHits(_ hits: [PDFPageHit], perDocumentLimit: Int = 3) -> [PDFPageHit] {
        var best: [String: PDFPageHit] = [:]
        for hit in hits {
            let key = "\(hit.documentID.uuidString)-\(hit.pageIndex)"
            if let existing = best[key], existing.rank <= hit.rank { continue }
            best[key] = hit
        }
        let sorted = best.values.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.documentID != rhs.documentID { return lhs.documentID.uuidString < rhs.documentID.uuidString }
            return lhs.pageIndex < rhs.pageIndex
        }
        var perDoc: [UUID: Int] = [:]
        return sorted.filter { hit in
            let n = perDoc[hit.documentID, default: 0]
            guard n < perDocumentLimit else { return false }
            perDoc[hit.documentID] = n + 1
            return true
        }
    }

    private static func matchesAllTokens(_ tokens: [String], in text: String) -> Bool {
        for token in tokens {
            if !text.contains(token) { return false }
        }
        return true
    }

    private static func fieldScore(
        normalizedQuery: String,
        tokens: [String],
        field: String,
        exactWeight: Double,
        prefixWeight: Double,
        tokenWeight: Double
    ) -> Double {
        guard !field.isEmpty else { return 0 }
        var score = 0.0
        if field == normalizedQuery {
            score += exactWeight
        } else if field.hasPrefix(normalizedQuery) {
            score += prefixWeight
        } else if field.contains(normalizedQuery) {
            score += prefixWeight * 0.72
        }

        let fieldWords = field.split(separator: " ")
        for token in tokens {
            if fieldWords.contains(where: { $0 == token }) {
                score += tokenWeight
            } else if fieldWords.contains(where: { $0.hasPrefix(token) }) {
                score += tokenWeight * 0.75
            } else if field.contains(token) {
                score += tokenWeight * 0.45
            }
        }
        return score
    }
}
