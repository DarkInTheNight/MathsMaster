import Foundation

/// What goes with a course when it is deleted. Shown in the confirmation and kept in Recently Deleted.
struct CourseContents: Hashable, Sendable {
    var lectureNotes = 0
    var exampleSheets = 0
    var pastPapers = 0
    var notebooks = 0
    var courseDocuments = 0
    var cards = 0

    var isEmpty: Bool { lectureNotes + exampleSheets + pastPapers + notebooks + courseDocuments + cards == 0 }

    /// "2 notebooks, 1 example sheet and 40 cards", or nil if the course is empty.
    var summary: String? {
        let parts = [
            DeleteCopy.count(lectureNotes, "lecture notes PDF", plural: "lecture notes PDFs"),
            DeleteCopy.count(exampleSheets, "example sheet"),
            DeleteCopy.count(pastPapers, "past paper"),
            DeleteCopy.count(notebooks, "notebook"),
            DeleteCopy.count(courseDocuments, "course document"),
            DeleteCopy.count(cards, "card"),
        ].compactMap { $0 }
        return DeleteCopy.list(parts)
    }
}

/// The wording of every delete confirmation, in one place so the whole app says the same thing.
enum DeleteCopy {
    static let whereItGoes = "You can restore it from Settings › Recently Deleted."

    static func count(_ n: Int, _ singular: String, plural: String? = nil) -> String? {
        guard n > 0 else { return nil }
        return "\(n) \(n == 1 ? singular : (plural ?? singular + "s"))"
    }

    /// "a", "a and b", "a, b and c".
    static func list(_ parts: [String]) -> String? {
        switch parts.count {
        case 0: return nil
        case 1: return parts[0]
        default: return parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
        }
    }

    static func course(contents: CourseContents) -> String {
        if let summary = contents.summary {
            return "This also moves its \(summary) to Recently Deleted. \(whereItGoes) Your review history is kept."
        }
        return "It has nothing in it yet. \(whereItGoes)"
    }

    static func document(kind: DocumentKind) -> String {
        switch kind {
        case .lectureNotes: return "The PDF and your annotations on it move to Recently Deleted. \(whereItGoes)"
        case .exampleSheet: return "The sheet and your answers move to Recently Deleted. \(whereItGoes)"
        case .pastPaper: return "The past paper and your solutions move to Recently Deleted. \(whereItGoes)"
        case .notebook: return "The notebook and all its pages move to Recently Deleted. \(whereItGoes)"
        case .courseDocument: return "The document and your annotations on it move to Recently Deleted. \(whereItGoes)"
        }
    }

    static let card = "It leaves your reviews, but its review history is kept. \(whereItGoes)"

    static func deck(cards: Int) -> String {
        "This deletes \(count(cards, "card") ?? "no cards") from the deck. The course, its notes and your review history stay. \(whereItGoes)"
    }

    static let inboxJob = "Its proposed cards leave the Inbox. Cards you already accepted stay in your deck. \(whereItGoes)"
    static let inboxProposal = "It is rejected: it won't be added to your deck and won't come back in this batch."
    static let inboxPending = "This only removes it from the list. Nothing in your library changes."
    static let page = "The page and its writing are removed from the notebook."

    static func title(_ name: String) -> String { "Delete “\(name)”?" }
}

/// Deleting and restoring single cards (tombstones in `cards.json`; review logs are never edited).
enum CardTrash {
    /// The card as deleted: out of review and the browser, but still in the deck file for `DeckMerge.tombstoneLifetime`.
    static func deleted(_ card: Card, at now: Date = Date()) -> Card {
        var c = card
        c.deletedAt = now
        c.updatedAt = now
        return c
    }

    /// The card brought back. Its `updatedAt` is later than the deletion so the restore wins a deck merge.
    static func restored(_ card: Card, at now: Date = Date()) -> Card {
        var c = card
        let floor = (card.deletedAt ?? card.updatedAt).addingTimeInterval(1)
        c.deletedAt = nil
        c.updatedAt = max(now, floor)
        return c
    }

    /// Deleted cards still within their 60 days, newest deletion first.
    static func recentlyDeleted(_ cards: [Card], now: Date = Date()) -> [Card] {
        cards.filter { card in
            guard let deleted = card.deletedAt else { return false }
            return now.timeIntervalSince(deleted) < DeckMerge.tombstoneLifetime
        }
        .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }

    static func daysLeft(_ card: Card, now: Date = Date()) -> Int? {
        guard let deleted = card.deletedAt else { return nil }
        let left = DeckMerge.tombstoneLifetime - now.timeIntervalSince(deleted)
        return max(0, Int((left / 86_400).rounded(.up)))
    }
}
