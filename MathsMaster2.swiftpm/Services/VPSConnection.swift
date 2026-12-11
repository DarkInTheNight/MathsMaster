import Foundation
import Observation

/// The app's link to the owner's VPS: the saved address and token, and the "Test connection" result.
/// Stored locally in UserDefaults + Keychain, and mirrored to `<libraryRoot>/AI/server-config.json`
/// (excluded from VPS backups, never logged in `AppLog`) so new Playgrounds builds pick it up automatically.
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
    @ObservationIgnored private var libraryFileStore: FileStore?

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

    /// Attaches the currently open library folder:
    /// - If Keychain/UserDefaults is missing URL or token and `AI/server-config.json` exists, loads them seamlessly.
    /// - If this device already has a config and `AI/server-config.json` doesn't exist yet, writes it for future builds.
    func syncWithLibrary(_ store: FileStore) async {
        libraryFileStore = store
        let configURL = store.url(LibraryLayout.serverConfigFile)
        let hasFile = await store.existsOrEvicted(configURL)

        if !isConfigured, hasFile {
            if let file = try? await store.readJSON(ServerConfigFile.self, at: configURL) {
                let decision = ServerConfigSync.autoLoad(localURL: urlText, hasLocalToken: hasToken, from: file)
                if let adoptedURL = decision.adoptURL {
                    defaults.set(adoptedURL, forKey: Self.urlKey)
                    urlText = adoptedURL
                }
                if let adoptedToken = decision.adoptToken {
                    if (try? keychain.write(adoptedToken, account: Self.tokenAccount)) != nil {
                        hasToken = true
                    }
                }
                if decision.shouldApply {
                    testState = .idle
                }
            }
        } else if !hasFile, (!urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasToken) {
            await persistToLibrary(store)
        }
    }

    func detachLibrary() {
        libraryFileStore = nil
    }

    func saveURL() {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { defaults.removeObject(forKey: Self.urlKey) } else { defaults.set(trimmed, forKey: Self.urlKey) }
        urlText = trimmed
        testState = .idle
        scheduleLibraryPersist()
    }

    /// Stores a new token (whitespace and a pasted "Bearer " prefix are dropped).
    func saveToken(_ pasted: String) throws {
        var token = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.lowercased().hasPrefix("bearer ") { token = String(token.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        guard !token.isEmpty else { return }
        try keychain.write(token, account: Self.tokenAccount)
        hasToken = true
        testState = .idle
        scheduleLibraryPersist()
    }

    func removeToken() {
        keychain.delete(Self.tokenAccount)
        hasToken = false
        testState = .idle
        scheduleLibraryPersist()
    }

    private func scheduleLibraryPersist() {
        guard let store = libraryFileStore else { return }
        let snapshot = ServerConfigSync.makeFile(urlText: urlText, token: keychain.read(Self.tokenAccount))
        Task {
            try? await store.writeJSON(snapshot, to: store.url(LibraryLayout.serverConfigFile))
        }
    }

    private func persistToLibrary(_ store: FileStore) async {
        let snapshot = ServerConfigSync.makeFile(urlText: urlText, token: keychain.read(Self.tokenAccount))
        try? await store.writeJSON(snapshot, to: store.url(LibraryLayout.serverConfigFile))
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
