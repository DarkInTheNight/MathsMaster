import Foundation

/// Whether Claude features can be used right now, in terms the UI can show (banner text and what to do next).
enum AIAvailability: Equatable, Sendable {
    case notConfigured
    case checking
    case ready
    case offline
    case unauthorized
    case claudeSignedOut
    case claudeLimit
    /// `library.json` or the guidelines aren't on the server yet.
    case needsBackup(String)
    case failed(String)

    var canSend: Bool {
        switch self {
        case .ready, .checking: return true
        default: return false
        }
    }

    var isProblem: Bool { self != .ready && self != .checking }

    /// Whether Settings › Server is the place to fix it.
    var needsSettings: Bool {
        switch self {
        case .notConfigured, .unauthorized: return true
        default: return false
        }
    }

    var title: String {
        switch self {
        case .notConfigured: return "Server not connected"
        case .checking: return "Checking the server…"
        case .ready: return "Antigravity is ready"
        case .offline: return "Server not reachable"
        case .unauthorized: return "Server token rejected"
        case .claudeSignedOut: return "Antigravity isn't signed in"
        case .claudeLimit: return "Antigravity usage limit reached"
        case .needsBackup: return "Back up to the server first"
        case .failed: return "Antigravity can't be reached"
        }
    }

    var message: String {
        switch self {
        case .notConfigured: return VPSError.notConfigured.userMessage
        case .checking: return ""
        case .ready: return ""
        case .offline: return VPSError.offline.userMessage
        case .unauthorized: return VPSError.unauthorized("").userMessage
        case .claudeSignedOut: return "Antigravity isn't signed in on the server. Sign in there (claude /login), then try again."
        case .claudeLimit: return VPSError.server(status: 429, code: "claude_limit", message: "").userMessage
        case .needsBackup(let detail): return detail
        case .failed(let detail): return detail
        }
    }

    static func evaluate(status: VPSStatus) -> AIAvailability {
        if !(status.claude?.available ?? false) { return .claudeSignedOut }
        if !(status.library ?? false) { return .needsBackup("The server doesn't have your library yet, and Antigravity reads the course from there. Back up to the server first (Settings › Server).") }
        if !(status.guidelines ?? false) { return .needsBackup("AI/card-guidelines.md isn't on the server yet. Add it to your library folder and back up (Settings › Server).") }
        return .ready
    }

    static func from(error: Error) -> AIAvailability {
        let e = VPSError.from(error)
        switch e {
        case .notConfigured, .invalidURL: return .notConfigured
        case .offline, .timeout, .insecureConnection: return .offline
        case .unauthorized: return .unauthorized
        case .server(_, let code, _):
            switch code {
            case "claude_auth", "claude_missing": return .claudeSignedOut
            case "claude_limit": return .claudeLimit
            case "library_not_mirrored", "course_not_mirrored", "guidelines_missing": return .needsBackup(e.userMessage)
            default: return .failed(e.userMessage)
            }
        default: return .failed(e.userMessage)
        }
    }
}
