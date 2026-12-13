import Foundation

// VPS wire types: v0.16 schedule / .ical / supervisions / Google Calendar / audio, plus VPSWireDate (split from VPSModels.swift).

// MARK: v0.16 — Live .ical Fetch, AI Supervision Manager, Supervisions Feed & Voice Transcription

/// Request body for `POST /v1/schedule/fetch-ical`.
struct VPSFetchICalRequest: Codable, Hashable, Sendable {
    var url: String
}

/// Response body from `POST /v1/schedule/fetch-ical`.
struct VPSFetchICalResponse: Codable, Hashable, Sendable {
    var ical: String
    var bytes: Int?

    enum CodingKeys: String, CodingKey { case ical, bytes }

    init(ical: String, bytes: Int? = nil) {
        self.ical = ical
        self.bytes = bytes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ical = try c.decode(String.self, forKey: .ical)
        bytes = try c.decodeIfPresent(Int.self, forKey: .bytes)
    }
}

/// Compact course descriptor sent to `POST /v1/schedule/apply-natural`.
struct VPSScheduleCourseRef: Codable, Hashable, Sendable {
    var id: String
    var name: String

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    init(course: Course) {
        self.id = course.id.uuidString
        self.name = course.name
    }
}

/// Wire representation of one supervision sent to `POST /v1/schedule/apply-natural`
/// and `PUT /v1/calendar/supervisions`.
struct VPSSupervisionWireEvent: Codable, Hashable, Sendable {
    var id: String
    var title: String
    var courseId: String?
    var start: String
    var end: String
    var location: String?
    var notes: String?
    /// ISO-8601 hand-in deadline of the linked example sheet (e.g. `"2026-12-15T17:00:00Z"`); omitted when none.
    var handInDeadline: String?

    init(
        id: String,
        title: String,
        courseId: String? = nil,
        start: String,
        end: String,
        location: String? = nil,
        notes: String? = nil,
        handInDeadline: String? = nil
    ) {
        self.id = id
        self.title = title
        self.courseId = courseId
        self.start = start
        self.end = end
        self.location = location
        self.notes = notes
        self.handInDeadline = handInDeadline
    }

    init(event: ScheduleEvent) {
        self.id = event.id.uuidString
        self.title = event.title
        self.courseId = event.courseID?.uuidString
        self.start = VPSWireDate.string(from: event.start)
        self.end = VPSWireDate.string(from: event.end)
        self.location = event.location
        if let sheet = event.linkedSheetName, let notes = event.notes {
            self.notes = "\(sheet) · \(notes)"
        } else {
            self.notes = event.notes ?? event.linkedSheetName
        }
        if let handIn = event.handInDeadline {
            self.handInDeadline = VPSWireDate.string(from: handIn)
        } else {
            self.handInDeadline = nil
        }
    }
}

/// Request body for `POST /v1/schedule/apply-natural`.
struct VPSScheduleApplyNaturalRequest: Codable, Hashable, Sendable {
    var instruction: String
    var nowISO: String
    var timezone: String
    var courses: [VPSScheduleCourseRef]
    var existingSupervisions: [VPSSupervisionWireEvent]
}

