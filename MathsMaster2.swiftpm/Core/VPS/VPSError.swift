import Foundation

/// Everything that can go wrong talking to the VPS, in terms the UI can show.
enum VPSError: Error, Equatable, Sendable {
    /// No server URL (or token) saved yet.
    case notConfigured
    /// The URL isn't a usable http(s) address.
    case invalidURL(String)
    /// No network, or the server can't be reached (host down, DNS, connection refused).
    case offline
    case timeout
    /// TLS problem (wrong certificate, plain http blocked).
    case insecureConnection
    /// 401: missing, unknown or revoked token.
    case unauthorized(String)
    /// The server answered with an error (`{"error": {"code", "message"}}` or a 5xx).
    case server(status: Int, code: String, message: String)
    /// The reply wasn't what the contract says.
    case badResponse(String)
    case cancelled

    /// The server's machine-readable code (`guidelines_missing`, `thread_busy`, …), if it sent one.
    var code: String? {
        switch self {
        case .server(_, let code, _): return code
        case .unauthorized: return "unauthorized"
        default: return nil
        }
    }

    /// True when retrying later may help (as opposed to fixing settings or the request).
    var isTransient: Bool {
        switch self {
        case .offline, .timeout: return true
        case .server(let status, _, _): return status >= 500 || status == 409 && code == "thread_busy"
        default: return false
        }
    }

    /// Plain-language text for banners and Settings.
    var userMessage: String {
        switch self {
        case .notConfigured: return "No server set up yet. Add the server address and token in Settings › Server."
        case .invalidURL(let text): return "“\(text)” isn't a valid server address. Use something like https://my-server.example.com."
        case .offline: return "Not connected: the server can't be reached. Check the network (and Tailscale, if the server is on it)."
        case .timeout: return "The server didn't answer in time. It may be busy or asleep; try again."
        case .insecureConnection: return "The secure connection to the server failed. Check the address (https) and its certificate."
        case .unauthorized: return "The server didn't accept the token. Create a new one on the server and paste it in Settings › Server."
        case .server(_, let code, let message):
            switch code {
            case "library_not_mirrored", "course_not_mirrored", "guidelines_missing":
                return "\(message) Run “Back up to server now” first, then try again."
            case "claude_auth": return "Antigravity isn't signed in on the server. Sign in to Antigravity there, then try again."
            case "claude_limit": return "The Antigravity usage limit is reached. Try again later."
            case "thread_busy": return "Antigravity is still answering the previous message in this thread."
            default: return message.isEmpty ? "The server reported an error (\(code))." : message
            }
        case .badResponse(let detail): return "The server's reply wasn't understood (\(detail)). The app and server may be different versions."
        case .cancelled: return "Cancelled."
        }
    }

    /// Maps URLSession errors onto the cases above.
    static func from(_ error: Error) -> VPSError {
        if let vps = error as? VPSError { return vps }
        if error is CancellationError { return .cancelled }
        guard let url = error as? URLError else { return .badResponse(error.localizedDescription) }
        switch url.code {
        case .cancelled: return .cancelled
        case .timedOut: return .timeout
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
             .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed, .resourceUnavailable:
            return .offline
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .appTransportSecurityRequiresSecureConnection:
            return .insecureConnection
        default: return .offline
        }
    }

    /// Builds the error for a non-2xx reply from its body (`{"error": …}`, FastAPI's `{"detail": …}`, or anything else).
    static func from(status: Int, body: Data) -> VPSError {
        var code = "http_\(status)"
        var message = ""
        if let json = try? JSONDecoder().decode(JSONValue.self, from: body) {
            if let err = json["error"] {
                code = err["code"]?.stringValue ?? code
                message = err["message"]?.stringValue ?? ""
            } else if case .array(let items)? = json["detail"] {
                code = "invalid_request"
                message = items.compactMap { $0["msg"]?.stringValue }.joined(separator: "; ")
            } else if let detail = json["detail"]?.stringValue {
                message = detail
            }
        }
        if status == 401 { return .unauthorized(message) }
        if message.isEmpty && status >= 500 { message = "The server had a problem (HTTP \(status))." }
        return .server(status: status, code: code, message: message)
    }
}
