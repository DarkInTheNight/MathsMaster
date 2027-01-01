import Foundation

/// Per-card derived Two-Phase Exam Mastery scheduling state, folded from append-only `ReviewEntry` logs (v0.34 §4).
struct CardMasterySchedule: Codable, Hashable, Sendable {
    var clearedThroughPass: Int = 0
    var lastClearedDay: CalendarDate? = nil
    var spotRepeatDueDay: CalendarDate? = nil
    var spotRepeatOriginPass: Int? = nil
    var spotRepeatScheduledDay: CalendarDate? = nil
    var lastActionAt: Date? = nil

    static let empty = CardMasterySchedule()

    /// Effective spot-repeat due study day, with backward-compatible fallback to legacy v0.27 `card.repeatDates`.
    func effectiveSpotDue(for card: Card, lastReview: Date? = nil, calendar: Calendar = .current) -> CalendarDate? {
        if let spotRepeatDueDay { return spotRepeatDueDay }
        guard let dates = card.repeatDates, !dates.isEmpty else { return nil }
        let last = lastReview ?? .distantPast
        let unsatisfied = dates
            .filter { date in
                guard last < date else { return false }
                let day = StudyDay.day(of: date, calendar: calendar)
                if let cleared = lastClearedDay, cleared >= day { return false }
                return true
            }
            .map { StudyDay.day(of: $0, calendar: calendar) }
        return unsatisfied.min()
    }
}

/// Exact 4-state partition of every live `.mainPool` card at `currentPass = P` on `today` (v0.34 §4.1).
enum MainPoolState: String, Hashable, Sendable {
    case dueSpotRepeat
    case futureSpotRepeat
    case clearedInPass
    case unseenInPass
}

/// 1-tap presets for bootstrapping an existing course deck into Phase 2 Active (v0.34 §5.3).
enum BootstrapPreset: String, CaseIterable, Hashable, Sendable {
    /// Active (`!suspended`) cards → `.mainPool`, paused (`suspended`) cards → `.fullCourseOnly`.
    case activeToMainPausedToFullCourse
    /// Starred (`★`) cards → `.mainPool`, all other live cards → `.fullCourseOnly`.
    case starredOnlyToMain
    /// Every live card → `.mainPool`.
    case allToMainPool

    var displayName: String {
        switch self {
        case .activeToMainPausedToFullCourse: return "Active → Main Pool, Paused → Full-course only"
        case .starredOnlyToMain: return "Starred only → Main Pool"
        case .allToMainPool: return "All cards → Main Pool"
        }
    }
}

/// Complete, pure Two-Phase Exam Mastery snapshot for one course at `now` (v0.34 §4).
struct CourseMasterySummary: Hashable, Sendable {
    var courseID: UUID
    var isInitialised: Bool
    var configuredPass: Int
    var currentPass: Int
    var targetPasses: Int
    var targetDate: CalendarDate
    var daysRemaining: Int
    var isCramMode: Bool

    var totalLiveCount: Int
    var uninitialisedCards: [Card]
    var mainPoolCards: [Card]
    var fullCourseOnlyCards: [Card]

    var dueSpotRepeat: [Card]
    var futureSpotRepeat: [Card]
    var clearedInPass: [Card]
    var unseenInPass: [Card]

    var clearedToday: Int
    var newlyScheduledFutureSpotsToday: Int
    var unclearedDueSpotRepeats: [Card]
    var unclearedInCurrentPass: Int
    var remainingTargetClearances: Int
    var dailyPassTarget: Int
    var unseenNeededToday: Int
    var todayQueue: [Card]

    var frontierOrder: Int
    var isPassComplete: Bool
    var shouldAutoRollover: Bool
    var nextPass: Int?

    var isTodayDone: Bool { todayQueue.isEmpty && !mainPoolCards.isEmpty }
    var mainPoolCount: Int { mainPoolCards.count }
    var clearedInPassCount: Int { clearedInPass.count }
    var fullCourseOnlyCount: Int { fullCourseOnlyCards.count }
    var uninitialisedCount: Int { uninitialisedCards.count }
}

