import Foundation

/// Pure Foundation calendar-grid helpers for the Today interactive mini-calendar
/// (compact week strip + expandable month grid + per-day event dot markers).
struct MiniCalendarDayMarker: Hashable, Sendable {
    var hasLecture: Bool = false
    var hasSupervision: Bool = false
    var hasExam: Bool = false
    var hasStudyBlockOrSheet: Bool = false
    /// A supervision's linked hand-in deadline falls on this day (amber tray dot).
    var hasHandIn: Bool = false

    var isEmpty: Bool {
        !hasLecture && !hasSupervision && !hasExam && !hasStudyBlockOrSheet && !hasHandIn
    }
}

enum MiniCalendarLogic {
    /// Monday-first 7-day strip containing `anchorDay`.
    static func weekDays(containing anchorDay: CalendarDate, calendar: Calendar = .current) -> [CalendarDate] {
        let monday = StudyPlanner.startOfWeek(containing: anchorDay, calendar: calendar)
        return (0..<7).map { monday.adding(days: $0, calendar: calendar) }
    }

    /// Monday-first month grid covering every day of `monthAnchor`'s month (padded to full weeks, 28–42 cells).
    static func monthGridDays(containing monthAnchor: CalendarDate, calendar: Calendar = .current) -> [CalendarDate] {
        let firstOfMonth = CalendarDate(year: monthAnchor.year, month: monthAnchor.month, day: 1)
        let firstDate = firstOfMonth.date(in: calendar)
        guard let monthRange = calendar.range(of: .day, in: .month, for: firstDate) else {
            return weekDays(containing: monthAnchor, calendar: calendar)
        }
        let lastOfMonth = CalendarDate(year: monthAnchor.year, month: monthAnchor.month, day: monthRange.count)
        let gridStart = StudyPlanner.startOfWeek(containing: firstOfMonth, calendar: calendar)
        let lastWeekStart = StudyPlanner.startOfWeek(containing: lastOfMonth, calendar: calendar)
        let totalDays = gridStart.days(to: lastWeekStart, calendar: calendar) + 7
        guard totalDays > 0 && totalDays <= 42 else {
            return weekDays(containing: monthAnchor, calendar: calendar)
        }
        return (0..<totalDays).map { gridStart.adding(days: $0, calendar: calendar) }
    }

    /// Computes dot markers for a set of visible calendar days in a single pass.
    static func markers(
        for days: [CalendarDate],
        events: [ScheduleEvent],
        sheetDeadlines: [CalendarDate] = [],
        calendar: Calendar = .current
    ) -> [CalendarDate: MiniCalendarDayMarker] {
        guard let first = days.first, let last = days.last else { return [:] }
        let visibleSet = Set(days)
        var map: [CalendarDate: MiniCalendarDayMarker] = [:]

        for event in events {
            let startDay = event.startDay(in: calendar)
            let endDay = CalendarDate(event.end.addingTimeInterval(-1), calendar: calendar)
            if endDay < first || startDay > last { continue }

            var cursor = max(startDay, first)
            let clampedEnd = min(max(startDay, endDay), last)
            var guardCount = 0
            while cursor <= clampedEnd && guardCount < 45 {
                if visibleSet.contains(cursor) {
                    var m = map[cursor] ?? MiniCalendarDayMarker()
                    switch event.kind {
                    case .lecture: m.hasLecture = true
                    case .supervision: m.hasSupervision = true
                    case .exam: m.hasExam = true
                    case .studyBlock: m.hasStudyBlockOrSheet = true
                    }
                    map[cursor] = m
                }
                cursor = cursor.adding(days: 1, calendar: calendar)
                guardCount += 1
            }
        }

        for event in events where event.kind == .supervision {
            guard let handInDay = event.handInDay(in: calendar), visibleSet.contains(handInDay) else { continue }
            var m = map[handInDay] ?? MiniCalendarDayMarker()
            m.hasHandIn = true
            map[handInDay] = m
        }

        for deadline in sheetDeadlines where visibleSet.contains(deadline) {
            var m = map[deadline] ?? MiniCalendarDayMarker()
            m.hasStudyBlockOrSheet = true
            map[deadline] = m
        }

        return map
    }

    /// Counts studyable cards due on `day` (for future/past days in the mini-calendar preview).
    static func dueCardCount(
        on day: CalendarDate,
        cards: [Card],
        states: [UUID: CardSchedule],
        calendar: Calendar = .current
    ) -> Int {
        var count = 0
        for card in cards where ReviewQueue.isStudyable(card) {
            guard let due = states[card.id]?.due else { continue }
            if CalendarDate(due, calendar: calendar) == day {
                count += 1
            }
        }
        return count
    }
}
