import Foundation

/// Cambridge term and week numbering. Week 1 starts on the first Thursday of Full Term
/// (Full Term starts on a Tuesday, so its first Tuesday and Wednesday are "week 0").
enum CambridgeCalendar {
    /// Full Term dates by the calendar year in which Michaelmas starts (2025 = 2025–26).
    /// Checked on 2026-12-08 against the University's published Full Term dates:
    ///  * https://www.cam.ac.uk/about-the-university/term-dates-and-calendars (2026–27 and 2027–28)
    ///  * https://www.undergraduate.study.cam.ac.uk/apply/application-dates-deadlines (2025–26, 2026–27, 2027–28)
    ///  * Cambridge University Reporter notices (2025–26)
    /// All three years are published dates; add any later year as an estimate via `estimatedStartYears`
    /// until the University publishes it.
    static let knownTerms: [Int: [Term]] = [
        2025: [
            term(.michaelmas, 2025, 10, 7, 2025, 12, 5),
            term(.lent, 2026, 1, 20, 2026, 3, 20),
            term(.easter, 2026, 4, 28, 2026, 6, 19),
        ],
        2026: [
            term(.michaelmas, 2026, 10, 6, 2026, 12, 4),
            term(.lent, 2027, 1, 19, 2027, 3, 19),
            term(.easter, 2027, 4, 27, 2027, 6, 18),
        ],
        2027: [
            term(.michaelmas, 2027, 10, 5, 2027, 12, 3),
            term(.lent, 2028, 1, 18, 2028, 3, 17),
            term(.easter, 2028, 4, 25, 2028, 6, 16),
        ],
    ]

    /// Start years in `knownTerms` whose dates are estimates, not published.
    static let estimatedStartYears: Set<Int> = []

    private static func term(_ name: TermName, _ y1: Int, _ m1: Int, _ d1: Int, _ y2: Int, _ m2: Int, _ d2: Int) -> Term {
        Term(name: name, start: CalendarDate(year: y1, month: m1, day: d1), end: CalendarDate(year: y2, month: m2, day: d2))
    }

    struct Position: Hashable, Sendable {
        var term: TermName
        var week: Int
        /// False in the vacation after the term (week counting continues from the last term).
        var inFullTerm: Bool

        var label: String {
            inFullTerm ? "\(term.displayName), week \(week)" : "After \(term.displayName) term"
        }
    }

    static func weekOne(of term: Term, calendar: Calendar = Calendar(identifier: .gregorian)) -> CalendarDate {
        // weekday: 1 = Sunday … 5 = Thursday
        let start = term.start.date(in: calendar)
        let weekday = calendar.component(.weekday, from: start)
        let offset = (5 - weekday + 7) % 7
        return term.start.adding(days: offset, calendar: calendar)
    }

    static func week(of day: CalendarDate, in term: Term, calendar: Calendar = Calendar(identifier: .gregorian)) -> Int {
        let days = weekOne(of: term, calendar: calendar).days(to: day, calendar: calendar)
        // floor division, so the Tuesday/Wednesday before week 1 are week 0
        let weeks = days >= 0 ? days / 7 : -((-days + 6) / 7)
        return weeks + 1
    }

    /// The term `day` falls in (or the most recent term before it), with its week number.
    static func position(of day: CalendarDate, in year: AcademicYear, calendar: Calendar = Calendar(identifier: .gregorian)) -> Position? {
        position(of: day, in: year.terms, calendar: calendar)
    }

    /// Same, over any list of terms (several years). Between terms it reports "After <term>";
    /// before the first term it reports that term's week counted backwards (inFullTerm false).
    static func position(of day: CalendarDate, in allTerms: [Term], calendar: Calendar = Calendar(identifier: .gregorian)) -> Position? {
        let terms = allTerms.sorted { $0.start < $1.start }
        if let current = terms.first(where: { $0.start <= day && day <= $0.end }) {
            return Position(term: current.name, week: week(of: day, in: current, calendar: calendar), inFullTerm: true)
        }
        if let previous = terms.last(where: { $0.end < day }) {
            return Position(term: previous.name, week: week(of: day, in: previous, calendar: calendar), inFullTerm: false)
        }
        if let first = terms.first {
            return Position(term: first.name, week: week(of: day, in: first, calendar: calendar), inFullTerm: false)
        }
        return nil
    }

    /// The term whose courses get new cards and sit at the top of the sidebar:
    /// the current term, or during a vacation the next one to start.
    static func currentTerm(on day: CalendarDate, in year: AcademicYear) -> TermName {
        currentTerm(on: day, in: year.terms)
    }

    static func currentTerm(on day: CalendarDate, in allTerms: [Term]) -> TermName {
        let terms = allTerms.sorted { $0.start < $1.start }
        if let t = terms.first(where: { day <= $0.end }) { return t.name }
        return terms.last?.name ?? .michaelmas
    }

    /// Terms from the library's own years (which win, they may be edited) plus any
    /// built-in years the library doesn't have.
    static func allTerms(libraryYears: [AcademicYear]) -> [Term] {
        let have = Set(libraryYears.compactMap(\.startYear))
        let extra = knownTerms.filter { !have.contains($0.key) }.values.flatMap { $0 }
        return libraryYears.flatMap(\.terms) + extra
    }
}
