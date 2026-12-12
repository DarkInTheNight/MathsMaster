import Foundation
import SQLite3
import Testing
@testable import MathsMasterCore

// v0.18 crash hardening: the v0.17 iPad crash audit (PDF indexer, SQLite cache threading + migration,
// schedule/.ical parsing, unified search and mini-calendar edge cases on malformed / empty / hostile data).

private func makeTempDir(_ name: String) -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mm-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// MARK: - SQLite cache: threading

@Suite struct LocalIndexCacheConcurrencyTests {
    @Test func concurrentFTS5ReadsAndPDFPageWritesNeverCrashOrCorrupt() throws {
        let dir = makeTempDir("sqlite-threads")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = try LocalIndexCache(databaseURL: dir.appendingPathComponent("c.sqlite"))
        defer { cache.close() }

        let docCount = 12
        let pagesPerDoc = 30
        let courseID = UUID()
        let docIDs = (0..<docCount).map { _ in UUID() }
        let card = Card.new(courseID: courseID, front: "Cauchy Schwarz inequality", back: "\\(|x\\cdot y| \\le |x||y|\\)")

        // 8 workers x 40 iterations: writers (PDF pages, card entries, courses/documents) mixed with readers.
        DispatchQueue.concurrentPerform(iterations: 8 * 40) { i in
            switch i % 8 {
            case 0, 1, 2:
                let d = (i / 8) % docCount
                let pages = (0..<pagesPerDoc).map { "page \($0) of document \(d) mentions eigenvalue and Cauchy theory" }
                cache.replacePDFPages(
                    documentID: docIDs[d], courseID: courseID,
                    stamp: PDFIndexStamp(mtime: Double(i), size: Int64(i)), pages: pages
                )
            case 3:
                cache.replaceSearchEntries([LocalIndexCache.searchItem(for: card)], forEntityType: .card)
            case 4:
                _ = cache.searchPDFPages("eigenvalue Cauchy", limit: 20)
            case 5:
                _ = cache.search("Cauchy Schwarz", limit: 20)
                _ = cache.pdfIndexStamp(documentID: docIDs[i % docCount])
            case 6:
                _ = cache.pdfPageCount()
                _ = cache.loadAllDocuments()
            default:
                cache.removePDFPages(documentID: docIDs[(i / 8) % docCount])
            }
        }

        // The database is still healthy: rewrite every document once more and verify exact counts.
        for (n, id) in docIDs.enumerated() {
            cache.replacePDFPages(
                documentID: id, courseID: courseID, stamp: PDFIndexStamp(mtime: 1, size: Int64(n)),
                pages: (0..<pagesPerDoc).map { "final page \($0) about eigenvalues" }
            )
        }
        #expect(cache.pdfPageCount() == docCount * pagesPerDoc)
        #expect(cache.searchPDFPages("final eigenvalues", limit: 500).count == docCount * pagesPerDoc)
        #expect(cache.pdfIndexStamp(documentID: docIDs[3]) == PDFIndexStamp(mtime: 1, size: 3))
    }

