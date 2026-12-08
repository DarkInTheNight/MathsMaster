import Foundation

/// Tripos part a catalogue course belongs to.
enum TriposPart: String, CaseIterable, Hashable, Sendable {
    case partIA, partIB
    var displayName: String { self == .partIA ? "Part IA" : "Part IB" }
}

/// A starting list of Tripos courses for the "Add courses" sheet. Everything is editable.
/// The id is the course name and must stay stable (existing libraries match on it).
struct CourseTemplate: Hashable, Identifiable, Sendable {
    var id: String { name }
    var name: String
    var term: TermName
    var lectures: Int?
    var part: TriposPart = .partIB

    init(name: String, term: TermName, lectures: Int?, part: TriposPart = .partIB) {
        self.name = name
        self.term = term
        self.lectures = lectures
        self.part = part
    }

    static func catalogue(for part: TriposPart) -> [CourseTemplate] {
        part == .partIA ? partIA : partIB
    }

    static let all: [CourseTemplate] = partIA + partIB

    /// Part IA (from memory of the Schedules: terms and lecture counts are approximate;
    /// edit after adding). Part IA has no new lecture courses in Easter term.
    static let partIA: [CourseTemplate] = [
        CourseTemplate(name: "Numbers and Sets", term: .michaelmas, lectures: 24, part: .partIA),
        CourseTemplate(name: "Vectors and Matrices", term: .michaelmas, lectures: 24, part: .partIA),
        CourseTemplate(name: "Differential Equations", term: .michaelmas, lectures: 24, part: .partIA),
        CourseTemplate(name: "Dynamics and Relativity", term: .michaelmas, lectures: 24, part: .partIA),
        CourseTemplate(name: "Algebra and Geometry", term: .lent, lectures: 24, part: .partIA),
        CourseTemplate(name: "Analysis I", term: .lent, lectures: 24, part: .partIA),
        CourseTemplate(name: "Probability", term: .lent, lectures: 24, part: .partIA),
        CourseTemplate(name: "Vector Calculus", term: .lent, lectures: 24, part: .partIA),
    ]

    static let partIB: [CourseTemplate] = [
        CourseTemplate(name: "Linear Algebra", term: .michaelmas, lectures: 24),
        CourseTemplate(name: "Analysis and Topology", term: .michaelmas, lectures: 24),
        CourseTemplate(name: "Methods", term: .michaelmas, lectures: 24),
        CourseTemplate(name: "Quantum Mechanics", term: .michaelmas, lectures: 16),
        CourseTemplate(name: "Markov Chains", term: .michaelmas, lectures: 12),
        CourseTemplate(name: "Groups, Rings and Modules", term: .lent, lectures: 24),
        CourseTemplate(name: "Complex Analysis", term: .lent, lectures: 16),
        CourseTemplate(name: "Complex Methods", term: .lent, lectures: 16),
        CourseTemplate(name: "Geometry", term: .lent, lectures: 16),
        CourseTemplate(name: "Electromagnetism", term: .lent, lectures: 16),
        CourseTemplate(name: "Numerical Analysis", term: .lent, lectures: 16),
        CourseTemplate(name: "Statistics", term: .lent, lectures: 16),
        CourseTemplate(name: "Fluid Dynamics", term: .lent, lectures: 16),
        CourseTemplate(name: "Optimisation", term: .easter, lectures: 12),
        CourseTemplate(name: "Variational Principles", term: .easter, lectures: 12),
    ]
}
