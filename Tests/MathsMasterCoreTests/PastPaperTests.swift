import Foundation
import Testing
@testable import MathsMasterCore

@Suite struct PastPaperTests {
    // MARK: Smart filename parser

    @Test func parsesCommonCambridgeTriposFilenames() {
        let a = PastPaperMeta.parse(fromFilename: "2024_Paper2.pdf")
        #expect(a.year == 2024)
        #expect(a.paper == "Paper 2")
        #expect(a.section == nil)
        #expect(a.badgeText == "2024 · Paper 2")

        let b = PastPaperMeta.parse(fromFilename: "IB_2023_P1.pdf")
        #expect(b.year == 2023)
        #expect(b.paper == "Paper 1")
        #expect(b.section == nil)

        let c = PastPaperMeta.parse(fromFilename: "2022 Paper 3 Q14.pdf")
        #expect(c.year == 2022)
        #expect(c.paper == "Paper 3")
        #expect(c.section == nil)

        let d = PastPaperMeta.parse(fromFilename: "Part_IB_2024_Paper_4_Section_II.pdf")
        #expect(d.year == 2024)
        #expect(d.paper == "Paper 4")
        #expect(d.section == "Section II")
        #expect(d.badgeText == "2024 · Paper 4 · Section II")

        let e = PastPaperMeta.parse(fromFilename: "Tripos_2021_P2_Sec1.pdf")
        #expect(e.year == 2021)
        #expect(e.paper == "Paper 2")
        #expect(e.section == "Section I")

        let f = PastPaperMeta.parse(fromFilename: "2024P2.pdf")
        #expect(f.year == 2024)
        #expect(f.paper == "Paper 2")

        let g = PastPaperMeta.parse(fromFilename: "Paper II (2019) Section I.pdf")
        #expect(g.year == 2019)
        #expect(g.paper == "Paper 2")
        #expect(g.section == "Section I")
    }

    @Test func filenameParserAvoidsFalsePositives() {
        let partII = PastPaperMeta.parse(fromFilename: "Part_II_2020_Linear_Algebra.pdf")
        #expect(partII.year == 2020)
        #expect(partII.paper == nil)
        #expect(partII.section == nil)

        let plain = PastPaperMeta.parse(fromFilename: "Random_Notes.pdf")
        #expect(plain.year == nil)
        #expect(plain.paper == nil)
        #expect(plain.section == nil)
        #expect(plain.badgeText == nil)

        let nested = PastPaperMeta.parse(fromFilename: "Courses/Groups/Past papers/2023_Paper1.pdf")
        #expect(nested.year == 2023)
        #expect(nested.paper == "Paper 1")
    }

    // MARK: DocumentKind, LibraryLayout & workspace reuse

