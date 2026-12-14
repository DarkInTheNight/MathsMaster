import Foundation

// v0.25: card ↔ lecture notes. Incremental merge of newly generated lecture cards, and applying `link-notes` results.
// Neither ever touches a card's front/back/revisions or its review history (reviews live in Reviews/**.jsonl by card id).

enum LectureCards {
    // MARK: Incremental merge

    /// Appends `incoming` cards to `existing`: every existing card is kept exactly as it is (same text, lecture, order, flags);
    /// incoming cards whose id is already in the deck, or whose front matches an existing card, are skipped; the rest are
    /// numbered after the deck's last `courseOrder`, in lecture then page order, then batch order.
    static func appendIncremental(existing: [Card], incoming: [Card]) -> (cards: [Card], added: [Card]) {
        var seenIDs = Set(existing.map(\.id))
        var seenFronts = Set(existing.filter { !$0.isDeleted }.map { InboxLogic.fingerprint(front: $0.front) })
        var fresh: [Card] = []
        for card in incoming {
            let key = InboxLogic.fingerprint(front: card.front)
            guard !seenIDs.contains(card.id), !seenFronts.contains(key) else { continue }
            seenIDs.insert(card.id)
            seenFronts.insert(key)
            fresh.append(card)
        }
        let ordered = fresh.enumerated().sorted { a, b in
            let la = a.element.lecture ?? Int.max, lb = b.element.lecture ?? Int.max
            if la != lb { return la < lb }
            let pa = a.element.sourcePage ?? Int.max, pb = b.element.sourcePage ?? Int.max
            if pa != pb { return pa < pb }
            return a.offset < b.offset
        }.map(\.element)
        var numbered = ordered
        CourseOrder.assign(&numbered, after: existing)
        return (existing + numbered, numbered)
    }

