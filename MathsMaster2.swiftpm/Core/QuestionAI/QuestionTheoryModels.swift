import Foundation

/// Deterministic persistence key shared across Example Sheets, Course Past Papers, and the Tripos Past Paper Bank.
/// Ensures zero split-brain when opening the same Tripos question from Course Question Bank, Past Papers Hub, or Post-Mock Review.
struct QuestionStorageKey: Hashable, Codable, Sendable {
    /// File stem used inside `<document.packageURL>/{threads,attempts,theory}/`:
    /// - Tripos Bank question: sanitized lowercase `TriposQuestion.id` (e.g. `"ib-2024-p1-q11e"`).
    /// - Course Example Sheet / Imported Course Past Paper: `"q\(questionNumber)"` (e.g. `"q4"`).
    let rawKey: String
    /// Deterministic VPS thread ID (`[A-Za-z0-9_-]{1,80}`):
    /// - Tripos Bank question: `"qchat-ib-2024-p1-q11e"`.
    /// - Course Sheet / Imported Paper: `"qchat-\(documentID.uuidString.lowercased())-q\(questionNumber)"`.
    let serverThreadID: String
    /// Non-nil when backed by `Past papers/tripos-bank.json` (e.g. `"IB-2024-P1-Q11E"`).
    let triposQuestionID: String?
    let questionNumber: Int

    static func sanitize(_ id: String) -> String {
        let lowered = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mapped = lowered.unicodeScalars.map { scalar -> String in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" {
                return String(scalar)
            }
            return "-"
        }.joined()
        let collapsed = mapped.replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return String((collapsed.isEmpty ? "q" : collapsed).prefix(64))
    }

    static func resolve(
        documentID: UUID,
        questionNumber: Int,
        triposQuestion: TriposQuestion?
    ) -> QuestionStorageKey {
        resolve(documentID: documentID, questionNumber: questionNumber, triposQuestionID: triposQuestion?.id)
    }

    static func resolve(
        documentID: UUID,
        questionNumber: Int,
        triposQuestionID: String?
    ) -> QuestionStorageKey {
        if let rawID = triposQuestionID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
            let key = sanitize(rawID)
            return QuestionStorageKey(
                rawKey: key,
                serverThreadID: String("qchat-\(key)".prefix(80)),
                triposQuestionID: rawID,
                questionNumber: questionNumber
            )
        }
        let key = "q\(questionNumber)"
        return QuestionStorageKey(
            rawKey: key,
            serverThreadID: "qchat-\(documentID.uuidString.lowercased())-q\(questionNumber)",
            triposQuestionID: nil,
            questionNumber: questionNumber
        )
    }
}

/// Marker written to `threads/<rawKey>.cleared.json` so older offline `.jsonl` files from another device
/// never resurrect cleared chat history after iCloud sync.
struct QuestionThreadClearMarker: Codable, Hashable, Sendable {
    var rawKey: String
    var clearedAt: Date
}

/// One card inside a persistent per-question Theory Mini-Deck (`<packageURL>/theory/<rawKey>.json`).
/// May be linked to an existing card in a Course Deck (`linkedCourseCardID != nil`) or be a standalone
/// AI-synthesized gap theory card ready for 1-tap promotion into the Course Deck.
struct QuestionTheoryCard: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var linkedCourseCardID: UUID?
    var linkedCourseID: UUID?
    var front: String
    var back: String
    var label: CardLabel
    var tags: [String]
    var conceptNote: String?
    var updatedAt: Date
    var deletedAt: Date?

    var isDeleted: Bool { deletedAt != nil }
    var isLinkedToCourseDeck: Bool { linkedCourseCardID != nil }

    init(
        id: UUID = UUID(),
        linkedCourseCardID: UUID? = nil,
        linkedCourseID: UUID? = nil,
        front: String,
        back: String,
        label: CardLabel = .theorem,
        tags: [String] = [],
        conceptNote: String? = nil,
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.linkedCourseCardID = linkedCourseCardID
        self.linkedCourseID = linkedCourseID
        self.front = front
        self.back = back
        self.label = label
        self.tags = tags
        self.conceptNote = conceptNote
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    init(courseCard: Card, now: Date = Date()) {
        self.init(
            id: UUID(),
            linkedCourseCardID: courseCard.id,
            linkedCourseID: courseCard.courseID,
            front: courseCard.front,
            back: courseCard.back,
            label: courseCard.label,
            tags: courseCard.tags,
            conceptNote: nil,
            updatedAt: now,
            deletedAt: nil
        )
    }

    static func parseLabel(_ raw: String?) -> CardLabel {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return .theorem }
        switch s {
        case "definition", "def": return .definition
        case "theorem", "thm", "lemma", "proposition", "corollary": return .theorem
        case "practice", "method", "technique", "example": return .practice
        case "synthesis", "overview": return .synthesis
        default: return .other
        }
    }
}

