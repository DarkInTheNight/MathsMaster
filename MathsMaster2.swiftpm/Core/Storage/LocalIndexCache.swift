import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Cached summary of one document in `LocalIndexCache` (paths are library-relative so the cache stays valid
/// even if the iCloud Drive mount path changes). Plain files in iCloud Drive remain 100% the source of truth.
struct CachedDocumentRecord: Hashable, Sendable {
    var id: UUID
    var courseID: UUID
    var kind: DocumentKind
    var title: String
    var fileRelativePath: String
    var manifestRelativePath: String
    var pageCount: Int
    var updatedAt: Date
    var sheet: ExampleSheetInfo?
    var pastPaperMeta: PastPaperMeta?
    var supoMeta: SupoDocumentMeta? = nil
    /// File modification timestamp of `document.json` when this row was cached (seconds since 1970).
    var manifestMtime: Double
    /// File size in bytes of `document.json` when this row was cached.
    var manifestSize: Int64
}

/// File stamp of one review log (`Reviews/<install>/<yyyy-MM>.jsonl`) used to watermark cached FSRS snapshots.
struct ReviewFileStamp: Hashable, Sendable {
    var relativePath: String
    var size: Int64
    var mtimeMillis: Int64
}

/// Cached FSRS + Two-Phase Exam Mastery scheduling state across all cards, invalidated whenever the review-log watermark changes.
struct CachedFSRSSnapshot: Equatable, Sendable {
    var watermark: String
    var states: [UUID: CardSchedule]
    var masteryStates: [UUID: CardMasterySchedule] = [:]
    var reviewedStudyDays: Set<CalendarDate>
    var latestEffectiveTime: Date
    var entryCount: Int
}

/// One searchable record indexed in the local FTS5 `search_index` table (ready for Phase 3 Unified Instant Search).
struct SearchIndexItem: Hashable, Sendable {
    enum EntityType: String, Codable, Hashable, Sendable {
        case course
        case document
        case card
    }

    var entityID: UUID
    var entityType: EntityType
    var courseID: UUID?
    var title: String
    var body: String
    var tags: String
}

/// One full-text search hit returned by `LocalIndexCache.search(_:)`.
struct SearchIndexHit: Hashable, Sendable {
    var entityID: UUID
    var entityType: SearchIndexItem.EntityType
    var courseID: UUID?
    var title: String
    var snippet: String
    var rank: Double
}

/// `(file_mtime, file_size)` a PDF was indexed at; an unchanged stamp means the PDF is skipped.
struct PDFIndexStamp: Hashable, Sendable {
    var mtime: Double
    var size: Int64
}

/// One matching PDF page from the local `pdf_pages` FTS5 table.
struct PDFPageHit: Hashable, Sendable {
    var documentID: UUID
    var courseID: UUID?
    /// 0-based page index.
    var pageIndex: Int
    var snippet: String
    /// bm25 (more negative = better).
    var rank: Double
}

enum LocalIndexCacheError: Error, LocalizedError {
    case openFailed(String)
    case sqlFailed(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "SQLite cache open failed: \(msg)"
        case .sqlFailed(let msg): return "SQLite cache query failed: \(msg)"
        }
    }
}

/// Disposable local SQLite3 read cache (B3) stored in `Application Support/MathsMasterCache/`
/// (NEVER synced to iCloud Drive, excluded from backup, rebuildable from plain files at any time).
///
/// Caches:
/// 1. Course metadata & document summaries (invalidated by `document.json` mtime/size)
/// 2. Card FSRS scheduling snapshots (watermarked by all `Reviews/**/*.jsonl` mtime/size + scheduler params + timezone)
/// 3. Full-text `search_index` FTS5 virtual table (ready for Phase 3 Unified Instant Search)
final class LocalIndexCache: @unchecked Sendable {
    static let schemaVersion: Int32 = 3

    let databaseURL: URL
    private let queue = DispatchQueue(label: "com.darkinthenight.mathsmaster.indexcache", qos: .userInitiated)
    private var db: OpaquePointer?

    // MARK: Lifecycle

