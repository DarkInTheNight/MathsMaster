import Foundation

/// Outcome of a conflict-aware read or write operation.
struct ConflictResolution<T> {
    var value: T
    var mergedConflictCount: Int
    var diskModifiedAt: Date?
}

extension ConflictResolution: Sendable where T: Sendable {}

/// Merge-on-read and merge-before-write iCloud conflict resolver for `library.json`, `document.json`,
/// and `cards.json` (B3). Detects ` 2`, `(1)`, and ` (1)` conflict copies, merges them by `updatedAt` / UUID,
/// writes the merged canonical file first, and safely moves each merged conflict copy to `.trash` via `LibraryTrash`.
struct ConflictFileResolver {
    let root: URL
    var readData: (URL) throws -> Data
    var writeData: (Data, URL) throws -> Void
    var trash: LibraryTrash

    init(
        root: URL,
        readData: @escaping (URL) throws -> Data = ConflictFileResolver.coordinatedRead,
        writeData: @escaping (Data, URL) throws -> Void = ConflictFileResolver.coordinatedWrite,
        move: @escaping (URL, URL) throws -> Void = ConflictFileResolver.coordinatedMove
    ) {
        self.root = root
        self.readData = readData
        self.writeData = writeData
        self.trash = LibraryTrash(root: root, move: move)
    }

    // MARK: Discovery

    /// Returns materialized iCloud conflict copies (` 2`, `(1)`, ` (1)`) in the same folder as `canonicalURL`.
    func conflictCopies(for canonicalURL: URL) -> [URL] {
        let dir = canonicalURL.deletingLastPathComponent()
        let canonicalName = canonicalURL.lastPathComponent
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: []) else {
            return []
        }
        var copies: [URL] = []
        for item in items {
            let name = item.lastPathComponent
            if let real = LibraryLayout.realNameForICloudPlaceholder(name) {
                if DeckMerge.isConflictCopy(fileName: real, of: canonicalName) {
                    let realURL = dir.appendingPathComponent(real)
                    try? fm.startDownloadingUbiquitousItem(at: realURL)
                }
                continue
            }
            if DeckMerge.isConflictCopy(fileName: name, of: canonicalName) {
                copies.append(item)
            }
        }
        return copies.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    // MARK: Merge-on-read

    /// Reads `canonicalURL` and folds in any sibling iCloud conflict copies (` 2`, `(1)`, ` (1)`).
    /// When conflicts are merged, writes the merged canonical file FIRST, then moves each merged conflict copy
    /// to `.trash` via `LibraryTrash` (unread or corrupt conflict copies are left untouched).
    func readMerging<T: Codable>(
        _ type: T.Type,
        at canonicalURL: URL,
        merge: (T, T, Date?, Date?) -> T
    ) throws -> ConflictResolution<T> {
        let fm = FileManager.default
        let conflicts = conflictCopies(for: canonicalURL)

        var merged: T
        var primaryModDate: Date?
        var mergedConflicts: [URL] = []

        if fm.fileExists(atPath: canonicalURL.path) {
            let data = try readData(canonicalURL)
            merged = try JSONCoding.decode(type, from: data)
            primaryModDate = modificationDate(of: canonicalURL)
        } else if !conflicts.isEmpty && !fm.fileExists(atPath: LibraryLayout.iCloudPlaceholderURL(for: canonicalURL).path) {
            // Canonical is absent (and not an evicted placeholder), but conflict copy(ies) exist: promote first readable one.
            var promoted: (T, Date?, URL)?
            for copyURL in conflicts {
                if let data = try? readData(copyURL), let decoded = try? JSONCoding.decode(type, from: data) {
                    promoted = (decoded, modificationDate(of: copyURL), copyURL)
                    break
                }
            }
            guard let (firstValue, firstMod, firstURL) = promoted else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            merged = firstValue
            primaryModDate = firstMod
            mergedConflicts.append(firstURL)
        } else {
            // Let coordinated read handle normal missing / evicted error semantics.
            let data = try readData(canonicalURL)
            merged = try JSONCoding.decode(type, from: data)
            primaryModDate = modificationDate(of: canonicalURL)
        }

        for copyURL in conflicts where !mergedConflicts.contains(copyURL) {
            guard let data = try? readData(copyURL),
                  let other = try? JSONCoding.decode(type, from: data) else { continue }
            let otherMod = modificationDate(of: copyURL)
            merged = merge(merged, other, primaryModDate, otherMod)
            if let otherMod, primaryModDate == nil || otherMod > (primaryModDate ?? .distantPast) {
                primaryModDate = otherMod
            }
            mergedConflicts.append(copyURL)
        }

        if !mergedConflicts.isEmpty {
            let encoded = try JSONCoding.encode(merged)
            try writeData(encoded, canonicalURL)
            trashConflictCopies(mergedConflicts, canonicalName: canonicalURL.lastPathComponent)
            return ConflictResolution(
                value: merged,
                mergedConflictCount: mergedConflicts.count,
                diskModifiedAt: modificationDate(of: canonicalURL)
            )
        }

        return ConflictResolution(value: merged, mergedConflictCount: 0, diskModifiedAt: primaryModDate)
    }

