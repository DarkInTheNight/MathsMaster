import Foundation
import CryptoKit

/// What goes into the VPS mirror and what stays out (server/API.md "Recommended sync loop").
enum BackupRules {
    /// Top-level folders that are generated or per-install noise.
    static let excludedTopLevel: Set<String> = ["Logs", "Exports"]

    /// Specific library-relative files that must never be uploaded to the VPS mirror (e.g. local secrets).
    static let excludedRelativePaths: Set<String> = [LibraryLayout.serverConfigFile]

    private static let canonicalLibraryFiles: [String] = [
        LibraryLayout.manifestFile,
        LibraryLayout.settingsFile,
        LibraryLayout.devicesFile,
        LibraryLayout.scheduleFile,
        LibraryLayout.triposBankStateFileName,
        LibraryLayout.courseFile,
        LibraryLayout.deckFile,
        LibraryLayout.documentManifestFile,
        "card-guidelines.md",
        LibraryLayout.coachingProfileFileName,
        LibraryLayout.serverConfigFileName,
        LibraryLayout.aiInstructionsFile,
    ]

    /// True when a relative path refers to an iCloud conflict copy of an app-managed file
    /// (e.g. `library(1).json`, `cards (1).json`, `cards 2.json`, `document(1).json`, `<uuid> 2.drawing`,
    /// `2026-11(1).jsonl`). User-named PDFs like `Sheet 2.pdf` or `Notes (1).pdf` are not flagged.
    static func isConflictCopy(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let name = parts.last else { return false }
        if canonicalLibraryFiles.contains(where: { DeckMerge.isConflictCopy(fileName: name, of: $0) }) {
            return true
        }
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == LibraryLayout.drawingExtension || ext == "jsonl" {
            return DeckMerge.hasConflictSuffix(LibraryLayout.stripExtension(name))
        }
        if ext == "json", parts.count >= 2, (parts[parts.count - 2] == "jobs" || parts[parts.count - 2] == LibraryLayout.threadsDir || parts[parts.count - 2] == LibraryLayout.questionTheoryDir) {
            return DeckMerge.hasConflictSuffix(LibraryLayout.stripExtension(name))
        }
        return false
    }

    /// `path` is library-relative with "/" separators.
    static func shouldUpload(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let name = parts.last else { return false }
        let normalized = parts.joined(separator: "/")
        if excludedRelativePaths.contains(normalized) { return false }
        if let top = parts.first, parts.count > 1, excludedTopLevel.contains(top) { return false }
        // Hidden names cover .DS_Store, .trash/, .open-<install> heartbeats and iCloud placeholders.
        if parts.contains(where: { $0.hasPrefix(".") }) { return false }
        if name.hasSuffix("~") || name.hasSuffix(".tmp") || name.hasSuffix(".icloud") { return false }
        if isConflictCopy(path) { return false }
        return true
    }

    /// Small, important files go first so a dropped connection still leaves Claude something to work with.
    static func priority(_ path: String) -> Int {
        if path == LibraryLayout.manifestFile || path == LibraryLayout.cardGuidelinesFile { return 0 }
        if path.hasSuffix("/cards.json") || path.hasSuffix("/ai-instructions.md") || path.hasSuffix("/course.json") { return 1 }
        return 2
    }
}

struct BackupLocalFile: Hashable, Sendable {
    var path: String
    var url: URL
    var size: Int64
    var modified: Date
}

struct BackupProgress: Hashable, Sendable {
    enum Phase: String, Sendable { case scanning, comparing, uploading, done }
    var phase: Phase
    var done: Int
    var total: Int
    var currentPath: String?
    /// While uploading one file: bytes sent so far and the file's size (a 64 MB scan takes a while over Tailscale).
    var bytesSent: Int64 = 0
    var bytesTotal: Int64 = 0

    /// One line for Settings and the Make-cards sheet: "Uploading 2/3: Probability.pdf (24 of 64 MB)".
    var text: String {
        switch phase {
        case .scanning: return "Looking for changes…"
        case .comparing: return "Comparing \(done)/\(total)"
        case .uploading:
            let name = (currentPath ?? "").split(separator: "/").last.map(String.init) ?? ""
            var line = "Uploading \(done + 1)/\(total): \(name)"
            if bytesTotal >= 1_000_000 { line += " (\(Self.megabytes(bytesSent)) of \(Self.megabytes(bytesTotal)) MB)" }
            return line
        case .done: return "Done"
        }
    }

