import Foundation

/// Tripos part a catalogue course belongs to.
enum TriposPart: String, Codable, CaseIterable, Hashable, Sendable {
    case partIA, partIB, partII
    var displayName: String {
        switch self {
        case .partIA: return "Part IA"
        case .partIB: return "Part IB"
        case .partII: return "Part II"
        }
    }

    /// Short code used by the Tripos Past Paper Bank (`"IA"`, `"IB"`, `"II"`).
    var shortCode: String {
        switch self {
        case .partIA: return "IA"
        case .partIB: return "IB"
        case .partII: return "II"
        }
    }

    init?(shortCode: String) {
        let cleaned = shortCode
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .replacingOccurrences(of: "PART ", with: "")
        switch cleaned {
        case "IA": self = .partIA
        case "IB": self = .partIB
        case "II": self = .partII
        default: return nil
        }
    }
}

/// A starting list of Tripos courses for the "Add courses" sheet. Everything is editable.
/// The id is the course name and must stay stable (existing libraries match on it); a course that
/// was renamed in the official lists keeps working through `renamedFrom` / `LibraryManifest.migrateCatalogue()`.
struct CourseTemplate: Hashable, Identifiable, Sendable {
    var id: String { name }
    var name: String
    var term: TermName
    var lectures: Int?
    var part: TriposPart = .partIB
    /// Names this course had in earlier versions of the app's catalogue.
    var renamedFrom: [String] = []
    /// Term an earlier catalogue wrongly gave this course, so untouched copies can be corrected.
    var previousTerm: TermName? = nil

    init(name: String, term: TermName, lectures: Int?, part: TriposPart = .partIB,
         renamedFrom: [String] = [], previousTerm: TermName? = nil) {
        self.name = name
        self.term = term
        self.lectures = lectures
        self.part = part
        self.renamedFrom = renamedFrom
        self.previousTerm = previousTerm
    }

    static func catalogue(for part: TriposPart) -> [CourseTemplate] {
        switch part {
        case .partIA: return partIA
        case .partIB: return partIB
        case .partII: return partII
        }
    }

    static let all: [CourseTemplate] = partIA + partIB + partII

    /// The template for `name`, current or a legacy name from an earlier catalogue.
    static func template(named name: String) -> CourseTemplate? {
        all.first { $0.name == name } ?? all.first { $0.renamedFrom.contains(name) }
    }

    /// True if a course called `courseName` is this template (under its current or an old name).
    func matches(courseName: String) -> Bool {
        courseName == name || renamedFrom.contains(courseName)
    }

    /// Academic year the lists below describe.
    static let catalogueYear = "2025–26"

    // MARK: 2025–26 lists
    //
    // Source of truth, read on 2026-12-08 (Faculty of Mathematics, University of Cambridge):
    //  * Schedules of Lecture Courses and Form of Examinations for the Mathematical Tripos 2025-26
    //    (revised 26 Aug 2025), the per-course "N lectures, <Term>" headings:
    //    https://www.maths.cam.ac.uk/undergrad/files/schedules.pdf
    //    (the live file is now the 2026-27 edition; the 2025-26 edition is archived at
    //    https://web.archive.org/web/20251011044153/https://www.maths.cam.ac.uk/undergrad/files/schedules.pdf )
    //  * Part IA lecture list 2025-26 (last update 24 Sep 2025):
    //    https://www.maths.cam.ac.uk/undergrad/files/lecturelist/current/Part_IA.pdf
    //    archived: https://web.archive.org/web/20251118190542/https://www.maths.cam.ac.uk/undergrad/files/lecturelist/current/Part_IA.pdf
    //  * Part IB lecture list 2025-26 (last update 6 Oct 2025):
    //    https://www.maths.cam.ac.uk/undergrad/files/lecturelist/current/Part_IB.pdf
    //    archived: https://web.archive.org/web/20251011022255/https://www.maths.cam.ac.uk/undergrad/files/lecturelist/current/Part_IB.pdf
    //
    // 2026-27 differs only slightly: Part IB gains "Geometry" (12 lectures, Easter) and Part IA's
    // non-examinable course is called "Mechanics" in the Schedules. Not included here (2025-26 is the
    // owner's Part IB year); add it if the library moves on.

