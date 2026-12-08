import Foundation

/// Decodes one array element, or yields nil if it is malformed (one bad line must not lose a whole deck).
struct LossyElement<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

/// The VPS's Anki conversion (`GET /v1/imports/{id}/result`, server/API.md), as much of it as the app reads.
/// Decode with `AnkiImportResult.decode(_:)` (off the main actor: results can be tens of MB).
struct AnkiImportResult: Sendable {
    struct Deck: Decodable, Hashable, Sendable, Identifiable {
        var id: String
        var name: String
        var cardCount: Int
        var reviewCount: Int
        var suggestedCourseId: String?
        var scheduler: DeckScheduler?

        enum CodingKeys: String, CodingKey { case id, name, cardCount, reviewCount, suggestedCourseId, scheduler }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = (try? c.decode(String.self, forKey: .name)) ?? id
            cardCount = (try? c.decode(Int.self, forKey: .cardCount)) ?? 0
            reviewCount = (try? c.decode(Int.self, forKey: .reviewCount)) ?? 0
            suggestedCourseId = try? c.decodeIfPresent(String.self, forKey: .suggestedCourseId)
            // `scheduler` also carries steps and limits; DeckScheduler keeps only what the app uses.
            if let s = try? c.decodeIfPresent(DeckScheduler.self, forKey: .scheduler),
               s.fsrsParams != nil || s.desiredRetention != nil { scheduler = s }
        }
        init(id: String, name: String, cardCount: Int = 0, reviewCount: Int = 0, suggestedCourseId: String? = nil, scheduler: DeckScheduler? = nil) {
            self.id = id; self.name = name; self.cardCount = cardCount; self.reviewCount = reviewCount
            self.suggestedCourseId = suggestedCourseId; self.scheduler = scheduler
        }

        /// The last `::` component, e.g. "IB::Methods" → "Methods".
        var shortName: String {
            let last = name.components(separatedBy: "::").last?.trimmingCharacters(in: .whitespaces) ?? name
            return last.isEmpty ? name : last
        }
    }

    struct WireCard: Decodable, Sendable {
        var id: UUID
        var deck: String
        var front: String
        var back: String
        var tags: [String]
        var label: CardLabel?
        var lecture: Int?
        var flagged: Bool
        var suspended: Bool
        var noteID: Int64?
        var noteGUID: String?
        /// Anki's scheduling type when the package says ("new", "learning", "review", "relearning").
        var ankiType: String?
        var createdAt: Date?
        var updatedAt: Date?

        enum CodingKeys: String, CodingKey {
            case id, deck, front, back, tags, label, lecture, flagged, suspended, origin, anki, createdAt, updatedAt
        }
        struct Origin: Decodable { var noteId: Int64?; var noteGuid: String? }
        struct Anki: Decodable { var type: String? }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let rawID = try c.decode(String.self, forKey: .id)
            guard let uuid = UUID(uuidString: rawID) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "Card id is not a UUID: \(rawID)")
            }
            id = uuid
            deck = try c.decode(String.self, forKey: .deck)
            front = (try? c.decode(String.self, forKey: .front)) ?? ""
            back = (try? c.decode(String.self, forKey: .back)) ?? ""
            tags = (try? c.decode([String].self, forKey: .tags)) ?? []
            label = try? c.decodeIfPresent(CardLabel.self, forKey: .label)
            lecture = try? c.decodeIfPresent(Int.self, forKey: .lecture)
            flagged = (try? c.decode(Bool.self, forKey: .flagged)) ?? false
            suspended = (try? c.decode(Bool.self, forKey: .suspended)) ?? false
            let origin = try? c.decodeIfPresent(Origin.self, forKey: .origin)
            noteID = origin?.noteId
            noteGUID = origin?.noteGuid
            ankiType = (try? c.decodeIfPresent(Anki.self, forKey: .anki))?.type
            createdAt = try? c.decodeIfPresent(Date.self, forKey: .createdAt)
            updatedAt = try? c.decodeIfPresent(Date.self, forKey: .updatedAt)
        }
    }

    struct Media: Decodable, Hashable, Sendable {
        var name: String
        var size: Int?
        var sha256: String?
        var referencedBy: [String]
        enum CodingKeys: String, CodingKey { case name, size, sha256, referencedBy }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            size = try? c.decodeIfPresent(Int.self, forKey: .size)
            sha256 = try? c.decodeIfPresent(String.self, forKey: .sha256)
            referencedBy = (try? c.decode([String].self, forKey: .referencedBy)) ?? []
        }
    }

    var id: String?
    var filename: String?
    var decks: [Deck]
    var cards: [WireCard]
    /// Review lines exactly as the server wrote them (same shape as the app's `ReviewEntry`).
    var reviews: [ReviewEntry]
    var media: [Media]
    /// Cards or reviews the app couldn't read.
    var malformedCards: Int
    var malformedReviews: Int
    var warningCount: Int

    private struct Wire: Decodable {
        var id: String?
        var source: Source?
        var decks: [Deck]?
        var cards: [LossyElement<WireCard>]?
        var reviews: [LossyElement<ReviewEntry>]?
        var media: [LossyElement<Media>]?
        var warnings: [JSONValue]?
        struct Source: Decodable { var filename: String? }
    }

    static func decode(_ data: Data) throws -> AnkiImportResult {
        let wire = try JSONCoding.decoder().decode(Wire.self, from: data)
        let cards = (wire.cards ?? []).compactMap(\.value)
        let reviews = (wire.reviews ?? []).compactMap(\.value)
        return AnkiImportResult(
            id: wire.id, filename: wire.source?.filename, decks: wire.decks ?? [], cards: cards, reviews: reviews,
            media: (wire.media ?? []).compactMap(\.value),
            malformedCards: (wire.cards?.count ?? 0) - cards.count,
            malformedReviews: (wire.reviews?.count ?? 0) - reviews.count,
            warningCount: wire.warnings?.count ?? 0)
    }
}
