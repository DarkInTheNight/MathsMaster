import Foundation

/// Where one Anki deck's cards go.
enum AnkiDestination: Hashable, Sendable {
    case existing(UUID)
    /// A new course (and so a new deck) with this name.
    case new(name: String)
    case skip
}

enum AnkiDeckMapping {
    /// The default choice for a deck:
    /// 1. The server's `suggestedCourseId` if it matches an unarchived course.
    /// 2. An unarchived course whose name matches the deck's name (or its last `::` component).
    /// 3. If opened from a specific course (`preferredCourseID`) and this is a single-deck import
    ///    (or Anki's `"Default"` deck), target that course instead of creating a duplicate.
    /// 4. Otherwise, a new course named after the deck.
    static func suggest(
        deck: AnkiImportResult.Deck,
        courses: [Course],
        preferredCourseID: UUID? = nil,
        deckCount: Int = 1
    ) -> AnkiDestination {
        let live = courses.filter { !$0.archived }
        if let raw = deck.suggestedCourseId, let id = UUID(uuidString: raw), live.contains(where: { $0.id == id }) {
            return .existing(id)
        }
        let candidates = [deck.name, deck.shortName].map(normalise)
        if let match = live.first(where: { candidates.contains(normalise($0.name)) }) { return .existing(match.id) }
        if let preferredCourseID, live.contains(where: { $0.id == preferredCourseID }),
           deckCount <= 1 || normalise(deck.shortName) == "default" {
            return .existing(preferredCourseID)
        }
        return .new(name: deck.shortName)
    }

    static func normalise(_ s: String) -> String {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
}
