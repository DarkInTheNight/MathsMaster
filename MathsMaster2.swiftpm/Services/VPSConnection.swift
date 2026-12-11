import Foundation
import Observation

/// The app's link to the owner's VPS: the saved address and token, and the "Test connection" result.
/// The address lives in the app defaults (per install); the token only in the Keychain. Nothing here logs the token.
@MainActor
@Observable
final class VPSConnection {
    static let shared = VPSConnection()

    enum TestState: Equatable {
        case idle
        case testing
        case connected(VPSStatus)
        case failed(VPSError)
    }

    private static let urlKey = "vps.baseURL"
    private static let tokenAccount = "vps-token"
    private let keychain = KeychainStore(service: "com.darkinthenight.mathsmaster.vps")
    private let defaults = UserDefaults.standard

    /// The address as typed (saved when you tap Save or Test).
    var urlText: String
    private(set) var hasToken: Bool
    private(set) var testState: TestState = .idle
    private(set) var lastTested: Date?
    /// Builds the transport for new clients (tests and previews swap in a mock).
    @ObservationIgnored var transportFactory: @Sendable () -> VPSTransport = { URLSessionTransport.shared }

    private init() {
        urlText = UserDefaults.standard.string(forKey: Self.urlKey) ?? ""
        hasToken = KeychainStore(service: "com.darkinthenight.mathsmaster.vps").read(Self.tokenAccount) != nil
    }

    var baseURL: URL? { VPSConfiguration.parseBaseURL(urlText) }
    var isConfigured: Bool { baseURL != nil && hasToken }

    func saveURL() {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { defaults.removeObject(forKey: Self.urlKey) } else { defaults.set(trimmed, forKey: Self.urlKey) }
        urlText = trimmed
        testState = .idle
    }

    /// Stores a new token (whitespace and a pasted "Bearer " prefix are dropped).
    func saveToken(_ pasted: String) throws {
        var token = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.lowercased().hasPrefix("bearer ") { token = String(token.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        guard !token.isEmpty else { return }
        try keychain.write(token, account: Self.tokenAccount)
        hasToken = true
        testState = .idle
    }

    func removeToken() {
        keychain.delete(Self.tokenAccount)
        hasToken = false
        testState = .idle
    }

    /// A client for the saved address and token, or `.notConfigured`.
    func makeClient() throws -> VPSClient {
        guard let baseURL else { throw urlText.trimmingCharacters(in: .whitespaces).isEmpty ? VPSError.notConfigured : VPSError.invalidURL(urlText) }
        guard let token = keychain.read(Self.tokenAccount) else { throw VPSError.notConfigured }
        return VPSClient(configuration: VPSConfiguration(baseURL: baseURL, token: token), transport: transportFactory())
    }

    /// Settings › Server › Test connection: health (reachable?), then status (token OK, Claude signed in, version).
    func test() async {
        saveURL()
        testState = .testing
        do {
            let client = try makeClient()
            _ = try await client.health()
            let status = try await client.status()
            testState = .connected(status)
        } catch {
            testState = .failed(VPSError.from(error))
        }
        lastTested = Date()
    }
}