/// One proposed change returned by `POST /v1/schedule/apply-natural`.
struct VPSScheduleOperation: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case add
        case update
        case delete
    }

    var op: Kind
    var eventId: String?
    var title: String?
    var courseId: String?
    var start: Date?
    var end: Date?
    var location: String?
    var notes: String?
    /// New or changed hand-in deadline for the supervision (`"Add Groups supo Thursday 2pm, hand-in Tuesday 5pm"`).
    var handInDeadline: Date?

    var id: String {
        let eventPart: String = eventId ?? "new"
        let titlePart: String = title ?? ""
        var startSeconds: Double = 0
        if let start = start { startSeconds = start.timeIntervalSince1970 }
        return op.rawValue + "-" + eventPart + "-" + titlePart + "-" + String(startSeconds)
    }

    enum CodingKeys: String, CodingKey {
        case op, eventId, title, courseId, start, end, location, notes, handInDeadline
    }

    init(
        op: Kind,
        eventId: String? = nil,
        title: String? = nil,
        courseId: String? = nil,
        start: Date? = nil,
        end: Date? = nil,
        location: String? = nil,
        notes: String? = nil,
        handInDeadline: Date? = nil
    ) {
        self.op = op
        self.eventId = eventId
        self.title = title
        self.courseId = courseId
        self.start = start
        self.end = end
        self.location = location
        self.notes = notes
        self.handInDeadline = handInDeadline
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawOp = (try c.decode(String.self, forKey: .op)).lowercased()
        switch rawOp {
        case "add": op = .add
        case "update", "reschedule", "move", "swap": op = .update
        case "delete", "remove", "cancel": op = .delete
        default:
            throw DecodingError.dataCorruptedError(forKey: .op, in: c, debugDescription: "Unknown schedule op: \(rawOp)")
        }
        eventId = try c.decodeIfPresent(String.self, forKey: .eventId)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        courseId = try c.decodeIfPresent(String.self, forKey: .courseId)
        if let startStr = try c.decodeIfPresent(String.self, forKey: .start) {
            start = JSONCoding.parseISODate(startStr)
        } else {
            start = nil
        }
        if let endStr = try c.decodeIfPresent(String.self, forKey: .end) {
            end = JSONCoding.parseISODate(endStr)
        } else {
            end = nil
        }
        location = try c.decodeIfPresent(String.self, forKey: .location)
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        // ISO-8601 string, or a missing / null / unparseable value (= no hand-in change).
        let handInString: String? = try? c.decodeIfPresent(String.self, forKey: .handInDeadline)
        if let raw = handInString {
            handInDeadline = JSONCoding.parseISODate(raw)
        } else {
            handInDeadline = nil
        }
    }
}

/// Response body from `POST /v1/schedule/apply-natural`.
struct VPSScheduleApplyNaturalResponse: Codable, Hashable, Sendable {
    var provider: String?
    var model: String?
    var durationMs: Int?
    var summary: String
    var operations: [VPSScheduleOperation]

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, summary, operations
    }

    init(
        provider: String? = nil,
        model: String? = nil,
        durationMs: Int? = nil,
        summary: String,
        operations: [VPSScheduleOperation]
    ) {
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.summary = summary
        self.operations = operations
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        operations = (try? c.decode([VPSScheduleOperation].self, forKey: .operations)) ?? []
    }
}

/// Request body for `PUT /v1/calendar/supervisions`.
struct VPSSupervisionsSyncRequest: Codable, Hashable, Sendable {
    var events: [VPSSupervisionWireEvent]
}

/// Response body from `PUT /v1/calendar/supervisions`.
struct VPSSupervisionsSyncResponse: Codable, Hashable, Sendable {
    var saved: Int
    var eventCount: Int
    var feedPath: String
    var updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case saved, eventCount, feedPath, updatedAt
    }

    init(saved: Int, eventCount: Int, feedPath: String, updatedAt: Date? = nil) {
        self.saved = saved
        self.eventCount = eventCount
        self.feedPath = feedPath
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        saved = (try? c.decode(Int.self, forKey: .saved)) ?? 0
        eventCount = (try? c.decode(Int.self, forKey: .eventCount)) ?? saved
        feedPath = (try? c.decode(String.self, forKey: .feedPath)) ?? ""
        updatedAt = try? c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    func fullFeedURL(baseURL: URL) -> URL? {
        VPSSupervisionsFeedInfo.resolveFeedURL(baseURL: baseURL, feedPath: feedPath)
    }
}

/// Response body from `GET /v1/calendar/supervisions-feed-info`.
struct VPSSupervisionsFeedInfo: Codable, Hashable, Sendable {
    var feedPath: String
    var eventCount: Int
    var updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case feedPath, eventCount, updatedAt
    }

    init(feedPath: String, eventCount: Int = 0, updatedAt: Date? = nil) {
        self.feedPath = feedPath
        self.eventCount = eventCount
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        feedPath = try c.decode(String.self, forKey: .feedPath)
        eventCount = (try? c.decode(Int.self, forKey: .eventCount)) ?? 0
        updatedAt = try? c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    func fullFeedURL(baseURL: URL) -> URL? {
        Self.resolveFeedURL(baseURL: baseURL, feedPath: feedPath)
    }

    static func resolveFeedURL(baseURL: URL, feedPath: String) -> URL? {
        let trimmed = feedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
            return URL(string: trimmed)
        }
        var base = baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        let suffix = trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
        return URL(string: base + suffix)
    }
}

