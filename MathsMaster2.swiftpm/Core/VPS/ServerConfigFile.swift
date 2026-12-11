import Foundation

/// VPS URL and bearer token stored in `<libraryRoot>/AI/server-config.json` inside the owner's iCloud library
/// so fresh versioned Swift Playgrounds builds and SideStore installs pick them up automatically.
/// Excluded from VPS backup (`BackupRules.shouldUpload`) and never logged in `AppLog`.
struct ServerConfigFile: Codable, Hashable, Sendable {
    static let currentSchema = 1

    var schemaVersion: Int = ServerConfigFile.currentSchema
    var baseURL: String?
    var token: String?
    var updatedAt: Date = Date()

    init(schemaVersion: Int = ServerConfigFile.currentSchema, baseURL: String? = nil, token: String? = nil, updatedAt: Date = Date()) {
        self.schemaVersion = schemaVersion
        self.baseURL = baseURL
        self.token = token
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey { case schemaVersion, baseURL, token, updatedAt }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? Self.currentSchema
        baseURL = try? c.decodeIfPresent(String.self, forKey: .baseURL)
        token = try? c.decodeIfPresent(String.self, forKey: .token)
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date(timeIntervalSince1970: 0)
    }

    /// Trimmed, syntactically valid server base URL, or nil if absent/invalid.
    var normalizedURL: String? {
        guard let raw = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        guard VPSConfiguration.parseBaseURL(raw) != nil else { return nil }
        return raw
    }

    /// Trimmed token with an optional leading `"Bearer "` stripped, or nil if empty.
    var normalizedToken: String? {
        guard var raw = token?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.lowercased().hasPrefix("bearer ") {
            raw = String(raw.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw.isEmpty ? nil : raw
    }

    var hasAnyValue: Bool { normalizedURL != nil || normalizedToken != nil }
}

/// Pure reconciliation rules between local device storage (UserDefaults + Keychain) and `AI/server-config.json`.
enum ServerConfigSync {
    struct AutoLoadDecision: Equatable, Sendable {
        var adoptURL: String?
        var adoptToken: String?

        var shouldApply: Bool { adoptURL != nil || adoptToken != nil }
    }

    /// Decides which fields from `AI/server-config.json` should populate an unconfigured (or partially configured) install.
    /// Existing local values are never overwritten.
    static func autoLoad(localURL: String, hasLocalToken: Bool, from file: ServerConfigFile) -> AutoLoadDecision {
        let trimmedLocal = localURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let adoptURL = trimmedLocal.isEmpty ? file.normalizedURL : nil
        let adoptToken = hasLocalToken ? nil : file.normalizedToken
        return AutoLoadDecision(adoptURL: adoptURL, adoptToken: adoptToken)
    }

    /// Builds the `ServerConfigFile` snapshot to persist after saving or removing settings.
    static func makeFile(urlText: String, token: String?, now: Date = Date()) -> ServerConfigFile {
        let trimmedURL = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleanedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let t = cleanedToken, t.lowercased().hasPrefix("bearer ") {
            cleanedToken = String(t.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ServerConfigFile(
            baseURL: trimmedURL.isEmpty ? nil : trimmedURL,
            token: (cleanedToken?.isEmpty == false) ? cleanedToken : nil,
            updatedAt: now
        )
    }
}
