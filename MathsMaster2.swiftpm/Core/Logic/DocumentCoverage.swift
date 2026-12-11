import Foundation

/// FSRS health bucket for a lecture-note PDF page in the Card-Coverage Gutter (#3).
enum PageCardHealth: String, CaseIterable, Hashable, Sendable {
    /// Every linked card on this page is in solid review shape (not due/lapsed, high retrievability).
    case solid
    /// Cards exist on this page, with at least one new, learning, due soon, or fading (< 85% retrievability).
    case fading
    /// At least one linked card on this page has lapsed / is relearning / is overdue with low retrievability.
    case lapsed
    /// No flashcards are linked to this page yet.
    case uncarded

    var displayName: String {
        switch self {
        case .solid: return "Solid"
        case .fading: return "Fading"
        case .lapsed: return "Lapsed"
        case .uncarded: return "Uncarded"
        }
    }
}

/// One page's flashcard coverage & FSRS health on a lecture-notes PDF.
struct PageCardCoverage: Identifiable, Hashable, Sendable {
    var pageID: UUID
    /// 0-based page index in the document manifest.
    var pageIndex: Int
    var cards: [Card]
    var health: PageCardHealth

    var id: UUID { pageID }
    var pageNumber: Int { pageIndex + 1 }
    var cardCount: Int { cards.count }
}

/// Rollup counts for the Lecture Card-Coverage Gutter pill and header.
struct DocumentCoverageSummary: Hashable, Sendable {
    var totalCards: Int
    var cardedPageCount: Int
    var totalPageCount: Int
    var solidPages: Int
    var fadingPages: Int
    var lapsedPages: Int
    var uncardedPages: Int
    var overallHealth: PageCardHealth
}

/// Pure computation of per-page flashcard coverage and FSRS health for a PDF document (#3).
enum DocumentCoverage {
    /// Classifies a single card's FSRS health at `now`.
    static func cardHealth(_ schedule: CardSchedule, fsrs: FSRS, now: Date = Date()) -> PageCardHealth {
        switch schedule.phase {
        case .relearning:
            return .lapsed
        case .new, .learning:
            return schedule.lapses > 0 ? .lapsed : .fading
        case .review:
            if schedule.lapses > 0, let due = schedule.due, due <= now {
                return .lapsed
            }
            let r = fsrs.retrievability(of: schedule, at: now)
            if r < 0.70 {
                return .lapsed
            }
            if r < 0.88 || (schedule.due.map { $0 <= now } ?? false) {
                return .fading
            }
            return .solid
        }
    }

    /// Combines multiple card healths on the same page: worst health wins (`lapsed > fading > solid`).
    static func aggregateHealth(_ healths: [PageCardHealth]) -> PageCardHealth {
        guard !healths.isEmpty else { return .uncarded }
        if healths.contains(.lapsed) { return .lapsed }
        if healths.contains(.fading) { return .fading }
        if healths.contains(.solid) { return .solid }
        return .uncarded
    }

    /// Computes page-by-page coverage for `documentID`.
    static func compute(
        pages: [Page],
        documentID: UUID,
        cards: [Card],
        states: [UUID: CardSchedule],
        fsrs: FSRS,
        now: Date = Date()
    ) -> [PageCardCoverage] {
        let linked = cards.filter { !$0.isDeleted && $0.source?.documentID == documentID }
        let byPageID = Dictionary(grouping: linked, by: { $0.source!.pageID })

        return pages.enumerated().map { index, page in
            let pageCards = (byPageID[page.id] ?? []).sorted { $0.createdAt < $1.createdAt }
            let healths = pageCards.map { cardHealth(states[$0.id] ?? .new, fsrs: fsrs, now: now) }
            return PageCardCoverage(
                pageID: page.id,
                pageIndex: index,
                cards: pageCards,
                health: aggregateHealth(healths)
            )
        }
    }

    static func summarize(_ entries: [PageCardCoverage]) -> DocumentCoverageSummary {
        let totalCards = entries.reduce(0) { $0 + $1.cardCount }
        let solid = entries.filter { $0.health == .solid }.count
        let fading = entries.filter { $0.health == .fading }.count
        let lapsed = entries.filter { $0.health == .lapsed }.count
        let uncarded = entries.filter { $0.health == .uncarded }.count
        let overall: PageCardHealth
        if lapsed > 0 { overall = .lapsed }
        else if fading > 0 { overall = .fading }
        else if solid > 0 { overall = .solid }
        else { overall = .uncarded }

        return DocumentCoverageSummary(
            totalCards: totalCards,
            cardedPageCount: entries.count - uncarded,
            totalPageCount: entries.count,
            solidPages: solid,
            fadingPages: fading,
            lapsedPages: lapsed,
            uncardedPages: uncarded,
            overallHealth: overall
        )
    }
}