/// Persistent per-question Theory Mini-Deck stored at `<document.packageURL>/theory/<rawKey>.json`.
struct QuestionTheoryDeck: Codable, Hashable, Sendable {
    var schemaVersion: Int = 1
    var documentID: UUID
    var questionNumber: Int
    var storageKey: String
    var triposQuestionID: String?
    /// Incremented whenever the user Regenerates or Deletes the entire mini-deck (wins outright during iCloud merge).
    var generation: Int
    var summary: String
    var cards: [QuestionTheoryCard]
    var scopeCourseOnly: Bool
    var usedOfflineFallback: Bool
    var updatedAt: Date
    var clearedAt: Date?

    var activeCards: [QuestionTheoryCard] {
        cards.filter { !$0.isDeleted }
    }

    init(
        schemaVersion: Int = 1,
        documentID: UUID,
        questionNumber: Int,
        storageKey: String,
        triposQuestionID: String? = nil,
        generation: Int = 1,
        summary: String = "",
        cards: [QuestionTheoryCard] = [],
        scopeCourseOnly: Bool = true,
        usedOfflineFallback: Bool = false,
        updatedAt: Date = Date(),
        clearedAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.documentID = documentID
        self.questionNumber = questionNumber
        self.storageKey = storageKey
        self.triposQuestionID = triposQuestionID
        self.generation = generation
        self.summary = summary
        self.cards = cards
        self.scopeCourseOnly = scopeCourseOnly
        self.usedOfflineFallback = usedOfflineFallback
        self.updatedAt = updatedAt
        self.clearedAt = clearedAt
    }

    /// Deterministic iCloud conflict merge:
    /// - Higher `generation` wins outright (Regenerate / Delete Deck).
    /// - Within the same `generation`, newer `clearedAt` wins if it clears the deck, otherwise cards merge
    ///   by `id` (or `linkedCourseCardID`) keeping the newer `updatedAt` / `deletedAt` tombstone without resurrecting deletions.
    static func merge(_ a: QuestionTheoryDeck, _ b: QuestionTheoryDeck) -> QuestionTheoryDeck {
        if a.generation != b.generation {
            return a.generation > b.generation ? a : b
        }

        let maxClearedAt: Date? = {
            switch (a.clearedAt, b.clearedAt) {
            case (let da?, let db?): return max(da, db)
            case (let da?, nil): return da
            case (nil, let db?): return db
            case (nil, nil): return nil
            }
        }()

        let newer = a.updatedAt >= b.updatedAt ? a : b
        let older = a.updatedAt >= b.updatedAt ? b : a

        // If a clear happened after both decks' cards were updated, keep cleared empty state.
        if let cleared = maxClearedAt,
           a.cards.allSatisfy({ $0.updatedAt <= cleared }) && b.cards.allSatisfy({ $0.updatedAt <= cleared }) {
            var empty = newer
            empty.cards = []
            empty.summary = ""
            empty.clearedAt = cleared
            empty.updatedAt = max(newer.updatedAt, cleared)
            return empty
        }

        var mergedByID: [UUID: QuestionTheoryCard] = [:]
        var order: [UUID] = []

        func ingest(_ card: QuestionTheoryCard) {
            if let cleared = maxClearedAt, card.updatedAt <= cleared {
                return
            }
            if let existing = mergedByID[card.id] {
                let existingEffective = max(existing.updatedAt, existing.deletedAt ?? .distantPast)
                let incomingEffective = max(card.updatedAt, card.deletedAt ?? .distantPast)
                if incomingEffective > existingEffective {
                    mergedByID[card.id] = card
                } else if incomingEffective == existingEffective {
                    // Prefer tombstone if timestamps tie, or linked course card if neither deleted.
                    if card.isDeleted && !existing.isDeleted {
                        mergedByID[card.id] = card
                    } else if !existing.isLinkedToCourseDeck && card.isLinkedToCourseDeck {
                        mergedByID[card.id] = card
                    }
                }
            } else {
                mergedByID[card.id] = card
                order.append(card.id)
            }
        }

        for card in newer.cards { ingest(card) }
        for card in older.cards { ingest(card) }

        var result = newer
        result.cards = order.compactMap { mergedByID[$0] }
        result.clearedAt = maxClearedAt
        result.updatedAt = max(a.updatedAt, b.updatedAt)
        if result.summary.isEmpty && !older.summary.isEmpty {
            result.summary = older.summary
        }
        return result
    }
}