    @Test func queriesAfterCloseAreSafeNoOps() throws {
        let dir = makeTempDir("sqlite-closed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = try LocalIndexCache(databaseURL: dir.appendingPathComponent("c.sqlite"))
        cache.close()
        // A background indexer can outlive `LibraryStore.open()` closing the cache: everything must be a no-op.
        cache.replacePDFPages(documentID: UUID(), courseID: UUID(), stamp: PDFIndexStamp(mtime: 1, size: 1), pages: ["x"])
        #expect(cache.pdfPageCount() == 0)
        #expect(cache.searchPDFPages("x").isEmpty)
        #expect(cache.search("x").isEmpty)
        #expect(cache.pdfIndexStamp(documentID: UUID()) == nil)
        cache.invalidateAll()
        cache.close()
    }

    @Test func hostileQueriesAndPageTextAreSafe() throws {
        let dir = makeTempDir("sqlite-hostile")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = try LocalIndexCache(databaseURL: dir.appendingPathComponent("c.sqlite"))
        defer { cache.close() }
        let doc = UUID()
        let huge = String(repeating: "eigenvalue ", count: 20_000) // far more than the per-page cap
        cache.replacePDFPages(
            documentID: doc, courseID: UUID(), stamp: PDFIndexStamp(mtime: 1, size: 1),
            pages: ["", "   \n", huge, "NUL\u{0}inside \" quote ' and \\ backslash", "emoji 😀 αβγ"]
        )
        for q in ["\"", "'", "(", ")", "AND", "OR NOT", "*", "NEAR(", "\\(\\alpha\\)", "col:umn", "😀", "", "   ", String(repeating: "a", count: 5_000)] {
            _ = cache.searchPDFPages(q)
            _ = cache.search(q)
        }
        #expect(!cache.searchPDFPages("eigenvalue").isEmpty)
        #expect(cache.pdfPageCount() >= 1)
    }
}

// MARK: - SQLite cache: migration of an existing v0.15 / v0.16 database

@Suite struct LocalIndexCacheMigrationTests {
    /// Builds a database file exactly like the one an iPad has from v0.15/v0.16: schema version 1, no pdf_* tables.
    private func makeLegacyDatabase(at url: URL) {
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        let statements = [
            "PRAGMA journal_mode = WAL;",
            "CREATE TABLE cache_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);",
            "INSERT INTO cache_meta (key, value) VALUES ('fsrs.watermark', 'abc');",
            """
            CREATE TABLE courses (id TEXT PRIMARY KEY, name TEXT NOT NULL, year_id TEXT NOT NULL, term TEXT NOT NULL,
              colour TEXT NOT NULL, folder TEXT NOT NULL, lectures INTEGER, exam_date TEXT, sort_order INTEGER NOT NULL,
              archived INTEGER NOT NULL, part TEXT, updated_at REAL, json_blob BLOB NOT NULL);
            """,
            """
            CREATE TABLE documents (id TEXT PRIMARY KEY, course_id TEXT NOT NULL, kind TEXT NOT NULL, title TEXT NOT NULL,
              file_rel_path TEXT NOT NULL, manifest_rel_path TEXT NOT NULL, page_count INTEGER NOT NULL,
              updated_at REAL NOT NULL, sheet_json BLOB, past_paper_json BLOB, manifest_mtime REAL NOT NULL,
              manifest_size INTEGER NOT NULL);
            """,
            """
            CREATE TABLE fsrs_snapshots (card_id TEXT PRIMARY KEY, phase TEXT NOT NULL, step INTEGER NOT NULL,
              stability REAL, difficulty REAL, due REAL, last_review REAL, interval_days INTEGER NOT NULL,
              reps INTEGER NOT NULL, lapses INTEGER NOT NULL, first_review REAL, total_ms INTEGER NOT NULL);
            """,
            """
            CREATE VIRTUAL TABLE search_index USING fts5(entity_id UNINDEXED, entity_type UNINDEXED, course_id UNINDEXED,
              title, body, tags, tokenize='unicode61 remove_diacritics 2');
            """,
            "INSERT INTO search_index (entity_id, entity_type, course_id, title, body, tags) VALUES ('\(UUID().uuidString)', 'card', NULL, 'Legacy card', 'rank nullity theorem', '');",
            "PRAGMA user_version = 1;",
        ]
        for sql in statements {
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "legacy setup failed: \(sql)")
        }
        sqlite3_close_v2(db)
    }

    @Test func upgradesLegacyDatabaseWithoutPDFTablesAndKeepsOldRows() throws {
        let dir = makeTempDir("sqlite-migrate")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("legacy.sqlite")
        makeLegacyDatabase(at: url)

        let cache = try LocalIndexCache(databaseURL: url)
        defer { cache.close() }

        // Old rows survive the upgrade...
        #expect(cache.search("nullity").count == 1)
        // ...and the new v0.17 tables work straight away.
        #expect(cache.pdfPageCount() == 0)
        let doc = UUID()
        cache.replacePDFPages(documentID: doc, courseID: UUID(), stamp: PDFIndexStamp(mtime: 5, size: 9), pages: ["keyhole contour integral"])
        #expect(cache.searchPDFPages("keyhole").count == 1)
        #expect(cache.pdfIndexStamp(documentID: doc) == PDFIndexStamp(mtime: 5, size: 9))
    }

    @Test func reopeningAnUpgradedDatabaseIsIdempotent() throws {
        let dir = makeTempDir("sqlite-reopen")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("legacy.sqlite")
        makeLegacyDatabase(at: url)
        for round in 0..<3 {
            let cache = try LocalIndexCache(databaseURL: url)
            cache.replacePDFPages(documentID: UUID(), courseID: UUID(), stamp: PDFIndexStamp(mtime: Double(round), size: 1), pages: ["round \(round)"])
            #expect(cache.pdfPageCount() == round + 1)
            cache.close()
        }
    }

