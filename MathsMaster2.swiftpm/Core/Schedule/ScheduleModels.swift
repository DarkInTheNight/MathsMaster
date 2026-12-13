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
    /// True for estimated Tripos exam placeholders until the student edits or confirms them.
    var isEstimated: Bool
    /// Supervisions only: when the linked work (an example sheet) is due in. Omitted from `schedule.json` when nil, so
    /// files written before v0.22 decode unchanged.
    var handInDeadline: Date?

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
        sourceICSUID: String? = nil,
        isEstimated: Bool = false,
        handInDeadline: Date? = nil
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
        self.isEstimated = isEstimated
        self.handInDeadline = kind == .supervision ? handInDeadline : nil
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, title, courseID, start, end, location, notes, linkedSheetName, sourceICSUID, isEstimated, handInDeadline
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(ScheduleEventKind.self, forKey: .kind)
        title = try c.decode(String.self, forKey: .title)
        courseID = try c.decodeIfPresent(UUID.self, forKey: .courseID)
        start = try c.decode(Date.self, forKey: .start)
        let decodedEnd = try c.decode(Date.self, forKey: .end)
        end = decodedEnd >= start ? decodedEnd : start.addingTimeInterval(kind.defaultDuration)
        location = Self.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .location))
        notes = Self.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .notes))
        linkedSheetName = Self.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .linkedSheetName))
        sourceICSUID = Self.cleanedOptional(try c.decodeIfPresent(String.self, forKey: .sourceICSUID))
        isEstimated = try c.decodeIfPresent(Bool.self, forKey: .isEstimated) ?? false
        let decodedHandIn = try c.decodeIfPresent(Date.self, forKey: .handInDeadline)
        handInDeadline = kind == .supervision ? decodedHandIn : nil
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(courseID, forKey: .courseID)
        try c.encode(start, forKey: .start)
        try c.encode(end, forKey: .end)
        try c.encodeIfPresent(location, forKey: .location)
        try c.encodeIfPresent(notes, forKey: .notes)
        try c.encodeIfPresent(linkedSheetName, forKey: .linkedSheetName)
        try c.encodeIfPresent(sourceICSUID, forKey: .sourceICSUID)
        if isEstimated {
            try c.encode(true, forKey: .isEstimated)
        }
        try c.encodeIfPresent(handInDeadline, forKey: .handInDeadline)
    }

    var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }

    /// The default hand-in when the toggle is switched on: 17:00, two days before the supervision's day.
    static func defaultHandIn(forSupervisionStart start: Date, calendar: Calendar = .current) -> Date {
        let twoDaysBefore = calendar.date(byAdding: .day, value: -2, to: start) ?? start.addingTimeInterval(-48 * 3600)
        return calendar.date(bySettingHour: 17, minute: 0, second: 0, of: twoDaysBefore) ?? twoDaysBefore
    }

    /// True for a supervision that has a hand-in deadline.
    var hasHandIn: Bool { kind == .supervision && handInDeadline != nil }

    /// The day the hand-in is due (nil if none).
    func handInDay(in calendar: Calendar = .current) -> CalendarDate? {
        handInDeadline.map { CalendarDate($0, calendar: calendar) }
    }

    /// Whether the hand-in falls on `day`.
    func handInOccursOn(_ day: CalendarDate, calendar: Calendar = .current) -> Bool {
        handInDay(in: calendar) == day
    }

    /// Imported from an `.ics` / `.ical` lecture feed (excluding synthetic estimated-exam UIDs).
    var isImported: Bool {
        guard let uid = sourceICSUID else { return false }
        return !uid.hasPrefix("estimated-tripos-")
    }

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
/// Subscribed `.ical` URLs live ONLY in `<libraryRoot>/schedule.json` (never committed to git).
struct ScheduleStoreFile: Codable, Hashable, Sendable {
    static let currentVersion = 1

    var version: Int
    var events: [ScheduleEvent]
    var icalURLs: [String]
    var updatedAt: Date

    init(
        version: Int = ScheduleStoreFile.currentVersion,
        events: [ScheduleEvent] = [],
        icalURLs: [String] = [],
        updatedAt: Date = Date()
    ) {
        self.version = version
        self.events = events
        self.icalURLs = Self.deduplicatedURLs(icalURLs)
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case version, events, icalURLs, updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        events = try c.decodeIfPresent([ScheduleEvent].self, forKey: .events) ?? []
        let rawURLs = try c.decodeIfPresent([String].self, forKey: .icalURLs) ?? []
        icalURLs = Self.deduplicatedURLs(rawURLs)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(events, forKey: .events)
        if !icalURLs.isEmpty {
            try c.encode(icalURLs, forKey: .icalURLs)
        }
        try c.encode(updatedAt, forKey: .updatedAt)
    }

    /// Normalizes a user-pasted `.ical` subscription URL (`webcal://` -> `https://`, validates host).
    static func normalizedICalURL(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("webcal://") {
            trimmed = "https://" + trimmed.dropFirst("webcal://".count)
        } else if lower.hasPrefix("webcals://") {
            trimmed = "https://" + trimmed.dropFirst("webcals://".count)
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url.absoluteString
    }

    static func deduplicatedURLs(_ urls: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in urls {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                out.append(trimmed)
            }
        }
        return out
    }
}

/// Summary shown to the user after importing an `.ics` file or refreshing `.ical` URL subscriptions.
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

/// Merges two `ScheduleStoreFile` copies (e.g. an iCloud conflict copy) without losing manual events or `.ical` URLs.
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

        let mergedURLs = ScheduleStoreFile.deduplicatedURLs(newer.icalURLs + older.icalURLs)
        let sorted = sortEvents(Array(byID.values))
        return ScheduleStoreFile(
            version: max(primary.version, other.version),
            events: sorted,
            icalURLs: mergedURLs,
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
