import Foundation

/// Tripos part a catalogue course belongs to.
enum TriposPart: String, Codable, CaseIterable, Hashable, Sendable {
    case partIA, partIB
    var displayName: String { self == .partIA ? "Part IA" : "Part IB" }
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
        part == .partIA ? partIA : partIB
    }

    static let all: [CourseTemplate] = partIA + partIB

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

    /// Part IA. Only these are examined in Part IA; Easter-term lectures attended in the first year
    /// (Optimisation, Variational Principles, Computational Projects) are examined in Part IB and listed there.
    static let partIA: [CourseTemplate] = [
        CourseTemplate(name: "Vectors and Matrices", term: .michaelmas, lectures: 24, part: .partIA),
        CourseTemplate(name: "Groups", term: .michaelmas, lectures: 24, part: .partIA, renamedFrom: ["Algebra and Geometry"]),
        CourseTemplate(name: "Numbers and Sets", term: .michaelmas, lectures: 24, part: .partIA),
        CourseTemplate(name: "Differential Equations", term: .michaelmas, lectures: 24, part: .partIA),
        // Non-examinable (lecture list: "Introduction to Mechanics", ten lectures; Schedules: "Mechanics").
        CourseTemplate(name: "Introduction to Mechanics", term: .michaelmas, lectures: 10, part: .partIA),
        CourseTemplate(name: "Analysis I", term: .lent, lectures: 24, part: .partIA),
        CourseTemplate(name: "Probability", term: .lent, lectures: 24, part: .partIA),
        CourseTemplate(name: "Vector Calculus", term: .lent, lectures: 24, part: .partIA),
        CourseTemplate(name: "Dynamics and Relativity", term: .lent, lectures: 24, part: .partIA, previousTerm: .michaelmas),
    ]

    /// Part IB: the sixteen courses examined in Part IB, including Computational Projects.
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
        CourseTemplate(name: "Variational Principles", term: .easter, lectures: 12),
        CourseTemplate(name: "Optimisation", term: .easter, lectures: 12),
        CourseTemplate(name: "Computational Projects", term: .easter, lectures: 8),
    ]
}

extension Course {
    /// The Tripos part for sidebar grouping: the stored one, else from the catalogue, else Part IB
    /// (the owner's part) for custom courses that predate the `part` field.
    var effectivePart: TriposPart {
        part ?? CourseTemplate.template(named: name)?.part ?? .partIB
    }
}

extension LibraryManifest {
    /// Brings courses saved by an earlier catalogue up to date: renamed courses get their new
    /// official name (folder and id untouched), a wrongly-termed untouched course gets the right
    /// term, and `part` is filled in. Idempotent; returns true if anything changed (then save).
    @discardableResult
    mutating func migrateCatalogue() -> Bool {
        var changed = false
        for i in courses.indices {
            let current = courses[i].name
            guard let template = CourseTemplate.template(named: current) else { continue }
            if current != template.name,
               !courses.contains(where: { $0.name == template.name && !$0.archived }) {
                courses[i].name = template.name
                changed = true
            }
            if courses[i].name == template.name {
                if let old = template.previousTerm, courses[i].term == old {
                    courses[i].term = template.term
                    changed = true
                }
            }
            if courses[i].part == nil {
                courses[i].part = template.part
                changed = true
            }
        }
        return changed
    }
}
