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
                return docKind == .lectureNotes || docKind == .exampleSheet || docKind == .notebook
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

/// Fast (<50 ms) Unified Instant Search combining SQLite3 FTS5 hits with LaTeX-normalized
/// in-memory matching across flashcards, documents, and cached PDF outline headings.
enum UnifiedSearch {
    /// Normalizes HTML + LaTeX into clean lowercase searchable text so queries like
    /// `"Cauchy"`, `"eigenvalue"`, `"rank nullity"`, or `"alpha"` match `Cauchy\(-\)Schwarz`,
    /// `\text{eigenvalue}`, `\mathbb{R}`, `\alpha`, and plain prose alike.
    static func normalizeForSearch(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var s = raw

        // 1. Strip inline SVGs and HTML tags.
        s = s.replacingOccurrences(of: #"(?is)<svg\b[\s\S]*?</svg>"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<br\s*/?>"#, with: " ", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        for (entity, rep) in [("&nbsp;", " "), ("&amp;", " "), ("&lt;", " "), ("&gt;", " "), ("&quot;", " "), ("&#39;", " "), ("&apos;", " ")] {
            s = s.replacingOccurrences(of: entity, with: rep)
        }

        // 2. Strip math delimiters and LaTeX formatting commands while keeping their arguments and symbol names.
        for delim in ["\\\\(", "\\\\)", "\\(", "\\)", "\\\\[", "\\\\]", "\\[", "\\]", "$$", "$"] {
            s = s.replacingOccurrences(of: delim, with: " ")
        }
        s = s.replacingOccurrences(of: #"\\(?:begin|end)\{[^}]*\}"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(
            of: #"\\(?:text|textrm|textit|textbf|mathrm|mathbf|mathit|mathbb|mathcal|mathsf|mathfrak|mathscr|operatorname|boldsymbol|bm|overline|underline|widehat|widetilde|hat|bar|tilde|vec|dot|ddot)\s*\{"#,
            with: " ",
            options: .regularExpression
        )
        // Drop remaining backslashes so `\alpha` -> `alpha`, `\lambda` -> `lambda`, `\ker` -> `ker`.
        s = s.replacingOccurrences(of: "\\", with: " ")

        // 3. Fold case + diacritics and normalize separators/punctuation to single spaces.
        s = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let tokens = s.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return tokens.joined(separator: " ")
    }