    @Test func corruptDatabaseFileIsRecreatedInsteadOfCrashing() throws {
        let dir = makeTempDir("sqlite-corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let libraryID = UUID()
        let file = dir.appendingPathComponent("\(libraryID.uuidString).sqlite")
        try Data((0..<4_096).map { UInt8($0 % 251) }).write(to: file)
        let cache = LocalIndexCache.open(libraryID: libraryID, in: dir)
        #expect(cache != nil)
        cache?.replacePDFPages(documentID: UUID(), courseID: UUID(), stamp: PDFIndexStamp(mtime: 1, size: 1), pages: ["hello world"])
        #expect(cache?.searchPDFPages("hello").count == 1)
        cache?.close()
    }

    @Test func newerSchemaVersionIsRebuiltNotReused() throws {
        let dir = makeTempDir("sqlite-newer")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("future.sqlite")
        var db: OpaquePointer?
        sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        sqlite3_exec(db, "CREATE TABLE junk (x); PRAGMA user_version = 99;", nil, nil, nil)
        sqlite3_close_v2(db)
        let cache = try LocalIndexCache(databaseURL: url)
        defer { cache.close() }
        cache.replacePDFPages(documentID: UUID(), courseID: UUID(), stamp: PDFIndexStamp(mtime: 1, size: 1), pages: ["fresh"])
        #expect(cache.searchPDFPages("fresh").count == 1)
    }
}

// MARK: - PDF indexer safety policy

@Suite struct PDFIndexPolicyTests {
    @Test func detectsICloudPlaceholderNames() {
        #expect(PDFIndexPolicy.isICloudPlaceholderName(".Notes.pdf.icloud"))
        #expect(!PDFIndexPolicy.isICloudPlaceholderName("Notes.pdf"))
        #expect(!PDFIndexPolicy.isICloudPlaceholderName("a.icloud"))
    }

    @Test func missingAndPlaceholderFilesAreNeverOpened() {
        let dir = makeTempDir("pdf-policy")
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(PDFIndexPolicy.fileState(of: dir.appendingPathComponent("nope.pdf")) == .missing)
        #expect(PDFIndexPolicy.fileState(of: dir.appendingPathComponent(".Evicted.pdf.icloud")) == .notDownloaded)
        // A directory is not a PDF either.
        #expect(PDFIndexPolicy.fileState(of: dir) == .missing)
    }

    @Test func emptyAndHugeFilesAreSkippedAndNormalFilesGetAStamp() throws {
        let dir = makeTempDir("pdf-policy-size")
        defer { try? FileManager.default.removeItem(at: dir) }

        let empty = dir.appendingPathComponent("empty.pdf")
        try Data().write(to: empty)
        #expect(PDFIndexPolicy.fileState(of: empty) == .missing)

        let small = dir.appendingPathComponent("small.pdf")
        try Data(repeating: 0x25, count: 1_234).write(to: small)
        guard case .local(let stamp) = PDFIndexPolicy.fileState(of: small) else {
            Issue.record("expected a local file")
            return
        }
        #expect(stamp.size == 1_234)

        // Sparse file just over the limit (no real disk usage).
        let big = dir.appendingPathComponent("big.pdf")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(PDFIndexPolicy.maxFileBytes) + 1)
        try handle.close()
        #expect(PDFIndexPolicy.fileState(of: big) == .tooLarge)
    }

    @Test func pageTextIsClamped() {
        let huge = String(repeating: "x", count: PDFIndexPolicy.maxCharactersPerPage * 3)
        #expect(PDFIndexPolicy.clamp(pageText: huge).count == PDFIndexPolicy.maxCharactersPerPage)
        #expect(PDFIndexPolicy.clamp(pageText: "short") == "short")
    }

