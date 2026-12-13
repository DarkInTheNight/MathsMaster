import Foundation

/// Pure-Foundation snapshot of an example sheet's progress, passed into `StudyPlanner`.
struct PlannerSheetSnapshot: Hashable, Identifiable, Sendable {
    var id: UUID
    var courseID: UUID
    var title: String
    var totalQuestions: Int
    var doneQuestions: Int
    var stuckQuestions: Int
    var supervisionDate: CalendarDate?
    var handInDate: CalendarDate?

    var remainingQuestions: Int { max(0, totalQuestions - doneQuestions) }
}

/// An upcoming supervision paired with example sheet progress and a daily question target.
struct SupervisionPlanItem: Identifiable, Hashable, Sendable {
    var id: UUID { event.id }
    var event: ScheduleEvent
    var course: Course?
    var daysUntil: Int
    var linkedSheet: PlannerSheetSnapshot?
    var remainingQuestions: Int
    var stuckQuestions: Int
    var questionsPerDay: Int
    var targetSummary: String

    var displaySubject: String { course?.name ?? event.title }
}

/// An upcoming exam paired with its course's flashcard due counts, mastery, and review priority.
struct ExamCountdownItem: Identifiable, Hashable, Sendable {
    var id: UUID { event.id }
    var event: ScheduleEvent
    var course: Course?
    var daysUntil: Int
    var totalCards: Int
    var dueCards: Int
    var newCards: Int
    var matureCards: Int
    var averageRetrievability: Double?
    /// Fraction of studyable cards that are mature (0...1).
    var masteryFraction: Double
    /// Higher means more urgent to focus on today.
    var priorityScore: Double
    var focusSuggestion: String

    var displaySubject: String { course?.name ?? event.title }
}

/// Aggregated study recommendations derived from the user's schedule, example sheets, and flashcard decks.
struct StudyPlan: Hashable, Sendable {
    /// Supervisions within the next 14 days, soonest first.
    var upcomingSupervisions: [SupervisionPlanItem]
    /// Upcoming exams (today or later), soonest first.
    var examCountdowns: [ExamCountdownItem]
    /// Upcoming exams within 90 days ordered by review/practice urgency (highest priority first).
    var prioritizedExamFocus: [ExamCountdownItem]
    /// All scheduled events occurring today, in chronological order.
    var todaysEvents: [ScheduleEvent]
    /// Next event that has not yet finished.
    var nextUpcomingEvent: ScheduleEvent?
    /// Linked supervision hand-in deadlines (soonest first), including overdue ones for supervisions still to come.
    var upcomingHandIns: [HandInPlanItem] = []

    /// Hand-ins due within 7 days (or overdue): shown first on Today, since that is what the work is planned towards.
    var soonHandIns: [HandInPlanItem] {
        upcomingHandIns.filter { $0.daysUntil <= 7 }
    }

    /// Supervisions within 7 days (shown in the Today highlight card).
    var soonSupervisions: [SupervisionPlanItem] {
        upcomingSupervisions.filter { $0.daysUntil <= 7 }
    }

    /// Exams within 60 days (shown in the Today highlight card).
    var soonExams: [ExamCountdownItem] {
        prioritizedExamFocus.filter { $0.daysUntil <= 60 }
    }

    /// True whenever the Today highlight card should appear.
    var hasTodayHighlight: Bool {
        !soonSupervisions.isEmpty || !soonExams.isEmpty || !soonHandIns.isEmpty
    }
}

/// Pure planning logic combining calendar events, example sheet progress, and FSRS card states.
enum StudyPlanner {
    static let supervisionHorizonDays = 14
    static let examFocusHorizonDays = 90

