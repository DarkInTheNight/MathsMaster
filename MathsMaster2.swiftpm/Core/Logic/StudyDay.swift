import Foundation

/// Study days start at 4 am local time (like Anki), so a late-night session counts for the day before.
enum StudyDay {
    static let rolloverHour = 4

    /// The calendar day a moment belongs to, as a study day (before 4:00 AM local time belongs to the previous day).
    static func day(of date: Date, calendar: Calendar = .current) -> CalendarDate {
        let local = CalendarDate(date, calendar: calendar)
        if calendar.component(.hour, from: date) < rolloverHour {
            return local.adding(days: -1, calendar: calendar)
        }
        return local
    }

    /// The start of `studyDay` at exactly 4:00 AM local time (DST-safe across BST/GMT transitions).
    static func start(of studyDay: CalendarDate, calendar: Calendar = .current) -> Date {
        let midnight = studyDay.date(in: calendar)
        return calendar.date(bySettingHour: rolloverHour, minute: 0, second: 0, of: midnight)
            ?? midnight.addingTimeInterval(Double(rolloverHour) * 3600)
    }

    /// The start of the study day containing `date` (always 4:00 AM local time, even on DST transition days).
    static func start(of date: Date, calendar: Calendar = .current) -> Date {
        start(of: day(of: date, calendar: calendar), calendar: calendar)
    }

    /// The end of the study day containing `date` (4:00 AM local time the next morning, DST-safe).
    static func end(of date: Date, calendar: Calendar = .current) -> Date {
        let nextDay = day(of: date, calendar: calendar).adding(days: 1, calendar: calendar)
        return start(of: nextDay, calendar: calendar)
    }

    /// Whole study days elapsed from `from` to `to` (`StudyDay.day(of: to) - StudyDay.day(of: from)`).
    static func elapsedDays(from: Date, to: Date, calendar: Calendar = .current) -> Int {
        day(of: from, calendar: calendar).days(to: day(of: to, calendar: calendar), calendar: calendar)
    }
}
