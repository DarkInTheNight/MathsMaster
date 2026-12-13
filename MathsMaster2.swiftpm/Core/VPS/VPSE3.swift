import Foundation

/// Minimal standalone stub (bisect E3 only).
struct VPSSupervisionWireEvent: Codable, Hashable, Sendable { var id: String }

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

