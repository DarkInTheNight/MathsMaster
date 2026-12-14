import Foundation

/// One flashcard (design plan §4.1). Fields are Anki-compatible HTML + MathJax:
/// `front` is plain text with `\( … \)` / `\[ … \]`; `back` is the guidelines' HTML subset
/// (`<b> <i> <br> <ul> <li>` + inline `<svg>`).
struct Card: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var courseID: UUID
    var front: String
    var back: String
    var label: CardLabel
    var lecture: Int?
    /// Stable chronological position within the course (1, 2, 3 …), shown as `#34`.
    var courseOrder: Int?
    /// v0.25: 1-indexed page in the course's unified lecture-notes PDF this card came from / was linked to, and its section.
    /// (`lecture` is the lecture number.) Link metadata only: never part of the card's content.
    var sourcePage: Int?
    var section: String?
    var tags: [String] = []
    var source: Anchor?
    /// Relative path inside the course's `cards-media/` folder.
    var image: String?
    var frontInk: String?
    var backInk: String?
    var flagged: Bool = false
    var starred: Bool = false
    var suspended: Bool = false
    var origin: CardOrigin
    var revisions: [CardRevision] = []
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
    /// v0.27: extra review days an accepted "repeat before" schedule asked for (start of each study day). Never alters FSRS state:
    /// the queue just shows the card on those days, and a date is satisfied once the card has been reviewed on/after it.
    var repeatDates: [Date]?

    var isDeleted: Bool { deletedAt != nil }

    /// Cambridge Tripos bookwork: definitions and theorems/lemmas/proofs.
    var isBookwork: Bool { label == .definition || label == .theorem }

    /// Riders / practice problems / synthesis cards (or non-bookwork cards tagged rider/practice/exercise).
    var isRiderOrPractice: Bool {
        if label == .practice || label == .synthesis { return true }
        guard !isBookwork else { return false }
        let riderTags: Set<String> = ["rider", "riders", "practice", "example-sheet", "exercise", "problem"]
        return tags.contains { riderTags.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
    }

    static func new(courseID: UUID, front: String, back: String, origin: CardOrigin = CardOrigin(kind: .you), now: Date = Date()) -> Card {
        Card(id: UUID(), courseID: courseID, front: front, back: back, label: CardLabel.infer(fromFront: front),
             origin: origin, createdAt: now, updatedAt: now)
    }
}

extension Card {
    enum CodingKeys: String, CodingKey {
        case id, courseID, front, back, label, lecture, courseOrder, sourcePage, section, tags, source, image, frontInk, backInk
        case flagged, starred, suspended, origin, revisions, createdAt, updatedAt, deletedAt, repeatDates
    }

    /// Tolerant decoding: only `id` is required, so cards written by other tools (or older builds) still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        courseID = (try? c.decodeIfPresent(UUID.self, forKey: .courseID)) ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        front = (try? c.decodeIfPresent(String.self, forKey: .front)) ?? ""
        back = (try? c.decodeIfPresent(String.self, forKey: .back)) ?? ""
        label = (try? c.decodeIfPresent(CardLabel.self, forKey: .label)) ?? CardLabel.infer(fromFront: front)
        lecture = try? c.decodeIfPresent(Int.self, forKey: .lecture)
        courseOrder = try? c.decodeIfPresent(Int.self, forKey: .courseOrder)
        sourcePage = try? c.decodeIfPresent(Int.self, forKey: .sourcePage)
        section = try? c.decodeIfPresent(String.self, forKey: .section)
        tags = (try? c.decodeIfPresent([String].self, forKey: .tags)) ?? []
        source = try? c.decodeIfPresent(Anchor.self, forKey: .source)
        image = try? c.decodeIfPresent(String.self, forKey: .image)
        frontInk = try? c.decodeIfPresent(String.self, forKey: .frontInk)
        backInk = try? c.decodeIfPresent(String.self, forKey: .backInk)
        flagged = (try? c.decodeIfPresent(Bool.self, forKey: .flagged)) ?? false
        starred = (try? c.decodeIfPresent(Bool.self, forKey: .starred)) ?? false
        suspended = (try? c.decodeIfPresent(Bool.self, forKey: .suspended)) ?? false
        origin = (try? c.decodeIfPresent(CardOrigin.self, forKey: .origin)) ?? CardOrigin(kind: .you)
        revisions = (try? c.decodeIfPresent([CardRevision].self, forKey: .revisions)) ?? []
        let created = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date(timeIntervalSince1970: 0)
        createdAt = created
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? created
        deletedAt = try? c.decodeIfPresent(Date.self, forKey: .deletedAt)
        repeatDates = try? c.decodeIfPresent([Date].self, forKey: .repeatDates)
    }

    /// Applies an edit, keeping the previous text as a revision (design plan §4.5: edits are reversible).
    mutating func edit(front newFront: String, back newBack: String, by: CardOrigin.Kind = .you, note: String? = nil, now: Date = Date()) {
        guard newFront != front || newBack != back else { return }
        revisions.append(CardRevision(at: updatedAt, by: by, front: front, back: back, note: note))
        front = newFront
        back = newBack
        updatedAt = now
    }
}

enum CardLabel: String, Codable, CaseIterable, Hashable, Sendable {
    case definition, theorem, practice, synthesis, other

    /// Accepts any case ("Theorem" from Claude jobs, "theorem" on disk); unknown values become `.other`.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = CardLabel(rawValue: raw.lowercased()) ?? .other
    }

    var displayName: String { rawValue.capitalized }

    /// Derive the label from the guidelines' front patterns.
    static func infer(fromFront front: String) -> CardLabel {
        let f = front.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if f.hasPrefix("practice") { return .practice }
        if f.hasPrefix("synthesis") { return .synthesis }
        if f.hasPrefix("definition") { return .definition }
        if f.hasPrefix("statement and proof") || f.hasPrefix("statement of") || f.contains("theorem") || f.contains("lemma") { return .theorem }
        return .other
    }
}

struct CardOrigin: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable { case you, claude, anki }
    var kind: Kind
    var jobID: String?
    var threadID: String?
    var ankiNoteID: Int64?
    var ankiGUID: String?
}

/// An earlier version of a card. Every edit appends one, so AI edits are reversible.
struct CardRevision: Codable, Hashable, Sendable {
    var at: Date
    var by: CardOrigin.Kind
    var front: String
    var back: String
    var note: String?
}

/// `cards.json` in each course folder: the course deck.
struct DeckFile: Codable, Hashable, Sendable {
    static let currentSchema = 1
    var schemaVersion: Int = DeckFile.currentSchema
    var courseID: UUID
    var cards: [Card]
    /// Per-deck scheduler overrides, e.g. the FSRS parameters from an imported Anki preset (design plan §4.6).
    var scheduler: DeckScheduler?
}

/// Matches the `scheduler` object of the VPS's Anki import result (server/API.md).
struct DeckScheduler: Codable, Hashable, Sendable {
    var fsrsParams: [Double]?
    var fsrsVersion: Int?
    var desiredRetention: Double?
}