    @Test func crashGuardQuarantinesTheFileTheAppDiedOn() throws {
        let suite = "mm-crashguard-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let guardRail = PDFIndexCrashGuard(defaults: defaults)
        let bad = UUID(), good = UUID()

        // Clean pass: nothing quarantined.
        guardRail.recoverFromPreviousCrash()
        guardRail.begin(documentID: good, size: 10)
        guardRail.end()
        guardRail.recoverFromPreviousCrash()
        #expect(!guardRail.isQuarantined(documentID: good, size: 10))

        // App "dies" while indexing `bad` (no `end()`): the next launch quarantines exactly that file.
        guardRail.begin(documentID: bad, size: 77)
        let nextLaunch = PDFIndexCrashGuard(defaults: defaults)
        nextLaunch.recoverFromPreviousCrash()
        #expect(nextLaunch.isQuarantined(documentID: bad, size: 77))
        #expect(!nextLaunch.isQuarantined(documentID: bad, size: 78)) // edited file gets another chance
        #expect(!nextLaunch.isQuarantined(documentID: good, size: 10))

        nextLaunch.clearQuarantine()
        #expect(!nextLaunch.isQuarantined(documentID: bad, size: 77))
    }
}

// MARK: - Dictionary safety

@Suite struct SafeDictionaryTests {
    @Test func duplicateKeysKeepFirstInsteadOfTrapping() {
        let id = UUID()
        let dict = Dictionary(safePairs: [(id, "first"), (UUID(), "other"), (id, "second")])
        #expect(dict.count == 2)
        #expect(dict[id] == "first")
        #expect(Dictionary<UUID, String>(safePairs: []).isEmpty)
    }
}

// MARK: - .ical / schedule robustness

@Suite struct ScheduleRobustnessTests {
    private func wrap(_ body: String) -> String {
        "BEGIN:VCALENDAR\r\nVERSION:2.0\r\n\(body)\r\nEND:VCALENDAR\r\n"
    }

    @Test func emptyAndGarbagePayloadsYieldNoEventsWithoutCrashing() {
        #expect(ICSParser.parse("").isEmpty)
        #expect(ICSParser.parse("\u{FEFF}").isEmpty)
        #expect(ICSParser.parse("not a calendar at all\n\n:::\n;;;==\n").isEmpty)
        #expect(ICSParser.parse(data: Data()).isEmpty)
        #expect(ICSParser.parse(data: Data([0xFF, 0xFE, 0x00, 0x80, 0xC3])).isEmpty)
        #expect(ICSParser.parse("BEGIN:VEVENT\nSUMMARY:No end marker\nDTSTART:20261012T100000Z").isEmpty)
        #expect(ICSParser.parse("END:VEVENT\nEND:VCALENDAR\nEND:VEVENT").isEmpty)
        #expect(ICSParser.parse(wrap("BEGIN:VEVENT\r\nEND:VEVENT")).isEmpty)
    }

