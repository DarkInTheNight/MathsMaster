import Foundation

/// What a "Recently Deleted" entry holds.
enum TrashKind: String, Codable, Hashable, Sendable {
    case course, document, inboxJob
}

/// One moved file or folder: where it was (relative to the library root) and where it now is
/// (relative to the entry's own folder).
struct TrashItem: Codable, Hashable, Sendable {
    var original: String
    var stored: String
}

/// `.trash/<id>/record.json`: what was deleted, when, and how to put it back.
struct TrashRecord: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var kind: TrashKind
    /// "Linear Algebra", "Lecture 3 notes", …
    var title: String
    /// "3 notebooks, 2 example sheets and 40 cards go with it."
    var detail: String
    var deletedAt: Date
    /// The first item is the primary one (the PDF, the notebook package, the course folder).
    var items: [TrashItem]
    /// Courses: the manifest entry to bring back. Documents: nil (`courseID` says where they belong).
    var course: Course?
    var courseID: UUID?
    var courseName: String?
}

enum TrashError: Error, Equatable, LocalizedError {
    case nothingToDelete
    case missingEntry
    var errorDescription: String? {
        switch self {
        case .nothingToDelete: return "That item is already gone from the library folder."
        case .missingEntry: return "That item is no longer in Recently Deleted."
        }
    }
}

/// Recently Deleted (Settings): deleting never erases, it moves files into `.trash/<id>/items/…` inside the
/// library folder together with a `record.json`, so the item can be restored (to its old place, under a free
/// name if that place is taken) or emptied for good. Pure file logic: `move` is injected so the app can use a
/// coordinated (iCloud-safe) move while tests use plain `FileManager`.
struct LibraryTrash {
    let root: URL
    var move: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }

    static let recordFile = "record.json"
    static let itemsDir = "items"

    var trashURL: URL { Self.url(LibraryLayout.trashDir, in: root) }

    func entryURL(_ id: UUID) -> URL { trashURL.appendingPathComponent(id.uuidString) }

    private static func url(_ relative: String, in root: URL) -> URL {
        relative.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1)) }
    }

    private func fileURL(_ relative: String) -> URL { Self.url(relative, in: root) }

    private var fm: FileManager { .default }

    // MARK: Deleting

    /// Moves the existing ones of `relativePaths` into a new trash entry. Paths that don't exist are skipped;
    /// if none exist, nothing happens and `nothingToDelete` is thrown. If a move fails, the ones already moved
    /// are put back, so a failed delete leaves the library as it was.
    @discardableResult
    func trash(kind: TrashKind, title: String, detail: String, relativePaths: [String],
               course: Course? = nil, courseID: UUID? = nil, courseName: String? = nil,
               now: Date = Date(), id: UUID = UUID()) throws -> TrashRecord {
        let existing = relativePaths.filter { fm.fileExists(atPath: fileURL($0).path) }
        // A course whose folder was never created can still be deleted (and restored from its record).
        guard !existing.isEmpty || course != nil else { throw TrashError.nothingToDelete }
        try fm.createDirectory(at: entryURL(id), withIntermediateDirectories: true)

        let entry = entryURL(id)
        var moved: [(from: URL, to: URL)] = []
        var items: [TrashItem] = []
        do {
            for (index, path) in existing.enumerated() {
                let source = fileURL(path)
                let folder = entry.appendingPathComponent(Self.itemsDir).appendingPathComponent(String(index))
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let destination = folder.appendingPathComponent(source.lastPathComponent)
                try move(source, destination)
                moved.append((source, destination))
                items.append(TrashItem(original: path, stored: "\(Self.itemsDir)/\(index)/\(source.lastPathComponent)"))
            }
            let record = TrashRecord(id: id, kind: kind, title: title, detail: detail, deletedAt: now, items: items,
                                     course: course, courseID: courseID, courseName: courseName)
            try JSONCoding.encode(record).write(to: entry.appendingPathComponent(Self.recordFile), options: .atomic)
            return record
        } catch {
            for pair in moved.reversed() { try? move(pair.to, pair.from) }
            try? fm.removeItem(at: entry)
            throw error
        }
    }

    // MARK: Listing

    /// Entries that have a readable `record.json`, newest first. (Loose files that older versions put straight
    /// into `.trash` have no record and are not listed.)
    func list() -> [TrashRecord] {
        let folders = (try? fm.contentsOfDirectory(at: trashURL, includingPropertiesForKeys: nil, options: [])) ?? []
        var records: [TrashRecord] = []
        for folder in folders {
            let file = folder.appendingPathComponent(Self.recordFile)
            guard let data = try? Data(contentsOf: file), let record = try? JSONCoding.decode(TrashRecord.self, from: data) else { continue }
            records.append(record)
        }
        return records.sorted { $0.deletedAt > $1.deletedAt }
    }

    func record(_ id: UUID) -> TrashRecord? { list().first { $0.id == id } }

    // MARK: Restoring

    /// Puts an entry back and removes it from the trash. Returns the relative paths the items now have, in
    /// order, which differ from `original` only when the old place was taken in the meantime (then every item
    /// gets the same numbered name, e.g. `Notes 2.pdf` and `Notes 2.pdf.ink`).
    @discardableResult
    func restore(_ record: TrashRecord) throws -> [String] {
        let entry = entryURL(record.id)
        guard fm.fileExists(atPath: entry.path) else { throw TrashError.missingEntry }
        let stem = Self.stem(ofFileName: ((record.items.first?.original ?? "") as NSString).lastPathComponent)

        var suffix = 1
        func target(_ item: TrashItem) -> String {
            suffix == 1 ? item.original : Self.renamed(path: item.original, stem: stem, number: suffix)
        }
        while record.items.contains(where: { fm.fileExists(atPath: fileURL(target($0)).path) }) { suffix += 1 }

        var placed: [(from: URL, to: URL)] = []
        var paths: [String] = []
        do {
            for item in record.items {
                let destination = fileURL(target(item))
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let source = entry.appendingPathComponent(item.stored)
                try move(source, destination)
                placed.append((source, destination))
                paths.append(target(item))
            }
        } catch {
            for pair in placed.reversed() { try? move(pair.to, pair.from) }
            throw error
        }
        try? fm.removeItem(at: entry)
        return paths
    }

    // MARK: Emptying

    func purge(_ record: TrashRecord) {
        try? fm.removeItem(at: entryURL(record.id))
    }

    /// Permanently removes every listed entry.
    func purgeAll() {
        for record in list() { purge(record) }
    }

    // MARK: Names

    /// The name without a document extension; folders keep their whole name (a course called "Probability 1.5").
    static func stem(ofFileName name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        let known = ["pdf", LibraryLayout.notebookExtension, LibraryLayout.sheetExtension, "json"]
        return known.contains(ext) ? LibraryLayout.stripExtension(name) : name
    }

    /// `Courses/Groups` → `Courses/Groups 2`; `…/Notes.pdf.ink` (stem "Notes") → `…/Notes 2.pdf.ink`.
    static func renamed(path: String, stem: String, number: Int) -> String {
        var parts = path.split(separator: "/").map(String.init)
        guard let last = parts.last else { return path }
        parts[parts.count - 1] = last.hasPrefix(stem) ? "\(stem) \(number)" + String(last.dropFirst(stem.count)) : "\(last) \(number)"
        return parts.joined(separator: "/")
    }
}
