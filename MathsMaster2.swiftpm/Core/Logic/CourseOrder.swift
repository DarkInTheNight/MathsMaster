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

    // MARK: v0.31 placement & reordering (never touches text or review history)

    /// A new card plus where it should land. `insertAfter` (a card id) wins over `order` (1-indexed).
    struct Placement {
        var card: Card
        var order: Int?
        var insertAfter: String?
    }

    /// Live cards of `courseID` as an ordered list (un-numbered last, ties by creation then array position).
    private static func sequence(_ cards: [Card], courseID: UUID) -> [Card] {
        cards.enumerated().filter { $0.element.courseID == courseID && !$0.element.isDeleted }
            .sorted { a, b in
                let oa = a.element.courseOrder ?? Int.max, ob = b.element.courseOrder ?? Int.max
                if oa != ob { return oa < ob }
                if a.element.createdAt != b.element.createdAt { return a.element.createdAt < b.element.createdAt }
                return a.offset < b.offset
            }.map(\.element)
    }

    /// Renumbers `seq` 1…N and returns only cards whose number changed (or that are in `alwaysInclude`).
    private static func renumbered(_ seq: [Card], alwaysInclude: Set<UUID> = []) -> [Card] {
        var out: [Card] = []
        for (i, c) in seq.enumerated() {
            var c = c
            if c.courseOrder != i + 1 || alwaysInclude.contains(c.id) {
                c.courseOrder = i + 1
                out.append(c)
            }
        }
        return out
    }

    /// Places new cards at their requested slots (or after an anchor card, or at the end) and renumbers the deck 1…N.
    /// Returns the new cards plus every existing card whose number shifted. Existing cards are otherwise unchanged.
    static func insert(_ placements: [Placement], into existing: [Card], courseID: UUID) -> [Card] {
        var seq = sequence(existing, courseID: courseID)
        let newIDs = Set(placements.map(\.card.id))
        // Slot-numbered cards go in ascending order so each lands exactly at its requested number; anchored/appended keep batch order.
        let slotted = placements.enumerated().filter { $0.element.insertAfter == nil && $0.element.order != nil }
            .sorted { ($0.element.order!, $0.offset) < ($1.element.order!, $1.offset) }.map(\.element)
        let others = placements.filter { $0.insertAfter != nil || $0.order == nil }
        for p in slotted + others {
            var card = p.card
            card.courseID = courseID
            let idx: Int
            if let anchor = p.insertAfter?.lowercased(),
               let at = seq.firstIndex(where: { $0.id.uuidString.lowercased() == anchor }) {
                idx = at + 1
            } else if let order = p.order {
                idx = min(max(order - 1, 0), seq.count)
            } else {
                idx = seq.count
            }
            seq.insert(card, at: idx)
        }
        return renumbered(seq, alwaysInclude: newIDs)
    }

    /// Moves each card to its requested 1-indexed slot (clamped to 1…N), keeping unmoved cards in their relative order,
    /// and renumbers each affected course 1…N. Unknown/deleted ids and repeats of the same card are ignored.
    /// Returns only the cards whose `courseOrder` changed.
    static func move(_ moves: [(cardID: String, order: Int)], in cards: [Card]) -> [Card] {
        let byID = Dictionary(cards.filter { !$0.isDeleted }.map { ($0.id.uuidString.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        var seenIDs = Set<String>()
        var perCourse: [UUID: [(id: UUID, order: Int, offset: Int)]] = [:]
        for (offset, m) in moves.enumerated() {
            let key = m.cardID.lowercased()
            guard let card = byID[key], seenIDs.insert(key).inserted else { continue }
            perCourse[card.courseID, default: []].append((card.id, m.order, offset))
        }
        var changed: [Card] = []
        for (courseID, courseMoves) in perCourse {
            var seq = sequence(cards, courseID: courseID)
            let movedIDs = Set(courseMoves.map(\.id))
            let movedCards = Dictionary(uniqueKeysWithValues: seq.filter { movedIDs.contains($0.id) }.map { ($0.id, $0) })
            seq.removeAll { movedIDs.contains($0.id) }
            for m in courseMoves.sorted(by: { ($0.order, $0.offset) < ($1.order, $1.offset) }) {
                guard let card = movedCards[m.id] else { continue }
                seq.insert(card, at: min(max(m.order - 1, 0), seq.count))
            }
            changed += renumbered(seq)
        }
        return changed
    }
}
