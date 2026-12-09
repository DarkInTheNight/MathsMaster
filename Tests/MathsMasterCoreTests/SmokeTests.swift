import Foundation
import Testing
@testable import MathsMasterCore

@Suite struct CalendarTests {
    let gregorian: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/London")!
        return c
    }()

    @Test func calendarDateRoundTrip() throws {
        let d = try #require(CalendarDate(string: "2026-10-06"))
        #expect(d.description == "2026-10-06")
        let data = try JSONCoding.encode(["d": d], pretty: false)
        #expect(String(decoding: data, as: UTF8.self) == #"{"d":"2026-10-06"}"#)
        let back = try JSONCoding.decode([String: CalendarDate].self, from: data)
        #expect(back["d"] == d)
        #expect(CalendarDate(string: "2026-13-01") == nil)
    }

    @Test func michaelmasWeekSeven() {
        let year = AcademicYear.partIB2026
        let michaelmas = year.term(.michaelmas)!
        #expect(CambridgeCalendar.weekOne(of: michaelmas, calendar: gregorian) == CalendarDate(year: 2026, month: 10, day: 8))
        let pos = CambridgeCalendar.position(of: CalendarDate(year: 2026, month: 11, day: 22), in: year, calendar: gregorian)
        #expect(pos == .init(term: .michaelmas, week: 7, inFullTerm: true))
        // Full Term's first Tuesday is week 0
        #expect(CambridgeCalendar.week(of: CalendarDate(year: 2026, month: 10, day: 6), in: michaelmas, calendar: gregorian) == 0)
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2026, month: 12, day: 20), in: year) == .lent)
    }
}

@Suite struct TermTableTests {
    let gregorian: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/London")!
        return c
    }()
    let terms = CambridgeCalendar.allTerms(libraryYears: [])

    @Test func tableCoversThreeYearsAndStartsOnTuesdays() {
        #expect(CambridgeCalendar.knownTerms.keys.sorted() == [2025, 2026, 2027])
        for (_, ts) in CambridgeCalendar.knownTerms {
            #expect(ts.count == 3)
            for t in ts {
                #expect(gregorian.component(.weekday, from: t.start.date(in: gregorian)) == 3, "\(t.name) start is not a Tuesday")
                #expect(gregorian.component(.weekday, from: t.end.date(in: gregorian)) == 6, "\(t.name) end is not a Friday")
                #expect(t.start.days(to: t.end, calendar: gregorian) == (t.name == .easter ? 52 : 59))
            }
        }
        #expect(CambridgeCalendar.knownTerms[2027]!.last!.end == CalendarDate(year: 2028, month: 6, day: 16))
    }

    @Test func weeksAcrossYears() {
        #expect(CambridgeCalendar.position(of: CalendarDate(year: 2025, month: 11, day: 20), in: terms, calendar: gregorian)
            == .init(term: .michaelmas, week: 7, inFullTerm: true))
        #expect(CambridgeCalendar.position(of: CalendarDate(year: 2028, month: 5, day: 1), in: terms, calendar: gregorian)
            == .init(term: .easter, week: 1, inFullTerm: true))
    }

    @Test func betweenTerms() {
        // Christmas vacation: after Michaelmas, current term is the next one (Lent)
        let xmas = CalendarDate(year: 2026, month: 12, day: 25)
        #expect(CambridgeCalendar.position(of: xmas, in: terms, calendar: gregorian)?.inFullTerm == false)
        #expect(CambridgeCalendar.position(of: xmas, in: terms, calendar: gregorian)?.term == .michaelmas)
        #expect(CambridgeCalendar.currentTerm(on: xmas, in: terms) == .lent)
        // Long vacation: current term is the coming Michaelmas
        let sept = CalendarDate(year: 2026, month: 9, day: 1)
        #expect(CambridgeCalendar.currentTerm(on: sept, in: terms) == .michaelmas)
        #expect(CambridgeCalendar.position(of: sept, in: terms, calendar: gregorian)?.term == .easter)
        // Before the table / after the table
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2025, month: 1, day: 1), in: terms) == .michaelmas)
        #expect(CambridgeCalendar.currentTerm(on: CalendarDate(year: 2030, month: 1, day: 1), in: terms) == .easter)
        #expect(CambridgeCalendar.currentTerm(on: xmas, in: []) == .michaelmas)
    }

    @Test func libraryYearsWinAndMissingOnesAreFilledIn() {
        var edited = AcademicYear.partIB2026
        edited.terms[0].end = CalendarDate(year: 2026, month: 12, day: 11)
        let merged = CambridgeCalendar.allTerms(libraryYears: [edited])
        #expect(merged.count == 9)
        #expect(merged.contains { $0.end == CalendarDate(year: 2026, month: 12, day: 11) })
        #expect(!merged.contains { $0.end == CalendarDate(year: 2026, month: 12, day: 4) })
    }

    @Test func addCourseIntoChosenYear() {
        var lib = LibraryManifest.makeNew()
        #expect(lib.years.count == 1)
        let c = lib.addCourse(name: "Numbers and Sets", term: .michaelmas, startYear: 2027)
        #expect(lib.years.count == 2)
        #expect(lib.year(id: c.yearID)?.startYear == 2027)
        // reusing the year doesn't duplicate it
        _ = lib.addCourse(name: "Analysis I", term: .michaelmas, startYear: 2027)
        #expect(lib.years.count == 2)
        // unknown year falls back to the current one
        let d = lib.addCourse(name: "X", term: .lent, startYear: 2040)
        #expect(lib.year(id: d.yearID) != nil)
    }

    @Test func catalogue() {
        let ia = CourseTemplate.partIA.map(\.name)
        #expect(ia.contains("Variational Principles") && ia.contains("Optimisation"))
        #expect(!CourseTemplate.partIB.contains { $0.name == "Variational Principles" || $0.name == "Optimisation" })
        #expect(Set(CourseTemplate.all.map(\.name)).count == CourseTemplate.all.count)
        #expect(CourseTemplate.partIA.allSatisfy { $0.part == .partIA })
        #expect(CourseTemplate.partIB.allSatisfy { $0.part == .partIB })
        for n in ["Variational Principles", "Optimisation"] {
            #expect(CourseTemplate.partIA.first { $0.name == n }?.term == .easter)
        }
        #expect(CourseTemplate.partIB.count == 13)
    }
}

