import Foundation
import SQLite3
import Testing
@testable import MathsMasterCore

@Suite struct SupoHubCoreTests {
    @Test func courseDocumentKindAndTolerantDecoding() throws {
        #expect(DocumentKind.courseDocument.displayName == "Course document")
        #expect(!DocumentKind.courseDocument.isQuestionDocument)
        #expect(DocumentKind.exampleSheet.isQuestionDocument)
        #expect(DocumentKind.pastPaper.isQuestionDocument)

        let meta = SupoDocumentMeta(
            role: .markedWork,
            parentSheetID: UUID(),
            supoKey: "es1",
            supoTitle: "Example Sheet 1",
            sheetNumber: 1,
            markedStage: .markedAndCorrected
        )
        let manifest = DocumentManifest(
            id: UUID(),
            kind: .courseDocument,
            title: "Analysis ES1 Marked",
            sourcePDF: "Analysis ES1 Marked.pdf",
            pages: [Page(size: .a4Portrait, background: .pdf(path: "Courses/Analysis I/Example sheets/Supo docs/Analysis ES1 Marked.pdf", pageIndex: 0))],
            sheet: ExampleSheetInfo(),
            supoMeta: meta,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )
        let encoded = try JSONCoding.encode(manifest)
        let decoded = try JSONCoding.decode(DocumentManifest.self, from: encoded)
        #expect(decoded.kind == .courseDocument)
        #expect(decoded.supoMeta == meta)

        // Legacy manifest without `supoMeta` and unknown future `kind` decodes tolerantly.
        let legacyJSON = """
        {
            "id": "\(UUID().uuidString)",
            "kind": "futureUnknownKind",
            "title": "Legacy",
            "pages": []
        }
        """
        let legacy = try JSONCoding.decode(DocumentManifest.self, from: Data(legacyJSON.utf8))
        #expect(legacy.kind == .lectureNotes)
        #expect(legacy.supoMeta == nil)
    }

    @Test func supoMetaFilenameInference() {
        let marked = SupoDocumentMeta.infer(fromFilename: "Analysis ES1 Marked.pdf", inSupoDocsDir: true)
        #expect(marked.role == .markedWork)
        #expect(marked.markedStage == .markedAndCorrected)
        #expect(marked.supoKey == "es1")
        #expect(marked.sheetNumber == 1)

        let unmarked = SupoDocumentMeta.infer(fromFilename: "Groups ES4 Unmarked.pdf", inSupoDocsDir: true)
        #expect(unmarked.role == .markedWork)
        #expect(unmarked.markedStage == .unmarkedSubmission)
        #expect(unmarked.supoKey == "es4")
        #expect(unmarked.sheetNumber == 4)

        let revisionNotes = SupoDocumentMeta.infer(fromFilename: "Analysis Revision Supo Notes.pdf", inSupoDocsDir: true)
        #expect(revisionNotes.role == .supoNotes)
        #expect(revisionNotes.supoKey == "revision")
        #expect(revisionNotes.supoTitle == "Revision Supo")
        #expect(revisionNotes.sheetNumber == 90)

        let supoNotes = SupoDocumentMeta.infer(fromFilename: "DnR ES4 Supo Notes.pdf", inSupoDocsDir: true)
        #expect(supoNotes.role == .supoNotes)
        #expect(supoNotes.supoKey == "es4")

        let attachment = SupoDocumentMeta.infer(fromFilename: "V+M ES2 Ashton Notes.pdf", inSupoDocsDir: true)
        #expect(attachment.role == .sheetAttachment)
        #expect(attachment.supoKey == "es2")

        let handout = SupoDocumentMeta.infer(fromFilename: "DEs Practice Integrals Sheet.pdf", inSupoDocsDir: false)
        #expect(handout.role == .courseHandout)
        #expect(handout.supoKey == nil)
    }

    @Test func conflictMergePreservesParentSheetIDAndPrefersMarkedAndCorrected() {
        let docID = UUID()
        let sheetID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_500)