    /// Compact fronts of the course's live cards, newest last, for `existing_card_fronts` (so Antigravity avoids duplicates).
    static func existingFronts(_ cards: [Card], limit: Int = 400, maxLength: Int = 160) -> [String] {
        let fronts = cards.filter { !$0.isDeleted }.map { String($0.front.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxLength)) }
            .filter { !$0.isEmpty }
        return Array(fronts.suffix(limit))
    }

    // MARK: Applying link-notes

    struct LinkSummary: Hashable, Sendable {
        var matched: Int
        var total: Int
        var lectures: [Int]
        /// "Matched 84 of 92 cards across Lectures 1–12"
        var text: String {
            guard matched > 0 else { return "No cards could be matched to your notes." }
            return "Matched \(matched) of \(total) card\(total == 1 ? "" : "s") across \(LectureLogic.rangeLabel(lectures))"
        }
    }

    /// A link is usable when it points at a page and has some confidence.
    static func usable(_ link: VPSLinkNotesLink, minConfidence: Double = 0.2) -> Bool {
        link.isMatch && (link.confidence ?? 0) >= minConfidence
    }

    static func summary(links: [VPSLinkNotesLink], cardIDs: [UUID], minConfidence: Double = 0.2) -> LinkSummary {
        let wanted = Set(cardIDs.map { $0.uuidString.uppercased() })
        let good = links.filter { wanted.contains($0.cardID.uppercased()) && usable($0, minConfidence: minConfidence) }
        return LinkSummary(matched: Set(good.map { $0.cardID.uppercased() }).count, total: cardIDs.count,
                           lectures: good.compactMap(\.lectureNumber))
    }

    /// Attaches `lecture`, `sourcePage`, `section` (and the note anchor from `anchorForPage`) to each matched live card.
    /// With `updateOrder`, matched cards get new `courseOrder` numbers 1…n in lecture/page order (the server's
    /// `suggested_order` breaks ties); unmatched cards follow, keeping their relative order.
    /// Front, back, revisions, flags and ids are never changed. Returns the number of cards linked.
    @discardableResult
    static func applyLinks(_ links: [VPSLinkNotesLink], to cards: inout [Card], updateOrder: Bool, minConfidence: Double = 0.2,
                           now: Date = Date(), anchorForPage: (Int) -> Anchor? = { _ in nil }) -> Int {
        var byID: [String: VPSLinkNotesLink] = [:]
        for link in links where usable(link, minConfidence: minConfidence) { byID[link.cardID.uppercased()] = link }
        var linked = 0
        for i in cards.indices where !cards[i].isDeleted {
            guard let link = byID[cards[i].id.uuidString.uppercased()], let page = link.sourcePage else { continue }
            if let n = link.lectureNumber { cards[i].lecture = n }
            cards[i].sourcePage = page
            if let section = link.section?.trimmingCharacters(in: .whitespacesAndNewlines), !section.isEmpty { cards[i].section = section }
            if let anchor = anchorForPage(page) { cards[i].source = anchor }
            cards[i].updatedAt = now
            linked += 1
        }
        if updateOrder { reorder(&cards, links: byID, now: now) }
        return linked
    }

    /// Renumbers each course's matched cards chronologically (lecture, page, suggested order, previous order); unmatched cards
    /// follow, keeping their previous relative order.
    private static func reorder(_ cards: inout [Card], links: [String: VPSLinkNotesLink], now: Date) {
        var courses: [UUID] = []
        for c in cards where !courses.contains(c.courseID) { courses.append(c.courseID) }
        for course in courses {
            let idx = cards.indices.filter { cards[$0].courseID == course && !cards[$0].isDeleted }
            func key(_ i: Int) -> (Int, Int, Int, Int)? {
                guard let link = links[cards[i].id.uuidString.uppercased()], let page = link.sourcePage else { return nil }
                return (link.lectureNumber ?? cards[i].lecture ?? Int.max, page, link.suggestedOrder ?? Int.max, cards[i].courseOrder ?? Int.max)
            }
            let matched = idx.filter { key($0) != nil }.sorted { a, b in
                let ka = key(a)!, kb = key(b)!
                if ka.0 != kb.0 { return ka.0 < kb.0 }
                if ka.1 != kb.1 { return ka.1 < kb.1 }
                if ka.2 != kb.2 { return ka.2 < kb.2 }
                return ka.3 < kb.3
            }
            let rest = idx.filter { key($0) == nil }.sorted { (cards[$0].courseOrder ?? Int.max) < (cards[$1].courseOrder ?? Int.max) }
            for (n, i) in (matched + rest).enumerated() where cards[i].courseOrder != n + 1 {
                cards[i].courseOrder = n + 1
                cards[i].updatedAt = now
            }
        }
    }

    // MARK: Lecture ↔ cards

    /// Live cards per lecture number.
    static func cardsPerLecture(_ cards: [Card]) -> [Int: Int] { LectureLogic.cardCounts(cards) }

    /// Live cards of a lecture, in course order then page order.
    static func cards(forLecture number: Int, in cards: [Card]) -> [Card] {
        cards.filter { !$0.isDeleted && $0.lecture == number }
            .sorted { ($0.courseOrder ?? Int.max, $0.sourcePage ?? Int.max) < ($1.courseOrder ?? Int.max, $1.sourcePage ?? Int.max) }
    }

    /// The page a card's note link should open (1-indexed), if it has one.
    static func notePage(of card: Card) -> Int? { card.sourcePage }

    /// Request pages for `link-notes`, labelled with their lecture. Text is capped per page.
    static func linkPages(pageTexts: [String], sections: [LectureSection], maxCharacters: Int = 6000) -> [VPSLinkNotesPage] {
        pageTexts.enumerated().map { i, text in
            let lecture = LectureLogic.lecture(forPage: i + 1, in: sections)
            return VPSLinkNotesPage(page: i + 1, lectureNumber: lecture?.number, lectureTitle: lecture?.title,
                                    text: String(text.prefix(maxCharacters)))
        }
    }
}