@Suite struct LayoutTests {
    @Test func safeNames() {
        #expect(LibraryLayout.safeFileName("Groups: Rings/Modules?") == "Groups- Rings-Modules-")
        #expect(LibraryLayout.safeFileName("  ..  ") == "Untitled")
        #expect(LibraryLayout.manifestFolderName(kind: .lectureNotes, fileName: "LA notes.pdf") == "LA notes.pdf.ink")
        #expect(LibraryLayout.manifestFolderName(kind: .exampleSheet, fileName: "Sheet 3.pdf") == "Sheet 3.sheet")
        #expect(LibraryLayout.realNameForICloudPlaceholder(".Sheet 3.pdf.icloud") == "Sheet 3.pdf")
        #expect(LibraryLayout.realNameForICloudPlaceholder("Sheet 3.pdf") == nil)
    }

    @Test func reviewLogPath() {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        let date = c.date(from: DateComponents(year: 2026, month: 11, day: 22))!
        #expect(LibraryLayout.reviewLogPath(installID: "abc", date: date, calendar: c) == "Reviews/abc/2026-11.jsonl")
    }
}

@Suite struct ModelTests {
    @Test func addCoursesPicksDistinctColoursAndFolders() {
        var lib = LibraryManifest.makeNew()
        let a = lib.addCourse(name: "Linear Algebra", term: .michaelmas, lectures: 24)
        let b = lib.addCourse(name: "Linear Algebra", term: .michaelmas)
        #expect(a.colour != b.colour)
        #expect(a.folder == "Courses/Linear Algebra")
        #expect(b.folder == "Courses/Linear Algebra 2")
        #expect(lib.courses(in: .michaelmas).map(\.order) == [0, 1])
    }

    // JSON dates are ISO-8601 without fractional seconds, so use whole-second dates.
    let fixed = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func manifestRoundTrip() throws {
        var lib = LibraryManifest.makeNew(now: fixed)
        lib.addCourse(name: "Methods", term: .michaelmas)
        let data = try JSONCoding.encode(lib)
        #expect(try JSONCoding.decode(LibraryManifest.self, from: data) == lib)

        var doc = DocumentManifest.notebook(title: "Lecture 16 working", pageCount: 2, now: fixed)
        doc.pages.append(Page(background: .pdf(path: "Courses/Methods/Example sheets/Sheet 1.pdf", pageIndex: 0), question: 3))
        let docData = try JSONCoding.encode(doc)
        #expect(try JSONCoding.decode(DocumentManifest.self, from: docData) == doc)
    }

    @Test func cardLabels() {
        #expect(CardLabel.infer(fromFront: "Statement and Proof of the Cayley–Hamilton Theorem") == .theorem)
        #expect(CardLabel.infer(fromFront: "Definition of the Minimal Polynomial") == .definition)
        #expect(CardLabel.infer(fromFront: "Practice: Find the Green's function") == .practice)
        #expect(CardLabel.infer(fromFront: "Synthesis: When Is a Matrix Diagonalisable?") == .synthesis)
    }

    @Test func reviewLinesSkipCorruptTail() throws {
        let e1 = ReviewEntry(card: UUID(), t: Date(timeIntervalSince1970: 1_800_000_000), rating: .good, ms: 9000)
        var data = try JSONCoding.encodeLine(e1)
        data.append(contentsOf: Array(#"{"card":"half-writ"#.utf8))
        let entries = JSONCoding.decodeLines(ReviewEntry.self, from: data)
        #expect(entries == [e1])
    }
}
