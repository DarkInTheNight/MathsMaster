import Foundation

/// One Michaelmas / Lent / Easter block of one Tripos part in the sidebar.
struct SidebarTermSection: Identifiable, Hashable, Sendable {
    var part: TriposPart
    var term: TermName
    var startYear: Int
    /// Calendar year the term falls in (Michaelmas 2025, Lent 2026, Easter 2026).
    var calendarYear: Int
    var courses: [Course]

    var id: String { "\(startYear)-\(part.rawValue)-\(term.rawValue)" }
    /// Open/closed state is remembered per part and term, so it survives switching academic year.
    var expandKey: String { "\(part.rawValue)-\(term.rawValue)" }
    var header: String { "\(part.displayName) · \(term.displayName) \(calendarYear)" }
}

struct SidebarPartGroup: Identifiable, Hashable, Sendable {
    var part: TriposPart
    var sections: [SidebarTermSection]
    var id: TriposPart { part }
}

/// What the sidebar shows, as a pure function of the library manifest and the selected academic
/// year. The terms and both Tripos parts are always present, whether or not any course has been
/// added, so a fresh library already has Part IA and Part IB × Michaelmas, Lent, Easter.
enum SidebarLayout {
    /// Academic years the sidebar can show: the built-in Full Term table plus the library's own years.
    static func startYears(in manifest: LibraryManifest) -> [Int] {
        Set(CambridgeCalendar.knownTerms.keys)
            .union(manifest.years.compactMap(\.startYear))
            .sorted()
    }

    /// Full Term dates for `startYear`: the library's (possibly edited) year first, else the built-in table.
    static func terms(startYear: Int, in manifest: LibraryManifest) -> [Term]? {
        manifest.years.first { $0.startYear == startYear }?.terms ?? CambridgeCalendar.knownTerms[startYear]
    }

    /// Courses (not archived) that belong to `startYear`.
    static func activeCourses(startYear: Int, in manifest: LibraryManifest) -> [Course] {
        manifest.courses.filter { c in
            !c.archived && manifest.year(id: c.yearID)?.startYear == startYear
        }
    }

    /// The year to show first: the academic year containing `today`; but if that has no courses yet
    /// and another year does, the latest year with courses (so existing courses are never hidden).
    static func defaultStartYear(in manifest: LibraryManifest, today: CalendarDate) -> Int {
        let years = startYears(in: manifest)
        guard !years.isEmpty else { return Self.fallbackStartYear(today) }
        let containing = years.last { y in
            (terms(startYear: y, in: manifest)?.map(\.start).min() ?? .distantPast) <= today
        } ?? years[0]
        if !activeCourses(startYear: containing, in: manifest).isEmpty { return containing }
        if let withCourses = years.last(where: { !activeCourses(startYear: $0, in: manifest).isEmpty }) {
            return withCourses
        }
        return containing
    }

    private static func fallbackStartYear(_ today: CalendarDate) -> Int {
        today.month >= 8 ? today.year : today.year - 1
    }

    /// Part IA then Part IB, each with Michaelmas, Lent and Easter, for `startYear`.
    static func partGroups(in manifest: LibraryManifest, startYear: Int) -> [SidebarPartGroup] {
        let yearTerms = terms(startYear: startYear, in: manifest) ?? []
        let courses = activeCourses(startYear: startYear, in: manifest)
        return TriposPart.allCases.map { part in
            SidebarPartGroup(part: part, sections: TermName.allCases.map { term in
                let inSection = courses
                    .filter { $0.effectivePart == part && $0.term == term }
                    .sorted { ($0.order, $0.name) < ($1.order, $1.name) }
                let calendarYear = yearTerms.first { $0.name == term }?.start.year
                    ?? (term == .michaelmas ? startYear : startYear + 1)
                return SidebarTermSection(part: part, term: term, startYear: startYear,
                                          calendarYear: calendarYear, courses: inSection)
            })
        }
    }
}