    /// Part IA, including the Easter-term Variational Principles and Optimisation.
    /// The optional, non-examinable "Introduction to Mechanics" is deliberately not offered (owner's decision);
    /// a library that already holds a course of that name keeps it, and it can be deleted like any other.
    static let partIA: [CourseTemplate] = [
        CourseTemplate(name: "Vectors and Matrices", term: .michaelmas, lectures: 24, part: .partIA),
        CourseTemplate(name: "Groups", term: .michaelmas, lectures: 24, part: .partIA, renamedFrom: ["Algebra and Geometry"]),
        CourseTemplate(name: "Numbers and Sets", term: .michaelmas, lectures: 24, part: .partIA),
        CourseTemplate(name: "Differential Equations", term: .michaelmas, lectures: 24, part: .partIA),
        CourseTemplate(name: "Analysis I", term: .lent, lectures: 24, part: .partIA),
        CourseTemplate(name: "Probability", term: .lent, lectures: 24, part: .partIA),
        CourseTemplate(name: "Vector Calculus", term: .lent, lectures: 24, part: .partIA),
        CourseTemplate(name: "Dynamics and Relativity", term: .lent, lectures: 24, part: .partIA, previousTerm: .michaelmas),
        CourseTemplate(name: "Variational Principles", term: .easter, lectures: 12, part: .partIA),
        CourseTemplate(name: "Optimisation", term: .easter, lectures: 12, part: .partIA),
    ]

    /// Part IB: no Easter-term lectures.
    static let partIB: [CourseTemplate] = [
        CourseTemplate(name: "Linear Algebra", term: .michaelmas, lectures: 24),
        CourseTemplate(name: "Analysis II", term: .michaelmas, lectures: 24, renamedFrom: ["Analysis and Topology"]),
        CourseTemplate(name: "Methods", term: .michaelmas, lectures: 24),
        CourseTemplate(name: "Quantum Mechanics", term: .michaelmas, lectures: 16),
        CourseTemplate(name: "Markov Chains", term: .michaelmas, lectures: 12),
        CourseTemplate(name: "Groups, Rings and Modules", term: .lent, lectures: 24),
        CourseTemplate(name: "Topological Spaces", term: .lent, lectures: 16),
        CourseTemplate(name: "Complex Analysis", term: .lent, lectures: 16),
        CourseTemplate(name: "Complex Methods", term: .lent, lectures: 16),
        CourseTemplate(name: "Electromagnetism", term: .lent, lectures: 16),
        CourseTemplate(name: "Fluid Dynamics", term: .lent, lectures: 16),
        CourseTemplate(name: "Numerical Analysis", term: .lent, lectures: 16),
        CourseTemplate(name: "Statistics", term: .lent, lectures: 16),
    ]

