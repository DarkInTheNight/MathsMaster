import Foundation

/// Where one Anki deck's cards go.
enum AnkiDestination: Hashable, Sendable {
    case existing(UUID)
    /// A new course (and so a new deck) with this name.
    case new(name: String)
    case skip
}

enum AnkiDeckMapping {
    /// The default choice for a deck: the server's `suggestedCourseId` if it is one of our course ids,
    /// else a course whose name matches the deck's name (or its last `::` component), else a new course
    /// named after the deck.
    static func suggest(deck: AnkiImportResult.Deck, courses: [Course]) -> AnkiDestination {
        let live = courses.filter { !$0.archived }
        if let raw = deck.suggestedCourseId, let id = UUID(uuidString: raw), live.contains(where: { $0.id == id }) {
            return .existing(id)
        }
        let candidates = [deck.name, deck.shortName].map(normalise)
        if let match = live.first(where: { candidates.contains(normalise($0.name)) }) { return .existing(match.id) }
        return .new(name: deck.shortName)
    }

    static func normalise(_ s: String) -> String {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
}
