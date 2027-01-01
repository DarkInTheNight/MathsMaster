import Foundation

/// One Michaelmas / Lent / Easter block of the selected academic year in the sidebar.
struct SidebarTermSection: Identifiable, Hashable, Sendable {
    var part: TriposPart
    var term: TermName
    var startYear: Int
    /// Calendar year the term falls in (Michaelmas 2025, Lent 2026, Easter 2026).
    var calendarYear: Int
    var courses: [Course]

    var id: String { "\(startYear)-\(part.rawValue)-\(term.rawValue)" }
    /// Open/closed state is remembered per term, so it survives switching academic year.
    var expandKey: String { term.rawValue }
    var header: String { "\(part.displayName) · \(term.displayName) \(calendarYear)" }
}

/// What the sidebar shows for one academic year: that year's single part, its three terms, and
/// (so nothing is ever hidden) courses of other parts that sit in this year.
struct SidebarYear: Hashable, Sendable {
    var startYear: Int
    var part: TriposPart
    var sections: [SidebarTermSection]
    var otherCourses: [Course]
}

/// The sidebar as a pure function of the library manifest and the selected academic year. The
/// terms are always present, whether or not any course has been added.
enum SidebarLayout {
    /// Academic years the sidebar can show: the mapped years plus any year the library holds courses in.
    static func startYears(in manifest: LibraryManifest) -> [Int] {
        Set(manifest.mappedStartYears)
            .union(manifest.years.filter { y in manifest.courses.contains { $0.yearID == y.id && !$0.archived } }
                .compactMap(\.startYear))
            .sorted()
    }

    /// "2026–27 · Part IB"
    static func yearLabel(startYear: Int, in manifest: LibraryManifest) -> String {
        "\(AcademicYear.label(startYear: startYear)) · \(resolvedPart(startYear: startYear, in: manifest).displayName)"
    }

    /// Full Term dates for `startYear`: the library's (possibly edited) year first, else the built-in table.
    static func terms(startYear: Int, in manifest: LibraryManifest) -> [Term]? {
        manifest.years.first { $0.startYear == startYear }?.terms ?? CambridgeCalendar.knownTerms[startYear]
    }

    /// Courses (not archived) that sit in `startYear`.
    static func activeCourses(startYear: Int, in manifest: LibraryManifest) -> [Course] {
        manifest.courses.filter { c in
            !c.archived && manifest.year(id: c.yearID)?.startYear == startYear
        }
    }

    /// The part of `startYear`: the mapping, else (unmapped year holding courses) the commonest part
    /// among its courses, else Part IB.
    static func resolvedPart(startYear: Int, in manifest: LibraryManifest) -> TriposPart {
        if let mapped = manifest.part(forStartYear: startYear) { return mapped }
        let counts = Dictionary(grouping: activeCourses(startYear: startYear, in: manifest).compactMap(\.knownPart), by: { $0 })
            .mapValues(\.count)
        return counts.max { $0.value < $1.value }?.key ?? .partIB
    }

    /// The academic year containing `today` (the latest year that has started on or after Oct 1;
    /// the first year if today is before all of them).
    static func currentStartYear(in manifest: LibraryManifest, today: CalendarDate) -> Int {
        let years = startYears(in: manifest)
        guard !years.isEmpty else { return CambridgeCalendar.academicStartYear(on: today) }
        let started = years.last { y in
            CalendarDate(year: y, month: 10, day: 1) <= today
        }
        return started ?? years[0]
    }

    /// Academic start years ordered with the current Part/year first, then remaining Parts in canonical order.
    static func orderedStartYears(in manifest: LibraryManifest, today: CalendarDate) -> [Int] {
        let currentPart = CambridgeCalendar.currentPart(on: today, manifest: manifest)
        let currentYear = currentStartYear(in: manifest, today: today)
        return startYears(in: manifest).sorted { lhs, rhs in
            if lhs == currentYear { return true }
            if rhs == currentYear { return false }
            let lpr = CambridgeCalendar.partRank(resolvedPart(startYear: lhs, in: manifest), currentPart: currentPart)
            let rpr = CambridgeCalendar.partRank(resolvedPart(startYear: rhs, in: manifest), currentPart: currentPart)
            if lpr != rpr { return lpr < rpr }
            return lhs > rhs
        }
    }

    /// `startYear`'s part with Michaelmas and Lent (and Easter where the part has lectures), plus any courses of another part.
    /// Pass `prioritizingTerm` to put that term's section at the top (used for the current academic year in the sidebar).
    static func year(in manifest: LibraryManifest, startYear: Int, prioritizingTerm: TermName? = nil) -> SidebarYear {
        let part = resolvedPart(startYear: startYear, in: manifest)
        let yearTerms = terms(startYear: startYear, in: manifest) ?? []
        let courses = activeCourses(startYear: startYear, in: manifest)
        func order(_ a: Course, _ b: Course) -> Bool { (a.order, a.name) < (b.order, b.name) }
        // A course with no known part (a custom one) takes the year's part.
        let mine = courses.filter { ($0.knownPart ?? part) == part }
        // A term with no catalogue lectures for this part (Easter in Part IB and II) is hidden,
        // unless the library already holds a course in it, so nothing disappears.
        let catalogueTerms = Set(CourseTemplate.catalogue(for: part).map(\.term))
        let baseTerms = prioritizingTerm.map { CambridgeCalendar.orderedTerms(currentTerm: $0) } ?? TermName.allCases
        let shownTerms = baseTerms.filter { term in
            catalogueTerms.contains(term) || mine.contains { $0.term == term }
        }
        let sections = shownTerms.map { term in
            SidebarTermSection(
                part: part, term: term, startYear: startYear,
                calendarYear: yearTerms.first { $0.name == term }?.start.year
                    ?? (term == .michaelmas ? startYear : startYear + 1),
                courses: mine.filter { $0.term == term }.sorted(by: order))
        }
        let others = courses.filter { ($0.knownPart ?? part) != part }.sorted(by: order)
        return SidebarYear(startYear: startYear, part: part, sections: sections, otherCourses: others)
    }
}