/// Aggregated Today study counts derived strictly from active Phase 2 Two-Phase Exam Mastery queues.
/// Guaranteed to match `todayMasteryQueue(scope: .all).count` (never inflated by uninitialised courses or legacy FSRS).
struct TodayMasteryCounts: Hashable, Sendable {
    var total: Int
    var spotRepeatsDue: Int
    var dailyPassQuota: Int
    var activeCourseCount: Int
    var uninitialisedCourseCount: Int
}

/// Pure Two-Phase Exam Mastery pass state machine, spot-repeat scheduler, and Zeno-free pacing engine (v0.34 §4).
enum ExamMastery {

    // MARK: Shadow FSRS Ratings & Log Entry Builders

    /// Shadow FSRS rating attached to interactive mastery reviews (`ms > 0`) so `StatsView`
    /// (streaks, 30-day counts, minutes studied, struggling cards) continues working seamlessly.
    static func shadowRating(for action: MasteryAction, intervalDays: Int? = nil) -> Rating? {
        switch action {
        case .clearPass:
            return .good
        case .spotRepeat:
            let days = max(1, intervalDays ?? 1)
            if days <= 1 { return .again }
            if days <= 7 { return .hard }
            return .good
        case .initialised, .unclearPass, .clearSpotRepeat:
            return nil
        }
    }

    static func clearPassEntry(
        cardID: UUID,
        epoch: Int,
        pass: Int,
        ms: Int,
        session: UUID?,
        reflips: Int = 0,
        source: String = "app",
        at now: Date = Date()
    ) -> ReviewEntry {
        let interactive = ms > 0 && source != "antigravity"
        return ReviewEntry(
            card: cardID,
            t: now,
            rating: interactive ? shadowRating(for: .clearPass) : nil,
            ms: interactive ? ms : 0,
            session: session,
            kind: .mastery,
            source: source,
            reflips: interactive ? reflips : nil,
            mastery: MasteryReviewInfo(action: .clearPass, epoch: max(1, epoch), pass: max(1, pass))
        )
    }

    static func unclearPassEntry(
        cardID: UUID,
        epoch: Int,
        pass: Int,
        source: String = "app",
        at now: Date = Date()
    ) -> ReviewEntry {
        ReviewEntry(
            card: cardID,
            t: now,
            rating: nil,
            ms: 0,
            session: nil,
            kind: .mastery,
            source: source,
            mastery: MasteryReviewInfo(action: .unclearPass, epoch: max(1, epoch), pass: max(1, pass))
        )
    }

    static func spotRepeatEntry(
        cardID: UUID,
        epoch: Int,
        pass: Int?,
        intervalDays: Int?,
        dueDay: CalendarDate,
        ms: Int,
        session: UUID?,
        reflips: Int = 0,
        source: String = "app",
        at now: Date = Date()
    ) -> ReviewEntry {
        let interactive = ms > 0 && source != "antigravity"
        let days = intervalDays ?? max(1, StudyDay.day(of: now).days(to: dueDay))
        return ReviewEntry(
            card: cardID,
            t: now,
            rating: interactive ? shadowRating(for: .spotRepeat, intervalDays: days) : nil,
            ms: interactive ? ms : 0,
            session: session,
            kind: .mastery,
            source: source,
            reflips: interactive ? reflips : nil,
            mastery: MasteryReviewInfo(
                action: .spotRepeat,
                epoch: max(1, epoch),
                pass: pass.map { max(1, $0) },
                dueDay: dueDay,
                intervalDays: days
            )
        )
    }

    static func clearSpotRepeatEntry(
        cardID: UUID,
        epoch: Int,
        source: String = "app",
        at now: Date = Date()
    ) -> ReviewEntry {
        ReviewEntry(
            card: cardID,
            t: now,
            rating: nil,
            ms: 0,
            session: nil,
            kind: .mastery,
            source: source,
            mastery: MasteryReviewInfo(action: .clearSpotRepeat, epoch: max(1, epoch))
        )
    }