        let older = DocumentManifest(
            id: docID,
            kind: .courseDocument,
            title: "Groups ES4",
            sourcePDF: "Groups ES4 Marked.pdf",
            pages: [],
            supoMeta: SupoDocumentMeta(
                role: .markedWork,
                parentSheetID: sheetID,
                supoKey: "es4",
                supoTitle: "Example Sheet 4",
                sheetNumber: 4,
                markedStage: .markedAndCorrected
            ),
            createdAt: t1,
            updatedAt: t1
        )
        let newer = DocumentManifest(
            id: docID,
            kind: .courseDocument,
            title: "Groups ES4",
            sourcePDF: "Groups ES4 Marked.pdf",
            pages: [],
            supoMeta: SupoDocumentMeta(
                role: .markedWork,
                parentSheetID: nil,
                supoKey: "es4",
                supoTitle: nil,
                sheetNumber: nil,
                markedStage: .unmarkedSubmission
            ),
            createdAt: t1,
            updatedAt: t2
        )

        let merged = ConflictMerge.merge(older, newer)
        #expect(merged.supoMeta?.parentSheetID == sheetID)
        #expect(merged.supoMeta?.markedStage == .markedAndCorrected)
        #expect(merged.supoMeta?.supoKey == "es4")
        #expect(merged.supoMeta?.supoTitle == "Example Sheet 4")
        #expect(merged.supoMeta?.sheetNumber == 4)
    }

    @Test func pageSizeNormalizedForCanvas() {
        // Oversized portrait Quartz scan (1750 × 2558 pt) → A4 short edge 595.276 pt, aspect preserved.
        let portrait = PageSize.normalizedForCanvas(rawWidth: 1750, rawHeight: 2558)
        #expect(portrait.width == PageSize.a4Portrait.width)
        #expect(abs(portrait.height - 870.1) < 0.05)

        // Oversized landscape scan (2558 × 1750 pt) → A4 short edge 595.276 pt on height.
        let landscape = PageSize.normalizedForCanvas(rawWidth: 2558, rawHeight: 1750)
        #expect(landscape.height == PageSize.a4Portrait.width)
        #expect(abs(landscape.width - 870.1) < 0.05)

        // Standard sizes remain untouched.
        let a4 = PageSize.normalizedForCanvas(rawWidth: 595.276, rawHeight: 841.89)
        #expect(a4 == .a4Portrait)
        let letter = PageSize.normalizedForCanvas(rawWidth: 612, rawHeight: 792)
        #expect(letter == PageSize(width: 612, height: 792))
        let geniusLandscape = PageSize.normalizedForCanvas(rawWidth: 831, rawHeight: 595)
        #expect(geniusLandscape == PageSize(width: 831, height: 595))

        // Invalid dimensions fall back to A4 portrait.
        #expect(PageSize.normalizedForCanvas(rawWidth: 0, rawHeight: -10) == .a4Portrait)
    }

    @Test func sheetQuestionDisplayTitleHandlesTriposLabels() {
        #expect(SheetQuestion(number: 4, label: nil).displayTitle == "Q4")
        #expect(SheetQuestion(number: 11, label: "11*").displayTitle == "Q11*")
        #expect(SheetQuestion(number: 12, label: "12†").displayTitle == "Q12†")
        #expect(SheetQuestion(number: 3, label: "Q3").displayTitle == "Q3")
        #expect(SheetQuestion(number: 1, label: "2024 P1 3F").displayTitle == "2024 P1 3F")
        #expect(SheetQuestion(number: 2, label: "2024-P1-3F").displayTitle == "2024-P1-3F")
        #expect(SheetQuestion(number: 3, label: "P1 3F").displayTitle == "P1 3F")
    }

    @Test func templateForNewPageInheritsAdjacentPDFDimensions() {
        let now = Date()
        let oversizedPDF = DocumentManifest(
            id: UUID(),
            kind: .courseDocument,
            title: "Oversized Supo Notes",
            sourcePDF: "Notes.pdf",
            pages: [Page(size: PageSize(width: 1750, height: 2558), background: .pdf(path: "Notes.pdf", pageIndex: 0))],
            createdAt: now,
            updatedAt: now
        )
        let (tpl1, size1) = oversizedPDF.templateForNewPage(near: 0)
        #expect(tpl1 == .default)
        #expect(size1 == .a4Portrait)

        let letterPDF = DocumentManifest(
            id: UUID(),
            kind: .courseDocument,
            title: "Letter Marked",
            sourcePDF: "Marked.pdf",
            pages: [Page(size: PageSize(width: 612, height: 792), background: .pdf(path: "Marked.pdf", pageIndex: 0))],
            createdAt: now,
            updatedAt: now
        )
        let (_, size2) = letterPDF.templateForNewPage(near: 0)
        #expect(size2.width == 612)
        #expect(abs(size2.height - 865.5) < 0.2)
    }

    @Test func libraryLayoutSupoDocsAndOtherDocuments() {
        #expect(LibraryLayout.supoDocsSubdir == "Example sheets/Supo docs")
        #expect(LibraryLayout.Shelf.otherDocuments.rawValue == "Other documents")
        #expect(LibraryLayout.Shelf.otherDocuments.kind == .courseDocument)
        #expect(LibraryLayout.Shelf(kind: .courseDocument) == .otherDocuments)
        #expect(LibraryLayout.manifestFolderName(kind: .courseDocument, fileName: "ES1 Marked.pdf") == "ES1 Marked.pdf.ink")
    }

    @Test func unifiedSearchIncludesCourseDocumentInNotesAndSheets() {
        let result = UnifiedSearchResult(
            id: "doc-1",
            kind: .document(documentID: UUID(), documentKind: .courseDocument, pageIndex: nil, badge: nil),
            courseID: UUID(),
            courseName: "Analysis I",
            title: "Analysis ES1 Marked",
            subtitle: "Course document",
            snippet: "Course document",
            score: 100
        )
        #expect(result.matches(.all))
        #expect(result.matches(.notesAndSheets))
        #expect(!result.matches(.pastPapers))
        #expect(!result.matches(.cards))
    }

    @Test func localIndexCacheV2ToV3AdditiveMigrationPreservesExistingTables() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mm-v2-v3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("v2.sqlite")

        let cardID = UUID()
        let existingDocID = UUID()
        let courseID = UUID()

        // Build a v2 database WITHOUT `supo_meta_json` on `documents`, with rows in search_index, pdf_pages, and mastery_snapshots.
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        let setup = [
            "PRAGMA journal_mode = WAL;",
            "CREATE TABLE cache_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);",
            "INSERT INTO cache_meta (key, value) VALUES ('fsrs_watermark', 'wm-v2');",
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
            CREATE TABLE mastery_snapshots (card_id TEXT PRIMARY KEY, cleared_through_pass INTEGER NOT NULL,
              last_cleared_day TEXT, spot_repeat_due_day TEXT, spot_repeat_origin_pass INTEGER,
              spot_repeat_scheduled_day TEXT, last_action_at REAL);
            """,
            "INSERT INTO mastery_snapshots (card_id, cleared_through_pass) VALUES ('\(cardID.uuidString)', 2);",
            """
            CREATE VIRTUAL TABLE search_index USING fts5(entity_id UNINDEXED, entity_type UNINDEXED, course_id UNINDEXED,
              title, body, tags, tokenize='unicode61 remove_diacritics 2');
            """,
            "INSERT INTO search_index (entity_id, entity_type, course_id, title, body, tags) VALUES ('\(cardID.uuidString)', 'card', '\(courseID.uuidString)', 'Bolzano-Weierstrass', 'bounded sequence has convergent subsequence', '');",
            """
            CREATE TABLE pdf_index_meta (document_id TEXT PRIMARY KEY, file_mtime REAL NOT NULL, file_size INTEGER NOT NULL, page_count INTEGER NOT NULL);
            """,
            "INSERT INTO pdf_index_meta (document_id, file_mtime, file_size, page_count) VALUES ('\(existingDocID.uuidString)', 100.0, 2048, 1);",
            """
            CREATE VIRTUAL TABLE pdf_pages USING fts5(document_id UNINDEXED, course_id UNINDEXED, page_index UNINDEXED, body, tokenize='unicode61 remove_diacritics 2');
            """,
            "INSERT INTO pdf_pages (document_id, course_id, page_index, body) VALUES ('\(existingDocID.uuidString)', '\(courseID.uuidString)', 0, 'Cauchy sequence completeness');",
            "PRAGMA user_version = 2;",
        ]
        for sql in setup {
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "v2 setup failed: \(sql)")
        }
        sqlite3_close_v2(db)

        // Upgrade in-place to v3.
        #expect(LocalIndexCache.schemaVersion == 3)
        let cache = try LocalIndexCache(databaseURL: url)
        defer { cache.close() }

        // Pre-existing search_index, pdf_pages, and mastery_snapshots rows survive intact!
        #expect(cache.search("Bolzano").count == 1)
        #expect(cache.searchPDFPages("Cauchy").count == 1)
        let snapshot = try #require(cache.loadFSRSSnapshot(matchingWatermark: "wm-v2"))
        #expect(snapshot.masteryStates[cardID]?.clearedThroughPass == 2)

        // New `supo_meta_json` column works immediately for round-tripping SupoDocumentMeta.
        let sheetID = UUID()
        let supoDocID = UUID()
        let meta = SupoDocumentMeta(
            role: .markedWork,
            parentSheetID: sheetID,
            supoKey: "es1",
            supoTitle: "Example Sheet 1",
            sheetNumber: 1,
            markedStage: .markedAndCorrected
        )
        let record = CachedDocumentRecord(
            id: supoDocID,
            courseID: courseID,
            kind: .courseDocument,
            title: "Analysis ES1 Marked",
            fileRelativePath: "Courses/Analysis I/Example sheets/Supo docs/Analysis ES1 Marked.pdf",
            manifestRelativePath: "Courses/Analysis I/Example sheets/Supo docs/Analysis ES1 Marked.pdf.ink/document.json",
            pageCount: 9,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            sheet: ExampleSheetInfo(),
            pastPaperMeta: nil,
            supoMeta: meta,
            manifestMtime: 1_700_000_000,
            manifestSize: 4096
        )
        cache.upsertDocument(record)
        let loaded = cache.loadDocuments(forCourse: courseID)
        #expect(loaded.count == 1)
        #expect(loaded[0].supoMeta == meta)
    }

    @Test func supoGroupingUnitesSheetsCompanionsAndStandaloneGroups() {
        let es1ID = UUID()
        let es2ID = UUID()
        let es1MarkedID = UUID()
        let es1NotesID = UUID()
        let es2AshtonID = UUID()
        let revMarkedID = UUID()
        let revNotesID = UUID()
        let preSheetSubID = UUID()
        let handoutID = UUID()

        let docs: [SupoDocDescriptor] = [
            SupoDocDescriptor(id: es2ID, kind: .exampleSheet, title: "V+M ES2", supoMeta: nil),
            SupoDocDescriptor(id: es1ID, kind: .exampleSheet, title: "V+M ES1", supoMeta: nil),
            SupoDocDescriptor(
                id: es1MarkedID,
                kind: .courseDocument,
                title: "V+M ES1 Marked",
                supoMeta: SupoDocumentMeta(role: .markedWork, parentSheetID: es1ID, supoKey: "es1", sheetNumber: 1, markedStage: .markedAndCorrected)
            ),
            SupoDocDescriptor(
                id: es1NotesID,
                kind: .courseDocument,
                title: "V+M ES1 Supo Notes",
                supoMeta: SupoDocumentMeta(role: .supoNotes, parentSheetID: nil, supoKey: "es1", sheetNumber: 1)
            ),
            SupoDocDescriptor(
                id: es2AshtonID,
                kind: .courseDocument,
                title: "V+M ES2 Ashton Notes",
                supoMeta: SupoDocumentMeta(role: .sheetAttachment, parentSheetID: es2ID, supoKey: "es2", sheetNumber: 2)
            ),
            SupoDocDescriptor(
                id: revMarkedID,
                kind: .courseDocument,
                title: "V+M Revision Supo Marked",
                supoMeta: SupoDocumentMeta(role: .markedWork, parentSheetID: nil, supoKey: "revision", supoTitle: "Revision Supo", sheetNumber: 90, markedStage: .markedAndCorrected)
            ),
            SupoDocDescriptor(
                id: revNotesID,
                kind: .courseDocument,
                title: "V+M Revision Supo Notes",
                supoMeta: SupoDocumentMeta(role: .supoNotes, parentSheetID: nil, supoKey: "revision", supoTitle: "Revision Supo", sheetNumber: 90)
            ),
            SupoDocDescriptor(
                id: preSheetSubID,
                kind: .courseDocument,
                title: "Linear Algebra ES3 Submission",
                supoMeta: SupoDocumentMeta(role: .markedWork, parentSheetID: nil, supoKey: "es3", supoTitle: "Example Sheet 3", sheetNumber: 3, markedStage: .unmarkedSubmission)
            ),
            SupoDocDescriptor(
                id: handoutID,
                kind: .courseDocument,
                title: "Practice Integrals Sheet",
                supoMeta: SupoDocumentMeta(role: .courseHandout)
            ),
        ]

        let groups = SupoGrouping.buildGroups(from: docs)
        // Handout is excluded; 4 groups ordered ES1 (1), ES2 (2), standalone ES3 (3), standalone Revision Supo (90).
        #expect(groups.count == 4)
        #expect(groups[0].primarySheetID == es1ID)
        #expect(groups[0].markedWorkID == es1MarkedID)
        #expect(groups[0].supoNotesIDs == [es1NotesID])
        #expect(groups[0].allDocumentIDs == [es1ID, es1MarkedID, es1NotesID])

        #expect(groups[1].primarySheetID == es2ID)
        #expect(groups[1].attachmentIDs == [es2AshtonID])

        #expect(groups[2].isStandalone)
        #expect(groups[2].title == "Example Sheet 3")
        #expect(groups[2].markedWorkID == preSheetSubID)

        #expect(groups[3].isStandalone)
        #expect(groups[3].title == "Revision Supo")
        #expect(groups[3].markedWorkID == revMarkedID)
        #expect(groups[3].supoNotesIDs == [revNotesID])
    }

    @Test func supoGroupingTrimsRedundantAttachmentPrefixes() {
        #expect(
            SupoGrouping.trimmedAttachmentLabel(title: "V+M ES2 Ashton Notes", groupTitle: "V+M ES2", courseName: "Vectors and Matrices")
                == "Ashton Notes"
        )
        #expect(
            SupoGrouping.trimmedAttachmentLabel(title: "VC ES3 Ashton Notes", groupTitle: "VC ES3", courseName: "Vector Calculus")
                == "Ashton Notes"
        )
        #expect(
            SupoGrouping.trimmedAttachmentLabel(title: "Analysis ES1 - Extension Problems", groupTitle: "Example Sheet 1", courseName: "Analysis I")
                == "Extension Problems"
        )
        #expect(
            SupoGrouping.trimmedAttachmentLabel(title: "Revision Supo Hints", groupTitle: "Revision Supo", courseName: "Probability")
                == "Hints"
        )
        #expect(
            SupoGrouping.trimmedAttachmentLabel(title: "V+M ES2", groupTitle: "V+M ES2", courseName: "Vectors and Matrices")
                == "V+M ES2"
        )
        #expect(SupoGrouping.slugifySupoKey(from: "Revision Supo") == "revision")
        #expect(SupoGrouping.slugifySupoKey(from: "Example Sheet 4") == "es4")
        #expect(SupoGrouping.slugifySupoKey(from: "Easter Mock Supo") == "easter-mock-supo")
    }
}
