import Foundation

/// A supervision's linked hand-in deadline, ready for Today / the Planner (see `ScheduleEvent.handInDeadline`).
struct HandInPlanItem: Identifiable, Hashable, Sendable {
    var id: UUID { event.id }
    /// The supervision the work is handed in for.
    var event: ScheduleEvent
    var course: Course?
    var deadline: Date
    /// Whole calendar days from today to the hand-in day (negative once the day has passed).
    var daysUntil: Int
    var isOverdue: Bool
    var remainingQuestions: Int
    /// "Hand-in: Tue 17:00".
    var label: String
    /// "due in 2d", "due in 3h", "overdue by 1d".
    var countdown: String

    var displaySubject: String { course?.name ?? event.title }
}

enum HandInPlanning {
    /// Hand-ins this far ahead are listed.
    static let horizonDays = 14

    /// Builds the hand-in items for supervisions that have not happened yet, soonest deadline first. Overdue hand-ins
    /// stay listed (flagged) until their supervision starts.
    static func items(
        events: [ScheduleEvent],
        courses: [Course],
        remainingQuestionsByEvent: [UUID: Int] = [:],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [HandInPlanItem] {
        let today = CalendarDate(now, calendar: calendar)
        var result: [HandInPlanItem] = []
        for event in events where event.kind == .supervision {
            guard let deadline = event.handInDeadline else { continue }
            guard event.start > now else { continue }
            let days = today.days(to: CalendarDate(deadline, calendar: calendar), calendar: calendar)
            guard days <= horizonDays else { continue }
            var course: Course?
            for candidate in courses where candidate.id == event.courseID {
                course = candidate
                break
            }
            result.append(HandInPlanItem(
                event: event,
                course: course,
                deadline: deadline,
                daysUntil: days,
                isOverdue: deadline < now,
                remainingQuestions: remainingQuestionsByEvent[event.id] ?? 0,
                label: label(for: deadline, calendar: calendar),
                countdown: countdown(to: deadline, now: now)
            ))
        }
        result.sort { $0.deadline < $1.deadline }
        return result
    }

    /// "Hand-in: Tue 17:00".
    static func label(for deadline: Date, calendar: Calendar = .current) -> String {
        "Hand-in: " + shortStamp(for: deadline, calendar: calendar)
    }

    /// "Tue 17:00".
    static func shortStamp(for date: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "EEE HH:mm"
        return formatter.string(from: date)
    }

    /// "due in 2d", "due in 3h", "due in 20m", "overdue by 1d" …
    static func countdown(to deadline: Date, now: Date = Date()) -> String {
        let seconds = deadline.timeIntervalSince(now)
        let magnitude = abs(seconds)
        let text: String
        if magnitude >= 86_400 {
            text = String(Int(magnitude / 86_400)) + "d"
        } else if magnitude >= 3600 {
            text = String(Int(magnitude / 3600)) + "h"
        } else {
            text = String(max(1, Int(magnitude / 60))) + "m"
        }
        return seconds >= 0 ? "due in " + text : "overdue by " + text
    }

    /// Title of the row shown on the hand-in day: "Hand-in due · Groups Supervision".
    static func dueTitle(for supervision: ScheduleEvent) -> String {
        "Hand-in due · " + supervision.title
    }
}

/// One line of the Planner's "Upcoming" agenda: an event on its start day, or a supervision's hand-in on the hand-in day.
enum AgendaEntry: Identifiable, Hashable, Sendable {
    case event(ScheduleEvent)
    /// The linked supervision whose hand-in is due that day.
    case handIn(ScheduleEvent)

    var id: String {
        switch self {
        case .event(let e): return "event-" + e.id.uuidString
        case .handIn(let e): return "handin-" + e.id.uuidString
        }
    }

    /// When the entry sits in the day (event start / hand-in deadline).
    var time: Date {
        switch self {
        case .event(let e): return e.start
        case .handIn(let e): return e.handInDeadline ?? e.start
        }
    }

    var supervision: ScheduleEvent? {
        if case .handIn(let e) = self { return e }
        return nil
    }
}

extension HandInPlanning {
    /// Groups events (by start day) and supervision hand-ins (by hand-in day) into agenda days, oldest day first,
    /// each day sorted by time. With `includePast` false, hand-ins before `startOfToday` are left out (events are expected
    /// to be pre-filtered by the caller, as they always were).
    static func agenda(
        events: [ScheduleEvent],
        includePast: Bool,
        startOfToday: Date,
        calendar: Calendar = .current
    ) -> [(day: CalendarDate, entries: [AgendaEntry])] {
        var buckets: [CalendarDate: [AgendaEntry]] = [:]
        for event in events {
            buckets[event.startDay(in: calendar), default: []].append(.event(event))
            guard event.kind == .supervision, let deadline = event.handInDeadline else { continue }
            if !includePast && deadline < startOfToday { continue }
            buckets[CalendarDate(deadline, calendar: calendar), default: []].append(.handIn(event))
        }
        return buckets.keys.sorted().map { day in
            let sorted = (buckets[day] ?? []).sorted { a, b in
                if a.time != b.time { return a.time < b.time }
                return a.id < b.id
            }
            return (day: day, entries: sorted)
        }
    }
}
