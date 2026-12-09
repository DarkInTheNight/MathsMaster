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
        #expect(CourseTemplate.partII.allSatisfy { $0.part == .partII })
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
        #expect(names(.easter).isEmpty)
        #expect(CourseTemplate.partIB.count == 13)
        #expect(!CourseTemplate.all.contains { $0.name == "Computational Projects" })
        #expect(CourseTemplate.partIB.first { $0.name == "Methods" }?.lectures == 24)
        #expect(CourseTemplate.partIB.first { $0.name == "Markov Chains" }?.lectures == 12)
        #expect(CourseTemplate.partIB.first { $0.name == "Quantum Mechanics" }?.lectures == 16)
    }

    @Test func partIAMatchesTheOfficial2025_26List() {
        func names(_ term: TermName) -> Set<String> { Set(CourseTemplate.partIA.filter { $0.term == term }.map(\.name)) }
        #expect(names(.michaelmas) == ["Vectors and Matrices", "Groups", "Numbers and Sets", "Differential Equations"])
        #expect(names(.lent) == ["Analysis I", "Probability", "Vector Calculus", "Dynamics and Relativity"])
        #expect(names(.easter) == ["Variational Principles", "Optimisation"])
    }

    @Test func partIIMatchesTheOfficial2025_26List() {
        func names(_ term: TermName) -> Set<String> { Set(CourseTemplate.partII.filter { $0.term == term }.map(\.name)) }
        // 10 C courses + 27 D courses
        #expect(CourseTemplate.partII.count == 37)
        #expect(names(.easter).isEmpty)
        #expect(names(.michaelmas).count == 19)
        #expect(names(.lent).count == 18)
        #expect(names(.michaelmas).isSuperset(of: ["Number Theory", "Algebraic Topology", "Probability and Measure", "Fluid Dynamics II"]))
        #expect(names(.lent).isSuperset(of: ["Topics in Analysis", "Algebraic Geometry", "General Relativity", "Waves", "Quantum Information and Computation"]))
        // the 16-lecture courses: Number Fields, Riemann Surfaces, Maths of ML, Integrable Systems, Asymptotic Methods, Electrodynamics
        let sixteen = Set(CourseTemplate.partII.filter { $0.lectures == 16 }.map(\.name))
        #expect(sixteen == ["Number Fields", "Riemann Surfaces", "Mathematics of Machine Learning", "Integrable Systems", "Asymptotic Methods", "Electrodynamics"])
        #expect(CourseTemplate.partII.filter { $0.lectures == 24 }.count == 31)
        // Part II "Numerical Analysis" must not collide with the Part IB id
        #expect(CourseTemplate.template(named: "Numerical Analysis")?.part == .partIB)
    }

    // MARK: Year → part mapping

    @Test func defaultMappingIsIA_IB_IIForTheOwnersYears() {
        let m = LibraryManifest.makeNew()
        #expect(m.part(forStartYear: 2025) == .partIA)
        #expect(m.part(forStartYear: 2026) == .partIB)
        #expect(m.part(forStartYear: 2027) == .partII)
        #expect(m.part(forStartYear: 2040) == nil)
        #expect(m.startYear(for: .partIB) == 2026)
    }

    @Test func settingAPartSwapsSoEachPartIsTakenOnce() {
        var m = LibraryManifest.makeNew()
        m.setPart(.partIB, forStartYear: 2025)  // 2025 was IA, 2026 had IB
        #expect(m.part(forStartYear: 2025) == .partIB)
        #expect(m.part(forStartYear: 2026) == .partIA)
        #expect(m.part(forStartYear: 2027) == .partII)
        let parts = m.mappedStartYears.compactMap { m.part(forStartYear: $0) }
        #expect(Set(parts).count == parts.count)
    }

    @Test func mappingRoundTripsThroughJSON() throws {
        var m = LibraryManifest.makeNew()
        m.setPart(.partII, forStartYear: 2026)
        let back = try JSONCoding.decode(LibraryManifest.self, from: try JSONCoding.encode(m))
        #expect(back.part(forStartYear: 2026) == .partII)
        #expect(back.part(forStartYear: 2027) == .partIB)
        // an old library.json has no mapping at all and falls back to the defaults
        let old = LibraryManifest.makeNew()
        #expect(old.yearParts == nil && old.part(forStartYear: 2026) == .partIB)
    }

    // MARK: Sidebar

    @Test func eachYearShowsOnlyItsOwnPartWithAllThreeTermsAndNoCourses() {
        let manifest = LibraryManifest.makeNew()
        #expect(manifest.courses.isEmpty)
        let expected: [Int: (TriposPart, String)] = [
            2025: (.partIA, "2025"), 2026: (.partIB, "2026"), 2027: (.partII, "2027"),
        ]
        for (startYear, (part, calendar)) in expected {
            let y = SidebarLayout.year(in: manifest, startYear: startYear)
            #expect(y.part == part)
            #expect(y.sections.map(\.term) == (part == .partIA ? [.michaelmas, .lent, .easter] : [.michaelmas, .lent]))
            #expect(y.sections.allSatisfy { $0.courses.isEmpty && $0.part == part })
            #expect(y.sections[0].header == "\(part.displayName) · Michaelmas \(calendar)")
            #expect(y.otherCourses.isEmpty)
        }
        let headers = SidebarLayout.year(in: manifest, startYear: 2025).sections.map(\.header)
        #expect(headers == ["Part IA · Michaelmas 2025", "Part IA · Lent 2026", "Part IA · Easter 2026"])
        #expect(SidebarLayout.startYears(in: manifest) == [2025, 2026, 2027])
        #expect(SidebarLayout.yearLabel(startYear: 2027, in: manifest) == "2027–28 · Part II")
    }

    @Test func sidebarSectionIDsAreUnique() {
        let manifest = LibraryManifest.makeNew()
        let all = SidebarLayout.startYears(in: manifest).flatMap { SidebarLayout.year(in: manifest, startYear: $0).sections }
        #expect(Set(all.map(\.id)).count == all.count)
    }

    @Test func coursesShowOnlyUnderTheirOwnYear() {
        var manifest = LibraryManifest.makeNew()
        manifest.addCourse(name: "Vectors and Matrices", term: .michaelmas, startYear: 2025)
        manifest.addCourse(name: "Linear Algebra", term: .michaelmas, startYear: 2026)
        manifest.addCourse(name: "Number Theory", term: .michaelmas, startYear: 2027)
        manifest.addCourse(name: "My own topic", term: .lent, startYear: 2026, part: .partIB)
        func names(_ startYear: Int, _ term: TermName) -> [String] {
            SidebarLayout.year(in: manifest, startYear: startYear).sections.first { $0.term == term }!.courses.map(\.name)
        }
        #expect(names(2025, .michaelmas) == ["Vectors and Matrices"])
        #expect(names(2026, .michaelmas) == ["Linear Algebra"])
        #expect(names(2027, .michaelmas) == ["Number Theory"])
        #expect(names(2026, .lent) == ["My own topic"])
        #expect(names(2025, .lent).isEmpty && names(2027, .lent).isEmpty)
    }

    @Test func aCourseOfAnotherPartIsNeverHidden() {
        var manifest = LibraryManifest.makeNew()
        manifest.addCourse(name: "Linear Algebra", term: .michaelmas, startYear: 2025)  // an IB course in the IA year
        let y = SidebarLayout.year(in: manifest, startYear: 2025)
        #expect(y.sections.allSatisfy { $0.courses.isEmpty })
        #expect(y.otherCourses.map(\.name) == ["Linear Algebra"])
        // a custom course with no part takes the year's part rather than being "other"
        var m2 = LibraryManifest.makeNew()
        m2.addCourse(name: "My own topic", term: .lent, startYear: 2025)
        let y2 = SidebarLayout.year(in: m2, startYear: 2025)
        #expect(y2.sections[1].courses.map(\.name) == ["My own topic"])
        #expect(y2.otherCourses.isEmpty)
    }

    @Test func changingTheMappingMovesTheYearsPartNotTheCourses() {
        var manifest = LibraryManifest.makeNew()
        manifest.addCourse(name: "Linear Algebra", term: .michaelmas, startYear: 2026)
        manifest.setPart(.partIA, forStartYear: 2026)   // 2026 is now IA, 2025 is IB
        let y = SidebarLayout.year(in: manifest, startYear: 2026)
        #expect(y.part == .partIA)
        #expect(y.otherCourses.map(\.name) == ["Linear Algebra"])  // kept, not lost
    }

    @Test func archivedCoursesAreHidden() {
        var manifest = LibraryManifest.makeNew()
        var c = manifest.addCourse(name: "Probability", term: .lent, startYear: 2025)
        c.archived = true
        manifest.updateCourse(c)
        #expect(SidebarLayout.year(in: manifest, startYear: 2025).sections[1].courses.isEmpty)
    }

    @Test func currentYearComesFromTodaysDate() {
        let manifest = LibraryManifest.makeNew()
        #expect(SidebarLayout.currentStartYear(in: manifest, today: CalendarDate(year: 2026, month: 12, day: 8)) == 2026)
        #expect(SidebarLayout.currentStartYear(in: manifest, today: CalendarDate(year: 2026, month: 8, day: 1)) == 2025)
        #expect(SidebarLayout.currentStartYear(in: manifest, today: CalendarDate(year: 2027, month: 10, day: 6)) == 2027)
        #expect(SidebarLayout.currentStartYear(in: manifest, today: CalendarDate(year: 2020, month: 1, day: 1)) == 2025)
        // courses elsewhere don't change it
        var m2 = manifest
        m2.addCourse(name: "Vectors and Matrices", term: .michaelmas, startYear: 2025)
        #expect(SidebarLayout.currentStartYear(in: m2, today: CalendarDate(year: 2026, month: 12, day: 8)) == 2026)
    }

    // MARK: Migration

    /// A v0.2 library as the owner has it: everything in the year the library was made with.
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
        #expect(m.courses.map(\.part) == [.partIB, .partIB, .partIA, .partIB, .partIA, .partIB])
    }

    @Test func migrationKeepsTheOwnersIBCoursesInTheirIBYearAndMovesIAOnesToIA() {
        var m = legacyLibrary()   // all sit in 2026–27 = Part IB
        _ = m.migrateCatalogue()
        func startYear(_ name: String) -> Int? { m.courses.first { $0.name == name }.flatMap { m.year(id: $0.yearID)?.startYear } }
        #expect(startYear("Linear Algebra") == 2026)
        #expect(startYear("Quantum Mechanics") == 2026)
        #expect(startYear("My own thing") == 2026)
        #expect(startYear("Groups") == 2025)
        #expect(startYear("Dynamics and Relativity") == 2025)
        // and they appear in the right sidebar year
        let ia = SidebarLayout.year(in: m, startYear: 2025)
        #expect(Set(ia.sections.flatMap(\.courses).map(\.name)) == ["Groups", "Dynamics and Relativity"])
        let ib = SidebarLayout.year(in: m, startYear: 2026)
        #expect(Set(ib.sections.flatMap(\.courses).map(\.name)) == ["Linear Algebra", "Quantum Mechanics", "Analysis II", "My own thing"])
    }

    @Test func ibCoursesAddedToTheIAYearByTheV02DefaultMoveToIB() {
        // v0.2's Add sheet defaulted to 2025–26 for everything
        var m = LibraryManifest.makeNew()
        _ = m.addCourse(name: "Linear Algebra", term: .michaelmas, startYear: 2025)
        _ = m.addCourse(name: "Quantum Mechanics", term: .michaelmas, startYear: 2025)
        for i in m.courses.indices { m.courses[i].part = nil }
        _ = m.migrateCatalogue()
        for c in m.courses { #expect(m.year(id: c.yearID)?.startYear == 2026) }
        #expect(SidebarLayout.year(in: m, startYear: 2025).otherCourses.isEmpty)
    }

    @Test func savedVPOAndOptimisationInPartIBMoveToPartIA() {
        var m = LibraryManifest.makeNew()
        _ = m.addCourse(name: "Variational Principles", term: .easter, startYear: 2026)
        _ = m.addCourse(name: "Optimisation", term: .easter, startYear: 2026)
        _ = m.addCourse(name: "Linear Algebra", term: .michaelmas, startYear: 2026)
        for i in m.courses.indices { m.courses[i].part = .partIB }
        m.catalogueVersion = 2
        let changed = m.migrateCatalogue()
        #expect(changed)
        for c in m.courses where c.name != "Linear Algebra" {
            #expect(c.part == .partIA)
            #expect(m.year(id: c.yearID)?.startYear == 2025)
        }
        let la = m.courses.first { $0.name == "Linear Algebra" }!
        #expect(la.part == .partIB)
        #expect(m.year(id: la.yearID)?.startYear == 2026)
        let again = m.migrateCatalogue()
        #expect(!again)
    }

    @Test func migrationIsIdempotentAndLeavesLaterMappingChangesAlone() {
        var m = legacyLibrary()
        _ = m.migrateCatalogue()
        let once = m
        let changedAgain = m.migrateCatalogue()
        #expect(!changedAgain)
        #expect(m == once)
        #expect(m.catalogueVersion == LibraryManifest.currentCatalogueVersion)
        // a mapping change after migration doesn't re-home courses on the next open
        m.setPart(.partIA, forStartYear: 2026)
        let again = m.migrateCatalogue()
        #expect(!again)
        #expect(m.courses == once.courses)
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

    // MARK: Adding a batch of courses to a term (v0.5 bug: only some of them appeared)

    private func listed(_ m: LibraryManifest, _ startYear: Int, _ term: TermName) -> [String] {
        SidebarLayout.year(in: m, startYear: startYear).sections.first { $0.term == term }!.courses.map(\.name)
    }

    @Test func sixCoursesAddedToLent2027AllAppearInThatTerm() {
        var m = LibraryManifest.makeNew()
        let lent = CourseTemplate.partIB.filter { $0.term == .lent }
        let six = Array(lent.prefix(6))
        let added = m.addCourses(from: six, startYear: 2026)
        #expect(added.count == 6)
        #expect(Set(listed(m, 2026, .lent)) == Set(six.map(\.name)))
        #expect(SidebarLayout.year(in: m, startYear: 2026).sections.first { $0.term == .lent }!.header == "Part IB · Lent 2027")
        #expect(SidebarLayout.year(in: m, startYear: 2026).otherCourses.isEmpty)
        // all eight, and again: nothing is added twice
        m.addCourses(from: lent, startYear: 2026)
        m.addCourses(from: lent, startYear: 2026)
        #expect(listed(m, 2026, .lent).count == 8)
    }

    @Test func fourCoursesAddedToPartIALent2026AllAppear() {
        var m = LibraryManifest.makeNew()
        let lent = CourseTemplate.partIA.filter { $0.term == .lent }
        let added = m.addCourses(from: lent, startYear: 2025)
        #expect(added.count == 4)
        #expect(Set(listed(m, 2025, .lent)) == Set(lent.map(\.name)))
        #expect(SidebarLayout.year(in: m, startYear: 2025).otherCourses.isEmpty)
    }

    @Test func aCourseAlreadyInAnotherYearDoesNotBlockAddingItToThisOne() {
        // the same title in a different year used to make "Add courses" skip it silently
        var m = LibraryManifest.makeNew()
        m.addCourse(name: "Probability", term: .lent, startYear: 2026, part: .partIA)   // stray, in the Part IB year
        m.addCourse(name: "Statistics", term: .lent, startYear: 2025, part: .partIB)    // stray, in the Part IA year
        let ia = m.addCourses(from: CourseTemplate.partIA.filter { $0.term == .lent }, startYear: 2025)
        let ib = m.addCourses(from: CourseTemplate.partIB.filter { $0.term == .lent }, startYear: 2026)
        #expect(ia.count == 4)
        #expect(ib.count == 8)
        #expect(listed(m, 2025, .lent).count == 4)
        #expect(listed(m, 2026, .lent).count == 8)
        #expect(m.hasCourse(matching: CourseTemplate.template(named: "Probability")!, startYear: 2025))
        #expect(!m.hasCourse(matching: CourseTemplate.template(named: "Analysis I")!, startYear: 2026))
    }

    @Test func oneAtATimeAndBatchGiveTheSameResult() {
        var batch = LibraryManifest.makeNew()
        var single = LibraryManifest.makeNew()
        let lent = CourseTemplate.partIB.filter { $0.term == .lent }
        batch.addCourses(from: lent, startYear: 2026)
        for t in lent { single.addCourses(from: [t], startYear: 2026) }
        #expect(Set(listed(batch, 2026, .lent)) == Set(listed(single, 2026, .lent)))
        #expect(Set(batch.courses.map(\.folder)).count == batch.courses.count)
        #expect(Set(batch.courses.map(\.id)).count == batch.courses.count)
    }

    @Test func sameTitleInDifferentTermsOrYearsKeepsEveryCourse() {
        var m = LibraryManifest.makeNew()
        m.addCourse(name: "Revision", term: .michaelmas, startYear: 2026, part: .partIB)
        m.addCourse(name: "Revision", term: .lent, startYear: 2026, part: .partIB)
        m.addCourse(name: "Revision", term: .lent, startYear: 2025, part: .partIA)
        #expect(listed(m, 2026, .michaelmas) == ["Revision"])
        #expect(listed(m, 2026, .lent) == ["Revision"])
        #expect(listed(m, 2025, .lent) == ["Revision"])
        #expect(Set(m.courses.map(\.folder)).count == 3)
    }

    @Test func aCourseWhoseYearWasLostIsRepairedNotDeleted() {
        var m = LibraryManifest.makeNew()
        m.addCourses(from: CourseTemplate.partIB.filter { $0.term == .lent }, startYear: 2026)
        let lost = m.courses[1]
        m.courses[1].yearID = UUID()   // points at no academic year: in no sidebar section
        #expect(listed(m, 2026, .lent).count == 7)
        m.catalogueVersion = 3
        let changed = m.migrateCatalogue()
        #expect(changed)
        #expect(listed(m, 2026, .lent).count == 8)
        let fixed = m.courses.first { $0.id == lost.id }!
        #expect(fixed.folder == lost.folder && fixed.name == lost.name)
        let again = m.migrateCatalogue()
        #expect(!again)
    }
}