    /// Splits a raw user query into normalized search tokens.
    static func queryTokens(from rawQuery: String) -> [String] {
        let normalized = normalizeForSearch(rawQuery)
        guard !normalized.isEmpty else { return [] }
        return normalized.split(separator: " ").map(String.init)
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
        let tokens = queryTokens(from: query)
        guard !tokens.isEmpty else { return [] }
        let normalizedQuery = tokens.joined(separator: " ")

        // Map FTS5 BM25 hits by (entityType, entityID) for bonus ranking (BM25 is more negative when better).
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

        var results: [UnifiedSearchResult] = []

        // 1. Cards
        if filter == .all || filter == .cards {
            for card in cards where !card.isDeleted {
                let courseName = courseNames[card.courseID] ?? ""
                let frontNorm = normalizeForSearch(card.front)
                let backNorm = normalizeForSearch(card.back)
                let tagsNorm = normalizeForSearch(([card.label.displayName, courseName] + card.tags + (card.lecture.map { ["lecture \($0)"] } ?? [])).joined(separator: " "))
                let combined = "\(frontNorm) \(backNorm) \(tagsNorm)"
                let ftsBonus = ftsBonusByCard[card.id] ?? 0

                guard ftsBonus > 0 || matchesAllTokens(tokens, in: combined) else { continue }

                var score = ftsBonus
                score += fieldScore(normalizedQuery: normalizedQuery, tokens: tokens, field: frontNorm, exactWeight: 120, prefixWeight: 85, tokenWeight: 26)
                score += fieldScore(normalizedQuery: normalizedQuery, tokens: tokens, field: tagsNorm, exactWeight: 55, prefixWeight: 35, tokenWeight: 14)
                score += fieldScore(normalizedQuery: normalizedQuery, tokens: tokens, field: backNorm, exactWeight: 40, prefixWeight: 25, tokenWeight: 10)
                if card.starred { score += 4 }

                var subtitleParts = [card.label.displayName]
                if !courseName.isEmpty { subtitleParts.append(courseName) }
                if let lec = card.lecture { subtitleParts.append("Lecture \(lec)") }

                results.append(UnifiedSearchResult(
                    id: "card-\(card.id.uuidString)",
                    kind: .card(cardID: card.id, label: card.label, lecture: card.lecture),
                    courseID: card.courseID,
                    courseName: courseName,
                    title: CardText.plainPreview(card.front, limit: 120),
                    subtitle: subtitleParts.joined(separator: " · "),
                    snippet: CardText.plainPreview(card.back, limit: 140),
                    score: score
                ))
            }
        }

        // 2. Documents + PDF outline headings
        if filter != .cards {
            for doc in documents {
                let includeDoc: Bool
                switch filter {
                case .all: includeDoc = true
                case .cards: includeDoc = false
                case .notesAndSheets: includeDoc = (doc.kind == .lectureNotes || doc.kind == .exampleSheet || doc.kind == .notebook)
                case .pastPapers: includeDoc = (doc.kind == .pastPaper)
                }
                guard includeDoc else { continue }

                let courseName = courseNames[doc.courseID] ?? ""
                let titleNorm = normalizeForSearch(doc.title)
                let metaNorm = normalizeForSearch([doc.kind.displayName, doc.pastPaperBadge ?? "", courseName].joined(separator: " "))
                let combined = "\(titleNorm) \(metaNorm)"
                let ftsBonus = ftsBonusByDoc[doc.id] ?? 0

                if ftsBonus > 0 || matchesAllTokens(tokens, in: combined) {
                    var score = ftsBonus
                    score += fieldScore(normalizedQuery: normalizedQuery, tokens: tokens, field: titleNorm, exactWeight: 130, prefixWeight: 90, tokenWeight: 28)
                    score += fieldScore(normalizedQuery: normalizedQuery, tokens: tokens, field: metaNorm, exactWeight: 45, prefixWeight: 30, tokenWeight: 12)

                    let subtitleParts = [doc.kind.displayName, courseName, doc.pastPaperBadge].compactMap { $0 }.filter { !$0.isEmpty }
                    results.append(UnifiedSearchResult(
                        id: "doc-\(doc.id.uuidString)",
                        kind: .document(documentID: doc.id, documentKind: doc.kind, pageIndex: nil, badge: doc.pastPaperBadge),
                        courseID: doc.courseID,
                        courseName: courseName,
                        title: doc.title,
                        subtitle: subtitleParts.joined(separator: " · "),
                        snippet: doc.pastPaperBadge ?? doc.kind.displayName,
                        score: score
                    ))
                }

                // Match cached outline entries so "Lecture 12" or "Sylow" jumps straight to that PDF page.
                for entry in doc.outline {
                    let headingNorm = normalizeForSearch(entry.title)
                    let entryCombined = "\(headingNorm) \(titleNorm) \(courseName.lowercased())"
                    guard matchesAllTokens(tokens, in: entryCombined),
                          tokens.contains(where: { headingNorm.contains($0) }) else { continue }

                    let score = 20.0 + fieldScore(normalizedQuery: normalizedQuery, tokens: tokens, field: headingNorm, exactWeight: 110, prefixWeight: 75, tokenWeight: 24)
                    results.append(UnifiedSearchResult(
                        id: "outline-\(doc.id.uuidString)-\(entry.page)-\(entry.title)",
                        kind: .document(documentID: doc.id, documentKind: doc.kind, pageIndex: entry.page, badge: "p. \(entry.page + 1)"),
                        courseID: doc.courseID,
                        courseName: courseName,
                        title: entry.title,
                        subtitle: "\(doc.title) · p. \(entry.page + 1)" + (courseName.isEmpty ? "" : " · \(courseName)"),
                        snippet: "Jump directly to page \(entry.page + 1) in \(doc.title)",
                        score: score
                    ))
                }
            }
        }

        results.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 {
                return lhs.score > rhs.score
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
        return Array(results.prefix(max(1, limit)))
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

        let fieldWords = field.split(separator: " ").map(String.init)
        for token in tokens {
            if fieldWords.contains(token) {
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
