import Foundation

/// `library.json` at the root of the library folder: the list of years, terms and courses.
struct LibraryManifest: Codable, Hashable, Sendable {
    static let currentSchema = 1

    var schemaVersion: Int = LibraryManifest.currentSchema
    var libraryID: UUID
    var name: String
    var years: [AcademicYear]
    var courses: [Course]
    var createdAt: Date
    /// Which Tripos part is taken in each academic year, keyed by the year Michaelmas starts
    /// ("2025" = 2025–26). nil/missing years use `LibraryManifest.defaultPartByStartYear`.
    /// String keys because JSON objects can't have integer keys.
    var yearParts: [String: TriposPart]? = nil
    /// Layout version of the course catalogue / year-part data (see `migrateCatalogue`). nil = 1.
    var catalogueVersion: Int? = nil
    /// Last modification timestamp for iCloud conflict merging (nil in older manifests).
    var updatedAt: Date? = nil

    /// The year that contains `day` (or the latest year that started before it, else the first).
    func year(containing day: CalendarDate) -> AcademicYear? {
        let sorted = years.sorted { ($0.firstDay ?? .distantPast) < ($1.firstDay ?? .distantPast) }
        return sorted.last { ($0.firstDay ?? .distantPast) <= day } ?? sorted.first
    }

    /// The year the sidebar and Today treat as current: the one containing today.
    var currentYear: AcademicYear? { year(containing: CalendarDate(Date())) ?? years.last }

    func year(id: UUID) -> AcademicYear? { years.first { $0.id == id } }

    /// Adds the standard year starting in `startYear` (Michaelmas) if absent; returns it.
    @discardableResult
    mutating func ensureYear(startYear: Int) -> AcademicYear? {
        if let existing = years.first(where: { $0.startYear == startYear }) { return existing }
        guard let year = AcademicYear.standard(startYear: startYear) else { return nil }
        years.append(year)
        years.sort { ($0.firstDay ?? .distantPast) < ($1.firstDay ?? .distantPast) }
        return year
    }

    func courses(in term: TermName, yearID: UUID? = nil) -> [Course] {
        courses
            .filter { $0.term == term && !$0.archived && (yearID == nil || $0.yearID == yearID) }
            .sorted { ($0.order, $0.name) < ($1.order, $1.name) }
    }

    func course(_ id: UUID) -> Course? { courses.first { $0.id == id } }

    /// A fresh library with one academic year and its three terms.
    static func makeNew(name: String = "MathsMaster", year: AcademicYear = .partIB2026, now: Date = Date()) -> LibraryManifest {
        LibraryManifest(libraryID: UUID(), name: name, years: [year], courses: [], createdAt: now)
    }
}

struct AcademicYear: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var terms: [Term]

    func term(_ name: TermName) -> Term? { terms.first { $0.name == name } }

    /// Year in which Michaelmas starts, e.g. 2026 for 2026–27.
    var startYear: Int? { term(.michaelmas)?.start.year ?? terms.map(\.start.year).min() }
    var firstDay: CalendarDate? { terms.map(\.start).min() }

    /// "2026–27"
    static func label(startYear: Int) -> String { "\(startYear)–\(String(format: "%02d", (startYear + 1) % 100))" }

    /// A year from the built-in Full Term table (`CambridgeCalendar.knownTerms`), nil if not covered.
    static func standard(startYear: Int, name: String? = nil) -> AcademicYear? {
        guard let terms = CambridgeCalendar.knownTerms[startYear] else { return nil }
        return AcademicYear(id: UUID(), name: name ?? label(startYear: startYear), terms: terms)
    }

    /// Part IB 2026–27 with Full Term dates (editable in Settings).
    static var partIB2026: AcademicYear { standard(startYear: 2026, name: "Part IB 2026–27")! }
}

enum TermName: String, Codable, CaseIterable, Hashable, Sendable {
    case michaelmas, lent, easter

    var displayName: String {
        switch self {
        case .michaelmas: return "Michaelmas"
        case .lent: return "Lent"
        case .easter: return "Easter"
        }
    }
}

/// Full Term dates (Cambridge Full Term starts on a Tuesday).
struct Term: Codable, Hashable, Sendable {
    var name: TermName
    var start: CalendarDate
    var end: CalendarDate
}

struct Course: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var yearID: UUID
    var term: TermName
    var colour: CourseColour
    /// Folder relative to the library root, e.g. "Courses/Linear Algebra".
    var folder: String
    var lectures: Int?
    var examDate: CalendarDate?
    var order: Int
    var archived: Bool = false
    /// Tripos part, for sidebar grouping. nil in libraries saved before v0.3 (see `knownPart`).
    var part: TriposPart? = nil
    /// Last modification timestamp for iCloud conflict merging (nil in older manifests).
    var updatedAt: Date? = nil
}

/// The 12 course colours (design plan §6.3). Hex values are sRGB.
enum CourseColour: String, Codable, CaseIterable, Hashable, Sendable {
    case indigo, teal, amber, coral, violet, sky, green, rose, slate, orange, olive, plum

    var hex: UInt32 {
        switch self {
        case .indigo: return 0x5B6CF0
        case .teal: return 0x1F9E8F
        case .amber: return 0xD69A00
        case .coral: return 0xE0645A
        case .violet: return 0x9A5BD8
        case .sky: return 0x2F9BDB
        case .green: return 0x4AA35A
        case .rose: return 0xD9578A
        case .slate: return 0x5F7389
        case .orange: return 0xE07B2E
        case .olive: return 0x8C9A2E
        case .plum: return 0x8E4F7A
        }
    }

    /// First colour not yet used by `existing`, cycling if all are taken.
    static func next(after existing: [CourseColour]) -> CourseColour {
        allCases.first { !existing.contains($0) } ?? allCases[existing.count % allCases.count]
    }
}

/// `course.json` inside each course folder. Lets the app re-link a folder to its course
/// if `library.json` is lost or edited by hand.
struct CourseFile: Codable, Hashable, Sendable {
    static let currentSchema = 1
    var schemaVersion: Int = CourseFile.currentSchema
    var id: UUID
    var name: String
    var ankiDeckName: String?
}
