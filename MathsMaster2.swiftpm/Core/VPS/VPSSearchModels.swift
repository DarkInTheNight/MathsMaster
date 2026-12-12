import Foundation

// v0.17: wire types for `POST /v1/search/semantic` and `POST /v1/search/reindex` ("Ask AI to find it").
// Foundation only. Every field the server may omit is optional so a newer/older server never breaks decoding.

/// Request body for `POST /v1/search/semantic`.
struct VPSSemanticSearchRequest: Codable, Hashable, Sendable {
    var query: String
    var courseId: String?
    /// `"all" | "cards" | "notesAndSheets" | "pastPapers"`.
    var filter: String
    /// Locked mock papers (2024–2026 by default) are NEVER returned unless this is explicitly `true`.
    var includeLockedMocks: Bool
    var limit: Int

    init(query: String, courseId: String? = nil, filter: String = "all", includeLockedMocks: Bool = false, limit: Int = 12) {
        self.query = query
        self.courseId = courseId
        self.filter = filter
        self.includeLockedMocks = includeLockedMocks
        self.limit = limit
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        query = try c.decode(String.self, forKey: .query)
        courseId = try c.decodeIfPresent(String.self, forKey: .courseId)
        filter = (try? c.decodeIfPresent(String.self, forKey: .filter)) ?? "all"
        includeLockedMocks = (try? c.decodeIfPresent(Bool.self, forKey: .includeLockedMocks)) ?? false
        limit = (try? c.decodeIfPresent(Int.self, forKey: .limit)) ?? 12
    }
}

/// One AI semantic search hit.
struct VPSSemanticSearchHit: Codable, Hashable, Sendable, Identifiable {
    /// `"card" | "documentPage" | "pastPaperQuestion"`.
    var id: String
    var kind: String
    var courseId: String?
    var courseName: String?
    var documentId: String?
    /// `"lectureNotes" | "exampleSheet" | "notebook" | "pastPaper"` or nil.
    var documentKind: String?
    var cardId: String?
    var questionId: String?
    /// 0-based page index.
    var pageIndex: Int?
    var title: String
    var subtitle: String?
    var snippet: String?
    var whyItMatches: String?
    var confidence: Double?
}

struct VPSSearchIndexedStats: Codable, Hashable, Sendable {
    var cards: Int
    var pdfPages: Int
    var pastPaperQuestions: Int

    init(cards: Int = 0, pdfPages: Int = 0, pastPaperQuestions: Int = 0) {
        self.cards = cards
        self.pdfPages = pdfPages
        self.pastPaperQuestions = pastPaperQuestions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cards = (try? c.decode(Int.self, forKey: .cards)) ?? 0
        pdfPages = (try? c.decode(Int.self, forKey: .pdfPages)) ?? 0
        pastPaperQuestions = (try? c.decode(Int.self, forKey: .pastPaperQuestions)) ?? 0
    }
}

/// Response body from `POST /v1/search/semantic`.
struct VPSSemanticSearchResponse: Codable, Hashable, Sendable {
    var query: String
    var expandedTerms: [String]
    var summary: String
    var hits: [VPSSemanticSearchHit]
    var indexedStats: VPSSearchIndexedStats?

    init(query: String, expandedTerms: [String] = [], summary: String = "", hits: [VPSSemanticSearchHit] = [], indexedStats: VPSSearchIndexedStats? = nil) {
        self.query = query
        self.expandedTerms = expandedTerms
        self.summary = summary
        self.hits = hits
        self.indexedStats = indexedStats
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        query = (try? c.decode(String.self, forKey: .query)) ?? ""
        // The UI renders these in `ForEach(id:)`: duplicate ids from a sloppy server reply must never reach SwiftUI.
        var seenTerms = Set<String>()
        expandedTerms = ((try? c.decode([String].self, forKey: .expandedTerms)) ?? []).filter { seenTerms.insert($0).inserted }
        summary = (try? c.decodeIfPresent(String.self, forKey: .summary)) ?? ""
        var seenHitIDs = Set<String>()
        hits = ((try? c.decode([VPSSemanticSearchHit].self, forKey: .hits)) ?? []).filter { seenHitIDs.insert($0.id).inserted }
        indexedStats = try? c.decodeIfPresent(VPSSearchIndexedStats.self, forKey: .indexedStats)
    }
}

/// Response body from `POST /v1/search/reindex`.
struct VPSSearchReindexResponse: Codable, Hashable, Sendable {
    var ok: Bool
    var cards: Int
    var pdfPages: Int
    var pastPaperQuestions: Int

    init(ok: Bool = true, cards: Int = 0, pdfPages: Int = 0, pastPaperQuestions: Int = 0) {
        self.ok = ok
        self.cards = cards
        self.pdfPages = pdfPages
        self.pastPaperQuestions = pastPaperQuestions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        cards = (try? c.decode(Int.self, forKey: .cards)) ?? 0
        pdfPages = (try? c.decode(Int.self, forKey: .pdfPages)) ?? 0
        pastPaperQuestions = (try? c.decode(Int.self, forKey: .pastPaperQuestions)) ?? 0
    }
}

// MARK: Typed accessors used by the Ask-AI search UI

enum VPSSemanticHitKind: Hashable, Sendable {
    case card, documentPage, pastPaperQuestion, unknown
}

extension VPSSemanticSearchHit {
    var hitKind: VPSSemanticHitKind {
        switch kind {
        case "card": return .card
        case "documentPage": return .documentPage
        case "pastPaperQuestion": return .pastPaperQuestion
        default: return .unknown
        }
    }
    var cardUUID: UUID? { cardId.flatMap(UUID.init(uuidString:)) }
    var documentUUID: UUID? { documentId.flatMap(UUID.init(uuidString:)) }
    /// `"p. N"` (1-based) badge text when the hit points at a page.
    var pageBadge: String? { pageIndex.map { "p. \($0 + 1)" } }
}

extension UnifiedSearchFilter {
    /// Wire value for `POST /v1/search/semantic`'s `filter` field.
    var semanticWireValue: String {
        switch self {
        case .all: return "all"
        case .cards: return "cards"
        case .notesAndSheets: return "notesAndSheets"
        case .pastPapers: return "pastPapers"
        }
    }

    /// True when past papers can appear in this filter's results (shows the "Include locked mocks" pill).
    var includesPastPapers: Bool { self == .all || self == .pastPapers }
}