    static func initialisedEntry(
        cardID: UUID,
        epoch: Int,
        source: String = "app",
        at now: Date = Date()
    ) -> ReviewEntry {
        ReviewEntry(
            card: cardID,
            t: now,
            rating: nil,
            ms: 0,
            session: nil,
            kind: .mastery,
            source: source,
            mastery: MasteryReviewInfo(action: .initialised, epoch: max(1, epoch))
        )
    }

    // MARK: Log Replay

    /// Applies one non-undo, non-cram `.mastery` log entry to a card's mastery state in O(1).
    static func apply(
        _ entry: ReviewEntry,
        to before: CardMasterySchedule,
        courseEpoch: Int,
        calendar: Calendar = .current
    ) -> CardMasterySchedule {
        guard entry.kind == .mastery, let info = entry.mastery else { return before }
        guard (info.epoch ?? 1) == max(1, courseEpoch) else { return before }

        var state = before
        let day = StudyDay.day(of: entry.t, calendar: calendar)

        switch info.action {
        case .initialised:
            break
        case .clearPass:
            let p = max(1, info.pass ?? 1)
            state.clearedThroughPass = max(state.clearedThroughPass, p)
            state.lastClearedDay = day
            state.spotRepeatDueDay = nil
            state.spotRepeatOriginPass = nil
            state.spotRepeatScheduledDay = nil
        case .unclearPass:
            let p = max(1, info.pass ?? 1)
            let updated = min(state.clearedThroughPass, max(0, p - 1))
            if updated < state.clearedThroughPass {
                state.clearedThroughPass = updated
                if state.lastClearedDay == day || updated == 0 {
                    state.lastClearedDay = nil
                }
            }
        case .spotRepeat:
            let due = info.dueDay ?? day.adding(days: max(1, info.intervalDays ?? 1), calendar: calendar)
            state.spotRepeatDueDay = due
            if let pass = info.pass {
                state.spotRepeatOriginPass = max(1, pass)
            }
            state.spotRepeatScheduledDay = day
        case .clearSpotRepeat:
            state.spotRepeatDueDay = nil
            state.spotRepeatOriginPass = nil
            state.spotRepeatScheduledDay = nil
        }

        state.lastActionAt = entry.t
        return state
    }

    /// Replays all effective `.mastery` entries across the library, respecting undo lines and per-course `epoch`.
    static func replay(
        _ entries: [ReviewEntry],
        courseEpochOfCard: (UUID) -> Int,
        calendar: Calendar = .current
    ) -> [UUID: CardMasterySchedule] {
        var result: [UUID: CardMasterySchedule] = [:]
        for entry in FSRS.effective(entries) where entry.kind == .mastery {
            let epoch = courseEpochOfCard(entry.card)
            let before = result[entry.card] ?? .empty
            let after = apply(entry, to: before, courseEpoch: epoch, calendar: calendar)
            if after != .empty {
                result[entry.card] = after
            } else {
                result.removeValue(forKey: entry.card)
            }
        }
        return result
    }

    // MARK: Target Date Resolution (§4.3)

    /// Default Easter-term readiness target date when unconfigured:
    /// April 15 of the current academic year's Easter term; June 1 fallback if already past April 15.
    static func defaultTargetDate(for today: CalendarDate) -> CalendarDate {
        if today.month >= 9 {
            return CalendarDate(year: today.year + 1, month: 4, day: 15)
        }
        let apr15 = CalendarDate(year: today.year, month: 4, day: 15)
        if today <= apr15 {
            return apr15
        }
        let jun1 = CalendarDate(year: today.year, month: 6, day: 1)
        if today <= jun1 {
            return jun1
        }
        return CalendarDate(year: today.year + 1, month: 4, day: 15)
    }

