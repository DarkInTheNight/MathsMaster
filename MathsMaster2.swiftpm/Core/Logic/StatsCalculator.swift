import Foundation

/// Pure statistics over the review log (unit-tested in Core, safe to run off `@MainActor`).
enum Stats {
    struct DayCount: Identifiable, Hashable, Sendable {
        let id: Date
        let count: Int
    }

    struct MaturityBucket: Hashable, Sendable {
        let label: String
        let count: Int
    }

    struct Snapshot: Hashable, Sendable {
        var streak: Int = 0
        var total30Days: Int = 0
        var minutes30Days: Double = 0
        var cardCount: Int = 0
        var retention30Days: Double?
        var perDay: [DayCount] = []
        var forecast: [DayCount] = []
        var maturity: [MaturityBucket] = []

        var retentionText: String {
            guard let r = retention30Days else { return "–" }
            return "\(Int((r * 100).rounded()))%"
        }
    }

    /// Consecutive study days with at least one review, ending today (or yesterday).
    static func streak(reviews: [ReviewEntry], now: Date = Date(), calendar: Calendar = .current) -> Int {
        let days = Set(reviews.map { StudyDay.day(of: $0.t, calendar: calendar) })
        return streak(studyDays: days, now: now, calendar: calendar)
    }

    /// O(streak) variant when the caller already maintains a cached set of reviewed study days.
    static func streak(studyDays: Set<CalendarDate>, now: Date = Date(), calendar: Calendar = .current) -> Int {
        var day = StudyDay.day(of: now, calendar: calendar)
        if !studyDays.contains(day) { day = day.adding(days: -1, calendar: calendar) }
        var n = 0
        while studyDays.contains(day) { n += 1; day = day.adding(days: -1, calendar: calendar) }
        return n
    }

    /// Fraction of review-phase answers that weren't Again.
    static func retention(reviews: [ReviewEntry], since: Date, matureOnly: Bool = false, phaseBefore: (ReviewEntry) -> CardPhase?) -> Double? {
        let r = reviews.filter { $0.t >= since && phaseBefore($0) == .review }
        guard !r.isEmpty else { return nil }
        return Double(r.filter { $0.rating != .again }.count) / Double(r.count)
    }

    /// Computes all `StatsView` metrics in one pass off `@MainActor`, honouring deck-specific FSRS parameters.
    static func computeSnapshot(
        cards: [Card],
        states: [UUID: CardSchedule],
        entries: [ReviewEntry],
        effectiveReviews: [ReviewEntry],
        baseParameters: FSRSParameters,
        deckParameters: [UUID: FSRSParameters],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Snapshot {
        let today = StudyDay.day(of: now, calendar: calendar)
        let since30 = StudyDay.start(of: today.adding(days: -29, calendar: calendar), calendar: calendar)

        let past = (0..<30).reversed().map {
            StudyDay.start(of: today.adding(days: -$0, calendar: calendar), calendar: calendar)
        }
        var dayBuckets: [Date: Int] = [:]
        var ms30 = 0
        for review in effectiveReviews where review.t >= since30 {
            let bucket = StudyDay.start(of: review.t, calendar: calendar)
            dayBuckets[bucket, default: 0] += 1
            ms30 += max(review.ms, 0)
        }
        let perDay = past.map { DayCount(id: $0, count: dayBuckets[$0] ?? 0) }
        let total30 = perDay.reduce(0) { $0 + $1.count }

        let liveCards = cards.filter { !$0.isDeleted }
        let forecast = (0..<30).map { n -> DayCount in
            let d = StudyDay.start(of: today.adding(days: n, calendar: calendar), calendar: calendar)
            let next = StudyDay.start(of: today.adding(days: n + 1, calendar: calendar), calendar: calendar)
            let count = liveCards.filter { card in
                guard !card.suspended, let s = states[card.id], s.phase == .review, let due = s.due else { return false }
                return n == 0 ? due < next : (due >= d && due < next)
            }.count
            return DayCount(id: d, count: count)
        }

        var newCount = 0, learningCount = 0, youngCount = 0, matureCount = 0
        for card in liveCards {
            let s = states[card.id] ?? .new
            if s.isNew { newCount += 1 }
            else if s.isLearning { learningCount += 1 }
            else if s.isMature { matureCount += 1 }
            else { youngCount += 1 }
        }
        let maturity = [
            MaturityBucket(label: "New", count: newCount),
            MaturityBucket(label: "Learning", count: learningCount),
            MaturityBucket(label: "Young", count: youngCount),
            MaturityBucket(label: "Mature", count: matureCount),
        ]

        // Replay with deck-specific FSRS parameters so phase-before matches actual deck scheduling.
        let courseOf = Dictionary(cards.map { ($0.id, $0.courseID) }, uniquingKeysWith: { a, _ in a })
        var before: [UUID: CardPhase] = [:]
        _ = FSRS(baseParameters).replay(entries, parameters: { cardID in
            guard let courseID = courseOf[cardID] else { return nil }
            return deckParameters[courseID]
        }) { entry, prior, _ in
            before[entry.id] = prior.phase
        }
        let retention30 = retention(reviews: effectiveReviews, since: since30, phaseBefore: { before[$0.id] })

        return Snapshot(
            streak: streak(reviews: effectiveReviews, now: now, calendar: calendar),
            total30Days: total30,
            minutes30Days: Double(ms30) / 60_000,
            cardCount: liveCards.count,
            retention30Days: retention30,
            perDay: perDay,
            forecast: forecast,
            maturity: maturity
        )
    }
}
