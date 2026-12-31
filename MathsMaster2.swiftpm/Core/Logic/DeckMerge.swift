import Foundation

/// Merging decks card by card (design plan §7.5): the newest `updatedAt` wins per card,
/// deletions are tombstones (`deletedAt`), purged after 60 days.
enum DeckMerge {
    static let tombstoneLifetime: TimeInterval = 60 * 86_400

    static func merge(_ a: [Card], _ b: [Card]) -> [Card] {
        var byID: [UUID: Card] = [:]
        var order: [UUID] = []
        for card in a + b {
            if let existing = byID[card.id] {
                if newer(card, than: existing) { byID[card.id] = card }
            } else {
                byID[card.id] = card
                order.append(card.id)
            }
        }
        return order.compactMap { byID[$0] }
    }

    static func merge(_ a: DeckFile, _ b: DeckFile) -> DeckFile {
        var result = a
        result.cards = merge(a.cards, b.cards)
        result.scheduler = a.scheduler ?? b.scheduler
        result.mastery = CourseMasteryConfig.merge(a.mastery, b.mastery)
        result.schemaVersion = max(a.schemaVersion, b.schemaVersion)
        return result
    }

    /// A card version is newer if edited later; on a tie, a deletion wins (so deletes stick).
    static func newer(_ x: Card, than y: Card) -> Bool {
        let xt = max(x.updatedAt, x.deletedAt ?? .distantPast)
        let yt = max(y.updatedAt, y.deletedAt ?? .distantPast)
        if xt != yt { return xt > yt }
        return x.isDeleted && !y.isDeleted
    }

    /// Drops tombstones older than 60 days.
    static func purgeTombstones(_ cards: [Card], now: Date = Date()) -> [Card] {
        cards.filter { card in
            guard let deleted = card.deletedAt else { return true }
            return now.timeIntervalSince(deleted) < tombstoneLifetime
        }
    }

    /// iCloud Drive and iCloud-for-Windows conflict copies of `cards.json`:
    /// `cards 2.json`, `cards(1).json`, `cards (1).json`.
    static func isConflictCopy(fileName: String) -> Bool {
        isConflictCopy(fileName: fileName, of: LibraryLayout.deckFile)
    }

    /// True when `fileName` is an iCloud conflict copy of `canonical` (matching `<base> N<ext>`,
    /// `<base>(N)<ext>`, or `<base> (N)<ext>` where `N` is one or more ASCII digits).
    static func isConflictCopy(fileName: String, of canonical: String) -> Bool {
        guard fileName != canonical else { return false }
        let base = LibraryLayout.stripExtension(canonical)
        let ext = String(canonical.dropFirst(base.count))
        guard fileName.hasPrefix(base), fileName.hasSuffix(ext) else { return false }
        let middle = fileName.dropFirst(base.count).dropLast(ext.count)
        return isConflictMarker(middle)
    }

    /// True when a file stem ends with an iCloud conflict suffix: ` N`, `(N)`, or ` (N)` (with non-empty base before it).
    static func hasConflictSuffix(_ stem: String) -> Bool {
        guard !stem.isEmpty else { return false }
        if stem.hasSuffix(")") {
            guard let open = stem.lastIndex(of: "("), open > stem.startIndex else { return false }
            let digits = stem[stem.index(after: open)..<stem.index(before: stem.endIndex)]
            guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return false }
            let before = stem[..<open]
            let trimmedBefore = before.hasSuffix(" ") ? before.dropLast() : before
            return !trimmedBefore.isEmpty
        }
        guard let space = stem.lastIndex(of: " "), space > stem.startIndex else { return false }
        let digits = stem[stem.index(after: space)...]
        return !digits.isEmpty && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
    }

    private static func isConflictMarker(_ middle: Substring) -> Bool {
        if middle.hasPrefix(" ("), middle.hasSuffix(")") {
            let digits = middle.dropFirst(2).dropLast()
            return !digits.isEmpty && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
        }
        if middle.hasPrefix("("), middle.hasSuffix(")") {
            let digits = middle.dropFirst().dropLast()
            return !digits.isEmpty && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
        }
        if middle.hasPrefix(" ") {
            let digits = middle.dropFirst()
            return !digits.isEmpty && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
        }
        return false
    }
}
