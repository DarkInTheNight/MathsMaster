import Foundation
import Observation

/// Runs library backups to the VPS mirror: on demand ("Back up to server now") and automatically while the app is open.
/// UI state only; the work happens in `BackupEngine` (an actor), never on the main thread.
@MainActor
@Observable
final class BackupController {
    static let shared = BackupController()

    private enum Key {
        static let auto = "vps.backup.auto"
        static let lastSuccess = "vps.backup.lastSuccess"
        static let lastAttempt = "vps.backup.lastAttempt"
        static let lastSummary = "vps.backup.lastSummary"
        static let lastError = "vps.backup.lastError"
    }

    /// How often the open app checks for changes, and how long it waits after a failed attempt.
    static let autoInterval: TimeInterval = 15 * 60
    static let retryAfterFailure: TimeInterval = 60 * 60

    private let defaults = UserDefaults.standard
    private(set) var isRunning = false
    private(set) var progress: BackupProgress?
    private(set) var lastSuccess: Date?
    private(set) var lastAttempt: Date?
    private(set) var lastSummary: String?
    private(set) var lastError: String?
    private var runTask: Task<Void, Never>?

    var autoEnabled: Bool {
        didSet { defaults.set(autoEnabled, forKey: Key.auto) }
    }

    private init() {
        autoEnabled = UserDefaults.standard.object(forKey: Key.auto) as? Bool ?? true
        lastSuccess = UserDefaults.standard.object(forKey: Key.lastSuccess) as? Date
        lastAttempt = UserDefaults.standard.object(forKey: Key.lastAttempt) as? Date
        lastSummary = UserDefaults.standard.string(forKey: Key.lastSummary)
        lastError = UserDefaults.standard.string(forKey: Key.lastError)
    }

    /// "12 min ago", or "never".
    var lastSuccessText: String {
        guard let lastSuccess else { return "Never" }
        return lastSuccess.formatted(.relative(presentation: .named))
    }

    /// Manual backup (button). Ignores the schedule.
    func backUpNow(library: LibraryStore, connection: VPSConnection = .shared) {
        guard !isRunning else { return }
        guard let root = library.rootURL else { record(error: "No library folder is open."); return }
        let client: VPSClient
        do { client = try connection.makeClient() } catch {
            record(error: VPSError.from(error).userMessage)
            return
        }
        isRunning = true
        progress = nil
        lastAttempt = Date()
        defaults.set(lastAttempt, forKey: Key.lastAttempt)
        let cacheURL = Self.cacheURL
        runTask = Task {
            let engine = BackupEngine(root: root, client: client, cacheURL: cacheURL)
            do {
                let report = try await engine.run { [weak self] p in
                    Task { @MainActor in self?.progress = p }
                }
                finish(report)
            } catch {
                record(error: error is CancellationError ? "Backup cancelled." : VPSError.from(error).userMessage)
            }
            isRunning = false
            progress = nil
        }
    }

    func cancel() { runTask?.cancel() }

    /// Called every few minutes while the app is in the foreground; runs a backup when one is due.
    func runIfDue(library: LibraryStore, connection: VPSConnection = .shared, now: Date = Date()) {
        guard autoEnabled, connection.isConfigured, !isRunning, library.phase == .ready else { return }
        let wait = lastError == nil ? Self.autoInterval : Self.retryAfterFailure
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < wait { return }
        backUpNow(library: library, connection: connection)
    }

    private func finish(_ report: BackupReport) {
        lastSummary = report.summary
        defaults.set(report.summary, forKey: Key.lastSummary)
        if report.failures.isEmpty {
            lastSuccess = report.finished
            defaults.set(report.finished, forKey: Key.lastSuccess)
            lastError = nil
            defaults.removeObject(forKey: Key.lastError)
        } else {
            let first = report.failures[0]
            record(error: "\(report.failures.count) file(s) couldn't be uploaded, e.g. \(first.path): \(first.message)")
        }
        if !report.skippedConflicts.isEmpty {
            let sample = report.skippedConflicts.prefix(5).joined(separator: ", ")
            AppLog.shared.info("Backup skipped \(report.skippedConflicts.count) iCloud conflict copy/copies: \(sample)")
        }
        AppLog.shared.info("Backup: \(report.summary)")
    }

    private func record(error message: String) {
        lastError = message
        defaults.set(message, forKey: Key.lastError)
        AppLog.shared.error("Backup failed: \(message)")
    }

    private static var cacheURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MathsMaster", isDirectory: true)
            .appendingPathComponent("backup-hash-cache.json")
    }
}