    static func build(
        events: [ScheduleEvent],
        courses: [Course],
        sheets: [PlannerSheetSnapshot],
        cards: [Card],
        cardStates: [UUID: CardSchedule],
        fsrs: FSRS = FSRS(),
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> StudyPlan {
        let sorted = ScheduleMerge.sortEvents(events)
        let courseByID = Dictionary(courses.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let today = CalendarDate(now, calendar: calendar)
        let queue = ReviewQueue(fsrs: fsrs, now: now, calendar: calendar)

        // 1. Upcoming supervisions (next 14 days)
        let supervisions: [SupervisionPlanItem] = sorted
            .filter { $0.kind == .supervision }
            .compactMap { event in
                let eventDay = event.startDay(in: calendar)
                let days = today.days(to: eventDay, calendar: calendar)
                guard days >= 0 && days <= supervisionHorizonDays else { return nil }
                // Skip supervisions that have already ended earlier today.
                if days == 0 && event.end < now { return nil }
                let course = event.courseID.flatMap { courseByID[$0] }
                let matchedSheet = matchSheet(for: event, sheets: sheets, eventDay: eventDay)
                let remaining = matchedSheet?.remainingQuestions ?? 0
                let stuck = matchedSheet?.stuckQuestions ?? 0
                let perDay: Int
                if remaining > 0 {
                    let workDays = max(1, days)
                    perDay = Int((Double(remaining) / Double(workDays)).rounded(.up))
                } else {
                    perDay = 0
                }
                let summary = supervisionTargetSummary(
                    subject: course?.name ?? event.title,
                    event: event,
                    daysUntil: days,
                    sheet: matchedSheet,
                    remaining: remaining,
                    stuck: stuck,
                    perDay: perDay,
                    calendar: calendar
                )
                return SupervisionPlanItem(
                    event: event,
                    course: course,
                    daysUntil: days,
                    linkedSheet: matchedSheet,
                    remainingQuestions: remaining,
                    stuckQuestions: stuck,
                    questionsPerDay: perDay,
                    targetSummary: summary
                )
            }

        // 2. Upcoming exams (today or later)
        var studyableCardsByCourse: [UUID: [Card]] = [:]
        for card in cards where ReviewQueue.isStudyable(card) {
            studyableCardsByCourse[card.courseID, default: []].append(card)
        }

        let exams: [ExamCountdownItem] = sorted
            .filter { $0.kind == .exam }
            .compactMap { event in
                let eventDay = event.startDay(in: calendar)
                let days = today.days(to: eventDay, calendar: calendar)
                guard days >= 0 else { return nil }
                if days == 0 && event.end < now { return nil }
                let course = event.courseID.flatMap { courseByID[$0] }
                let courseCards = event.courseID.flatMap { studyableCardsByCourse[$0] } ?? []

                var dueCount = 0
                var newCount = 0
                var matureCount = 0
                var retrievabilitySum = 0.0
                var reviewedCount = 0

                for card in courseCards {
                    let s = cardStates[card.id] ?? .new
                    if queue.isDueLearning(s) || queue.isDueReview(s) {
                        dueCount += 1
                    }
                    if s.isNew {
                        newCount += 1
                    } else {
                        if s.isMature { matureCount += 1 }
                        retrievabilitySum += fsrs.exactRetrievability(of: s, at: now)
                        reviewedCount += 1
                    }
                }

                let total = courseCards.count
                let mastery = total > 0 ? Double(matureCount) / Double(total) : 0.0
                let avgR: Double? = reviewedCount > 0 ? retrievabilitySum / Double(reviewedCount) : nil
                let priority = examPriorityScore(
                    daysUntil: days,
                    totalCards: total,
                    dueCards: dueCount,
                    masteryFraction: mastery,
                    averageRetrievability: avgR
                )
                let suggestion = examFocusSuggestion(
                    daysUntil: days,
                    totalCards: total,
                    dueCards: dueCount,
                    newCards: newCount,
                    masteryFraction: mastery
                )

                return ExamCountdownItem(
                    event: event,
                    course: course,
                    daysUntil: days,
                    totalCards: total,
                    dueCards: dueCount,
                    newCards: newCount,
                    matureCards: matureCount,
                    averageRetrievability: avgR,
                    masteryFraction: mastery,
                    priorityScore: priority,
                    focusSuggestion: suggestion
                )
            }

        let prioritized = exams
            .filter { $0.daysUntil <= examFocusHorizonDays }
            .sorted { a, b in
                if abs(a.priorityScore - b.priorityScore) > 0.0001 {
                    return a.priorityScore > b.priorityScore
                }
                return a.daysUntil < b.daysUntil
            }

        let todaysEvents = sorted.filter { $0.occursOn(today, calendar: calendar) }
        let nextEvent = sorted.first { $0.end > now }

        var remainingByEvent: [UUID: Int] = [:]
        for item in supervisions {
            remainingByEvent[item.event.id] = item.remainingQuestions
        }
        let handIns: [HandInPlanItem] = HandInPlanning.items(
            events: sorted,
            courses: courses,
            remainingQuestionsByEvent: remainingByEvent,
            now: now,
            calendar: calendar
        )

        return StudyPlan(
            upcomingSupervisions: supervisions,
            examCountdowns: exams,
            prioritizedExamFocus: prioritized,
            todaysEvents: todaysEvents,
            nextUpcomingEvent: nextEvent,
            upcomingHandIns: handIns
        )
    }

    // MARK: Sheet Matching & Copy

    private static func matchSheet(
        for event: ScheduleEvent,
        sheets: [PlannerSheetSnapshot],
        eventDay: CalendarDate
    ) -> PlannerSheetSnapshot? {
        let courseSheets = event.courseID.map { id in sheets.filter { $0.courseID == id } } ?? sheets

        // 1. Explicit linkedSheetName match (case-insensitive exact, then substring).
        if let linked = event.linkedSheetName?.trimmingCharacters(in: .whitespacesAndNewlines), !linked.isEmpty {
            let needle = linked.lowercased()
            if let exact = courseSheets.first(where: { $0.title.lowercased() == needle }) {
                return exact
            }
            if let partial = courseSheets.first(where: {
                $0.title.lowercased().contains(needle) || needle.contains($0.title.lowercased())
            }) {
                return partial
            }
        }

        // Only fall back to course-level matching when the event is linked to a specific course.
        guard event.courseID != nil, !courseSheets.isEmpty else { return nil }

        // 2. Sheet whose supervisionDate matches this supervision's day.
        if let dated = courseSheets.first(where: { $0.supervisionDate == eventDay }) {
            return dated
        }

        // 3. Unfinished sheet with the earliest upcoming supervision/hand-in date, or first unfinished sheet.
        let unfinished = courseSheets.filter { $0.remainingQuestions > 0 || $0.stuckQuestions > 0 }
        if let bestUnfinished = unfinished.sorted(by: { sheetSortKey($0) < sheetSortKey($1) }).first {
            return bestUnfinished
        }

        // 4. Most recent sheet for the course if all are completed.
        return courseSheets.last
    }

    private static func sheetSortKey(_ sheet: PlannerSheetSnapshot) -> (Int, String, String) {
        let date = sheet.supervisionDate ?? sheet.handInDate
        let hasDate = date == nil ? 1 : 0
        return (hasDate, date?.description ?? "9999-99-99", sheet.title.lowercased())
    }

    private static func supervisionTargetSummary(
        subject: String,
        event: ScheduleEvent,
        daysUntil: Int,
        sheet: PlannerSheetSnapshot?,
        remaining: Int,
        stuck: Int,
        perDay: Int,
        calendar: Calendar
    ) -> String {
        let sheetPrefix = sheet.map { "\($0.title): " } ?? (event.linkedSheetName.map { "\($0): " } ?? "")

        if remaining > 0 {
            let qWord = remaining == 1 ? "question" : "questions"
            if daysUntil == 0 {
                return "\(sheetPrefix)Finish \(remaining) remaining \(qWord) today before \(subject) supo"
            }
            if daysUntil == 1 {
                return "\(sheetPrefix)Finish \(remaining) \(qWord) before tomorrow's \(subject) supo"
            }
            let dayName = weekdayName(for: event.start, calendar: calendar)
            let rateWord = perDay == 1 ? "question" : "questions"
            return "Finish \(perDay) \(rateWord)/day before \(dayName)'s \(subject) supo"
        }

        if sheet != nil && stuck > 0 {
            let qWord = stuck == 1 ? "question" : "questions"
            return "\(sheetPrefix)Review \(stuck) stuck \(qWord) before \(subject) supo"
        }

        if let sheet, sheet.totalQuestions > 0 {
            return "\(sheetPrefix)All questions done — review proofs before \(subject) supo"
        }

        if let sheet {
            return "\(sheet.title): Prepare work before \(subject) supo"
        }

        if daysUntil == 0 {
            return "Today's \(subject) supervision"
        }
        if daysUntil == 1 {
            return "Prepare for tomorrow's \(subject) supervision"
        }
        let dayName = weekdayName(for: event.start, calendar: calendar)
        return "Prepare for \(dayName)'s \(subject) supervision"
    }

    private static func weekdayName(for date: Date, calendar: Calendar) -> String {
        let weekday = calendar.component(.weekday, from: date)
        let names = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        guard weekday >= 1 && weekday <= 7 else { return "upcoming" }
        return names[weekday - 1]
    }

    // MARK: Exam Priority & Copy

    private static func examPriorityScore(
        daysUntil: Int,
        totalCards: Int,
        dueCards: Int,
        masteryFraction: Double,
        averageRetrievability: Double?
    ) -> Double {
        // Proximity factor: sharper as exam approaches (1.0 on exam day/tomorrow, ~0.2 at 30 days, ~0.1 at 60 days).
        let proximity = 10.0 / Double(max(daysUntil, 1) + 4)
        let unmastered = 1.0 - masteryFraction
        let retentionGap = averageRetrievability.map { max(0.0, 1.0 - $0) } ?? (totalCards > 0 ? 0.5 : 0.35)
        let dueBoost = min(Double(dueCards), 50.0) / 50.0
        return proximity * (1.0 + unmastered * 1.4 + retentionGap * 0.8 + dueBoost * 1.2)
    }

    private static func examFocusSuggestion(
        daysUntil: Int,
        totalCards: Int,
        dueCards: Int,
        newCards: Int,
        masteryFraction: Double
    ) -> String {
        let pct = Int((masteryFraction * 100).rounded())
        if totalCards == 0 {
            if daysUntil <= 14 {
                return "No flashcards yet — focus on past papers & key proofs"
            }
            return "No flashcards yet — generate cards or practise past papers"
        }
        if dueCards > 0 {
            let cardWord = dueCards == 1 ? "card" : "cards"
            return "\(dueCards) \(cardWord) due · \(pct)% mastered — review today"
        }
        if masteryFraction < 0.7 && newCards > 0 {
            return "\(pct)% mastered · \(newCards) new — introduce & practise cards"
        }
        if masteryFraction < 0.7 {
            return "\(pct)% mastered — drill weaker cards & past paper questions"
        }
        return "\(pct)% mastered — on track, keep daily reviews steady"
    }

    // MARK: Calendar Helpers

    /// Returns the Monday (start of week) containing `day`.
    static func startOfWeek(containing day: CalendarDate, calendar: Calendar = .current) -> CalendarDate {
        let date = day.date(in: calendar)
        let weekday = calendar.component(.weekday, from: date) // 1 = Sun, 2 = Mon ... 7 = Sat
        let offsetFromMonday = (weekday - 2 + 7) % 7
        return day.adding(days: -offsetFromMonday, calendar: calendar)
    }
}