    /// Default cache directory: `Application Support/MathsMasterCache/` (marked `isExcludedFromBackup = true`).
    static func defaultDirectory() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        var dir = appSupport.appendingPathComponent("MathsMasterCache", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
            return dir
        } catch {
            return nil
        }
    }

    /// Opens (or recreates if corrupt/outdated) the disposable cache for `libraryID`. Never throws:
    /// if the local cache cannot be opened, returns `nil` so the app falls back seamlessly to plain files.
    static func open(libraryID: UUID, in directory: URL? = nil) -> LocalIndexCache? {
        guard let dir = directory ?? defaultDirectory() else { return nil }
        let url = dir.appendingPathComponent("\(libraryID.uuidString).sqlite")
        if let cache = try? LocalIndexCache(databaseURL: url) {
            return cache
        }
        // Disposable cache: wipe corrupt files and try once more from scratch.
        removeDatabaseFiles(at: url)
        return try? LocalIndexCache(databaseURL: url)
    }

    static func removeDatabaseFiles(at url: URL) {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let path = url.path + suffix
            if fm.fileExists(atPath: path) {
                try? fm.removeItem(atPath: path)
            }
        }
    }

    init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
        let dir = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try openAndMigrate()
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    func close() {
        queue.sync {
            if let db {
                sqlite3_close_v2(db)
                self.db = nil
            }
        }
    }

    /// Wipes all cached rows (rebuilt lazily from plain iCloud files on next read).
    func invalidateAll() {
        queue.sync {
            guard db != nil else { return }
            _ = exec("BEGIN IMMEDIATE;")
            _ = exec("DELETE FROM cache_meta;")
            _ = exec("DELETE FROM courses;")
            _ = exec("DELETE FROM documents;")
            _ = exec("DELETE FROM fsrs_snapshots;")
            _ = exec("DELETE FROM mastery_snapshots;")
            _ = exec("DELETE FROM search_index;")
            _ = exec("DELETE FROM pdf_pages;")
            _ = exec("DELETE FROM pdf_index_meta;")
            _ = exec("COMMIT;")
        }
    }

    private func openAndMigrate() throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close_v2(handle) }
            throw LocalIndexCacheError.openFailed(msg)
        }
        self.db = handle

        _ = exec("PRAGMA journal_mode = WAL;")
        _ = exec("PRAGMA synchronous = NORMAL;")
        _ = exec("PRAGMA busy_timeout = 3000;")

        let currentVersion = readUserVersion()
        // v1 → v2 is purely additive (`mastery_snapshots` + `pdf_*` via `CREATE TABLE IF NOT EXISTS`),
        // so upgrade in-place without wiping existing `search_index` / `pdf_pages` rows.
        // Recreate from scratch only on unknown future versions or invalid negative versions.
        if currentVersion < 0 || currentVersion > Self.schemaVersion {
            sqlite3_close_v2(handle)
            self.db = nil
            Self.removeDatabaseFiles(at: databaseURL)
            var fresh: OpaquePointer?
            let rc2 = sqlite3_open_v2(databaseURL.path, &fresh, flags, nil)
            guard rc2 == SQLITE_OK, let fresh else {
                if let fresh { sqlite3_close_v2(fresh) }
                throw LocalIndexCacheError.openFailed("recreate failed (\(rc2))")
            }
            self.db = fresh
            _ = exec("PRAGMA journal_mode = WAL;")
            _ = exec("PRAGMA synchronous = NORMAL;")
            _ = exec("PRAGMA busy_timeout = 3000;")
        }

        try createSchema()
        // v2 → v3 additive migration: add `supo_meta_json` column in-place without dropping
        // existing `search_index`, `pdf_pages`, or `mastery_snapshots` rows.
        if currentVersion > 0 && currentVersion < 3 {
            _ = exec("ALTER TABLE documents ADD COLUMN supo_meta_json BLOB;")
        }
        _ = exec("PRAGMA user_version = \(Self.schemaVersion);")
    }

    private func readUserVersion() -> Int32 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int(stmt, 0) : 0
    }

    private func createSchema() throws {
        let statements = [
            """
            CREATE TABLE IF NOT EXISTS cache_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS courses (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                year_id TEXT NOT NULL,
                term TEXT NOT NULL,
                colour TEXT NOT NULL,
                folder TEXT NOT NULL,
                lectures INTEGER,
                exam_date TEXT,
                sort_order INTEGER NOT NULL,
                archived INTEGER NOT NULL,
                part TEXT,
                updated_at REAL,
                json_blob BLOB NOT NULL
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS documents (
                id TEXT PRIMARY KEY,
                course_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                title TEXT NOT NULL,
                file_rel_path TEXT NOT NULL,
                manifest_rel_path TEXT NOT NULL,
                page_count INTEGER NOT NULL,
                updated_at REAL NOT NULL,
                sheet_json BLOB,
                past_paper_json BLOB,
                supo_meta_json BLOB,
                manifest_mtime REAL NOT NULL,
                manifest_size INTEGER NOT NULL
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_documents_course ON documents(course_id);",
            "CREATE INDEX IF NOT EXISTS idx_documents_manifest_path ON documents(manifest_rel_path);",
            """
            CREATE TABLE IF NOT EXISTS fsrs_snapshots (
                card_id TEXT PRIMARY KEY,
                phase TEXT NOT NULL,
                step INTEGER NOT NULL,
                stability REAL,
                difficulty REAL,
                due REAL,
                last_review REAL,
                interval_days INTEGER NOT NULL,
                reps INTEGER NOT NULL,
                lapses INTEGER NOT NULL,
                first_review REAL,
                total_ms INTEGER NOT NULL
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS mastery_snapshots (
                card_id TEXT PRIMARY KEY,
                cleared_through_pass INTEGER NOT NULL,
                last_cleared_day TEXT,
                spot_repeat_due_day TEXT,
                spot_repeat_origin_pass INTEGER,
                spot_repeat_scheduled_day TEXT,
                last_action_at REAL
            );
            """,
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS search_index USING fts5(
                entity_id UNINDEXED,
                entity_type UNINDEXED,
                course_id UNINDEXED,
                title,
                body,
                tags,
                tokenize='unicode61 remove_diacritics 2'
            );
            """,
            // v0.17: per-page PDF full text + (document_id, file_mtime, file_size) stamps so unchanged PDFs are skipped.
            """
            CREATE TABLE IF NOT EXISTS pdf_index_meta (
                document_id TEXT PRIMARY KEY,
                file_mtime REAL NOT NULL,
                file_size INTEGER NOT NULL,
                page_count INTEGER NOT NULL
            );
            """,
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS pdf_pages USING fts5(
                document_id UNINDEXED,
                course_id UNINDEXED,
                page_index UNINDEXED,
                body,
                tokenize='unicode61 remove_diacritics 2'
            );
            """,
        ]
        for sql in statements {
            if !exec(sql) {
                throw LocalIndexCacheError.sqlFailed(lastErrorMessage())
            }
        }
    }

    // MARK: Courses

    func replaceCourses(_ courses: [Course]) {
        queue.sync {
            guard db != nil else { return }
            guard exec("BEGIN IMMEDIATE;") else { return }
            _ = exec("DELETE FROM courses;")
            let sql = """
                INSERT OR REPLACE INTO courses
                (id, name, year_id, term, colour, folder, lectures, exam_date, sort_order, archived, part, updated_at, json_blob)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                for course in courses {
                    guard let blob = try? JSONCoding.encode(course, pretty: false) else { continue }
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    bindText(stmt, 1, course.id.uuidString)
                    bindText(stmt, 2, course.name)
                    bindText(stmt, 3, course.yearID.uuidString)
                    bindText(stmt, 4, course.term.rawValue)
                    bindText(stmt, 5, course.colour.rawValue)
                    bindText(stmt, 6, course.folder)
                    bindInt64(stmt, 7, course.lectures.map(Int64.init))
                    bindText(stmt, 8, course.examDate?.description)
                    bindInt64(stmt, 9, Int64(course.order))
                    bindInt64(stmt, 10, course.archived ? 1 : 0)
                    bindText(stmt, 11, course.part?.rawValue)
                    bindDouble(stmt, 12, course.updatedAt?.timeIntervalSince1970)
                    bindBlob(stmt, 13, blob)
                    _ = sqlite3_step(stmt)
                }
            }
            // Keep course titles searchable in FTS5 as well.
            _ = exec("DELETE FROM search_index WHERE entity_type = 'course';")
            for course in courses where !course.archived {
                insertSearchItemLocked(SearchIndexItem(
                    entityID: course.id,
                    entityType: .course,
                    courseID: course.id,
                    title: course.name,
                    body: "\(course.term.displayName) \(course.part?.displayName ?? "")",
                    tags: course.term.rawValue
                ))
            }
            _ = exec("COMMIT;")
        }
    }

    func loadCourses() -> [Course] {
        queue.sync {
            guard db != nil else { return [] }
            let sql = "SELECT json_blob FROM courses ORDER BY sort_order ASC, name ASC;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var result: [Course] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let blob = colData(stmt, 0), let course = try? JSONCoding.decode(Course.self, from: blob) {
                    result.append(course)
                }
            }
            return result
        }
    }

    // MARK: Document Summaries

    func replaceDocuments(_ docs: [CachedDocumentRecord], forCourse courseID: UUID) {
        queue.sync {
            guard db != nil else { return }
            guard exec("BEGIN IMMEDIATE;") else { return }

            var delStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM documents WHERE course_id = ?;", -1, &delStmt, nil) == SQLITE_OK {
                bindText(delStmt, 1, courseID.uuidString)
                _ = sqlite3_step(delStmt)
                sqlite3_finalize(delStmt)
            }

            var delSearch: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM search_index WHERE entity_type = 'document' AND course_id = ?;", -1, &delSearch, nil) == SQLITE_OK {
                bindText(delSearch, 1, courseID.uuidString)
                _ = sqlite3_step(delSearch)
                sqlite3_finalize(delSearch)
            }

            for doc in docs {
                upsertDocumentLocked(doc)
            }
            _ = exec("COMMIT;")
        }
    }

    func upsertDocument(_ doc: CachedDocumentRecord) {
        queue.sync {
            guard db != nil else { return }
            guard exec("BEGIN IMMEDIATE;") else { return }
            upsertDocumentLocked(doc)
            _ = exec("COMMIT;")
        }
    }

    func removeDocuments(forCourse courseID: UUID) {
        queue.sync {
            guard db != nil else { return }
            guard exec("BEGIN IMMEDIATE;") else { return }
            for sql in [
                "DELETE FROM pdf_index_meta WHERE document_id IN (SELECT id FROM documents WHERE course_id = ?);",
                "DELETE FROM pdf_pages WHERE course_id = ?;",
            ] {
                var ps: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &ps, nil) == SQLITE_OK {
                    bindText(ps, 1, courseID.uuidString)
                    _ = sqlite3_step(ps)
                    sqlite3_finalize(ps)
                }
            }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM documents WHERE course_id = ?;", -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, 1, courseID.uuidString)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
            var s2: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM search_index WHERE entity_type = 'document' AND course_id = ?;", -1, &s2, nil) == SQLITE_OK {
                bindText(s2, 1, courseID.uuidString)
                _ = sqlite3_step(s2)
                sqlite3_finalize(s2)
            }
            _ = exec("COMMIT;")
        }
    }

    private func upsertDocumentLocked(_ doc: CachedDocumentRecord) {
        let sql = """
            INSERT OR REPLACE INTO documents
            (id, course_id, kind, title, file_rel_path, manifest_rel_path, page_count, updated_at, sheet_json, past_paper_json, supo_meta_json, manifest_mtime, manifest_size)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, doc.id.uuidString)
            bindText(stmt, 2, doc.courseID.uuidString)
            bindText(stmt, 3, doc.kind.rawValue)
            bindText(stmt, 4, doc.title)
            bindText(stmt, 5, doc.fileRelativePath)
            bindText(stmt, 6, doc.manifestRelativePath)
            bindInt64(stmt, 7, Int64(doc.pageCount))
            bindDouble(stmt, 8, doc.updatedAt.timeIntervalSince1970)
            bindBlob(stmt, 9, doc.sheet.flatMap { try? JSONCoding.encode($0, pretty: false) })
            bindBlob(stmt, 10, doc.pastPaperMeta.flatMap { try? JSONCoding.encode($0, pretty: false) })
            bindBlob(stmt, 11, doc.supoMeta.flatMap { try? JSONCoding.encode($0, pretty: false) })
            bindDouble(stmt, 12, doc.manifestMtime)
            bindInt64(stmt, 13, doc.manifestSize)
            _ = sqlite3_step(stmt)
        }

        deleteSearchItemLocked(entityID: doc.id, entityType: .document)
        let extraBody = [
            doc.kind.displayName,
            doc.pastPaperMeta?.badgeText ?? "",
            doc.supoMeta?.role.displayName ?? "",
            doc.supoMeta?.supoTitle ?? "",
        ].filter { !$0.isEmpty }.joined(separator: " ")
        insertSearchItemLocked(SearchIndexItem(
            entityID: doc.id,
            entityType: .document,
            courseID: doc.courseID,
            title: doc.title,
            body: extraBody,
            tags: doc.kind.rawValue
        ))
    }

    func loadAllDocuments() -> [CachedDocumentRecord] {
        queue.sync {
            loadDocumentsLocked(courseID: nil)
        }
    }

    func loadDocuments(forCourse courseID: UUID) -> [CachedDocumentRecord] {
        queue.sync {
            loadDocumentsLocked(courseID: courseID)
        }
    }

    private func loadDocumentsLocked(courseID: UUID?) -> [CachedDocumentRecord] {
        guard db != nil else { return [] }
        let sql: String
        if courseID != nil {
            sql = """
                SELECT id, course_id, kind, title, file_rel_path, manifest_rel_path, page_count, updated_at, sheet_json, past_paper_json, supo_meta_json, manifest_mtime, manifest_size
                FROM documents WHERE course_id = ?;
            """
        } else {
            sql = """
                SELECT id, course_id, kind, title, file_rel_path, manifest_rel_path, page_count, updated_at, sheet_json, past_paper_json, supo_meta_json, manifest_mtime, manifest_size
                FROM documents;
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        if let courseID {
            bindText(stmt, 1, courseID.uuidString)
        }
        var result: [CachedDocumentRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = colString(stmt, 0), let id = UUID(uuidString: idStr),
                  let courseStr = colString(stmt, 1), let cID = UUID(uuidString: courseStr),
                  let kindRaw = colString(stmt, 2), let kind = DocumentKind(rawValue: kindRaw),
                  let title = colString(stmt, 3),
                  let fileRel = colString(stmt, 4),
                  let manifestRel = colString(stmt, 5),
                  let pageCount = colInt64(stmt, 6),
                  let updatedAt = colDouble(stmt, 7),
                  let mtime = colDouble(stmt, 11),
                  let size = colInt64(stmt, 12) else { continue }
            let sheet = colData(stmt, 8).flatMap { try? JSONCoding.decode(ExampleSheetInfo.self, from: $0) }
            let pastPaper = colData(stmt, 9).flatMap { try? JSONCoding.decode(PastPaperMeta.self, from: $0) }
            let supoMeta = colData(stmt, 10).flatMap { try? JSONCoding.decode(SupoDocumentMeta.self, from: $0) }
            result.append(CachedDocumentRecord(
                id: id,
                courseID: cID,
                kind: kind,
                title: title,
                fileRelativePath: fileRel,
                manifestRelativePath: manifestRel,
                pageCount: Int(pageCount),
                updatedAt: Date(timeIntervalSince1970: updatedAt),
                sheet: sheet,
                pastPaperMeta: pastPaper,
                supoMeta: supoMeta,
                manifestMtime: mtime,
                manifestSize: size
            ))
        }
        return result
    }

    // MARK: FSRS Snapshots (Watermarked by Review Log mtime/size)

    /// Computes a deterministic watermark covering every review `.jsonl` file's path, size, and mtime,
    /// plus scheduler settings, per-course mastery epochs, and local timezone (since B4 uses local 4 AM study days).
    static func computeReviewWatermark(
        files: [ReviewFileStamp],
        desiredRetention: Double,
        schedulers: [UUID: DeckScheduler],
        courseEpochs: [UUID: Int] = [:],
        timeZoneID: String = TimeZone.current.identifier
    ) -> String {
        var parts: [String] = []
        parts.append("v2|tz=\(timeZoneID)|ret=\(String(format: "%.4f", desiredRetention))")
        for (courseID, sched) in schedulers.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            let weights = sched.fsrsParams?.map { String(format: "%.6f", $0) }.joined(separator: ",") ?? ""
            let r = sched.desiredRetention.map { String(format: "%.4f", $0) } ?? ""
            parts.append("s:\(courseID.uuidString)=\(weights):\(r)")
        }
        for (courseID, epoch) in courseEpochs.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            parts.append("e:\(courseID.uuidString)=\(max(1, epoch))")
        }
        for file in files.sorted(by: { $0.relativePath < $1.relativePath }) {
            parts.append("f:\(file.relativePath)=\(file.size):\(file.mtimeMillis)")
        }
        return parts.joined(separator: "\n")
    }

    func loadFSRSSnapshot(matchingWatermark watermark: String) -> CachedFSRSSnapshot? {
        queue.sync {
            guard db != nil else { return nil }
            guard readMetaLocked("fsrs_watermark") == watermark else { return nil }

            let daysRaw = readMetaLocked("fsrs_reviewed_days") ?? "[]"
            let dayStrings = (try? JSONCoding.decode([String].self, from: Data(daysRaw.utf8))) ?? []
            let reviewedDays = Set(dayStrings.compactMap { CalendarDate(string: $0) })
            let latestEpoch = readMetaLocked("fsrs_latest_time").flatMap(Double.init) ?? Date.distantPast.timeIntervalSince1970
            let entryCount = readMetaLocked("fsrs_entry_count").flatMap(Int.init) ?? 0

            let sql = """
                SELECT card_id, phase, step, stability, difficulty, due, last_review, interval_days, reps, lapses, first_review, total_ms
                FROM fsrs_snapshots;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }

            var states: [UUID: CardSchedule] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = colString(stmt, 0), let cardID = UUID(uuidString: idStr),
                      let phaseRaw = colString(stmt, 1), let phase = CardPhase(rawValue: phaseRaw) else { continue }
                let schedule = CardSchedule(
                    phase: phase,
                    step: Int(colInt64(stmt, 2) ?? 0),
                    stability: colDouble(stmt, 3),
                    difficulty: colDouble(stmt, 4),
                    due: colDouble(stmt, 5).map { Date(timeIntervalSince1970: $0) },
                    lastReview: colDouble(stmt, 6).map { Date(timeIntervalSince1970: $0) },
                    intervalDays: Int(colInt64(stmt, 7) ?? 0),
                    reps: Int(colInt64(stmt, 8) ?? 0),
                    lapses: Int(colInt64(stmt, 9) ?? 0),
                    firstReview: colDouble(stmt, 10).map { Date(timeIntervalSince1970: $0) },
                    totalMs: Int(colInt64(stmt, 11) ?? 0)
                )
                states[cardID] = schedule
            }

            var masteryStates: [UUID: CardMasterySchedule] = [:]
            let masterySQL = """
                SELECT card_id, cleared_through_pass, last_cleared_day, spot_repeat_due_day,
                       spot_repeat_origin_pass, spot_repeat_scheduled_day, last_action_at
                FROM mastery_snapshots;
            """
            var mStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, masterySQL, -1, &mStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(mStmt) }
                while sqlite3_step(mStmt) == SQLITE_ROW {
                    guard let idStr = colString(mStmt, 0), let cardID = UUID(uuidString: idStr) else { continue }
                    let schedule = CardMasterySchedule(
                        clearedThroughPass: Int(colInt64(mStmt, 1) ?? 0),
                        lastClearedDay: colString(mStmt, 2).flatMap { CalendarDate(string: $0) },
                        spotRepeatDueDay: colString(mStmt, 3).flatMap { CalendarDate(string: $0) },
                        spotRepeatOriginPass: colInt64(mStmt, 4).map(Int.init),
                        spotRepeatScheduledDay: colString(mStmt, 5).flatMap { CalendarDate(string: $0) },
                        lastActionAt: colDouble(mStmt, 6).map { Date(timeIntervalSince1970: $0) }
                    )
                    masteryStates[cardID] = schedule
                }
            }

            return CachedFSRSSnapshot(
                watermark: watermark,
                states: states,
                masteryStates: masteryStates,
                reviewedStudyDays: reviewedDays,
                latestEffectiveTime: Date(timeIntervalSince1970: latestEpoch),
                entryCount: entryCount
            )
        }
    }

    func saveFSRSSnapshot(_ snapshot: CachedFSRSSnapshot) {
        queue.sync {
            guard db != nil else { return }
            guard exec("BEGIN IMMEDIATE;") else { return }
            _ = exec("DELETE FROM fsrs_snapshots;")
            _ = exec("DELETE FROM mastery_snapshots;")

            let sql = """
                INSERT OR REPLACE INTO fsrs_snapshots
                (card_id, phase, step, stability, difficulty, due, last_review, interval_days, reps, lapses, first_review, total_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                for (cardID, s) in snapshot.states {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    bindFSRSSchedule(stmt, cardID: cardID, schedule: s)
                    _ = sqlite3_step(stmt)
                }
            }

            let masterySQL = """
                INSERT OR REPLACE INTO mastery_snapshots
                (card_id, cleared_through_pass, last_cleared_day, spot_repeat_due_day,
                 spot_repeat_origin_pass, spot_repeat_scheduled_day, last_action_at)
                VALUES (?, ?, ?, ?, ?, ?, ?);
            """
            var mStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, masterySQL, -1, &mStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(mStmt) }
                for (cardID, m) in snapshot.masteryStates {
                    sqlite3_reset(mStmt)
                    sqlite3_clear_bindings(mStmt)
                    bindMasterySchedule(mStmt, cardID: cardID, schedule: m)
                    _ = sqlite3_step(mStmt)
                }
            }

            let dayStrings = snapshot.reviewedStudyDays.map(\.description).sorted()
            let daysJSON = (try? JSONCoding.encode(dayStrings, pretty: false)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            writeMetaLocked("fsrs_watermark", snapshot.watermark)
            writeMetaLocked("fsrs_reviewed_days", daysJSON)
            writeMetaLocked("fsrs_latest_time", String(snapshot.latestEffectiveTime.timeIntervalSince1970))
            writeMetaLocked("fsrs_entry_count", String(snapshot.entryCount))
            _ = exec("COMMIT;")
        }
    }

    /// Incrementally updates a single graded card's FSRS row (and optional Two-Phase mastery row) and refreshes the watermark in O(1).
    func updateFSRSCard(
        _ cardID: UUID,
        schedule: CardSchedule,
        mastery: CardMasterySchedule? = nil,
        reviewedStudyDays: Set<CalendarDate>,
        latestEffectiveTime: Date,
        entryCount: Int,
        watermark: String
    ) {
        queue.sync {
            guard db != nil else { return }
            guard exec("BEGIN IMMEDIATE;") else { return }
            let sql = """
                INSERT OR REPLACE INTO fsrs_snapshots
                (card_id, phase, step, stability, difficulty, due, last_review, interval_days, reps, lapses, first_review, total_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                bindFSRSSchedule(stmt, cardID: cardID, schedule: schedule)
                _ = sqlite3_step(stmt)
            }
            if let mastery {
                let masterySQL = """
                    INSERT OR REPLACE INTO mastery_snapshots
                    (card_id, cleared_through_pass, last_cleared_day, spot_repeat_due_day,
                     spot_repeat_origin_pass, spot_repeat_scheduled_day, last_action_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?);
                """
                var mStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, masterySQL, -1, &mStmt, nil) == SQLITE_OK {
                    defer { sqlite3_finalize(mStmt) }
                    bindMasterySchedule(mStmt, cardID: cardID, schedule: mastery)
                    _ = sqlite3_step(mStmt)
                }
            }
            let dayStrings = reviewedStudyDays.map(\.description).sorted()
            let daysJSON = (try? JSONCoding.encode(dayStrings, pretty: false)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            writeMetaLocked("fsrs_watermark", watermark)
            writeMetaLocked("fsrs_reviewed_days", daysJSON)
            writeMetaLocked("fsrs_latest_time", String(latestEffectiveTime.timeIntervalSince1970))
            writeMetaLocked("fsrs_entry_count", String(entryCount))
            _ = exec("COMMIT;")
        }
    }

    private func bindMasterySchedule(_ stmt: OpaquePointer?, cardID: UUID, schedule m: CardMasterySchedule) {
        bindText(stmt, 1, cardID.uuidString)
        bindInt64(stmt, 2, Int64(m.clearedThroughPass))
        bindText(stmt, 3, m.lastClearedDay?.description)
        bindText(stmt, 4, m.spotRepeatDueDay?.description)
        bindInt64(stmt, 5, m.spotRepeatOriginPass.map(Int64.init))
        bindText(stmt, 6, m.spotRepeatScheduledDay?.description)
        bindDouble(stmt, 7, m.lastActionAt?.timeIntervalSince1970)
    }

    private func bindFSRSSchedule(_ stmt: OpaquePointer?, cardID: UUID, schedule s: CardSchedule) {
        bindText(stmt, 1, cardID.uuidString)
        bindText(stmt, 2, s.phase.rawValue)
        bindInt64(stmt, 3, Int64(s.step))
        bindDouble(stmt, 4, s.stability)
        bindDouble(stmt, 5, s.difficulty)
        bindDouble(stmt, 6, s.due?.timeIntervalSince1970)
        bindDouble(stmt, 7, s.lastReview?.timeIntervalSince1970)
        bindInt64(stmt, 8, Int64(s.intervalDays))
        bindInt64(stmt, 9, Int64(s.reps))
        bindInt64(stmt, 10, Int64(s.lapses))
        bindDouble(stmt, 11, s.firstReview?.timeIntervalSince1970)
        bindInt64(stmt, 12, Int64(s.totalMs))
    }

    // MARK: FTS5 Search Index (Ready for Phase 3 Unified Instant Search)

    func replaceSearchEntries(
        _ items: [SearchIndexItem],
        forEntityType type: SearchIndexItem.EntityType,
        courseID: UUID? = nil
    ) {
        queue.sync {
            guard db != nil else { return }
            guard exec("BEGIN IMMEDIATE;") else { return }
            if let courseID {
                var delStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM search_index WHERE entity_type = ? AND course_id = ?;", -1, &delStmt, nil) == SQLITE_OK {
                    bindText(delStmt, 1, type.rawValue)
                    bindText(delStmt, 2, courseID.uuidString)
                    _ = sqlite3_step(delStmt)
                    sqlite3_finalize(delStmt)
                }
            } else {
                var delStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM search_index WHERE entity_type = ?;", -1, &delStmt, nil) == SQLITE_OK {
                    bindText(delStmt, 1, type.rawValue)
                    _ = sqlite3_step(delStmt)
                    sqlite3_finalize(delStmt)
                }
            }
            for item in items {
                insertSearchItemLocked(item)
            }
            _ = exec("COMMIT;")
        }
    }

    func upsertSearchEntry(_ item: SearchIndexItem) {
        queue.sync {
            guard db != nil else { return }
            guard exec("BEGIN IMMEDIATE;") else { return }
            deleteSearchItemLocked(entityID: item.entityID, entityType: item.entityType)
            insertSearchItemLocked(item)
            _ = exec("COMMIT;")
        }
    }

    func removeSearchEntry(entityID: UUID, entityType: SearchIndexItem.EntityType) {
        queue.sync {
            guard db != nil else { return }
            deleteSearchItemLocked(entityID: entityID, entityType: entityType)
        }
    }

    /// Full-text search over `search_index` using safe FTS5 prefix matching (ranked by BM25).
    func search(
        _ query: String,
        entityType: SearchIndexItem.EntityType? = nil,
        courseID: UUID? = nil,
        limit: Int = 50
    ) -> [SearchIndexHit] {
        guard let ftsQuery = Self.fts5MatchQuery(from: query) else { return [] }
        return queue.sync {
            guard db != nil else { return [] }
            var clauses = ["search_index MATCH ?"]
            if entityType != nil { clauses.append("entity_type = ?") }
            if courseID != nil { clauses.append("course_id = ?") }
            let sql = """
                SELECT entity_id, entity_type, course_id, title, snippet(search_index, -1, '', '', '…', 18), bm25(search_index)
                FROM search_index
                WHERE \(clauses.joined(separator: " AND "))
                ORDER BY bm25(search_index)
                LIMIT ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var param: Int32 = 1
            bindText(stmt, param, ftsQuery); param += 1
            if let entityType { bindText(stmt, param, entityType.rawValue); param += 1 }
            if let courseID { bindText(stmt, param, courseID.uuidString); param += 1 }
            bindInt64(stmt, param, Int64(max(1, limit)))

            var hits: [SearchIndexHit] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = colString(stmt, 0), let entityID = UUID(uuidString: idStr),
                      let typeRaw = colString(stmt, 1), let type = SearchIndexItem.EntityType(rawValue: typeRaw),
                      let title = colString(stmt, 3) else { continue }
                let cID = colString(stmt, 2).flatMap(UUID.init(uuidString:))
                let snippet = colString(stmt, 4) ?? ""
                let rank = colDouble(stmt, 5) ?? 0
                hits.append(SearchIndexHit(
                    entityID: entityID,
                    entityType: type,
                    courseID: cID,
                    title: title,
                    snippet: snippet,
                    rank: rank
                ))
            }
            return hits
        }
    }

    // MARK: PDF page full-text index (v0.17)

    /// The stamp a PDF was last indexed at, or nil if never indexed.
    func pdfIndexStamp(documentID: UUID) -> PDFIndexStamp? {
        queue.sync {
            guard db != nil else { return nil }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT file_mtime, file_size FROM pdf_index_meta WHERE document_id = ?;", -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, documentID.uuidString)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return PDFIndexStamp(mtime: sqlite3_column_double(stmt, 0), size: sqlite3_column_int64(stmt, 1))
        }
    }

    /// Atomically replaces every indexed page of a document and records its stamp. Blank pages are skipped.
    func replacePDFPages(documentID: UUID, courseID: UUID, stamp: PDFIndexStamp, pages: [String]) {
        queue.sync {
            guard db != nil else { return }
            guard exec("BEGIN IMMEDIATE;") else { return }
            deletePDFPagesLocked(documentID)
            var ins: OpaquePointer?
            if sqlite3_prepare_v2(db, "INSERT INTO pdf_pages (document_id, course_id, page_index, body) VALUES (?, ?, ?, ?);", -1, &ins, nil) == SQLITE_OK {
                for (i, text) in pages.enumerated() {
                    let trimmed = PDFIndexPolicy.clamp(pageText: text.trimmingCharacters(in: .whitespacesAndNewlines))
                    if trimmed.isEmpty { continue }
                    sqlite3_reset(ins)
                    sqlite3_clear_bindings(ins)
                    bindText(ins, 1, documentID.uuidString)
                    bindText(ins, 2, courseID.uuidString)
                    bindInt64(ins, 3, Int64(i))
                    bindText(ins, 4, trimmed)
                    _ = sqlite3_step(ins)
                }
                sqlite3_finalize(ins)
            }
            var meta: OpaquePointer?
            if sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO pdf_index_meta (document_id, file_mtime, file_size, page_count) VALUES (?, ?, ?, ?);", -1, &meta, nil) == SQLITE_OK {
                bindText(meta, 1, documentID.uuidString)
                bindDouble(meta, 2, stamp.mtime)
                bindInt64(meta, 3, stamp.size)
                bindInt64(meta, 4, Int64(pages.count))
                _ = sqlite3_step(meta)
                sqlite3_finalize(meta)
            }
            if !exec("COMMIT;") { _ = exec("ROLLBACK;") }
        }
    }

    func removePDFPages(documentID: UUID) {
        queue.sync {
            guard db != nil else { return }
            guard exec("BEGIN IMMEDIATE;") else { return }
            deletePDFPagesLocked(documentID)
            _ = exec("COMMIT;")
        }
    }

    /// Number of indexed PDF page rows (for the "Reindex" status line).
    func pdfPageCount() -> Int {
        queue.sync {
            guard db != nil else { return 0 }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM pdf_pages;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }
    }

    /// BM25-ranked full-text search over indexed PDF pages (safe prefix matching, never opens a PDF).
    func searchPDFPages(_ query: String, limit: Int = 40) -> [PDFPageHit] {
        guard let ftsQuery = Self.fts5MatchQuery(from: query) else { return [] }
        return queue.sync {
            guard db != nil else { return [] }
            let sql = """
                SELECT document_id, course_id, page_index, snippet(pdf_pages, 3, '', '', '…', 20), bm25(pdf_pages)
                FROM pdf_pages
                WHERE pdf_pages MATCH ?
                ORDER BY bm25(pdf_pages)
                LIMIT ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, ftsQuery)
            bindInt64(stmt, 2, Int64(max(1, limit)))
            var hits: [PDFPageHit] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = colString(stmt, 0), let docID = UUID(uuidString: idStr),
                      let page = colInt64(stmt, 2) else { continue }
                hits.append(PDFPageHit(
                    documentID: docID,
                    courseID: colString(stmt, 1).flatMap(UUID.init(uuidString:)),
                    pageIndex: Int(page),
                    snippet: colString(stmt, 3) ?? "",
                    rank: colDouble(stmt, 4) ?? 0
                ))
            }
            return hits
        }
    }

    private func deletePDFPagesLocked(_ documentID: UUID) {
        for sql in ["DELETE FROM pdf_pages WHERE document_id = ?;", "DELETE FROM pdf_index_meta WHERE document_id = ?;"] {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, 1, documentID.uuidString)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    /// Converts arbitrary user input into a safe FTS5 MATCH expression (`"token1"* "token2"*`),
    /// immune to FTS5 syntax errors on quotes, parentheses, colons, or LaTeX backslashes.
    static func fts5MatchQuery(from raw: String) -> String? {
        let tokens = raw
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        return tokens.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    /// Strips HTML tags (and `<svg>...</svg>` blocks) for clean FTS5 indexing of flashcards.
    static func plainText(fromHTML html: String) -> String {
        var text = html
        if let svgRegex = try? NSRegularExpression(pattern: #"<svg\b[\s\S]*?</svg>"#, options: [.caseInsensitive]) {
            text = svgRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        }
        if let tagRegex = try? NSRegularExpression(pattern: #"<[^>]+>"#) {
            text = tagRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        }
        return text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Convenience helper to turn a live `Card` into a `SearchIndexItem`.
    static func searchItem(for card: Card) -> SearchIndexItem {
        let tagParts = [card.label.rawValue] + card.tags + (card.lecture.map { ["lecture \($0)"] } ?? [])
        let titlePlain = UnifiedSearch.normalizeForSearch(card.front)
        let bodyPlain = UnifiedSearch.normalizeForSearch(card.back)
        return SearchIndexItem(
            entityID: card.id,
            entityType: .card,
            courseID: card.courseID,
            title: titlePlain.isEmpty ? plainText(fromHTML: card.front) : titlePlain,
            body: bodyPlain.isEmpty ? plainText(fromHTML: card.back) : bodyPlain,
            tags: tagParts.joined(separator: " ")
        )
    }

    private func deleteSearchItemLocked(entityID: UUID, entityType: SearchIndexItem.EntityType) {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM search_index WHERE entity_id = ? AND entity_type = ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, entityID.uuidString)
            bindText(stmt, 2, entityType.rawValue)
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    private func insertSearchItemLocked(_ item: SearchIndexItem) {
        let sql = "INSERT INTO search_index (entity_id, entity_type, course_id, title, body, tags) VALUES (?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, item.entityID.uuidString)
            bindText(stmt, 2, item.entityType.rawValue)
            bindText(stmt, 3, item.courseID?.uuidString ?? "")
            bindText(stmt, 4, item.title)
            bindText(stmt, 5, item.body)
            bindText(stmt, 6, item.tags)
            _ = sqlite3_step(stmt)
        }
    }

    // MARK: Meta & Low-level SQLite Helpers

    private func readMetaLocked(_ key: String) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM cache_meta WHERE key = ?;", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return colString(stmt, 0)
    }

    private func writeMetaLocked(_ key: String, _ value: String) {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO cache_meta (key, value) VALUES (?, ?);", -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, key)
            bindText(stmt, 2, value)
            _ = sqlite3_step(stmt)
        }
    }

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        guard let db else { return false }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if let errMsg { sqlite3_free(errMsg) }
        return rc == SQLITE_OK
    }

    private func lastErrorMessage() -> String {
        guard let db else { return "database closed" }
        return String(cString: sqlite3_errmsg(db))
    }

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
        if let value {
            value.withCString { sqlite3_bind_text(stmt, idx, $0, -1, sqliteTransient) }
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func bindInt64(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Int64?) {
        if let value {
            sqlite3_bind_int64(stmt, idx, value)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func bindDouble(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Double?) {
        if let value {
            sqlite3_bind_double(stmt, idx, value)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func bindBlob(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Data?) {
        guard let value else {
            sqlite3_bind_null(stmt, idx)
            return
        }
        if value.isEmpty {
            sqlite3_bind_blob(stmt, idx, "", 0, sqliteTransient)
        } else {
            value.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, idx, raw.baseAddress, Int32(raw.count), sqliteTransient)
            }
        }
    }

    private func colString(_ stmt: OpaquePointer?, _ col: Int32) -> String? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, col) else { return nil }
        return String(cString: ptr)
    }

    private func colInt64(_ stmt: OpaquePointer?, _ col: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, col)
    }

    private func colDouble(_ stmt: OpaquePointer?, _ col: Int32) -> Double? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, col)
    }

    private func colData(_ stmt: OpaquePointer?, _ col: Int32) -> Data? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, col))
        if count == 0 { return Data() }
        guard let ptr = sqlite3_column_blob(stmt, col) else { return nil }
        return Data(bytes: ptr, count: count)
    }
}
