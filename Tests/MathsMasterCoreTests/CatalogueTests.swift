import Foundation
import Testing
@testable import MathsMasterCore

/// The 2025–26 course lists (Faculty of Mathematics Schedules / lecture lists), the sidebar that
/// always shows the terms, and migration of libraries saved by the earlier catalogue.
@Suite struct CatalogueTests {
    @Test func noDuplicateIDsAndEveryCourseHasTermAndPart() {
        let names = CourseTemplate.all.map(\.id)
        #expect(Set(names).count == names.count)
        #expect(CourseTemplate.partIA.allSatisfy { $0.part == .partIA })
        #expect(CourseTemplate.partIB.allSatisfy { $0.part == .partIB })
        for t in CourseTemplate.all {
            #expect(!t.name.isEmpty)
            #expect(TermName.allCases.contains(t.term))
            #expect((t.lectures ?? 0) > 0, "\(t.name) has no lecture count")
        }
        // old names never collide with a current name or with each other
        let old = CourseTemplate.all.flatMap(\.renamedFrom)
        #expect(Set(old).count == old.count)
        #expect(Set(old).isDisjoint(with: names))
    }

    @Test func partIBMatchesTheOfficial2025_26List() {
        func names(_ term: TermName) -> Set<String> { Set(CourseTemplate.partIB.filter { $0.term == term }.map(\.name)) }
        #expect(names(.michaelmas) == ["Linear Algebra", "Analysis II", "Methods", "Quantum Mechanics", "Markov Chains"])
        #expect(names(.lent) == ["Groups, Rings and Modules", "Topological Spaces", "Complex Analysis", "Complex Methods",
                                 "Electromagnetism", "Fluid Dynamics", "Numerical Analysis", "Statistics"])
        #expect(names(.easter) == ["Variational Principles", "Optimisation", "Computational Projects"])
        // sixteen courses examined in Part IB, including Computational Projects
        #expect(CourseTemplate.partIB.count == 16)
        #expect(CourseTemplate.partIB.first { $0.name == "Methods" }?.lectures == 24)
        #expect(CourseTemplate.partIB.first { $0.name == "Markov Chains" }?.lectures == 12)
        #expect(CourseTemplate.partIB.first { $0.name == "Quantum Mechanics" }?.lectures == 16)
    }

    @Test func partIAMatchesTheOfficial2025_26List() {
        func names(_ term: TermName) -> Set<String> { Set(CourseTemplate.partIA.filter { $0.term == term }.map(\.name)) }
        #expect(names(.michaelmas) == ["Vectors and Matrices", "Groups", "Numbers and Sets", "Differential Equations", "Introduction to Mechanics"])
        #expect(names(.lent) == ["Analysis I", "Probability", "Vector Calculus", "Dynamics and Relativity"])
        #expect(names(.easter).isEmpty)
    }

    // MARK: Sidebar

    @Test func sidebarShowsAllTermsOfBothPartsWithNoCourses() {
        let manifest = LibraryManifest.makeNew()
        #expect(manifest.courses.isEmpty)
        for startYear in [2025, 2026, 2027] {
            let groups = SidebarLayout.partGroups(in: manifest, startYear: startYear)
            #expect(groups.map(\.part) == [.partIA, .partIB])
            for g in groups {
                #expect(g.sections.map(\.term) == [.michaelmas, .lent, .easter])
                #expect(g.sections.allSatisfy { $0.courses.isEmpty })
            }
        }
        // 2025–26 is not one of the library's own years yet it still shows, with the right calendar years
        let headers = SidebarLayout.partGroups(in: manifest, startYear: 2025).flatMap(\.sections).map(\.header)
        #expect(headers == [
            "Part IA · Michaelmas 2025", "Part IA · Lent 2026", "Part IA · Easter 2026",
            "Part IB · Michaelmas 2025", "Part IB · Lent 2026", "Part IB · Easter 2026",
        ])
        #expect(SidebarLayout.startYears(in: manifest) == [2025, 2026, 2027])
    }

    @Test func sidebarSectionIDsAreUnique() {
        let manifest = LibraryManifest.makeNew()
        let all = SidebarLayout.startYears(in: manifest).flatMap { SidebarLayout.partGroups(in: manifest, startYear: $0).flatMap(\.sections) }
        #expect(Set(all.map(\.id)).count == all.count)
    }

    @Test func coursesLandInTheirPartTermAndYear() {
        var manifest = LibraryManifest.makeNew()
        manifest.addCourse(name: "Vectors and Matrices", term: .michaelmas, startYear: 2025, part: .partIA)
        manifest.addCourse(name: "Linear Algebra", term: .michaelmas, startYear: 2025, part: .partIB)
        manifest.addCourse(name: "My own topic", term: .lent, startYear: 2025, part: .partIA)
        manifest.addCourse(name: "Statistics", term: .lent, startYear: 2026)
        let groups = SidebarLayout.partGroups(in: manifest, startYear: 2025)
        func courses(_ part: TriposPart, _ term: TermName) -> [String] {
            groups.first { $0.part == part }!.sections.first { $0.term == term }!.courses.map(\.name)
        }
        #expect(courses(.partIA, .michaelmas) == ["Vectors and Matrices"])
        #expect(courses(.partIB, .michaelmas) == ["Linear Algebra"])
        #expect(courses(.partIA, .lent) == ["My own topic"])
        #expect(courses(.partIB, .lent).isEmpty)  // Statistics is in 2026–27
        let next = SidebarLayout.partGroups(in: manifest, startYear: 2026)
        #expect(next.first { $0.part == .partIB }!.sections.first { $0.term == .lent }!.courses.map(\.name) == ["Statistics"])
        // a catalogue course picks its part up even when none is passed
        #expect(manifest.courses.first { $0.name == "Statistics" }?.part == .partIB)
    }

    @Test func archivedCoursesAreHidden() {
        var manifest = LibraryManifest.makeNew()
        var c = manifest.addCourse(name: "Probability", term: .lent, startYear: 2025, part: .partIA)
        c.archived = true
        manifest.updateCourse(c)
        let lent = SidebarLayout.partGroups(in: manifest, startYear: 2025)[0].sections[1]
        #expect(lent.courses.isEmpty)
    }

    @Test func defaultYearIsTheCurrentOneUnlessOnlyAnotherYearHasCourses() {
        var manifest = LibraryManifest.makeNew()
        let dec2026 = CalendarDate(year: 2026, month: 12, day: 8)
        #expect(SidebarLayout.defaultStartYear(in: manifest, today: dec2026) == 2026)
        #expect(SidebarLayout.defaultStartYear(in: manifest, today: CalendarDate(year: 2026, month: 8, day: 1)) == 2025)
        #expect(SidebarLayout.defaultStartYear(in: manifest, today: CalendarDate(year: 2020, month: 1, day: 1)) == 2025)
        // the owner's existing courses live in 2025–26: don't hide them behind an empty 2026–27
        manifest.addCourse(name: "Linear Algebra", term: .michaelmas, startYear: 2025)
        #expect(SidebarLayout.defaultStartYear(in: manifest, today: dec2026) == 2025)
        // once the current year has courses it wins
        manifest.addCourse(name: "Quantum Mechanics", term: .michaelmas, startYear: 2026)
        #expect(SidebarLayout.defaultStartYear(in: manifest, today: dec2026) == 2026)
    }

    // MARK: Migration

    private func legacyLibrary() -> LibraryManifest {
        var m = LibraryManifest.makeNew()
        let year = m.years[0]
        func legacy(_ name: String, _ term: TermName, order: Int) -> Course {
            Course(id: UUID(), name: name, yearID: year.id, term: term, colour: .indigo,
                   folder: "Courses/\(name)", lectures: 24, examDate: nil, order: order)
        }
        m.courses = [
            legacy("Linear Algebra", .michaelmas, order: 0),
            legacy("Quantum Mechanics", .michaelmas, order: 1),
            legacy("Algebra and Geometry", .lent, order: 0),
            legacy("Analysis and Topology", .michaelmas, order: 2),
            legacy("Dynamics and Relativity", .michaelmas, order: 3),
            legacy("My own thing", .lent, order: 1),
        ]
        return m
    }

    @Test func migrationRenamesAndKeepsIDsAndFolders() {
        var m = legacyLibrary()
        let before = m.courses
        let changed = m.migrateCatalogue()
        #expect(changed)
        #expect(m.courses.map(\.id) == before.map(\.id))
        #expect(m.courses.map(\.folder) == before.map(\.folder))
        #expect(m.courses.map(\.name) == ["Linear Algebra", "Quantum Mechanics", "Groups", "Analysis II", "Dynamics and Relativity", "My own thing"])
        #expect(m.courses[4].term == .lent)
        #expect(m.courses.map(\.part) == [.partIB, .partIB, .partIA, .partIB, .partIA, nil])
        #expect(m.courses[5].effectivePart == .partIB)
    }

    @Test func migrationIsIdempotent() {
        var m = legacyLibrary()
        _ = m.migrateCatalogue()
        let once = m
        let changedAgain = m.migrateCatalogue()
        #expect(!changedAgain)
        #expect(m == once)
    }

    @Test func migrationLeavesAnEditedTermAndAClashingNameAlone() {
        var m = legacyLibrary()
        // the owner already has a "Groups" course, so the legacy one must not be renamed into a duplicate
        m.addCourse(name: "Groups", term: .michaelmas, part: .partIA)
        // and moved Dynamics and Relativity to Easter on purpose
        m.courses[4].term = .easter
        _ = m.migrateCatalogue()
        #expect(m.courses.filter { $0.name == "Groups" }.count == 1)
        #expect(m.courses[2].name == "Algebra and Geometry")
        #expect(m.courses[4].term == .easter)
    }

    @Test func legacyNamesStillCountAsTheCatalogueCourse() throws {
        let groups = try #require(CourseTemplate.partIA.first { $0.name == "Groups" })
        #expect(groups.matches(courseName: "Algebra and Geometry"))
        #expect(groups.matches(courseName: "Groups"))
        #expect(!groups.matches(courseName: "Probability"))
        #expect(CourseTemplate.template(named: "Analysis and Topology")?.name == "Analysis II")
        #expect(CourseTemplate.template(named: "Nonexistent") == nil)
    }

    @Test func courseSavedWithoutPartStillDecodes() throws {
        var m = LibraryManifest.makeNew()
        let c = m.addCourse(name: "Custom", term: .lent)  // no part: encoded exactly as an old library had it
        #expect(c.part == nil)
        let data = try JSONCoding.encode(m)
        #expect(!String(decoding: data, as: UTF8.self).contains("\"part\""))
        let decoded = try JSONCoding.decode(LibraryManifest.self, from: data)
        #expect(decoded.courses.first?.part == nil)
        // and a part round-trips
        m.courses[0].part = .partIA
        let again = try JSONCoding.decode(LibraryManifest.self, from: try JSONCoding.encode(m))
        #expect(again.courses.first?.part == .partIA)
    }
}