    /// Fraction of the current file uploaded, once it's big enough to be worth a bar.
    var fileFraction: Double? {
        guard phase == .uploading, bytesTotal >= 1_000_000 else { return nil }
        return min(1, Double(bytesSent) / Double(bytesTotal))
    }

    private static func megabytes(_ bytes: Int64) -> Int { Int(bytes / 1_000_000) }
}

struct BackupReport: Hashable, Sendable {
    struct Failure: Hashable, Sendable { var path: String; var message: String }
    var scanned = 0
    var uploaded = 0
    var skipped = 0
    /// iCloud files that weren't on the device yet (a download was requested); they're picked up next run.
    var notDownloaded = 0
    /// iCloud conflict copies skipped instead of being uploaded to the mirror.
    var skippedConflicts: [String] = []
    var bytesUploaded: Int64 = 0
    var failures: [Failure] = []
    var finished = Date()

    var isClean: Bool { failures.isEmpty && notDownloaded == 0 }

    var summary: String {
        var text = uploaded == 0 ? "Up to date (\(scanned) files checked)" : "Uploaded \(uploaded) of \(scanned) files"
        if !failures.isEmpty { text += ", \(failures.count) failed" }
        if notDownloaded > 0 { text += ", \(notDownloaded) still downloading from iCloud" }
        return text
    }
}

/// Hashes cached by size + modification time, so unchanged files are never re-read.
struct HashCache: Codable, Sendable {
    struct Entry: Codable, Hashable, Sendable { var size: Int64; var modified: Double; var sha256: String }
    var entries: [String: Entry] = [:]

    static func load(from url: URL?) -> HashCache {
        guard let url, let data = try? Data(contentsOf: url), let cache = try? JSONDecoder().decode(HashCache.self, from: data) else { return HashCache() }
        return cache
    }

    func save(to url: URL?) {
        guard let url, let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    func hash(for file: BackupLocalFile) -> String? {
        guard let e = entries[file.path], e.size == file.size, e.modified == file.modified.timeIntervalSince1970 else { return nil }
        return e.sha256
    }

    mutating func store(_ sha: String, for file: BackupLocalFile) {
        entries[file.path] = Entry(size: file.size, modified: file.modified.timeIntervalSince1970, sha256: sha)
    }
}

enum BackupHashing {
    /// Streamed SHA-256 (1 MB at a time), hex.
    static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Mirrors the library folder to the VPS: `GET /v1/manifest`, hash (cached), `PUT` what differs.
/// Never deletes anything on the server (it keeps its own trash and nightly snapshots; a stale file is harmless).
/// The server takes one `PUT` per file up to `MM_MAX_UPLOAD_MB` (1 GB), so large PDFs are streamed from disk in one request
/// instead of being chunked.
actor BackupEngine {
    private let root: URL
    private let client: VPSClient
    private let cacheURL: URL?

    init(root: URL, client: VPSClient, cacheURL: URL?) {
        self.root = root
        self.client = client
        self.cacheURL = cacheURL
    }

    /// Lists the uploadable files under the root. iCloud placeholders are counted and asked to download.
    /// Walks directories by name (no path-prefix arithmetic, so symlinked temp/iCloud paths can't confuse it).
    func scan() -> (files: [BackupLocalFile], notDownloaded: Int, skippedConflicts: [String]) {
        var files: [BackupLocalFile] = []
        var notDownloaded = 0
        var skippedConflicts: [String] = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var stack: [(url: URL, relative: String)] = [(root, "")]
        while let (directory, prefix) = stack.popLast() {
            let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [])) ?? []
            for url in items {
                let name = url.lastPathComponent
                if let real = LibraryLayout.realNameForICloudPlaceholder(name) {
                    try? FileManager.default.startDownloadingUbiquitousItem(at: directory.appendingPathComponent(real))
                    notDownloaded += 1
                    continue
                }
                if name.hasPrefix(".") { continue }
                let relative = prefix.isEmpty ? name : prefix + "/" + name
                let values = try? url.resourceValues(forKeys: Set(keys))
                if values?.isDirectory == true {
                    if let top = relative.split(separator: "/").first, relative.contains("/") == false, BackupRules.excludedTopLevel.contains(String(top)) { continue }
                    stack.append((url, relative))
                } else if values?.isRegularFile == true {
                    let path = relative.precomposedStringWithCanonicalMapping
                    if BackupRules.isConflictCopy(path) {
                        skippedConflicts.append(path)
                        continue
                    }
                    guard BackupRules.shouldUpload(path) else { continue }
                    files.append(BackupLocalFile(path: path, url: url, size: Int64(values?.fileSize ?? 0),
                                                 modified: values?.contentModificationDate ?? Date(timeIntervalSince1970: 0)))
                }
            }
        }
        return (files, notDownloaded, skippedConflicts.sorted())
    }