    // MARK: Merge-before-write

    /// Merges any sibling iCloud conflict copies (and, when `mergeWithExistingCanonical` is true or the canonical
    /// file changed externally since `knownDiskModifiedAt`, the on-disk canonical file) into `value` BEFORE writing,
    /// then safely moves merged conflict copies to `.trash` via `LibraryTrash`.
    func writeMerging<T: Codable>(
        _ value: T,
        to canonicalURL: URL,
        knownDiskModifiedAt: Date? = nil,
        mergeWithExistingCanonical: Bool = false,
        merge: (T, T, Date?, Date?) -> T
    ) throws -> ConflictResolution<T> {
        let fm = FileManager.default
        let now = Date()
        var merged = value
        var mergedConflicts: [URL] = []

        if fm.fileExists(atPath: canonicalURL.path) {
            let diskMod = modificationDate(of: canonicalURL)
            let changedExternally: Bool
            if let known = knownDiskModifiedAt, let diskMod {
                changedExternally = abs(diskMod.timeIntervalSince(known)) > 0.001
            } else {
                changedExternally = false
            }
            if mergeWithExistingCanonical || changedExternally,
               let data = try? readData(canonicalURL),
               let onDisk = try? JSONCoding.decode(T.self, from: data) {
                merged = merge(merged, onDisk, now, diskMod)
            }
        }

        for copyURL in conflictCopies(for: canonicalURL) {
            guard let data = try? readData(copyURL),
                  let other = try? JSONCoding.decode(T.self, from: data) else { continue }
            let otherMod = modificationDate(of: copyURL)
            merged = merge(merged, other, now, otherMod)
            mergedConflicts.append(copyURL)
        }

        let encoded = try JSONCoding.encode(merged)
        try writeData(encoded, canonicalURL)

        if !mergedConflicts.isEmpty {
            trashConflictCopies(mergedConflicts, canonicalName: canonicalURL.lastPathComponent)
        }

        return ConflictResolution(
            value: merged,
            mergedConflictCount: mergedConflicts.count,
            diskModifiedAt: modificationDate(of: canonicalURL)
        )
    }

    // MARK: Helpers

    private func trashConflictCopies(_ urls: [URL], canonicalName: String) {
        for url in urls {
            let rel = relativePath(of: url)
            _ = try? trash.trash(
                kind: .conflictCopy,
                title: url.lastPathComponent,
                detail: "Merged iCloud conflict copy of \(canonicalName)",
                relativePaths: [rel]
            )
        }
    }

    private func relativePath(of url: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath) else { return url.lastPathComponent }
        return String(path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func modificationDate(of url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    static func coordinatedRead(at url: URL) throws -> Data {
        var coordinationError: NSError?
        var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            result = Result { try Data(contentsOf: readURL) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    static func coordinatedWrite(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { writeURL in
            do { try data.write(to: writeURL, options: .atomic) } catch { writeError = error }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }

    static func coordinatedMove(_ source: URL, _ destination: URL) throws {
        var coordinationError: NSError?
        var moveError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: source, options: .forMoving,
            writingItemAt: destination, options: .forReplacing,
            error: &coordinationError
        ) { from, to in
            do { try FileManager.default.moveItem(at: from, to: to) } catch { moveError = error }
        }
        if let coordinationError { throw coordinationError }
        if let moveError { throw moveError }
    }
}
