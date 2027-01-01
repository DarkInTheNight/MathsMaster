import Foundation
import Testing
@testable import MathsMasterCore

@Suite struct AcademicContextTests {
    private let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        CalendarDate(year: year, month: month, day: day).date(in: utc)
    }

    @Test func currentPartFollowsCambridgeTimeline() {
        // 2025–26 (before Oct 1, 2026) -> Part IA
        #expect(CambridgeCalendar.currentPart(on: CalendarDate(year: 2025, month: 10, day: 1)) == .partIA)
        #expect(CambridgeCalendar.currentPart(on: CalendarDate(year: 2026, month: 1, day: 15)) == .partIA)
        #expect(CambridgeCalendar.currentPart(on: CalendarDate(year: 2026, month: 9, day: 30)) == .partIA)

        // 2026–27 (Oct 1, 2026 – Sep 30, 2027) -> Part IB
        #expect(CambridgeCalendar.currentPart(on: CalendarDate(year: 2026, month: 10, day: 1)) == .partIB)
        #expect(CambridgeCalendar.currentPart(on: CalendarDate(year: 2027, month: 1, day: 1)) == .partIB)
        #expect(CambridgeCalendar.currentPart(on: CalendarDate(year: 2027, month: 9, day: 30)) == .partIB)

        // 2027–28 (Oct 1, 2027 onward) -> Part II
        #expect(CambridgeCalendar.currentPart(on: CalendarDate(year: 2027, month: 10, day: 1)) == .partII)
        #expect(CambridgeCalendar.currentPart(on: CalendarDate(year: 2028, month: 1, day: 1)) == .partII)
        #expect(CambridgeCalendar.currentPart(on: CalendarDate(year: 2028, month: 6, day: 10)) == .partII)

        // Date overload
        #expect(CambridgeCalendar.currentPart(now: date(2027, 1, 1), calendar: utc) == .partIB)
        #expect(CambridgeCalendar.currentPart(now: date(2027, 10, 1), calendar: utc) == .partII)
    }

    @Test func currentPartRespectsManifestYearPartsOverride() {
        var manifest = LibraryManifest.makeNew()
        manifest.setPart(.partII, forStartYear: 2026)
        #expect(CambridgeCalendar.currentPart(on: CalendarDate(year: 2027, month: 1, day: 1), manifest: manifest) == .partII)
    }

    @Test func currentTermBoundaries() {
        // Michaelmas: Oct 1 – Dec 19
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2026, month: 10, day: 1)) == .michaelmas)
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2026, month: 11, day: 15)) == .michaelmas)
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2026, month: 12, day: 19)) == .michaelmas)

        // Lent: Dec 20 – Mar 31 (including Christmas vac prep & Jan 1)
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2026, month: 12, day: 20)) == .lent)
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2026, month: 12, day: 31)) == .lent)
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2027, month: 1, day: 1)) == .lent)
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2027, month: 2, day: 14)) == .lent)
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2027, month: 3, day: 31)) == .lent)

        // Easter: Apr 1 – Sep 30
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2027, month: 4, day: 1)) == .easter)
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2027, month: 5, day: 20)) == .easter)
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2027, month: 9, day: 30)) == .easter)

        // Date overload
        #expect(CambridgeCalendar.currentTerm(now: date(2027, 1, 1), calendar: utc) == .lent)
    }

    @Test func canonicalPartAndTermOrderings() {
        #expect(CambridgeCalendar.orderedParts(currentPart: .partIA) == [.partIA, .partIB, .partII])
        #expect(CambridgeCalendar.orderedParts(currentPart: .partIB) == [.partIB, .partIA, .partII])
        #expect(CambridgeCalendar.orderedParts(currentPart: .partII) == [.partII, .partIB, .partIA])

        // Current Part puts current Term first
        #expect(CambridgeCalendar.orderedTerms(for: .partIB, currentPart: .partIB, currentTerm: .michaelmas) == [.michaelmas, .lent, .easter])
        #expect(CambridgeCalendar.orderedTerms(for: .partIB, currentPart: .partIB, currentTerm: .lent) == [.lent, .michaelmas, .easter])
        #expect(CambridgeCalendar.orderedTerms(for: .partIB, currentPart: .partIB, currentTerm: .easter) == [.easter, .lent, .michaelmas])

        // Non-current Parts keep natural Michaelmas -> Lent -> Easter order
        #expect(CambridgeCalendar.orderedTerms(for: .partIA, currentPart: .partIB, currentTerm: .lent) == [.michaelmas, .lent, .easter])
        #expect(CambridgeCalendar.orderedTerms(for: .partII, currentPart: .partIB, currentTerm: .lent) == [.michaelmas, .lent, .easter])
    }

    @Test func sortedCoursesPrioritizesCurrentPartAndTerm() {
        var manifest = LibraryManifest.makeNew()
        manifest.addCourse(name: "Vectors and Matrices", term: .michaelmas, startYear: 2025, part: .partIA)
        manifest.addCourse(name: "Analysis I", term: .lent, startYear: 2025, part: .partIA)
        manifest.addCourse(name: "Optimisation", term: .easter, startYear: 2025, part: .partIA)
        manifest.addCourse(name: "Linear Algebra", term: .michaelmas, startYear: 2026, part: .partIB)
        manifest.addCourse(name: "Complex Analysis", term: .lent, startYear: 2026, part: .partIB)
        manifest.addCourse(name: "Number Theory", term: .michaelmas, startYear: 2027, part: .partII)
        manifest.addCourse(name: "General Relativity", term: .lent, startYear: 2027, part: .partII)

        // Jan 1, 2027 -> Part IB, Lent
        let jan2027 = CambridgeCalendar.sortedCourses(
            manifest.courses,
            in: manifest,
            on: CalendarDate(year: 2027, month: 1, day: 1)
        )
        #expect(jan2027.map(\.name) == [
            "Complex Analysis",       // Part IB · Lent (current Part & Term)
            "Linear Algebra",         // Part IB · Michaelmas
            "Vectors and Matrices",   // Part IA · Michaelmas
            "Analysis I",             // Part IA · Lent
            "Optimisation",           // Part IA · Easter
            "Number Theory",          // Part II · Michaelmas
            "General Relativity",     // Part II · Lent
        ])

        // Oct 15, 2027 -> Part II, Michaelmas
        let oct2027 = CambridgeCalendar.sortedCourses(
            manifest.courses,
            in: manifest,
            now: date(2027, 10, 15),
            calendar: utc
        )
        #expect(oct2027.map(\.name) == [
            "Number Theory",          // Part II · Michaelmas (current Part & Term)
            "General Relativity",     // Part II · Lent
            "Linear Algebra",         // Part IB · Michaelmas
            "Complex Analysis",       // Part IB · Lent
            "Vectors and Matrices",   // Part IA · Michaelmas
            "Analysis I",             // Part IA · Lent
            "Optimisation",           // Part IA · Easter
        ])
    }

    @Test func sidebarLayoutPrioritizesCurrentYearAndTerm() {
        let manifest = LibraryManifest.makeNew()

        // Oct 1 boundary for currentStartYear
        #expect(SidebarLayout.currentStartYear(in: manifest, today: CalendarDate(year: 2026, month: 9, day: 30)) == 2025)
        #expect(SidebarLayout.currentStartYear(in: manifest, today: CalendarDate(year: 2026, month: 10, day: 1)) == 2026)
        #expect(SidebarLayout.currentStartYear(in: manifest, today: CalendarDate(year: 2027, month: 9, day: 30)) == 2026)
        #expect(SidebarLayout.currentStartYear(in: manifest, today: CalendarDate(year: 2027, month: 10, day: 1)) == 2027)

        // Current year first in year picker
        #expect(SidebarLayout.orderedStartYears(in: manifest, today: CalendarDate(year: 2027, month: 1, day: 1)) == [2026, 2025, 2027])
        #expect(SidebarLayout.orderedStartYears(in: manifest, today: CalendarDate(year: 2027, month: 10, day: 1)) == [2027, 2026, 2025])

        // Current term section appears at the top when prioritizingTerm is set
        let ibLentFirst = SidebarLayout.year(in: manifest, startYear: 2026, prioritizingTerm: .lent)
        #expect(ibLentFirst.sections.map(\.term) == [.lent, .michaelmas])

        // Default (nil) preserves natural Michaelmas -> Lent order
        let ibDefault = SidebarLayout.year(in: manifest, startYear: 2026)
        #expect(ibDefault.sections.map(\.term) == [.michaelmas, .lent])
    }

    @Test func triposPartShortCodeRoundTrip() {
        for part in TriposPart.allCases {
            #expect(TriposPart(shortCode: part.shortCode) == part)
            #expect(TriposPart(shortCode: "Part \(part.shortCode)") == part)
        }
        #expect(TriposPart(shortCode: "III") == nil)
    }
}
