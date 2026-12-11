import Foundation
import Observation

/// In-app log (there's no Xcode console on the iPad). Keeps the last 500 lines in memory
/// for Settings → Diagnostics and writes batched, rotated chunks to `Logs/<installID>.log`.
@MainActor
@Observable
final class AppLog {
    static let shared = AppLog()
    static let maxLogBytes = 512 * 1024
    static let flushBatchSize = 20
    static let flushDelay: Duration = .seconds(2)

    struct Line: Identifiable, Hashable {
        let id = UUID()
        let date: Date
        let level: Level
        let message: String
    }

    enum Level: String { case info = "INFO", error = "ERROR" }

    private(set) var lines: [Line] = []
    @ObservationIgnored private var fileStore: FileStore?
    @ObservationIgnored private var pending: [String] = []
    @ObservationIgnored private var scheduledFlush: Task<Void, Never>?
    @ObservationIgnored private var activeWrite: Task<Void, Never>?
    @ObservationIgnored private var needsFlushAfterWrite = false

    func attach(_ store: FileStore) {
        fileStore = store
        if !pending.isEmpty { flushNow() }
    }

    func info(_ message: String) { add(.info, message) }
    func error(_ message: String) { add(.error, message) }

    var text: String {
        lines.map { "\(Self.format($0.date)) \($0.level.rawValue) \($0.message)" }.joined(separator: "\n")
    }

    /// Flushes any buffered lines immediately in a single serialized write.
    func flushNow() {
        scheduledFlush?.cancel()
        scheduledFlush = nil
        triggerFlush()
    }

    private func add(_ level: Level, _ message: String) {
        let line = Line(date: Date(), level: level, message: message)
        lines.append(line)
        if lines.count > 500 { lines.removeFirst(lines.count - 500) }
        pending.append("\(Self.format(line.date)) \(level.rawValue) \(message)\n")
        if pending.count >= Self.flushBatchSize {
            flushNow()
        } else {
            scheduleFlush()
        }
    }

    private func scheduleFlush() {
        guard fileStore != nil, !pending.isEmpty, scheduledFlush == nil else { return }
        scheduledFlush = Task { [weak self] in
            try? await Task.sleep(for: Self.flushDelay)
            guard !Task.isCancelled else { return }
            self?.scheduledFlush = nil
            self?.triggerFlush()
        }
    }

    private func triggerFlush() {
        guard fileStore != nil, !pending.isEmpty else { return }
        if activeWrite != nil {
            needsFlushAfterWrite = true
            return
        }
        activeWrite = Task { [weak self] in
            guard let self else { return }
            await self.drainPendingWrites()
        }
    }

    private func drainPendingWrites() async {
        defer {
            activeWrite = nil
            if !pending.isEmpty, scheduledFlush == nil {
                scheduleFlush()
            }
        }
        repeat {
            needsFlushAfterWrite = false
            guard let store = fileStore, !pending.isEmpty else { return }
            let batch = pending
            pending.removeAll(keepingCapacity: true)
            let data = Data(batch.joined().utf8)
            let url = store.url("\(LibraryLayout.logsDir)/\(InstallIdentity.id).log")
            try? await store.appendRotating(data, to: url, maxBytes: Self.maxLogBytes)
        } while needsFlushAfterWrite
    }

    private static func format(_ date: Date) -> String {
        date.ISO8601Format()
    }
}