    @Test func pastPaperFolderMappingAndWorkspaceFlags() {
        #expect(DocumentKind.pastPaper.displayName == "Past paper")
        #expect(DocumentKind.pastPaper.isQuestionDocument)
        #expect(DocumentKind.exampleSheet.isQuestionDocument)
        #expect(!DocumentKind.lectureNotes.isQuestionDocument)
        #expect(!DocumentKind.notebook.isQuestionDocument)

        #expect(LibraryLayout.Shelf(kind: .pastPaper) == .pastPapers)
        #expect(LibraryLayout.Shelf.pastPapers.rawValue == "Past papers")
        #expect(LibraryLayout.Shelf.pastPapers.kind == .pastPaper)
        #expect(LibraryLayout.manifestFolderName(kind: .pastPaper, fileName: "2024_Paper2.pdf") == "2024_Paper2.sheet")

        #expect(AutoPagePolicy.grows(.pastPaper))
        #expect(AutoPagePolicy.shouldAppendPage(
            kind: .pastPaper,
            pageCount: 1,
            lastPageIsTemplate: true,
            lastPageInk: InkSummary(strokeCount: 3, totalLength: 200)
        ))

        let paper = DocumentManifest(
            id: UUID(), kind: .pastPaper, title: "2024_Paper2", sourcePDF: "2024_Paper2.pdf",
            pages: [], sheet: ExampleSheetInfo(), createdAt: Date(), updatedAt: Date()
        )
        #expect(paper.templateForNewPage(near: 0).0 == .answerSheet)

        #expect(DeleteCopy.document(kind: .pastPaper).contains("Recently Deleted"))
        #expect(CourseContents(pastPapers: 2).summary == "2 past papers")
        #expect(!CourseContents(pastPapers: 1).isEmpty)
    }

    // MARK: Backward-compatible Codable & timer/grade persistence

    @Test func backwardCompatibleDecodingAndRoundTrip() throws {
        let fixed = Date(timeIntervalSince1970: 1_800_000_000)

        // Legacy manifest JSON without `pastPaperMeta` still decodes cleanly.
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "id": "11111111-1111-1111-1111-111111111111",
          "kind": "exampleSheet",
          "title": "Sheet 1",
          "sourcePDF": "Sheet 1.pdf",
          "pages": [],
          "bookmarks": [],
          "tags": [],
          "createdAt": "2027-01-15T08:00:00Z",
          "updatedAt": "2027-01-15T08:00:00Z"
        }
        """
        let legacy = try JSONCoding.decode(DocumentManifest.self, from: Data(legacyJSON.utf8))
        #expect(legacy.kind == .exampleSheet)
        #expect(legacy.pastPaperMeta == nil)

        // Empty PastPaperMeta JSON decodes cleanly with defaults.
        let emptyMeta = try JSONCoding.decode(PastPaperMeta.self, from: Data("{}".utf8))
        #expect(emptyMeta == PastPaperMeta())

        // Full PastPaper manifest round-trips timer & Tripos grades intact.
        var meta = PastPaperMeta(year: 2024, paper: "Paper 2", section: "Section II")
        meta.setElapsedSeconds(745, for: 1)
        meta.setElapsedSeconds(1230, for: 2)
        meta.setElapsedSeconds(0, for: 3)
        meta.setGrade(.alpha, for: 1)
        meta.setGrade(.beta, for: 2)
        meta.setGrade(.stuck, for: 4)

        let manifest = DocumentManifest(
            id: UUID(),
            kind: .pastPaper,
            title: "2024_Paper2",
            sourcePDF: "2024_Paper2.pdf",
            pages: [Page(background: .template(.answerSheet), question: 1)],
            sheet: ExampleSheetInfo(questions: [
                SheetQuestion(number: 1, status: .done),
                SheetQuestion(number: 2, status: .attempted),
                SheetQuestion(number: 4, status: .stuck),
            ]),
            pastPaperMeta: meta,
            createdAt: fixed,
            updatedAt: fixed
        )
        let data = try JSONCoding.encode(manifest)
        let decoded = try JSONCoding.decode(DocumentManifest.self, from: data)
        #expect(decoded == manifest)
        #expect(decoded.pastPaperMeta?.elapsedSeconds(for: 1) == 745)
        #expect(decoded.pastPaperMeta?.elapsedSeconds(for: 3) == 0)
        #expect(decoded.pastPaperMeta?.totalElapsedSeconds == 1975)
        #expect(decoded.pastPaperMeta?.grade(for: 1) == .alpha)
        #expect(decoded.pastPaperMeta?.grade(for: 2) == .beta)
        #expect(decoded.pastPaperMeta?.grade(for: 4) == .stuck)
        #expect(decoded.pastPaperMeta?.gradeSummary == "1α 1β · 1 stuck")
    }

    @Test func durationFormatting() {
        #expect(PastPaperMeta.formatTimer(0) == "00:00")
        #expect(PastPaperMeta.formatTimer(65) == "01:05")
        #expect(PastPaperMeta.formatTimer(3661) == "1:01:01")

        #expect(PastPaperMeta.formatCompactDuration(0) == nil)
        #expect(PastPaperMeta.formatCompactDuration(45) == "45s")
        #expect(PastPaperMeta.formatCompactDuration(720) == "12m")
        #expect(PastPaperMeta.formatCompactDuration(3600) == "1h")
        #expect(PastPaperMeta.formatCompactDuration(5100) == "1h 25m")
    }

    // MARK: Question band edits preserve PastPaperMeta timers & grades

    @Test func bandRenumberingAndMergeKeepTimersAndGrades() {
        var meta = PastPaperMeta(year: 2024, paper: "Paper 1")
        meta.setElapsedSeconds(300, for: 1)
        meta.setElapsedSeconds(600, for: 2)
        meta.setElapsedSeconds(120, for: 3)
        meta.setGrade(.alpha, for: 1)
        meta.setGrade(.beta, for: 2)

        var manifest = DocumentManifest(
            id: UUID(),
            kind: .pastPaper,
            title: "2024_P1",
            sourcePDF: "2024_P1.pdf",
            pages: [],
            sheet: ExampleSheetInfo(questions: [
                SheetQuestion(number: 1, status: .done),
                SheetQuestion(number: 2, status: .attempted),
                SheetQuestion(number: 3, status: .attempted),
            ]),
            pastPaperMeta: meta,
            createdAt: Date(),
            updatedAt: Date()
        )

        // Swap Q1 <-> Q2 and merge deleted Q3 into Q2 (which becomes Q1 after swap).
        let bands = [
            QuestionBand(number: 1, regions: [QuestionRegion(page: 0, rect: Rect(x: 0, y: 10, width: 500, height: 100))]),
            QuestionBand(number: 2, regions: [QuestionRegion(page: 0, rect: Rect(x: 0, y: 120, width: 500, height: 100))]),
        ]
        manifest.applyBands(
            bands,
            source: .manual,
            renumberMap: [1: 2, 2: 1],
            deletedMergeTargets: [3: 2],
            deletedNumbers: [3]
        )

        #expect(manifest.pastPaperMeta?.elapsedSeconds(for: 2) == 300)
        #expect(manifest.pastPaperMeta?.elapsedSeconds(for: 1) == 720) // 600 + 120 merged
        #expect(manifest.pastPaperMeta?.elapsedSeconds(for: 3) == 0)
        #expect(manifest.pastPaperMeta?.grade(for: 2) == .alpha)
        #expect(manifest.pastPaperMeta?.grade(for: 1) == .beta)
        #expect(manifest.pastPaperMeta?.grade(for: 3) == nil)
    }

    // MARK: Sorting & revision filtering

    @Test func sortsNewestYearFirstAndFiltersRevisionQueue() {
        let items: [(year: Int?, title: String)] = [
            (2022, "2022_Paper1"),
            (nil, "Specimen"),
            (2024, "2024_Paper2"),
            (2024, "2024_Paper1"),
            (2023, "2023_Paper3"),
        ]
        let sorted = items.sorted {
            PastPaperRevision.isOrderedBefore(lhsYear: $0.year, lhsTitle: $0.title, rhsYear: $1.year, rhsTitle: $1.title)
        }
        #expect(sorted.map(\.title) == ["2024_Paper1", "2024_Paper2", "2023_Paper3", "2022_Paper1", "Specimen"])

        let docID = UUID()
        let courseID = UUID()
        let sheet = ExampleSheetInfo(questions: [
            SheetQuestion(number: 1, status: .done),
            SheetQuestion(number: 2, status: .attempted),
            SheetQuestion(number: 3, status: .stuck),
            SheetQuestion(number: 4, status: .done),
            SheetQuestion(number: 5, status: .notStarted),
        ])
        var meta = PastPaperMeta(year: 2024, paper: "Paper 2")
        meta.setGrade(.alpha, for: 1)
        meta.setGrade(.beta, for: 2)
        meta.setGrade(.stuck, for: 3)
        meta.setGrade(.alpha, for: 4)
        meta.setElapsedSeconds(900, for: 1)
        meta.setElapsedSeconds(600, for: 2)

        let entries = PastPaperRevision.entries(documentID: docID, courseID: courseID, sheet: sheet, meta: meta)
        #expect(entries.count == 4)
        #expect(entries.filter { $0.matches(.needsWork) }.map(\.questionNumber) == [2, 3])
        #expect(entries.filter { $0.matches(.stuck) }.map(\.questionNumber) == [3])
        #expect(entries.filter { $0.matches(.beta) }.map(\.questionNumber) == [2])
        #expect(entries.filter { $0.matches(.all) }.count == 4)

        let summary = PastPaperRevision.progressSummary(sheet: sheet, meta: meta)
        #expect(summary == "2/5 done · 2α 1β · 1 stuck · 25m")
    }

    // MARK: BackupRules & LibraryTrash compatibility

    @Test func backupRulesAndTrashPreservePastPapers() throws {
        let pdfPath = "Courses/Linear Algebra/Past papers/2024_Paper2.pdf"
        let manifestPath = "Courses/Linear Algebra/Past papers/2024_Paper2.sheet/document.json"
        let drawingPath = "Courses/Linear Algebra/Past papers/2024_Paper2.sheet/pages/1234.drawing"
        let conflictManifest = "Courses/Linear Algebra/Past papers/2024_Paper2.sheet/document (1).json"
        let userRenamedPDF = "Courses/Linear Algebra/Past papers/2024_Paper2 (1).pdf"

        #expect(BackupRules.shouldUpload(pdfPath))
        #expect(BackupRules.shouldUpload(manifestPath))
        #expect(BackupRules.shouldUpload(drawingPath))
        #expect(BackupRules.shouldUpload(userRenamedPDF))
        #expect(!BackupRules.shouldUpload(conflictManifest))
        #expect(BackupRules.isConflictCopy(conflictManifest))
        #expect(!BackupRules.isConflictCopy(userRenamedPDF))

        // Trash & restore with collision rename preserves PastPaperMeta and rewrites sourcePDF.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mm-pastpaper-trash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func url(_ rel: String) -> URL {
            rel.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1)) }
        }
        try FileManager.default.createDirectory(at: url("Courses/Linear Algebra/Past papers/2024_Paper2.sheet"), withIntermediateDirectories: true)
        try Data("pdf-bytes".utf8).write(to: url(pdfPath))

        let fixed = Date(timeIntervalSince1970: 1_800_000_000)
        var meta = PastPaperMeta(year: 2024, paper: "Paper 2")
        meta.setGrade(.alpha, for: 1)
        meta.setElapsedSeconds(420, for: 1)
        let originalManifest = DocumentManifest(
            id: UUID(), kind: .pastPaper, title: "2024_Paper2", sourcePDF: "2024_Paper2.pdf",
            pages: [], sheet: ExampleSheetInfo(), pastPaperMeta: meta,
            createdAt: fixed, updatedAt: fixed
        )
        try JSONCoding.encode(originalManifest).write(to: url(manifestPath))

        let trash = LibraryTrash(root: root)
        let sidecarPath = "Courses/Linear Algebra/Past papers/2024_Paper2.sheet"
        let record = try trash.trash(
            kind: .document, title: "2024_Paper2", detail: "Past paper in Linear Algebra",
            relativePaths: [pdfPath, sidecarPath]
        )
        #expect(!FileManager.default.fileExists(atPath: url(pdfPath).path))
        #expect(!FileManager.default.fileExists(atPath: url(sidecarPath).path))

        // Re-create a file at the old PDF path so restore renames both PDF and sidecar cleanly.
        try Data("replacement".utf8).write(to: url(pdfPath))
        let restored = try trash.restore(record)
        #expect(restored == [
            "Courses/Linear Algebra/Past papers/2024_Paper2 2.pdf",
            "Courses/Linear Algebra/Past papers/2024_Paper2 2.sheet",
        ])

        let restoredManifestData = try Data(contentsOf: url(restored[1] + "/document.json"))
        let restoredManifest = try JSONCoding.decode(DocumentManifest.self, from: restoredManifestData)
        #expect(restoredManifest.kind == .pastPaper)
        #expect(restoredManifest.sourcePDF == "2024_Paper2 2.pdf")
        #expect(restoredManifest.pastPaperMeta == meta)
    }
}
