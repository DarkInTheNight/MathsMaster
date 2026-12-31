import Foundation

/// `settings.json`: shared, non-secret settings (secrets live in each app copy's Keychain).
struct LibrarySettings: Codable, Hashable, Sendable {
    static let currentSchema = 1
    var schemaVersion: Int = LibrarySettings.currentSchema
    var newCardsPerDay: Int = 15
    var desiredRetention: Double = 0.90
    var defaultTemplate: PageTemplate = .default
    /// VPS base URL, e.g. "https://maths.example.com" (the token is in the Keychain).
    var vpsURL: String?
    /// v0.34: Global default number of full Main Pool passes per course before exam target date.
    var defaultTargetPasses: Int = 3
    /// v0.34: Global default exam readiness target date (nil falls back to Easter Apr 15 / Jun 1).
    var examTargetDate: CalendarDate? = nil
    /// v0.34: Last modification timestamp for iCloud conflict merging.
    var updatedAt: Date? = nil

    init(
        schemaVersion: Int = LibrarySettings.currentSchema,
        newCardsPerDay: Int = 15,
        desiredRetention: Double = 0.90,
        defaultTemplate: PageTemplate = .default,
        vpsURL: String? = nil,
        defaultTargetPasses: Int = 3,
        examTargetDate: CalendarDate? = nil,
        updatedAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.newCardsPerDay = newCardsPerDay
        self.desiredRetention = desiredRetention
        self.defaultTemplate = defaultTemplate
        self.vpsURL = vpsURL
        self.defaultTargetPasses = max(1, defaultTargetPasses)
        self.examTargetDate = examTargetDate
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, newCardsPerDay, desiredRetention, defaultTemplate, vpsURL
        case defaultTargetPasses, examTargetDate, updatedAt
    }

    /// Tolerant decoding so v0.33 `settings.json` files without Exam Mastery fields load cleanly.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? LibrarySettings.currentSchema
        newCardsPerDay = (try? c.decodeIfPresent(Int.self, forKey: .newCardsPerDay)) ?? 15
        desiredRetention = (try? c.decodeIfPresent(Double.self, forKey: .desiredRetention)) ?? 0.90
        defaultTemplate = (try? c.decodeIfPresent(PageTemplate.self, forKey: .defaultTemplate)) ?? .default
        vpsURL = try? c.decodeIfPresent(String.self, forKey: .vpsURL)
        defaultTargetPasses = max(1, (try? c.decodeIfPresent(Int.self, forKey: .defaultTargetPasses)) ?? 3)
        examTargetDate = try? c.decodeIfPresent(CalendarDate.self, forKey: .examTargetDate)
        updatedAt = try? c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    /// Deterministic conflict merge by `updatedAt` (falling back to file mtime).
    static func merge(
        _ a: LibrarySettings,
        _ b: LibrarySettings,
        aModified: Date? = nil,
        bModified: Date? = nil
    ) -> LibrarySettings {
        let aTime = a.updatedAt ?? aModified ?? .distantPast
        let bTime = b.updatedAt ?? bModified ?? .distantPast
        var merged = aTime >= bTime ? a : b
        merged.schemaVersion = max(a.schemaVersion, b.schemaVersion)
        let latest = max(aTime, bTime)
        if latest != .distantPast {
            merged.updatedAt = latest
        }
        return merged
    }
}

/// `devices.json`: install IDs → human names, so logs and conflicts can say where an edit came from.
struct DevicesFile: Codable, Hashable, Sendable {
    var devices: [String: String] = [:]
}
