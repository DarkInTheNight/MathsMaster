import Foundation

/// Stable chronological numbering (`Card.courseOrder`, shown as `#34`) and "In Course Order" sorting.
enum CourseOrder {
    /// Gives every card without a number the next free one (per course), in array order. Existing numbers are
    /// never touched. Returns true if anything changed.
    @discardableResult
    static func backfill(_ cards: inout [Card]) -> Bool {
        var next: [UUID: Int] = [:]
        for card in cards { next[card.courseID] = max(next[card.courseID] ?? 0, card.courseOrder ?? 0) }
        var changed = false
        for i in cards.indices where cards[i].courseOrder == nil {
            let n = (next[cards[i].courseID] ?? 0) + 1
            next[cards[i].courseID] = n
            cards[i].courseOrder = n
            changed = true
        }
        return changed
    }

    /// Numbers `incoming` cards that lack one, continuing after `existing` in each course, keeping batch order.
    /// A card already stored keeps its stored number.
    static func assign(_ incoming: inout [Card], after existing: [Card]) {
        var next: [UUID: Int] = [:]
        for card in existing { next[card.courseID] = max(next[card.courseID] ?? 0, card.courseOrder ?? 0) }
        let stored = Dictionary(existing.map { ($0.id, $0.courseOrder) }, uniquingKeysWith: { a, _ in a })
        for i in incoming.indices where incoming[i].courseOrder == nil {
            if let prior = stored[incoming[i].id] ?? nil { incoming[i].courseOrder = prior; continue }
            let n = (next[incoming[i].courseID] ?? 0) + 1
            next[incoming[i].courseID] = n
            incoming[i].courseOrder = n
        }
    }

    /// Sorts by course, then `courseOrder` (un-numbered last, in their original relative order).
    static func sorted(_ cards: [Card], courseRank: [UUID: Int] = [:]) -> [Card] {
        cards.enumerated().sorted { a, b in
            let ra = courseRank[a.element.courseID] ?? 0, rb = courseRank[b.element.courseID] ?? 0
            if ra != rb { return ra < rb }
            if a.element.courseID != b.element.courseID { return a.element.courseID.uuidString < b.element.courseID.uuidString }
            let oa = a.element.courseOrder ?? Int.max, ob = b.element.courseOrder ?? Int.max
            if oa != ob { return oa < ob }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Anki import order: note creation time (`createdAt`, then note id), then original position.
    static func ankiSorted(_ wires: [AnkiImportResult.WireCard]) -> [AnkiImportResult.WireCard] {
        wires.enumerated().sorted { a, b in
            let da = a.element.createdAt ?? .distantFuture, db = b.element.createdAt ?? .distantFuture
            if da != db { return da < db }
            let na = a.element.noteID ?? Int64.max, nb = b.element.noteID ?? Int64.max
            if na != nb { return na < nb }
            return a.offset < b.offset
        }.map(\.element)
    }
}
