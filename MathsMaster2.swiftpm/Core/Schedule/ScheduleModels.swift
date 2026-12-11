import Foundation

/// Categories of entries stored in `schedule.json`.
enum ScheduleEventKind: String, Codable, CaseIterable, Hashable, Sendable {
    case lecture
    case supervision
    case exam
    case studyBlock

    var displayName: String {
        switch self {
        case .lecture: return "Lecture"
        case .supervision: return "Supervision"
        case .exam: return "Exam"
        case .studyBlock: return "Study block"
        }
    }

    var pluralDisplayName: String {
        switch self {
        case .lecture: return "Lectures"
        case .supervision: return "Supervisions"
        case .exam: return "Exams"
        case .studyBlock: return "Study blocks"
        }
    }

    var systemImage: String {
        switch self {
        case .lecture: return "person.chalkboard"
        case .supervision: return "person.2"
        case .exam: return "doc.text.magnifyingglass"
        case .studyBlock: return "pencil.and.outline"
        }
    }

    /// Default duration when creating a new event of this kind.
    var defaultDuration: TimeInterval {
        switch self {
        case .lecture: return 60 * 60
        case .supervision: return 60 * 60
        case .exam: return 3 * 60 * 60
        case .studyBlock: return 90 * 60
        }
    }
}

/// A scheduled lecture, supervision, exam or planned study block.
struct ScheduleEvent: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var kind: ScheduleEventKind
    var title: String
    var courseID: UUID?
    var start: Date
    var end: Date
    var location: String?
    var notes: String?
    var linkedSheetName: String?
    var sourceICSUID: String?

    init(
        id: UUID = UUID(),
        kind: ScheduleEventKind,
        title: String,
        courseID: UUID? = nil,
        start: Date,
        end: Date,
        location: String? = nil,
        notes: String? = nil,
        linkedSheetName: String? = nil,
        sourceICSUID: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.courseID = courseID
        self.start = start
        self.end = end >= start ? end : start.addingTimeInterval(kind.defaultDuration)
        self.location = Self.cleanedOptional(location)
        self.notes = Self.cleanedOptional(notes)
        self.linkedSheetName = Self.cleanedOptional(linkedSheetName)
        self.sourceICSUID = Self.cleanedOptional(sourceICSUID)
    }

    var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }

    var isImported: Bool { sourceICSUID != nil }

    func startDay(in calendar: Calendar = .current) -> CalendarDate {
        CalendarDate(start, calendar: calendar)
    }

    /// True if the event overlaps `day` in `calendar`.
    func occursOn(_ day: CalendarDate, calendar: Calendar = .current) -> Bool {
        let dayStart = day.date(in: calendar)
        guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
            return startDay(in: calendar) == day
        }
        if end == start {
            return start >= dayStart && start < dayEnd
        }
        return start < dayEnd && end > dayStart
    }

    private static func cleanedOptional(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// `schedule.json` at the root of the library folder.
struct ScheduleStoreFile: Codable, Hashable, Sendable {
    static let currentVersion = 1

    var version: Int
    var events: [ScheduleEvent]
    var updatedAt: Date

    init(version: Int = ScheduleStoreFile.currentVersion, events: [ScheduleEvent] = [], updatedAt: Date = Date()) {
        self.version = version
        self.events = events
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case version, events, updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        events = try c.decodeIfPresent([ScheduleEvent].self, forKey: .events) ?? []
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

/// Summary shown to the user after importing an `.ics` file.
struct ICSImportSummary: Hashable, Sendable {
    var importedCount: Int
    var addedCount: Int
    var updatedCount: Int
    var matchedCourseIDs: Set<UUID>
    var unmatchedTitles: [String]

    var matchedCourseCount: Int { matchedCourseIDs.count }

    var headline: String {
        let lectureWord = importedCount == 1 ? "lecture" : "lectures"
        if matchedCourseCount > 0 {
            let courseWord = matchedCourseCount == 1 ? "course" : "courses"
            return "Imported \(importedCount) \(lectureWord) across \(matchedCourseCount) \(courseWord)"
        }
        return "Imported \(importedCount) \(lectureWord)"
    }

    var detail: String {
        var parts: [String] = []
        if addedCount > 0 { parts.append("\(addedCount) added") }
        if updatedCount > 0 { parts.append("\(updatedCount) updated") }
        if !unmatchedTitles.isEmpty {
            let n = unmatchedTitles.count
            parts.append("\(n) unmatched \(n == 1 ? "series" : "series")")
        }
        return parts.joined(separator: " · ")
    }
}

/// Merges two `ScheduleStoreFile` copies (e.g. an iCloud conflict copy) without losing manual events.
enum ScheduleMerge {
    static func merge(_ primary: ScheduleStoreFile, _ other: ScheduleStoreFile) -> ScheduleStoreFile {
        let newer = primary.updatedAt >= other.updatedAt ? primary : other
        let older = primary.updatedAt >= other.updatedAt ? other : primary

        var byID: [UUID: ScheduleEvent] = [:]
        var uidToID: [String: UUID] = [:]

        for event in older.events {
            byID[event.id] = event
            if let uid = event.sourceICSUID {
                uidToID[uid] = event.id
            }
        }
        for event in newer.events {
            if let uid = event.sourceICSUID, let existingID = uidToID[uid], existingID != event.id {
                byID.removeValue(forKey: existingID)
            }
            byID[event.id] = event
            if let uid = event.sourceICSUID {
                uidToID[uid] = event.id
            }
        }

        let sorted = sortEvents(Array(byID.values))
        return ScheduleStoreFile(
            version: max(primary.version, other.version),
            events: sorted,
            updatedAt: max(primary.updatedAt, other.updatedAt)
        )
    }

    static func sortEvents(_ events: [ScheduleEvent]) -> [ScheduleEvent] {
        events.sorted { a, b in
            if a.start != b.start { return a.start < b.start }
            if a.end != b.end { return a.end < b.end }
            if a.title != b.title { return a.title < b.title }
            return a.id.uuidString < b.id.uuidString
        }
    }
}