    @Test func malformedDatesAndDurationsAreDropped() {
        let dates = ["", "x", "2026", "20261301T250000Z", "2026-10-12", "99999999T999999Z", "20261012T1", "20261012", "T", "²⁰²⁶¹⁰¹²T¹⁰⁰⁰⁰⁰"]
        for value in dates {
            let ics = wrap("BEGIN:VEVENT\r\nUID:u\r\nSUMMARY:Bad\r\nDTSTART:\(value)\r\nDURATION:PT\r\nEND:VEVENT")
            _ = ICSParser.parse(ics) // must not crash, result irrelevant
        }
        let durations = ["P", "PT", "-P", "PTXH", "P1Y", "PT99999999999999999999H", "PTH", "+", "-"]
        for d in durations {
            let ics = wrap("BEGIN:VEVENT\r\nUID:d\r\nSUMMARY:D\r\nDTSTART:20261012T100000Z\r\nDURATION:\(d)\r\nEND:VEVENT")
            let events = ICSParser.parse(ics)
            for e in events { #expect(e.end >= e.start) }
        }
    }

    @Test func hostileRecurrenceRulesAreBoundedAndNeverTrap() {
        let rules = [
            "FREQ=WEEKLY;INTERVAL=9223372036854775807;COUNT=5",
            "FREQ=DAILY;INTERVAL=9223372036854775807",
            "FREQ=WEEKLY;INTERVAL=-3;COUNT=4",
            "FREQ=WEEKLY;COUNT=999999999999",
            "FREQ=DAILY;COUNT=-5",
            "FREQ=WEEKLY;BYDAY=XX,YY,ZZ;COUNT=3",
            "FREQ=WEEKLY;UNTIL=garbage",
            "FREQ=WEEKLY;WKST=QQ;BYDAY=MO",
            "FREQ=YEARLY;COUNT=2",
            "FREQ=",
            "=;=;=",
            "COUNT=3",
        ]
        for rule in rules {
            let ics = wrap("BEGIN:VEVENT\r\nUID:r\r\nSUMMARY:Rule\r\nDTSTART;TZID=Europe/London:20261012T100000\r\nDTEND;TZID=Europe/London:20261012T110000\r\nRRULE:\(rule)\r\nEND:VEVENT")
            let events = ICSParser.parse(ics)
            #expect(events.count <= ICSParser.maxOccurrencesPerRule, "rule \(rule)")
        }
    }

    @Test func fullYearTimetableParsesQuickly() {
        var body = ""
        for i in 0..<600 {
            body += "BEGIN:VEVENT\r\nUID:ev\(i)\r\nSUMMARY:Lecture \(i % 21) Linear Algebra\r\nDTSTART;TZID=Europe/London:20261012T\(String(format: "%02d", 8 + i % 8))0000\r\nDTEND;TZID=Europe/London:20261012T\(String(format: "%02d", 9 + i % 8))0000\r\nRRULE:FREQ=WEEKLY;COUNT=8\r\nEND:VEVENT\r\n"
        }
        let start = Date()
        let events = ICSParser.parse(wrap(body))
        #expect(events.count == 600 * 8)
        #expect(Date().timeIntervalSince(start) < 20)
    }

    @Test func scheduleFileDecodingToleratesMissingAndExtraKeys() throws {
        let minimal = try JSONCoding.decode(ScheduleStoreFile.self, from: Data("{}".utf8))
        #expect(minimal.events.isEmpty && minimal.icalURLs.isEmpty)
        // The real owner file: ical URLs but no events.
        let real = try JSONCoding.decode(ScheduleStoreFile.self, from: Data(#"{"events":[],"icalURLs":["https://a.example/x.ical","https://a.example/x.ical","  "],"updatedAt":"2026-12-11T23:06:01Z","version":1,"futureKey":1}"#.utf8))
        #expect(real.icalURLs == ["https://a.example/x.ical"])
        // A corrupt event must fail with an error, never crash.
        #expect(throws: (any Error).self) {
            try JSONCoding.decode(ScheduleStoreFile.self, from: Data(#"{"events":[{"id":"nope"}]}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try JSONCoding.decode(ScheduleStoreFile.self, from: Data("[1,2".utf8))
        }
    }

    @Test func icalURLNormalisationRejectsGarbage() {
        #expect(ScheduleStoreFile.normalizedICalURL("") == nil)
        #expect(ScheduleStoreFile.normalizedICalURL("   ") == nil)
        #expect(ScheduleStoreFile.normalizedICalURL("not a url") == nil)
        #expect(ScheduleStoreFile.normalizedICalURL("ftp://x.example/a.ical") == nil)
        #expect(ScheduleStoreFile.normalizedICalURL("https://") == nil)
        #expect(ScheduleStoreFile.normalizedICalURL("webcal://") == nil)
        #expect(ScheduleStoreFile.normalizedICalURL("webcal://t.example/a.ical") == "https://t.example/a.ical")
    }

    @Test func mergeOfEmptyAndDuplicateInputsIsSafe() {
        let (events, summary) = ICSParser.mergeImported([], into: [])
        #expect(events.isEmpty && summary.importedCount == 0)
        let e = ScheduleEvent(kind: .lecture, title: "A", start: Date(), end: Date().addingTimeInterval(3600), sourceICSUID: "same")
        let merged = ICSParser.mergeImported([e, e, e], into: [e])
        #expect(merged.events.count == 1)
    }
}

// MARK: - Mini calendar & unified search robustness

@Suite struct CalendarAndSearchRobustnessTests {
    @Test func monthGridsAreAlwaysWholeWeeksForEveryMonth() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/London")!
        for year in [1999, 2024, 2026, 2027, 2100] {
            for month in 1...12 {
                let days = MiniCalendarLogic.monthGridDays(containing: CalendarDate(year: year, month: month, day: 1), calendar: cal)
                #expect(days.count % 7 == 0 && (28...42).contains(days.count), "\(year)-\(month)")
                #expect(Set(days).count == days.count) // unique ids for ForEach
            }
        }
        #expect(MiniCalendarLogic.weekDays(containing: CalendarDate(year: 2026, month: 12, day: 31), calendar: cal).count == 7)
    }

    @Test func markersHandleInvertedHugeAndEmptyEvents() {
        let cal = Calendar(identifier: .gregorian)
        let days = MiniCalendarLogic.weekDays(containing: CalendarDate(year: 2026, month: 10, day: 14), calendar: cal)
        #expect(MiniCalendarLogic.markers(for: [], events: [], calendar: cal).isEmpty)
        let now = Date(timeIntervalSince1970: 1_792_000_000)
        let inverted = ScheduleEvent(kind: .lecture, title: "Inv", start: now, end: now, sourceICSUID: "i")
        var broken = inverted
        broken.end = now.addingTimeInterval(-86_400 * 400)
        var huge = inverted
        huge.end = now.addingTimeInterval(86_400 * 4_000)
        _ = MiniCalendarLogic.markers(for: days, events: [inverted, broken, huge], sheetDeadlines: days, calendar: cal)
    }

    @Test func unifiedSearchSurvivesEmptyHostileAndOrphanedInputs() {
        let courseID = UUID()
        let doc = SearchableDocument(
            id: UUID(), courseID: courseID, kind: .lectureNotes, title: "Linear Algebra",
            outline: [
                DocumentOutlineEntry(title: "Rank nullity", page: 3, level: 0),
                DocumentOutlineEntry(title: "Rank nullity", page: 3, level: 1), // same page + title: ids must not collide
            ]
        )
        let index = UnifiedSearchIndex.build(cards: [], documents: [doc], courseNames: [courseID: "Linear Algebra"])
        let orphan = PDFPageHit(documentID: UUID(), courseID: nil, pageIndex: 9, snippet: "ghost", rank: -1)
        let known = PDFPageHit(documentID: doc.id, courseID: courseID, pageIndex: 0, snippet: "  spaced   snippet ", rank: .nan)

        #expect(UnifiedSearch.search(query: "", index: index).results.isEmpty)
        #expect(UnifiedSearch.search(query: "   ", index: index).results.isEmpty)
        #expect(UnifiedSearch.search(query: "!@#$%^&*()", index: index).results.isEmpty)
        _ = UnifiedSearch.search(query: String(repeating: "rank ", count: 3_000), index: index)
        _ = UnifiedSearch.search(query: "rank", filter: .pastPapers, index: index, pdfPageHits: [orphan, known], limit: 0)
        _ = UnifiedSearch.search(query: "rank", index: index, pdfPageHits: [orphan, known], limit: -5)
        _ = UnifiedSearch.search(query: "x", index: UnifiedSearchIndex(cards: [], documents: []))

        let response = UnifiedSearch.search(query: "rank nullity", index: index, pdfPageHits: [orphan, known])
        let ids = response.results.map(\.id)
        #expect(Set(ids).count == ids.count, "result ids must be unique for SwiftUI ForEach")
    }

    @Test func fts5MatchQueryNeverProducesInvalidSyntax() {
        #expect(LocalIndexCache.fts5MatchQuery(from: "") == nil)
        #expect(LocalIndexCache.fts5MatchQuery(from: "\"()*:^-") == nil)
        #expect(LocalIndexCache.fts5MatchQuery(from: "a\"b OR c") == "\"a\"* \"b\"* \"OR\"* \"c\"*")
    }
}

@Suite struct SemanticResponseRobustnessTests {
    @Test func duplicateHitIDsAndTermsFromTheServerAreDeduplicated() throws {
        let json = #"""
        {"query": "q", "expandedTerms": ["a", "a", "b"], "summary": "",
         "hits": [{"id": "h1", "kind": "card", "title": "one"}, {"id": "h1", "kind": "card", "title": "dup"}, {"id": "h2", "kind": "card", "title": "two"}]}
        """#
        let r = try JSONCoding.decode(VPSSemanticSearchResponse.self, from: Data(json.utf8))
        #expect(r.expandedTerms == ["a", "b"])
        #expect(r.hits.map(\.id) == ["h1", "h2"])
        // Totally broken payloads degrade to an empty response instead of throwing/crashing.
        let empty = try JSONCoding.decode(VPSSemanticSearchResponse.self, from: Data("{}".utf8))
        #expect(empty.hits.isEmpty && empty.expandedTerms.isEmpty)
    }
}