    static func resolvedTargetDate(
        config: CourseMasteryConfig,
        courseExamDate: CalendarDate?,
        settings: LibrarySettings,
        today: CalendarDate
    ) -> CalendarDate {
        config.targetDate
            ?? courseExamDate
            ?? settings.examTargetDate
            ?? defaultTargetDate(for: today)
    }

    // MARK: 4-State Partition & Frontier-Aware Clearance (§4.1 & §4.2)

    static func classify(
        _ card: Card,
        schedule: CardMasterySchedule,
        fsrsSchedule: CardSchedule = .new,
        currentPass: Int,
        today: CalendarDate,
        calendar: Calendar = .current
    ) -> MainPoolState {
        if let spotDue = schedule.effectiveSpotDue(for: card, lastReview: fsrsSchedule.lastReview, calendar: calendar) {
            return spotDue <= today ? .dueSpotRepeat : .futureSpotRepeat
        }
        if schedule.clearedThroughPass >= max(1, currentPass) {
            return .clearedInPass
        }
        return .unseenInPass
    }

    /// Frontier-aware `targetPass` credited when tapping `"Good until next pass"` (§4.2):
    /// - Normally credits `currentPass` (`P`).
    /// - If the card is a carry-over spot-repeat (`spotRepeatOriginPass == Q < P`) AND its `courseOrder`
    ///   is still far ahead of Pass `P`'s sequential frontier (`> frontierOrder + max(6, 3 * dailyPassTarget)`),
    ///   credits `Q` so the carry-over debt clears without prematurely skipping the card in Pass `P` weeks later.
    static func targetPassForClearance(
        card: Card,
        schedule: CardMasterySchedule,
        currentPass: Int,
        frontierOrder: Int,
        dailyPassTarget: Int
    ) -> Int {
        let p = max(1, currentPass)
        if let originPass = schedule.spotRepeatOriginPass,
           originPass >= 1,
           originPass < p,
           let order = card.courseOrder {
            let buffer = max(6, 3 * max(0, dailyPassTarget))
            if order > frontierOrder + buffer {
                return originPass
            }
        }
        return p
    }

