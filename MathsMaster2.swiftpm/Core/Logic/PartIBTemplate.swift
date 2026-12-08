import Foundation

/// Tripos part a catalogue course belongs to.
enum TriposPart: String, CaseIterable, Hashable, Sendable {
    case partIB, partII
    var displayName: String { self == .partIB ? "Part IB" : "Part II" }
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
        part == .partIB ? partIB : partII
    }

    static let all: [CourseTemplate] = partIB + partII

    /// Part II (from memory of recent Schedules: terms and lecture counts are approximate and
    /// change year to year; check the Faculty's course list and edit after adding).
    static let partII: [CourseTemplate] = [
        // Michaelmas
        CourseTemplate(name: "Algebraic Topology", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Linear Analysis", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Number Theory", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Representation Theory", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Logic and Set Theory", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Coding and Cryptography", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Probability and Measure", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Applied Probability", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Principles of Statistics", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Stochastic Financial Models", term: .michaelmas, lectures: 16, part: .partII),
        CourseTemplate(name: "Principles of Quantum Mechanics", term: .michaelmas, lectures: 24, part: .partII),
        CourseTemplate(name: "Statistical Physics", term: .michaelmas, lectures: 16, part: .partII),
        CourseTemplate(name: "Electrodynamics", term: .michaelmas, lectures: 16, part: .partII),
        CourseTemplate(name: "Dynamical Systems", term: .michaelmas, lectures: 16, part: .partII),
        CourseTemplate(name: "Asymptotic Methods", term: .michaelmas, lectures: 16, part: .partII),
        CourseTemplate(name: "Classical Dynamics", term: .michaelmas, lectures: 16, part: .partII),
        CourseTemplate(name: "Cosmology", term: .michaelmas, lectures: 16, part: .partII),
        // Lent
        CourseTemplate(name: "Galois Theory", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Algebraic Geometry", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Differential Geometry", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Riemann Surfaces", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Topics in Analysis", term: .lent, lectures: 16, part: .partII),
        CourseTemplate(name: "Graph Theory", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Automata and Formal Languages", term: .lent, lectures: 16, part: .partII),
        CourseTemplate(name: "Statistical Modelling", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Mathematics of Operations Research", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Applications of Quantum Mechanics", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Quantum Information and Computation", term: .lent, lectures: 16, part: .partII),
        CourseTemplate(name: "General Relativity", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Fluid Dynamics II", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Waves", term: .lent, lectures: 16, part: .partII),
        CourseTemplate(name: "Integrable Systems", term: .lent, lectures: 16, part: .partII),
        CourseTemplate(name: "Partial Differential Equations", term: .lent, lectures: 24, part: .partII),
        CourseTemplate(name: "Numerical Analysis II", term: .lent, lectures: 16, part: .partII),
        // Easter (Part II has few Easter lectures; mostly revision)
        CourseTemplate(name: "Optimization and Control", term: .easter, lectures: 16, part: .partII),
        CourseTemplate(name: "Mathematical Biology", term: .easter, lectures: 16, part: .partII),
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
