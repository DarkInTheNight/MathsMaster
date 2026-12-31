import Foundation
import CoreGraphics
import PDFKit

/// All file I/O on the library folder goes through here (design plan §7.4):
/// coordinated reads and writes (iCloud Drive safe), atomic replace, JSON helpers, and conflict merging.
/// Every blocking `NSFileCoordinator` / filesystem call runs on a dedicated serial `DispatchQueue` bridged
/// with `withCheckedThrowingContinuation` so Swift's cooperative thread pool never starves during iCloud downloads (B3).
/// URLs passed in must be inside `root`.
actor FileStore {
    let root: URL
    private let ioQueue = DispatchQueue(label: "com.darkinthenight.mathsmaster.filestore.io", qos: .userInitiated)

    init(root: URL) {
        self.root = root
    }

    nonisolated func url(_ relativePath: String) -> URL {
        relativePath.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1)) }
    }

    nonisolated func relativePath(of url: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath) else { return url.lastPathComponent }
        return String(path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    // MARK: Dedicated I/O Queue Bridge (B3)

    private nonisolated func runIO<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated func runIONonThrowing<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private nonisolated var resolver: ConflictFileResolver {
        ConflictFileResolver(
            root: root,
            readData: Self.syncReadData,
            writeData: Self.syncWriteData,
            move: Self.coordinatedMove
        )
    }

    // MARK: Reading

    func exists(_ url: URL) async -> Bool {
        await runIONonThrowing {
            FileManager.default.fileExists(atPath: url.path)
        }
    }

    /// True when `url` is evicted in iCloud Drive (present only as `.<name>.icloud`).
    /// Triggers `startDownloadingUbiquitousItem` so iCloud brings the file back.
    func isEvictedPlaceholder(_ url: URL) async -> Bool {
        await runIONonThrowing {
            Self.syncIsEvictedPlaceholder(url)
        }
    }

    /// True if `url` exists locally or as an evicted iCloud placeholder (`.<name>.icloud`).
    func existsOrEvicted(_ url: URL) async -> Bool {
        await runIONonThrowing {
            FileManager.default.fileExists(atPath: url.path) || Self.syncIsEvictedPlaceholder(url)
        }
    }

    /// Opens an existing library (merging any iCloud conflict copies of `library.json`) or creates a new one
    /// under file coordination on the dedicated I/O queue.
    func openOrCreateLibrary() async throws -> (manifest: LibraryManifest, created: Bool) {
        let rootURL = root
        return try await runIO {
            try LibraryBootstrap.openOrCreate(root: rootURL)
        }
    }

    func readData(at url: URL) async throws -> Data {
        try await runIO {
            try Self.syncReadData(at: url)
        }
    }

    func readJSON<T: Decodable>(_ type: T.Type, at url: URL) async throws -> T {
        try await runIO {
            try JSONCoding.decode(type, from: Self.syncReadData(at: url))
        }
    }

    /// Lists a directory. iCloud placeholders (`.name.icloud`) are reported under their real
    /// name and a download is requested, so evicted files still show up.
    func listDirectory(_ url: URL) async throws -> [URL] {
        try await runIO {
            let fm = FileManager.default
            guard fm.fileExists(atPath: url.path) else { return [] }
            let items = try fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: []
            )
            var result: [URL] = []
            for item in items {
                let name = item.lastPathComponent
                if let real = LibraryLayout.realNameForICloudPlaceholder(name) {
                    let realURL = url.appendingPathComponent(real)
                    try? fm.startDownloadingUbiquitousItem(at: realURL)
                    result.append(realURL)
                } else if !name.hasPrefix(".") {
                    result.append(item)
                }
            }
            return result.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
    }

    func isDirectory(_ url: URL) async -> Bool {
        await runIONonThrowing {
            Self.syncIsDirectory(url)
        }
    }

    func modificationDate(_ url: URL) async -> Date? {
        await runIONonThrowing {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
    }

    /// File modification date and byte size (for local SQLite cache validation & review-log watermarking).
    func fileStamp(_ url: URL) async -> (mtime: Date, size: Int64)? {
        await runIONonThrowing {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let mtime = values.contentModificationDate,
                  let size = values.fileSize else { return nil }
            return (mtime, Int64(size))
        }
    }

    /// True if any iCloud conflict copy (` 2`, `(1)`, ` (1)`) currently sits beside `url`.
    func hasConflictCopies(for url: URL) async -> Bool {
        let r = resolver
        return await runIONonThrowing {
            !r.conflictCopies(for: url).isEmpty
        }
    }

    // MARK: Conflict-Merging Reads & Writes (B3)

    func readLibraryManifest() async throws -> ConflictResolution<LibraryManifest> {
        let r = resolver
        let manifestURL = url(LibraryLayout.manifestFile)
        return try await runIO {
            try r.readMerging(LibraryManifest.self, at: manifestURL) { a, b, aMod, bMod in
                ConflictMerge.merge(a, b, aModified: aMod, bModified: bMod)
            }
        }
    }

    func writeLibraryManifest(
        _ manifest: LibraryManifest,
        knownDiskModifiedAt: Date?,
        excludingCourseIDs: Set<UUID> = []
    ) async throws -> ConflictResolution<LibraryManifest> {
        let r = resolver
        let manifestURL = url(LibraryLayout.manifestFile)
        return try await runIO {
            try r.writeMerging(
                manifest,
                to: manifestURL,
                knownDiskModifiedAt: knownDiskModifiedAt,
                mergeWithExistingCanonical: false
            ) { a, b, aMod, bMod in
                ConflictMerge.merge(a, b, aModified: aMod, bModified: bMod, excludingCourseIDs: excludingCourseIDs)
            }
        }
    }

    func readDocumentManifest(at url: URL) async throws -> ConflictResolution<DocumentManifest> {
        let r = resolver
        return try await runIO {
            try r.readMerging(DocumentManifest.self, at: url) { a, b, _, _ in
                ConflictMerge.merge(a, b)
            }
        }
    }

    func writeDocumentManifest(
        _ manifest: DocumentManifest,
        to url: URL,
        knownDiskModifiedAt: Date?,
        excludingPageIDs: Set<UUID> = []
    ) async throws -> ConflictResolution<DocumentManifest> {
        let r = resolver
        return try await runIO {
            try r.writeMerging(
                manifest,
                to: url,
                knownDiskModifiedAt: knownDiskModifiedAt,
                mergeWithExistingCanonical: false
            ) { a, b, _, _ in
                ConflictMerge.merge(a, b, excludingPageIDs: excludingPageIDs)
            }
        }
    }

    func readDeckFile(at url: URL, courseID: UUID) async throws -> ConflictResolution<DeckFile> {
        let r = resolver
        return try await runIO {
            var resolved = try r.readMerging(DeckFile.self, at: url) { a, b, _, _ in
                DeckMerge.merge(a, b)
            }
            for i in resolved.value.cards.indices where resolved.value.cards[i].courseID != courseID {
                resolved.value.cards[i].courseID = courseID
            }
            return resolved
        }
    }

    func writeDeckFile(
        _ deck: DeckFile,
        to url: URL,
        excludingCardIDs: Set<UUID> = []
    ) async throws -> ConflictResolution<DeckFile> {
        let r = resolver
        return try await runIO {
            // Card deletions are tombstones (`deletedAt`), so merging with on-disk canonical + conflict copies
            // before write never resurrects deleted cards while preserving cards added on other devices.
            try r.writeMerging(
                deck,
                to: url,
                knownDiskModifiedAt: nil,
                mergeWithExistingCanonical: true
            ) { a, b, _, _ in
                var merged = ConflictMerge.merge(a, b, excludingCardIDs: excludingCardIDs)
                merged.cards = DeckMerge.purgeTombstones(merged.cards)
                return merged
            }
        }
    }

    func readCoachingProfile() async throws -> ConflictResolution<CoachingProfile> {
        let r = resolver
        let profileURL = url(LibraryLayout.coachingProfileFile)
        return try await runIO {
            try r.readMerging(CoachingProfile.self, at: profileURL) { a, b, _, _ in
                CoachingProfile.merge(a, b)
            }
        }
    }

    func writeCoachingProfile(_ profile: CoachingProfile) async throws -> ConflictResolution<CoachingProfile> {
        let r = resolver
        let profileURL = url(LibraryLayout.coachingProfileFile)
        return try await runIO {
            try r.writeMerging(
                profile,
                to: profileURL,
                knownDiskModifiedAt: nil,
                mergeWithExistingCanonical: false
            ) { a, b, _, _ in
                CoachingProfile.merge(a, b)
            }
        }
    }

    func readLibrarySettings() async throws -> ConflictResolution<LibrarySettings> {
        let r = resolver
        let settingsURL = url(LibraryLayout.settingsFile)
        return try await runIO {
            try r.readMerging(LibrarySettings.self, at: settingsURL) { a, b, aMod, bMod in
                LibrarySettings.merge(a, b, aModified: aMod, bModified: bMod)
            }
        }
    }

    func writeLibrarySettings(_ settings: LibrarySettings) async throws -> ConflictResolution<LibrarySettings> {
        let r = resolver
        let settingsURL = url(LibraryLayout.settingsFile)
        return try await runIO {
            try r.writeMerging(
                settings,
                to: settingsURL,
                knownDiskModifiedAt: nil,
                mergeWithExistingCanonical: false
            ) { a, b, aMod, bMod in
                LibrarySettings.merge(a, b, aModified: aMod, bModified: bMod)
            }
        }
    }

    // MARK: Writing

    func ensureDirectory(_ url: URL) async throws {
        try await runIO {
            try Self.syncEnsureDirectory(url)
        }
    }

    /// Coordinated, atomic write (temp file + replace).
    func writeData(_ data: Data, to url: URL) async throws {
        try await runIO {
            try Self.syncWriteData(data, to: url)
        }
    }

    func writeJSON<T: Encodable>(_ value: T, to url: URL) async throws {
        let encoded = try JSONCoding.encode(value)
        try await writeData(encoded, to: url)
    }

    /// Appends to a file (creating it if needed). For append-only logs.
    func append(_ data: Data, to url: URL) async throws {
        try await runIO {
            try Self.syncAppend(data, to: url)
        }
    }

    /// Appends to a log file, rotating `<name>` → `<name>.1` once it would exceed `maxBytes`
    /// so logs stay bounded on disk and in iCloud Drive.
    func appendRotating(_ data: Data, to url: URL, maxBytes: Int) async throws {
        try await runIO {
            try Self.syncEnsureDirectory(url.deletingLastPathComponent())
            let fm = FileManager.default
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber,
               size.intValue > 0,
               size.intValue + data.count > maxBytes {
                let rotated = url.appendingPathExtension("1")
                var coordinationError: NSError?
                var rotateError: Error?
                NSFileCoordinator(filePresenter: nil).coordinate(
                    writingItemAt: url, options: .forMoving,
                    writingItemAt: rotated, options: .forReplacing,
                    error: &coordinationError
                ) { from, to in
                    do {
                        if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
                        try fm.moveItem(at: from, to: to)
                    } catch {
                        rotateError = error
                    }
                }
                if coordinationError != nil || rotateError != nil {
                    try Self.syncWriteData(data, to: url)
                    return
                }
            }
            try Self.syncAppend(data, to: url)
        }
    }

    /// Copies a file into the library (e.g. an imported PDF), picking a free name. Returns the destination.
    func importFile(from source: URL, into directory: URL, preferredName: String? = nil) async throws -> URL {
        try await runIO {
            try Self.syncEnsureDirectory(directory)
            let destination = Self.freeURL(in: directory, name: preferredName ?? source.lastPathComponent)
            var coordinationError: NSError?
            var copyError: Error?
            NSFileCoordinator(filePresenter: nil).coordinate(
                readingItemAt: source, options: [],
                writingItemAt: destination, options: .forReplacing,
                error: &coordinationError
            ) { readURL, writeURL in
                do { try FileManager.default.copyItem(at: readURL, to: writeURL) } catch { copyError = error }
            }
            if let coordinationError { throw coordinationError }
            if let copyError { throw copyError }
            return destination
        }
    }

    /// Moves an item to `.trash/<timestamp> <name>` (loose files: erased page ink).
    /// Things the user deletes (and merged conflict copies) go through `trashEntry` / `LibraryTrash` instead.
    func moveToTrash(_ url: URL) async throws {
        let trash = self.url(LibraryLayout.trashDir)
        try await runIO {
            try Self.syncEnsureDirectory(trash)
            let stamp = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
            let destination = Self.freeURL(in: trash, name: "\(stamp) \(url.lastPathComponent)")
            try Self.coordinatedMove(url, destination)
        }
    }

    /// A move under file coordination (iCloud Drive safe).
    nonisolated static func coordinatedMove(_ source: URL, _ destination: URL) throws {
        try ConflictFileResolver.coordinatedMove(source, destination)
    }

    // MARK: Recently Deleted (Core/Storage/LibraryTrash.swift)

    private nonisolated var recentlyDeleted: LibraryTrash { LibraryTrash(root: root, move: Self.coordinatedMove) }

    /// Moves library items (paths relative to the library root) into Recently Deleted, with a record to restore them.
    @discardableResult
    func trashEntry(kind: TrashKind, title: String, detail: String, relativePaths: [String],
                    course: Course? = nil, courseID: UUID? = nil, courseName: String? = nil) async throws -> TrashRecord {
        let trash = recentlyDeleted
        return try await runIO {
            try trash.trash(kind: kind, title: title, detail: detail, relativePaths: relativePaths,
                            course: course, courseID: courseID, courseName: courseName)
        }
    }

    func trashRecords() async -> [TrashRecord] {
        let trash = recentlyDeleted
        return await runIONonThrowing { trash.list() }
    }

    func restoreEntry(_ record: TrashRecord) async throws -> [String] {
        let trash = recentlyDeleted
        return try await runIO { try trash.restore(record) }
    }

    func purgeEntry(_ record: TrashRecord) async {
        let trash = recentlyDeleted
        await runIONonThrowing { trash.purge(record) }
    }

    func purgeAllEntries() async {
        let trash = recentlyDeleted
        await runIONonThrowing { trash.purgeAll() }
    }

    // MARK: PDFs (B1: URL-backed CGPDFDocument, zero 64 MB heap Data copy)

    /// Opens a `CGPDFDocument` directly from its URL under `NSFileCoordinator` (off the cooperative thread pool),
    /// avoiding loading multi-dozen-MB scanned PDFs into heap `Data`.
    func openPDFDocument(at url: URL) async throws -> CGPDFDocument {
        try await runIO {
            var coordinationError: NSError?
            var result: Result<CGPDFDocument, Error> = .failure(CocoaError(.fileReadCorruptFile))
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
                if let doc = CGPDFDocument(readURL as CFURL) {
                    result = .success(doc)
                } else {
                    result = .failure(CocoaError(.fileReadCorruptFile))
                }
            }
            if let coordinationError { throw coordinationError }
            return try result.get()
        }
    }

    /// Opens a `PDFDocument` directly from its URL under `NSFileCoordinator` (off the cooperative thread pool),
    /// avoiding loading multi-dozen-MB scanned PDFs into heap `Data` while preserving PDFKit `/Annots` access.
    func openPDFKitDocument(at url: URL) async throws -> PDFDocument {
        try await runIO {
            var coordinationError: NSError?
            var result: Result<PDFDocument, Error> = .failure(CocoaError(.fileReadCorruptFile))
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
                if let doc = PDFDocument(url: readURL) {
                    result = .success(doc)
                } else {
                    result = .failure(CocoaError(.fileReadCorruptFile))
                }
            }
            if let coordinationError { throw coordinationError }
            return try result.get()
        }
    }

    /// Page sizes of a PDF (points), normalized via `PageSize.normalizedForCanvas` so oversized Quartz scans
    /// match A4 canvas width, read from a URL-backed `CGPDFDocument` under coordination.
    func pdfPageSizes(_ url: URL) async throws -> [PageSize] {
        try await runIO {
            var coordinationError: NSError?
            var result: Result<[PageSize], Error> = .failure(CocoaError(.fileReadCorruptFile))
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
                guard let document = CGPDFDocument(readURL as CFURL) else {
                    result = .failure(CocoaError(.fileReadCorruptFile))
                    return
                }
                let count = document.numberOfPages
                guard count > 0 else {
                    result = .success([])
                    return
                }
                let sizes: [PageSize] = (1...count).map { index in
                    let bounds = document.page(at: index)?.getBoxRect(.mediaBox) ?? .zero
                    return bounds.width > 0 && bounds.height > 0
                        ? PageSize.normalizedForCanvas(rawWidth: Double(bounds.width), rawHeight: Double(bounds.height))
                        : .a4Portrait
                }
                result = .success(sizes)
            }
            if let coordinationError { throw coordinationError }
            return try result.get()
        }
    }

    /// The text lines of a question PDF with their positions, for finding where each question starts.
    func sheetPageTexts(_ url: URL) async throws -> [SheetPageText] {
        try await runIO {
            var coordinationError: NSError?
            var result: Result<[SheetPageText], Error> = .failure(CocoaError(.fileReadCorruptFile))
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
                if let document = PDFDocument(url: readURL) {
                    result = .success(SheetPDFReader.pageTexts(of: document))
                } else {
                    result = .failure(CocoaError(.fileReadCorruptFile))
                }
            }
            if let coordinationError { throw coordinationError }
            return try result.get()
        }
    }

    // MARK: Synchronous Primitives (Invoked Strictly on `ioQueue`)

    private nonisolated static func syncIsDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private nonisolated static func syncIsEvictedPlaceholder(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path) else { return false }
        let placeholder = LibraryLayout.iCloudPlaceholderURL(for: url)
        guard fm.fileExists(atPath: placeholder.path) else { return false }
        try? fm.startDownloadingUbiquitousItem(at: url)
        return true
    }

    private nonisolated static func syncEnsureDirectory(_ url: URL) throws {
        if !syncIsDirectory(url) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    private nonisolated static func syncReadData(at url: URL) throws -> Data {
        try ConflictFileResolver.coordinatedRead(at: url)
    }

    private nonisolated static func syncWriteData(_ data: Data, to url: URL) throws {
        try syncEnsureDirectory(url.deletingLastPathComponent())
        try ConflictFileResolver.coordinatedWrite(data, to: url)
    }

    private nonisolated static func syncAppend(_ data: Data, to url: URL) throws {
        try syncEnsureDirectory(url.deletingLastPathComponent())
        let wasEvicted = syncIsEvictedPlaceholder(url)
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: url, options: [],
            writingItemAt: url, options: .forReplacing,
            error: &coordinationError
        ) { readURL, writeURL in
            do {
                if FileManager.default.fileExists(atPath: readURL.path) {
                    var combined = try Data(contentsOf: readURL)
                    combined.append(data)
                    try combined.write(to: writeURL, options: .atomic)
                } else if wasEvicted || syncIsEvictedPlaceholder(writeURL) {
                    throw CocoaError(.fileReadNoSuchFile, userInfo: [
                        NSLocalizedDescriptionKey: "Refused to overwrite evicted iCloud file \(writeURL.lastPathComponent) while appending."
                    ])
                } else {
                    try data.write(to: writeURL, options: .atomic)
                }
            } catch { writeError = error }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }

    private nonisolated static func freeURL(in directory: URL, name: String) -> URL {
        let base = LibraryLayout.stripExtension(name)
        let ext = (name as NSString).pathExtension
        var candidate = directory.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }
}