    /// Part II: the 10 C courses and 27 D courses of 2025–26 (Schedules "PART II" headings, terms and
    /// lecture counts; the Part II lecture list of 4 Mar 2026 agrees):
    /// https://web.archive.org/web/20260514131646/https://www.maths.cam.ac.uk/undergrad/files/lecturelist/current/Part_II.pdf
    /// There are no Easter-term Part II lectures. Titles are the Schedules' headings, except that the
    /// Part II "Numerical Analysis" is called "Numerical Analysis (Part II)" because the id (the name)
    /// must differ from the Part IB course of the same title.
    static let partII: [CourseTemplate] = [
        // Michaelmas
        CourseTemplate(name: "Number Theory", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Automata and Formal Languages", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Statistical Modelling", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Classical Dynamics", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Cosmology", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Graph Theory", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Galois Theory", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Representation Theory", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Algebraic Topology", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Linear Analysis", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Probability and Measure", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Principles of Statistics", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Stochastic Financial Models", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Asymptotic Methods", term: .michaelmas, lectures: 16, part: .partII),
        CourseTemplate(name: "Dynamical Systems", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Principles of Quantum Mechanics", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Electrodynamics", term: .michaelmas, lectures: 16, part: .partII),
        CourseTemplate(name: "Fluid Dynamics II", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Numerical Analysis (Part II)", term: .michaelmas, lectures: 24, part: .partII),
        // Lent
        CourseTemplate(name: "Topics in Analysis", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Coding and Cryptography", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Mathematical Biology", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Further Complex Methods", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Quantum Information and Computation", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Logic and Set Theory", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Number Fields", term: .lent, lectures: 16, part: .partII),
        CourseTemplate(name: "Analysis of Functions", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Riemann Surfaces", term: .lent, lectures: 16, part: .partII),
        CourseTemplate(name: "Algebraic Geometry", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Differential Geometry", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Applied Probability", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Mathematics of Machine Learning", term: .lent, lectures: 16, part: .partII),
        CourseTemplate(name: "Integrable Systems", term: .lent, lectures: 16, part: .partII),
        CourseTemplate(name: "Applications of Quantum Mechanics", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Statistical Physics", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "General Relativity", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Waves", term: .lent, lectures: 24, part: .partII),
    ]
}

extension Course {
    /// The Tripos part this course belongs to, if known: the stored one, else the catalogue's.
    /// nil for custom courses saved before the `part` field existed.
    var knownPart: TriposPart? {
        part ?? CourseTemplate.template(named: name)?.part
    }
}

extension LibraryManifest {
    /// Version of the catalogue/year-part layout this code writes (`catalogueVersion`).
    static let currentCatalogueVersion = 4

    /// Brings courses saved by an earlier version up to date. Idempotent; returns true if anything
    /// changed (then save). Ids and folders are never touched.
    ///  * Renamed catalogue courses get their official name ("Algebra and Geometry" → "Groups").
    ///  * A wrongly-termed, untouched course gets the right term.
    ///  * `part` is filled in (catalogue part, else the part of the year the course sits in).
    ///  * Once (catalogueVersion < 3): Variational Principles and Optimisation saved as Part IB
    ///    (they were listed there before v0.5) become Part IA courses.
    ///  * Once (catalogueVersion < 3): a course whose part differs from the part of its academic
    ///    year moves to the year that part is mapped to, so it shows under the right year.
    ///  * Once (catalogueVersion < 4): a course pointing at an academic year that no longer exists
    ///    (so it appears in no sidebar section) is moved to the year its part is mapped to.
    ///    Nothing is deleted; ids and folders never change. Courses merely sitting in another
    ///    part's year are left alone: they show under "Other courses in this year".
    @discardableResult
    mutating func migrateCatalogue() -> Bool {
        var changed = false
        for i in courses.indices {
            let current = courses[i].name
            if let template = CourseTemplate.template(named: current) {
                if current != template.name,
                   !courses.contains(where: { $0.name == template.name && !$0.archived }) {
                    courses[i].name = template.name
                    changed = true
                }
                if courses[i].name == template.name, let old = template.previousTerm, courses[i].term == old {
                    courses[i].term = template.term
                    changed = true
                }
            }
            if courses[i].part == nil {
                let inYear = year(id: courses[i].yearID)?.startYear.flatMap { part(forStartYear: $0) }
                if let p = CourseTemplate.template(named: courses[i].name)?.part ?? inYear {
                    courses[i].part = p
                    changed = true
                }
            }
        }
        if (catalogueVersion ?? 1) < 3 {
            for i in courses.indices where courses[i].part == .partIB
                && ["Variational Principles", "Optimisation"].contains(courses[i].name) {
                courses[i].part = .partIA
            }
            relocateCoursesToTheirPartYear()
        }
        if (catalogueVersion ?? 1) < 4 {
            repairOrphanedCourses()
        }
        if (catalogueVersion ?? 1) < Self.currentCatalogueVersion {
            catalogueVersion = Self.currentCatalogueVersion
            changed = true
        }
        return changed
    }

    /// A course whose `yearID` matches no academic year is in no sidebar section at all. Gives it the
    /// year its part is mapped to (else the current year).
    mutating func repairOrphanedCourses() {
        for i in courses.indices where year(id: courses[i].yearID) == nil {
            let target = courses[i].knownPart.flatMap { startYear(for: $0) }.flatMap { ensureYear(startYear: $0) } ?? currentYear
            if let target { courses[i].yearID = target.id }
        }
    }

    /// Moves every course whose part differs from the part of its academic year to the year that
    /// part is mapped to, so it shows in the sidebar section of the right year.
    mutating func relocateCoursesToTheirPartYear() {
        for i in courses.indices {
            guard let p = courses[i].part,
                  let currentStart = year(id: courses[i].yearID)?.startYear,
                  let yearPart = part(forStartYear: currentStart), yearPart != p,
                  let target = startYear(for: p),
                  let targetYear = ensureYear(startYear: target) else { continue }
            courses[i].yearID = targetYear.id
        }
    }
}