/// Request body for `POST /v1/audio/transcribe`.
struct VPSAudioTranscribeRequest: Codable, Hashable, Sendable {
    var mediaType: String
    var data: String
    var contextHint: String?
}

/// Response body from `POST /v1/audio/transcribe`.
struct VPSAudioTranscribeResponse: Codable, Hashable, Sendable {
    var provider: String?
    var model: String?
    var durationMs: Int?
    var text: String

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, text
    }

    init(provider: String? = nil, model: String? = nil, durationMs: Int? = nil, text: String) {
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.text = text
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
    }
}

// MARK: Instant ~1s Google Calendar Push Sync (`GET /v1/calendar/gcal-status`, `POST /v1/calendar/gcal-sync`)

/// Response body from `GET /v1/calendar/gcal-status`.
struct VPSGoogleCalendarStatus: Codable, Hashable, Sendable {
    var configured: Bool
    /// `"apps_script" | "service_account" | "none"`
    var mode: String
    var calendarName: String?

    enum CodingKeys: String, CodingKey {
        case configured, mode, calendarName
    }

    init(configured: Bool, mode: String = "none", calendarName: String? = nil) {
        self.configured = configured
        self.mode = mode
        self.calendarName = calendarName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configured = (try? c.decode(Bool.self, forKey: .configured)) ?? false
        mode = (try? c.decode(String.self, forKey: .mode)) ?? "none"
        calendarName = try c.decodeIfPresent(String.self, forKey: .calendarName)
    }
}

/// Request body for `POST /v1/calendar/gcal-sync`.
struct VPSGoogleCalendarSyncRequest: Codable, Hashable, Sendable {
    var supervisions: [VPSSupervisionWireEvent]
}

/// Response body from `POST /v1/calendar/gcal-sync`.
struct VPSGoogleCalendarSyncResponse: Codable, Hashable, Sendable {
    var ok: Bool
    var configured: Bool
    var mode: String
    var created: Int
    var updated: Int
    var deleted: Int
    var unchanged: Int
    var syncedAt: Date?
    var error: String?

    enum CodingKeys: String, CodingKey {
        case ok, configured, mode, created, updated, deleted, unchanged, syncedAt, error
    }

    init(
        ok: Bool,
        configured: Bool,
        mode: String = "none",
        created: Int = 0,
        updated: Int = 0,
        deleted: Int = 0,
        unchanged: Int = 0,
        syncedAt: Date? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.configured = configured
        self.mode = mode
        self.created = created
        self.updated = updated
        self.deleted = deleted
        self.unchanged = unchanged
        self.syncedAt = syncedAt
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        configured = (try? c.decode(Bool.self, forKey: .configured)) ?? false
        mode = (try? c.decode(String.self, forKey: .mode)) ?? "none"
        created = (try? c.decode(Int.self, forKey: .created)) ?? 0
        updated = (try? c.decode(Int.self, forKey: .updated)) ?? 0
        deleted = (try? c.decode(Int.self, forKey: .deleted)) ?? 0
        unchanged = (try? c.decode(Int.self, forKey: .unchanged)) ?? 0
        syncedAt = try? c.decodeIfPresent(Date.self, forKey: .syncedAt)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    /// Brief human-readable sync result, e.g. `"Synced: +1 / ~0 / -0"`.
    var deltaSummary: String {
        "Synced: +\(created) / ~\(updated) / -\(deleted)"
    }
}

/// Plain `ISO8601DateFormatter` wrapper for wire timestamps (v0.15-style Foundation, no `Date.ISO8601Format`).
enum VPSWireDate {
    static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
