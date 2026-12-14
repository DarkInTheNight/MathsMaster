import Foundation

// v0.25 `POST /v1/cards/link-notes` (server/API.md): map existing flashcards to the lecture/page/section they came from.
// Wire format is snake_case, spelled out in CodingKeys.

struct VPSLinkNotesCard: Codable, Hashable, Sendable {
    var id: String
    var front: String
    var back: String
}

/// One page of the unified lecture-notes PDF. `page` is 1-indexed.
struct VPSLinkNotesPage: Codable, Hashable, Sendable {
    var page: Int
    var lectureNumber: Int?
    var lectureTitle: String?
    var text: String

    enum CodingKeys: String, CodingKey { case page, text, lectureNumber = "lecture_number", lectureTitle = "lecture_title" }
}

struct VPSLinkNotesRequest: Codable, Hashable, Sendable {
    var courseName: String
    var cards: [VPSLinkNotesCard]
    var pages: [VPSLinkNotesPage]

    enum CodingKeys: String, CodingKey { case cards, pages, courseName = "course_name" }
}

/// One card's match. Unmatched cards come back with nil fields and confidence 0.
struct VPSLinkNotesLink: Codable, Hashable, Sendable {
    var cardID: String
    var lectureNumber: Int?
    var lectureTitle: String?
    var sourcePage: Int?
    var section: String?
    var confidence: Double?
    var suggestedOrder: Int?

    enum CodingKeys: String, CodingKey {
        case section, confidence
        case cardID = "card_id", lectureNumber = "lecture_number", lectureTitle = "lecture_title"
        case sourcePage = "source_page", suggestedOrder = "suggested_order"
    }

    init(cardID: String, lectureNumber: Int? = nil, lectureTitle: String? = nil, sourcePage: Int? = nil,
         section: String? = nil, confidence: Double? = nil, suggestedOrder: Int? = nil) {
        self.cardID = cardID; self.lectureNumber = lectureNumber; self.lectureTitle = lectureTitle
        self.sourcePage = sourcePage; self.section = section; self.confidence = confidence; self.suggestedOrder = suggestedOrder
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cardID = try c.decode(String.self, forKey: .cardID)
        lectureNumber = try? c.decodeIfPresent(Int.self, forKey: .lectureNumber)
        lectureTitle = try? c.decodeIfPresent(String.self, forKey: .lectureTitle)
        sourcePage = try? c.decodeIfPresent(Int.self, forKey: .sourcePage)
        section = try? c.decodeIfPresent(String.self, forKey: .section)
        confidence = try? c.decodeIfPresent(Double.self, forKey: .confidence)
        suggestedOrder = try? c.decodeIfPresent(Int.self, forKey: .suggestedOrder)
    }

    /// A link that points at a page.
    var isMatch: Bool { sourcePage != nil && (confidence ?? 0) > 0 }
}

struct VPSLinkNotesResponse: Codable, Hashable, Sendable {
    var links: [VPSLinkNotesLink]
    var provider: String?
    var model: String?
}

extension VPSClient {
    /// `POST /v1/cards/link-notes`. Cards go to the AI in chunks server-side, so allow several minutes for a big deck.
    func linkCardsToNotes(courseName: String, cards: [VPSLinkNotesCard], pages: [VPSLinkNotesPage],
                          timeout: TimeInterval = 600) async throws -> VPSLinkNotesResponse {
        let payload = VPSLinkNotesRequest(courseName: String(courseName.prefix(200)), cards: cards, pages: pages)
        return try await json(
            VPSLinkNotesResponse.self, "POST", "/v1/cards/link-notes",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }
}
