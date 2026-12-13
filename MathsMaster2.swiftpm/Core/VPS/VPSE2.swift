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

    init(
        id: String,
        title: String,
        courseId: String? = nil,
        start: String,
        end: String,
        location: String? = nil,
        notes: String? = nil
    ) {
        self.id = id
        self.title = title
        self.courseId = courseId
        self.start = start
        self.end = end
        self.location = location
        self.notes = notes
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

    var id: String {
        let eventPart: String = eventId ?? "new"
        let titlePart: String = title ?? ""
        var startSeconds: Double = 0
        if let start = start { startSeconds = start.timeIntervalSince1970 }
        return op.rawValue + "-" + eventPart + "-" + titlePart + "-" + String(startSeconds)
    }

    enum CodingKeys: String, CodingKey {
        case op, eventId, title, courseId, start, end, location, notes
    }

    init(
        op: Kind,
        eventId: String? = nil,
        title: String? = nil,
        courseId: String? = nil,
        start: Date? = nil,
        end: Date? = nil,
        location: String? = nil,
        notes: String? = nil
    ) {
        self.op = op
        self.eventId = eventId
        self.title = title
        self.courseId = courseId
        self.start = start
        self.end = end
        self.location = location
        self.notes = notes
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


/// Plain `ISO8601DateFormatter` wrapper for wire timestamps (v0.15-style Foundation, no `Date.ISO8601Format`).
enum VPSWireDate {
    static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