    /// Returns `P + 1` when Pass `P` should auto-rollover (either 100% complete with `P < K`,
    /// or deadlock-free rollover when `unseenInPass == 0 && dueSpotRepeat == 0 && futureSpotRepeat > 0` with `P < K`).
    static func shouldRolloverPass(
        config: CourseMasteryConfig,
        cards: [Card],
        masteryStates: [UUID: CardMasterySchedule],
        fsrsStates: [UUID: CardSchedule] = [:],
        settings: LibrarySettings = LibrarySettings(),
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Int? {
        guard config.isInitialised else { return nil }
        let p = max(1, config.currentPass)
        let k = max(1, config.targetPasses ?? settings.defaultTargetPasses)
        guard p < k else { return nil }

        let today = StudyDay.day(of: now, calendar: calendar)
        let mainPool = cards.filter { !$0.isDeleted && $0.effectivePoolTier(courseIsInitialised: true) == .mainPool }
        guard !mainPool.isEmpty else { return nil }

        var unseenCount = 0
        var dueSpotCount = 0
        for card in mainPool {
            let ms = masteryStates[card.id] ?? .empty
            let fs = fsrsStates[card.id] ?? .new
            switch classify(card, schedule: ms, fsrsSchedule: fs, currentPass: p, today: today, calendar: calendar) {
            case .unseenInPass: unseenCount += 1
            case .dueSpotRepeat: dueSpotCount += 1
            case .futureSpotRepeat, .clearedInPass: break
            }
        }
        guard unseenCount == 0 && dueSpotCount == 0 else { return nil }
        return p + 1
    }

    // MARK: Full Course Evaluation & Zeno-Free Pacing (§4.3)

    /// Evaluates a course's live Two-Phase mastery state, 4-state partition, rollover, and today's queue.
    static func evaluate(
        courseID: UUID,
        cards: [Card],
        masteryStates: [UUID: CardMasterySchedule],
        fsrsStates: [UUID: CardSchedule] = [:],
        config: CourseMasteryConfig,
        courseExamDate: CalendarDate? = nil,
        settings: LibrarySettings = LibrarySettings(),
        buried: Set<UUID> = [],
        autoRollover: Bool = true,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> CourseMasterySummary {
        let today = StudyDay.day(of: now, calendar: calendar)
        let live = CourseOrder.sorted(cards.filter { $0.courseID == courseID && !$0.isDeleted })
        let isInit = config.isInitialised
        let k = max(1, config.targetPasses ?? settings.defaultTargetPasses)
        let configuredPass = max(1, config.currentPass)
        let targetDate = resolvedTargetDate(config: config, courseExamDate: courseExamDate, settings: settings, today: today)
        let daysRemaining = today.days(to: targetDate, calendar: calendar) + 1
        let isCramMode = daysRemaining <= 0

        var uninitialised: [Card] = []
        var mainPool: [Card] = []
        var fullCourseOnly: [Card] = []

        for card in live {
            switch card.effectivePoolTier(courseIsInitialised: isInit) {
            case .uninitialised: uninitialised.append(card)
            case .mainPool: mainPool.append(card)
            case .fullCourseOnly: fullCourseOnly.append(card)
            }
        }

        func partition(at pass: Int) -> (due: [Card], future: [Card], cleared: [Card], unseen: [Card]) {
            var due: [Card] = []
            var future: [Card] = []
            var cleared: [Card] = []
            var unseen: [Card] = []
            for card in mainPool {
                let ms = masteryStates[card.id] ?? .empty
                let fs = fsrsStates[card.id] ?? .new
                switch classify(card, schedule: ms, fsrsSchedule: fs, currentPass: pass, today: today, calendar: calendar) {
                case .dueSpotRepeat: due.append(card)
                case .futureSpotRepeat: future.append(card)
                case .clearedInPass: cleared.append(card)
                case .unseenInPass: unseen.append(card)
                }
            }
            return (due, future, cleared, unseen)
        }

        var effectivePass = configuredPass
        var part = partition(at: effectivePass)
        let rawPassComplete = isInit && !mainPool.isEmpty && part.unseen.isEmpty && part.due.isEmpty && part.future.isEmpty
        var rolledOver = false

        if isInit && !mainPool.isEmpty && part.unseen.isEmpty && part.due.isEmpty && effectivePass < k {
            rolledOver = true
            if autoRollover {
                while effectivePass < k && part.unseen.isEmpty && part.due.isEmpty {
                    effectivePass += 1
                    part = partition(at: effectivePass)
                }
            }
        }

        let m = mainPool.count
        var clearedToday = 0
        var newlyScheduledFutureSpotsToday = 0
        var unclearedInCurrentPass = 0

        for card in mainPool {
            let ms = masteryStates[card.id] ?? .empty
            if ms.clearedThroughPass < effectivePass {
                unclearedInCurrentPass += 1
            } else if ms.lastClearedDay == today {
                clearedToday += 1
            }
        }

        for card in part.future {
            let ms = masteryStates[card.id] ?? .empty
            if ms.spotRepeatScheduledDay == today && ms.clearedThroughPass < effectivePass {
                newlyScheduledFutureSpotsToday += 1
            }
        }

        let unclearedDueSpotRepeats = part.due.filter { (masteryStates[$0.id]?.clearedThroughPass ?? 0) < effectivePass }
        let remainingTargetClearances = unclearedInCurrentPass + max(0, k - effectivePass) * m

        let dailyPassTarget: Int
        if !isInit || m == 0 {
            dailyPassTarget = 0
        } else if daysRemaining >= 1 {
            let numerator = remainingTargetClearances + clearedToday
            dailyPassTarget = numerator > 0 ? (numerator + daysRemaining - 1) / daysRemaining : 0
        } else {
            // Post-target cram mode: min(unclearedInCurrentPass, max(15, ceil(M / 5)))
            let cramCap = max(15, (m + 4) / 5)
            dailyPassTarget = min(unclearedInCurrentPass, cramCap)
        }

        let visibleDue = part.due.filter { !buried.contains($0.id) }
        let visibleUnseen = part.unseen.filter { !buried.contains($0.id) }
        let unseenNeededToday = min(
            visibleUnseen.count,
            max(0, dailyPassTarget - clearedToday - newlyScheduledFutureSpotsToday - unclearedDueSpotRepeats.count)
        )
        let todayQueue = isInit
            ? CourseOrder.sorted(visibleDue + Array(visibleUnseen.prefix(unseenNeededToday)))
            : []

        let frontierOrder = part.unseen.first?.courseOrder ?? ((mainPool.last?.courseOrder ?? 0) + 1)
        let isPassComplete = rawPassComplete || (isInit && !mainPool.isEmpty && part.unseen.isEmpty && part.due.isEmpty && part.future.isEmpty)
        let nextPass: Int? = rolledOver ? (configuredPass + 1) : (isPassComplete ? (effectivePass + 1) : nil)

        return CourseMasterySummary(
            courseID: courseID,
            isInitialised: isInit,
            configuredPass: configuredPass,
            currentPass: effectivePass,
            targetPasses: k,
            targetDate: targetDate,
            daysRemaining: daysRemaining,
            isCramMode: isCramMode,
            totalLiveCount: live.count,
            uninitialisedCards: uninitialised,
            mainPoolCards: mainPool,
            fullCourseOnlyCards: fullCourseOnly,
            dueSpotRepeat: part.due,
            futureSpotRepeat: part.future,
            clearedInPass: part.cleared,
            unseenInPass: part.unseen,
            clearedToday: clearedToday,
            newlyScheduledFutureSpotsToday: newlyScheduledFutureSpotsToday,
            unclearedDueSpotRepeats: unclearedDueSpotRepeats,
            unclearedInCurrentPass: unclearedInCurrentPass,
            remainingTargetClearances: remainingTargetClearances,
            dailyPassTarget: dailyPassTarget,
            unseenNeededToday: unseenNeededToday,
            todayQueue: todayQueue,
            frontierOrder: frontierOrder,
            isPassComplete: isPassComplete,
            shouldAutoRollover: rolledOver,
            nextPass: nextPass
        )
    }

    // MARK: Queue & Bootstrap Helpers

    /// Aggregates Today's exact Two-Phase Exam Mastery study counts across courses.
    /// Only active Phase 2 (`isInitialised`) courses contribute to `total`, `spotRepeatsDue`, and `dailyPassQuota`.
    static func todayCounts(from summaries: [CourseMasterySummary]) -> TodayMasteryCounts {
        var total = 0
        var spotDue = 0
        var passQuota = 0
        var activeCourses = 0
        var uninitCourses = 0
        for s in summaries {
            if s.isInitialised {
                activeCourses += 1
                let qIDs = Set(s.todayQueue.map(\.id))
                let qCount = s.todayQueue.count
                let sCount = s.dueSpotRepeat.filter { qIDs.contains($0.id) }.count
                total += qCount
                spotDue += sCount
                passQuota += max(0, qCount - sCount)
            } else if s.totalLiveCount > 0 {
                uninitCourses += 1
            }
        }
        return TodayMasteryCounts(
            total: total,
            spotRepeatsDue: spotDue,
            dailyPassQuota: passQuota,
            activeCourseCount: activeCourses,
            uninitialisedCourseCount: uninitCourses
        )
    }

    /// Counts Main Pool spot-repeat cards scheduled on a specific future/past `day` across initialised courses.
    static func scheduledSpotRepeatCount(
        on day: CalendarDate,
        cards: [Card],
        masteryStates: [UUID: CardMasterySchedule],
        fsrsStates: [UUID: CardSchedule] = [:],
        masteryConfigs: [UUID: CourseMasteryConfig],
        calendar: Calendar = .current
    ) -> Int {
        var count = 0
        for card in cards where !card.isDeleted {
            guard masteryConfigs[card.courseID]?.isInitialised == true else { continue }
            guard card.effectivePoolTier(courseIsInitialised: true) == .mainPool else { continue }
            let ms = masteryStates[card.id] ?? .empty
            let fs = fsrsStates[card.id] ?? .new
            if let spotDue = ms.effectiveSpotDue(for: card, lastReview: fs.lastReview, calendar: calendar),
               spotDue == day {
                count += 1
            }
        }
        return count
    }

    /// Moves the card at `index` to the end of the session queue without recording any completion or burying it.
    /// Returns `(updatedQueue, movedToEnd)`. When `index` is already the last card, `movedToEnd` is `false` so
    /// the session can finish cleanly while leaving the card untouched in the pass.
    static func skipCardForNow(queue: [Card], at index: Int) -> (queue: [Card], movedToEnd: Bool) {
        guard index >= 0 && index < queue.count else { return (queue, false) }
        guard index < queue.count - 1 else { return (queue, false) }
        var updated = queue
        let card = updated.remove(at: index)
        updated.append(card)
        return (updated, true)
    }

    /// Returns the next `count` unseen cards in the current pass in `#1 → #N` course order (for "Continue (+10 in order)").
    static func continuePassQueue(
        from summary: CourseMasterySummary,
        buried: Set<UUID> = [],
        count: Int = 10
    ) -> [Card] {
        guard count > 0 else { return [] }
        return Array(summary.unseenInPass.filter { !buried.contains($0.id) }.prefix(count))
    }

    /// Returns Phase 1 / incremental uninitialised cards in `CourseOrder.sorted`,
    /// starting at `config.initResumeCardID` if present (with any earlier uninitialised cards appended after).
    static func initialisationQueue(
        cards: [Card],
        courseID: UUID,
        config: CourseMasteryConfig
    ) -> [Card] {
        let sorted = CourseOrder.sorted(cards.filter {
            $0.courseID == courseID
                && !$0.isDeleted
                && $0.effectivePoolTier(courseIsInitialised: config.isInitialised) == .uninitialised
        })
        guard let resumeID = config.initResumeCardID,
              let idx = sorted.firstIndex(where: { $0.id == resumeID }),
              idx > 0 else {
            return sorted
        }
        return Array(sorted[idx...]) + Array(sorted[..<idx])
    }

    /// Applies a 1-tap bootstrap preset to a course's live cards and returns the updated cards + Phase 2 config.
    static func bootstrapCards(
        _ cards: [Card],
        courseID: UUID,
        preset: BootstrapPreset = .activeToMainPausedToFullCourse,
        targetPasses: Int? = nil,
        targetDate: CalendarDate? = nil,
        startPass: Int = 1,
        existingConfig: CourseMasteryConfig? = nil,
        now: Date = Date()
    ) -> (updatedCards: [Card], config: CourseMasteryConfig) {
        var updated: [Card] = []
        for var card in cards where card.courseID == courseID && !card.isDeleted {
            let tier: CardPoolTier
            switch preset {
            case .activeToMainPausedToFullCourse:
                tier = card.isFullCourseOnly ? .fullCourseOnly : .mainPool
            case .starredOnlyToMain:
                tier = card.starred ? .mainPool : .fullCourseOnly
            case .allToMainPool:
                tier = .mainPool
            }
            card.setPoolTier(tier, now: now)
            updated.append(card)
        }
        var config = existingConfig ?? CourseMasteryConfig()
        config.initialisedAt = config.initialisedAt ?? now
        if let targetPasses { config.targetPasses = max(1, targetPasses) }
        if let targetDate { config.targetDate = targetDate }
        config.currentPass = max(1, startPass)
        config.initResumeCardID = nil
        config.updatedAt = now
        return (updated, config)
    }
}