    /// Runs one backup pass. Throws for problems that make continuing pointless (offline, unauthorised, timeout);
    /// per-file server errors are collected in the report.
    func run(progress: @escaping @Sendable (BackupProgress) -> Void = { _ in }) async throws -> BackupReport {
        var report = BackupReport()
        progress(BackupProgress(phase: .scanning, done: 0, total: 0, currentPath: nil))
        let (files, notDownloaded, skippedConflicts) = scan()
        report.scanned = files.count
        report.notDownloaded = notDownloaded
        report.skippedConflicts = skippedConflicts

        let manifest = try await client.manifest()
        var remote: [String: MirrorEntry] = [:]
        for entry in manifest.files { remote[entry.path.precomposedStringWithCanonicalMapping] = entry }

        var cache = HashCache.load(from: cacheURL)
        defer { cache.save(to: cacheURL) }

        // Compare: hash (cached) and keep what the server doesn't have in this exact state.
        var pending: [(file: BackupLocalFile, sha: String)] = []
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            progress(BackupProgress(phase: .comparing, done: index, total: files.count, currentPath: file.path))
            do {
                let sha: String
                if let cached = cache.hash(for: file) { sha = cached } else {
                    sha = try BackupHashing.sha256Hex(of: file.url)
                    cache.store(sha, for: file)
                }
                if let remoteEntry = remote[file.path], remoteEntry.sha256 == sha {
                    report.skipped += 1
                } else if let reason = Self.overwriteGuardReason(for: file, remote: remote[file.path]) {
                    report.failures.append(.init(path: file.path, message: reason))
                } else {
                    pending.append((file, sha))
                }
            } catch {
                report.failures.append(.init(path: file.path, message: "Couldn't read the file: \(error.localizedDescription)"))
            }
        }
        pending.sort {
            let (a, b) = (BackupRules.priority($0.file.path), BackupRules.priority($1.file.path))
            return a != b ? a < b : $0.file.size < $1.file.size
        }

        for (index, item) in pending.enumerated() {
            try Task.checkCancellation()
            progress(BackupProgress(phase: .uploading, done: index, total: pending.count, currentPath: item.file.path))
            do {
                let (done, total, path) = (index, pending.count, item.file.path)
                try await client.putFile(path: item.file.path, from: item.file.url, sha256: item.sha, modified: item.file.modified,
                                         onProgress: { sent, expected in
                    progress(BackupProgress(phase: .uploading, done: done, total: total, currentPath: path, bytesSent: sent, bytesTotal: expected))
                })
                report.uploaded += 1
                report.bytesUploaded += item.file.size
            } catch let error as VPSError {
                switch error {
                case .server(_, let code, let message):
                    // Per-file problem (bad path, hash changed while uploading, too large): note it, carry on.
                    report.failures.append(.init(path: item.file.path, message: message.isEmpty ? code : message))
                default:
                    throw error   // offline, timeout, unauthorised, cancelled: stop the whole pass
                }
            }
        }
        report.finished = Date()
        progress(BackupProgress(phase: .done, done: pending.count, total: pending.count, currentPath: nil))
        return report
    }

    /// Guards against clobbering a non-empty remote file with a 0-byte local file or an empty 0-course `library.json`.
    private static func overwriteGuardReason(for file: BackupLocalFile, remote: MirrorEntry?) -> String? {
        guard let remote, remote.size > 0 else { return nil }
        if file.size == 0 {
            return "Refused to overwrite non-empty server file with an empty (0-byte) local file."
        }
        if file.path == LibraryLayout.manifestFile,
           let data = try? Data(contentsOf: file.url),
           let manifest = try? JSONCoding.decode(LibraryManifest.self, from: data),
           manifest.courses.isEmpty {
            return "Refused to overwrite server library.json with a 0-course library."
        }
        return nil
    }
}
