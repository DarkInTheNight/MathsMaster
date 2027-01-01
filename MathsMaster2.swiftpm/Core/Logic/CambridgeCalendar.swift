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

    // MARK: Current Academic Context & Canonical Sorting

    /// The Cambridge academic year starting on Oct 1 (e.g. Oct 1, 2026 – Sep 30, 2027 → 2026).
    static func academicStartYear(on day: CalendarDate) -> Int {
        day.month >= 10 ? day.year : day.year - 1
    }

    static func academicStartYear(now: Date = Date(), calendar: Calendar = .current) -> Int {
        academicStartYear(on: CalendarDate(now, calendar: calendar))
    }

    /// Date-aware current Tripos Part for this student:
    /// - 2025–26 (before Oct 1, 2026) → Part IA
    /// - 2026–27 (Oct 1, 2026 – Sep 30, 2027) → Part IB
    /// - 2027–28 (Oct 1, 2027 onward) → Part II
    /// Respects any custom year→Part mapping stored in `manifest.yearParts`.
    static func currentPart(on day: CalendarDate, manifest: LibraryManifest? = nil) -> TriposPart {
        let startYear = academicStartYear(on: day)
        if let mapped = manifest?.part(forStartYear: startYear) {
            return mapped
        }
        if startYear <= 2025 { return .partIA }
        if startYear == 2026 { return .partIB }
        return .partII
    }

    static func currentPart(now: Date = Date(), manifest: LibraryManifest? = nil, calendar: Calendar = .current) -> TriposPart {
        currentPart(on: CalendarDate(now, calendar: calendar), manifest: manifest)
    }

    /// Date-aware current Cambridge Term using common-sense boundaries:
    /// - Michaelmas: Oct 1 – Dec 19
    /// - Lent: Dec 20 – Mar 31 (covers Christmas vac prep + Lent Term so Jan 1 maps to Lent)
    /// - Easter: Apr 1 – Sep 30 (Easter Term + exam revision)
    static func currentTerm(on day: CalendarDate) -> TermName {
        switch day.month {
        case 10, 11:
            return .michaelmas
        case 12:
            return day.day <= 19 ? .michaelmas : .lent
        case 1, 2, 3:
            return .lent
        default:
            return .easter
        }
    }

    static func currentTerm(now: Date = Date(), calendar: Calendar = .current) -> TermName {
        currentTerm(on: CalendarDate(now, calendar: calendar))
    }

    /// Canonical Part ordering: current Part first, then most recent / adjacent Parts.
    /// - IA → [IA, IB, II]
    /// - IB → [IB, IA, II]
    /// - II → [II, IB, IA]
    static func orderedParts(currentPart: TriposPart) -> [TriposPart] {
        switch currentPart {
        case .partIA: return [.partIA, .partIB, .partII]
        case .partIB: return [.partIB, .partIA, .partII]
        case .partII: return [.partII, .partIB, .partIA]
        }
    }

    static func orderedParts(on day: CalendarDate, manifest: LibraryManifest? = nil) -> [TriposPart] {
        orderedParts(currentPart: currentPart(on: day, manifest: manifest))
    }

    static func orderedParts(now: Date = Date(), manifest: LibraryManifest? = nil, calendar: Calendar = .current) -> [TriposPart] {
        orderedParts(on: CalendarDate(now, calendar: calendar), manifest: manifest)
    }

    /// Canonical Term ordering for the current Part: current Term first, then the remaining terms.
    /// - Michaelmas → [Michaelmas, Lent, Easter]
    /// - Lent → [Lent, Michaelmas, Easter]
    /// - Easter → [Easter, Lent, Michaelmas]
    static func orderedTerms(currentTerm: TermName) -> [TermName] {
        switch currentTerm {
        case .michaelmas: return [.michaelmas, .lent, .easter]
        case .lent: return [.lent, .michaelmas, .easter]
        case .easter: return [.easter, .lent, .michaelmas]
        }
    }

    /// Term ordering for a given Part: current Part puts the current Term first;
    /// other Parts use standard Michaelmas → Lent → Easter order.
    static func orderedTerms(for part: TriposPart?, currentPart: TriposPart, currentTerm: TermName) -> [TermName] {
        if part == currentPart {
            return orderedTerms(currentTerm: currentTerm)
        }
        return [.michaelmas, .lent, .easter]
    }

    /// Sort rank for a Part relative to `currentPart` (0 = current Part; unknown Parts sort last).
    static func partRank(_ part: TriposPart?, currentPart: TriposPart) -> Int {
        guard let part else { return TriposPart.allCases.count }
        return orderedParts(currentPart: currentPart).firstIndex(of: part) ?? TriposPart.allCases.count
    }

    /// Sort rank for a Term within `part` relative to `currentPart` and `currentTerm`.
    static func termRank(_ term: TermName, in part: TriposPart?, currentPart: TriposPart, currentTerm: TermName) -> Int {
        let order = orderedTerms(for: part, currentPart: currentPart, currentTerm: currentTerm)
        return order.firstIndex(of: term) ?? TermName.allCases.count
    }

    /// Resolves a course's Tripos Part from the course itself, catalogue, or its academic year.
    static func resolvedPart(of course: Course, in manifest: LibraryManifest) -> TriposPart? {
        course.knownPart
            ?? manifest.year(id: course.yearID)?.startYear.flatMap { manifest.part(forStartYear: $0) }
    }

    /// Sorts courses with the current Part first, the current Term's courses first within the current Part,
    /// standard Michaelmas → Lent → Easter within other Parts, and `(order, name)` within each group.
    static func sortedCourses(_ courses: [Course], in manifest: LibraryManifest, on day: CalendarDate) -> [Course] {
        let activePart = currentPart(on: day, manifest: manifest)
        let activeTerm = currentTerm(on: day)
        return courses.sorted { lhs, rhs in
            let lp = resolvedPart(of: lhs, in: manifest)
            let rp = resolvedPart(of: rhs, in: manifest)
            let lpr = partRank(lp, currentPart: activePart)
            let rpr = partRank(rp, currentPart: activePart)
            if lpr != rpr { return lpr < rpr }

            let ltr = termRank(lhs.term, in: lp, currentPart: activePart, currentTerm: activeTerm)
            let rtr = termRank(rhs.term, in: rp, currentPart: activePart, currentTerm: activeTerm)
            if ltr != rtr { return ltr < rtr }

            if lhs.order != rhs.order { return lhs.order < rhs.order }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    static func sortedCourses(_ courses: [Course], in manifest: LibraryManifest, now: Date = Date(), calendar: Calendar = .current) -> [Course] {
        sortedCourses(courses, in: manifest, on: CalendarDate(now, calendar: calendar))
    }
}
