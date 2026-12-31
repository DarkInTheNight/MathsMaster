import Foundation

enum DocumentKind: String, Codable, CaseIterable, Hashable, Sendable {
    case lectureNotes, exampleSheet, pastPaper, notebook, courseDocument

    var displayName: String {
        switch self {
        case .lectureNotes: return "Lecture notes"
        case .exampleSheet: return "Example sheet"
        case .pastPaper: return "Past paper"
        case .notebook: return "Notebook"
        case .courseDocument: return "Course document"
        }
    }

    /// True ONLY for documents with a separate read-only question PDF + blank answer-page runs
    /// (example sheets and past papers). Note: `.courseDocument` with `role == .markedWork` puts
    /// its PDF pages directly on the main canvas.
    var isQuestionDocument: Bool {
        self == .exampleSheet || self == .pastPaper
    }
}

enum SupoDocumentRole: String, Codable, CaseIterable, Hashable, Sendable {
    case markedWork       // Marked & Corrected script (or unmarked submission awaiting marking); smart-split into Q1..Qn
    case supoNotes        // Supervisor's handwritten/typed notes written during the supervision
    case sheetAttachment  // Extra doc tied to an Example Sheet (e.g. supervisor notes, solutions, extension problems)
    case courseHandout    // Course-level misc doc not tied to a single sheet (e.g. practice sheet, syllabus, formula sheet)

    var displayName: String {
        switch self {
        case .markedWork: return "Marked & Corrected"
        case .supoNotes: return "Supo Notes"
        case .sheetAttachment: return "Sheet Attachment"
        case .courseHandout: return "Handout"
        }
    }
}

enum MarkedWorkStage: String, Codable, Hashable, Sendable {
    case unmarkedSubmission
    case markedAndCorrected
}

struct SupoDocumentMeta: Codable, Hashable, Sendable {
    var role: SupoDocumentRole
    /// UUID of the parent `.exampleSheet` DocumentManifest when linked to an uploaded Example Sheet.
    var parentSheetID: UUID? = nil
    /// Canonical lower-case sheet/supo key ("es0", "es1", ..., "es4", "revision", or slug) so companion docs
    /// group into a standalone SupoGroup even before a blank Example Sheet PDF is uploaded.
    var supoKey: String? = nil
    /// Display title when rendered as a standalone/sheetless SupoGroup (e.g. "Revision Supo", "Example Sheet 2").
    var supoTitle: String? = nil
    /// Numeric sort key (0 = ES0, 1..10 = ES1..ES10, 90 = Revision Supo).
    var sheetNumber: Int? = nil
    /// For `.markedWork`: `.markedAndCorrected` (default) or `.unmarkedSubmission`.
    var markedStage: MarkedWorkStage? = nil

    /// Extracts canonical `(supoKey, supoTitle, sheetNumber)` from a filename or title (e.g. `"Analysis ES1 Marked.pdf"` → `("es1", "Example Sheet 1", 1)`).
    static func inferSupoKey(from filenameOrTitle: String) -> (key: String, title: String, number: Int)? {
        let stem = LibraryLayout.stripExtension(filenameOrTitle)
        let lower = stem.lowercased()
        if lower.contains("revision") {
            return ("revision", "Revision Supo", 90)
        }
        let patterns = [
            #"(?:^|[^a-z0-9])es\s*(\d+)(?:[^a-z0-9]|$)"#,
            #"(?:^|[^a-z0-9])example\s*sheet\s*(\d+)(?:[^a-z0-9]|$)"#,
            #"(?:^|[^a-z0-9])sheet\s*(\d+)(?:[^a-z0-9]|$)"#,
        ]
        let ns = lower as NSString
        let full = NSRange(location: 0, length: ns.length)
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               let match = regex.firstMatch(in: lower, options: [], range: full),
               match.numberOfRanges >= 2,
               let n = Int(ns.substring(with: match.range(at: 1))) {
                return ("es\(n)", "Example Sheet \(n)", n)
            }
        }
        return nil
    }

    /// Infers `SupoDocumentMeta` from a filename when a PDF is dropped directly via Files.app.
    static func infer(fromFilename filename: String, inSupoDocsDir: Bool) -> SupoDocumentMeta {
        guard inSupoDocsDir else {
            return SupoDocumentMeta(role: .courseHandout)
        }
        let lower = LibraryLayout.stripExtension(filename).lowercased()
        let keyInfo = inferSupoKey(from: filename)
        let role: SupoDocumentRole
        let stage: MarkedWorkStage?
        if lower.contains("unmarked") || lower.contains("submission") {
            role = .markedWork
            stage = .unmarkedSubmission
        } else if lower.contains("marked") {
            role = .markedWork
            stage = .markedAndCorrected
        } else if lower.contains("supo notes") || lower.contains("supo_notes") || lower.contains("supo-notes")
                    || (lower.contains("revision") && lower.contains("notes")) {
            role = .supoNotes
            stage = nil
        } else {
            role = .sheetAttachment
            stage = nil
        }
        return SupoDocumentMeta(
            role: role,
            parentSheetID: nil,
            supoKey: keyInfo?.key,
            supoTitle: keyInfo?.title,
            sheetNumber: keyInfo?.number,
            markedStage: stage
        )
    }
}

/// `document.json`: the page list of one document (design plan §3.1, §7.2).
///
/// Where it lives:
/// - lecture notes: `Lecture notes/<name>.pdf.ink/document.json` next to `<name>.pdf`
/// - example sheet: `Example sheets/<name>.sheet/document.json` next to `<name>.pdf` (the questions)
/// - notebook:      `Notebooks/<name>.mmnote/document.json`
/// Ink for each page lives beside it in `pages/<pageID>.drawing` (one PKDrawing per page).
struct DocumentManifest: Codable, Hashable, Identifiable, Sendable {
    static let currentSchema = 1

    var schemaVersion: Int = DocumentManifest.currentSchema
    var id: UUID
    var kind: DocumentKind
    var title: String
    /// File name of the source PDF in the same folder as the sidecar/package
    /// (lecture notes: the notes; example sheet: the question sheet). Nil for notebooks.
    var sourcePDF: String?
    var pages: [Page]
    var bookmarks: [Bookmark] = []
    var tags: [String] = []
    var lastPosition: PagePosition?
    /// Example sheets and past papers.
    var sheet: ExampleSheetInfo?
    /// Past papers only (exam year, paper, section, timed practice, Tripos α/β grading).
    var pastPaperMeta: PastPaperMeta? = nil
    /// Supervision companion & course handout metadata (`.courseDocument`).
    var supoMeta: SupoDocumentMeta? = nil
    /// Cached PDF lecture/chapter/section outline (#7), extracted once locally or via `/v1/docs/extract-outline`.
    var outline: [DocumentOutlineEntry]? = nil
    var createdAt: Date
    var updatedAt: Date

    init(
        schemaVersion: Int = DocumentManifest.currentSchema,
        id: UUID,
        kind: DocumentKind,
        title: String,
        sourcePDF: String?,
        pages: [Page],
        bookmarks: [Bookmark] = [],
        tags: [String] = [],
        lastPosition: PagePosition? = nil,
        sheet: ExampleSheetInfo? = nil,
        pastPaperMeta: PastPaperMeta? = nil,
        supoMeta: SupoDocumentMeta? = nil,
        outline: [DocumentOutlineEntry]? = nil,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.kind = kind
        self.title = title
        self.sourcePDF = sourcePDF
        self.pages = pages
        self.bookmarks = bookmarks
        self.tags = tags
        self.lastPosition = lastPosition
        self.sheet = sheet
        self.pastPaperMeta = pastPaperMeta
        self.supoMeta = supoMeta
        self.outline = outline
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, id, kind, title, sourcePDF, pages, bookmarks, tags
        case lastPosition, sheet, pastPaperMeta, supoMeta, outline, createdAt, updatedAt
    }

    /// Backward-compatible decoding so manifests written before `outline` / `pastPaperMeta` / `supoMeta` load cleanly.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? DocumentManifest.currentSchema
        id = try c.decode(UUID.self, forKey: .id)
        kind = (try? c.decode(DocumentKind.self, forKey: .kind)) ?? .lectureNotes
        title = try c.decode(String.self, forKey: .title)
        sourcePDF = try c.decodeIfPresent(String.self, forKey: .sourcePDF)
        pages = try c.decodeIfPresent([Page].self, forKey: .pages) ?? []
        bookmarks = try c.decodeIfPresent([Bookmark].self, forKey: .bookmarks) ?? []
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        lastPosition = try c.decodeIfPresent(PagePosition.self, forKey: .lastPosition)
        sheet = try c.decodeIfPresent(ExampleSheetInfo.self, forKey: .sheet)
        pastPaperMeta = try c.decodeIfPresent(PastPaperMeta.self, forKey: .pastPaperMeta)
        supoMeta = try c.decodeIfPresent(SupoDocumentMeta.self, forKey: .supoMeta)
        outline = try c.decodeIfPresent([DocumentOutlineEntry].self, forKey: .outline)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
    }

    static func notebook(title: String, template: PageTemplate = .default, pageCount: Int = 1, now: Date = Date()) -> DocumentManifest {
        DocumentManifest(
            id: UUID(), kind: .notebook, title: title, sourcePDF: nil,
            pages: (0..<max(1, pageCount)).map { _ in Page(background: .template(template)) },
            createdAt: now, updatedAt: now
        )
    }
}

struct Page: Codable, Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var size: PageSize = .a4Portrait
    var background: PageBackground
    /// Example-sheet answers: which question this page answers.
    var question: Int?
}

struct PageSize: Codable, Hashable, Sendable {
    var width: Double
    var height: Double
    /// A4 portrait in points (1 pt = 1/72 in).
    static let a4Portrait = PageSize(width: 595.276, height: 841.89)
    static let a4Landscape = PageSize(width: 841.89, height: 595.276)

    /// Normalizes oversized raw-pixel Quartz scans (`min(rawWidth, rawHeight) > 900 pt`, e.g. `1750 × 2558 pt`)
    /// to standard A4 short-edge (`595.276 pt`) while preserving exact aspect ratio so PencilKit stroke widths
    /// and newly inserted A4 correction pages match naturally.
    static func normalizedForCanvas(rawWidth: Double, rawHeight: Double) -> PageSize {
        guard rawWidth > 0, rawHeight > 0 else { return .a4Portrait }
        if min(rawWidth, rawHeight) > 900 {
            let targetShort = PageSize.a4Portrait.width
            if rawWidth <= rawHeight {
                let scale = targetShort / rawWidth
                return PageSize(width: targetShort, height: (rawHeight * scale * 10).rounded() / 10)
            } else {
                let scale = targetShort / rawHeight
                return PageSize(width: (rawWidth * scale * 10).rounded() / 10, height: targetShort)
            }
        }
        return PageSize(width: rawWidth, height: rawHeight)
    }
}

enum PageBackground: Codable, Hashable, Sendable {
    /// A page of a PDF. `path` is relative to the library root.
    case pdf(path: String, pageIndex: Int)
    case template(PageTemplate)
}

struct PageTemplate: Codable, Hashable, Sendable {
    var kind: TemplateKind
    var spacingMM: Double
    var paper: PaperColour

    /// Plain white paper. Notebooks made before this change keep the template stored in their
    /// manifest (usually the old dot grid); only new notebooks and new pages start blank.
    static let `default` = PageTemplate(kind: .blank, spacingMM: 5, paper: .white)
    static let answerSheet = PageTemplate(kind: .answerSheet, spacingMM: 5, paper: .white)
}

enum TemplateKind: String, Codable, CaseIterable, Hashable, Sendable {
    case blank, dotGrid, squared, ruled, answerSheet

    var displayName: String {
        switch self {
        case .blank: return "Blank"
        case .dotGrid: return "Dot grid"
        case .squared: return "Squared"
        case .ruled: return "Ruled"
        case .answerSheet: return "Answer sheet"
        }
    }
}

enum PaperColour: String, Codable, CaseIterable, Hashable, Sendable {
    case white, cream, dark
}

struct Bookmark: Codable, Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var title: String
    var pageID: UUID
    /// Set when the bookmark marks the start of a lecture ("Lecture 16").
    var lecture: Int?
}

/// One heading entry in a PDF's lecture/chapter/section outline (#7).
/// Both `page` and `level` are 0-based (matching `POST /v1/docs/extract-outline`).
struct DocumentOutlineEntry: Codable, Hashable, Identifiable, Sendable {
    var title: String
    /// 0-based PDF page index.
    var page: Int
    /// 0-based nesting depth (`0` = Lecture/Chapter, `1` = Section, `2` = Subsection).
    var level: Int

    var id: String { "\(page)-\(level)-\(title)" }

    init(title: String, page: Int, level: Int = 0) {
        self.title = title
        self.page = max(0, page)
        self.level = max(0, level)
    }

    enum CodingKeys: String, CodingKey { case title, page, level }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title)
        page = max(0, (try? c.decodeIfPresent(Int.self, forKey: .page)) ?? 0)
        level = max(0, (try? c.decodeIfPresent(Int.self, forKey: .level)) ?? 0)
    }
}

struct PagePosition: Codable, Hashable, Sendable {
    var pageID: UUID
    var zoom: Double
}

/// A place in a document: a page, optionally a rectangle on it (page coordinates, points).
struct Anchor: Codable, Hashable, Sendable {
    var documentID: UUID
    var pageID: UUID
    var rect: Rect?
}

struct Rect: Codable, Hashable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

/// How the owner answers an example sheet (chosen per sheet, changeable). Each format keeps its own pages, so
/// switching never loses ink: see `SheetRuns` and design plan §3.7.
enum AnswerFormat: String, Codable, CaseIterable, Hashable, Sendable {
    /// One continuous run of plain A4 pages that are printed on paper.
    case print
    /// Fresh pages for each question, joined into one PDF for online hand-in.
    case perQuestion

    var displayName: String {
        switch self {
        case .print: return "Print"
        case .perQuestion: return "Per-question PDF"
        }
    }
}

struct ExampleSheetInfo: Codable, Hashable, Sendable {
    var questions: [SheetQuestion] = []
    var supervisionDate: CalendarDate?
    var handInDate: CalendarDate?
    /// Nil until the owner picks one (the editor asks on first open).
    var format: AnswerFormat?
    /// Where each question starts in the question PDF: detected automatically, correctable by hand.
    var layout: SheetLayout?
    /// The Print format's own run of pages. (The per-question format's pages are `DocumentManifest.pages`.)
    var printPages: [Page] = []
    /// The question shown in the editor's header when the sheet was last open.
    var lastQuestion: Int?

    init(questions: [SheetQuestion] = [], supervisionDate: CalendarDate? = nil, handInDate: CalendarDate? = nil,
         format: AnswerFormat? = nil, layout: SheetLayout? = nil, printPages: [Page] = [], lastQuestion: Int? = nil) {
        self.questions = questions
        self.supervisionDate = supervisionDate
        self.handInDate = handInDate
        self.format = format
        self.layout = layout
        self.printPages = printPages
        self.lastQuestion = lastQuestion
    }

    enum CodingKeys: String, CodingKey {
        case questions, supervisionDate, handInDate, format, layout, printPages, lastQuestion
    }

    /// Tolerant: sheets saved before the answer formats existed have none of the newer keys.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        questions = try c.decodeIfPresent([SheetQuestion].self, forKey: .questions) ?? []
        supervisionDate = try c.decodeIfPresent(CalendarDate.self, forKey: .supervisionDate)
        handInDate = try c.decodeIfPresent(CalendarDate.self, forKey: .handInDate)
        format = try c.decodeIfPresent(AnswerFormat.self, forKey: .format)
        layout = try c.decodeIfPresent(SheetLayout.self, forKey: .layout)
        printPages = try c.decodeIfPresent([Page].self, forKey: .printPages) ?? []
        lastQuestion = try c.decodeIfPresent(Int.self, forKey: .lastQuestion)
    }

    var stuckCount: Int { questions.filter { $0.status == .stuck }.count }
    var doneCount: Int { questions.filter { $0.status == .done }.count }
}

struct SheetQuestion: Codable, Hashable, Identifiable, Sendable {
    var id: Int { number }
    var number: Int
    var status: QuestionStatus = .notStarted
    /// Where the question is on the question PDF (a cache of `SheetLayout.regions`), so it can be shown as a cropped image.
    var regions: [QuestionRegion] = []
    /// Optional display label when the sheet marks a question specially (e.g. "11*", "12†").
    var label: String?

    var displayTitle: String {
        if let label, !label.isEmpty {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let lower = trimmed.lowercased()
                if lower.hasPrefix("q") || trimmed.contains(" ") || lower.hasPrefix("p") {
                    return trimmed
                }
                if trimmed.count >= 4, trimmed.prefix(4).allSatisfy(\.isNumber) {
                    return trimmed
                }
                return "Q\(trimmed)"
            }
        }
        return "Q\(number)"
    }

    init(number: Int, status: QuestionStatus = .notStarted, regions: [QuestionRegion] = [], label: String? = nil) {
        self.number = number
        self.status = status
        self.regions = regions
        self.label = label
    }

    enum CodingKeys: String, CodingKey { case number, status, regions, label }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        number = try c.decode(Int.self, forKey: .number)
        status = try c.decodeIfPresent(QuestionStatus.self, forKey: .status) ?? .notStarted
        regions = try c.decodeIfPresent([QuestionRegion].self, forKey: .regions) ?? []
        label = try c.decodeIfPresent(String.self, forKey: .label)
    }
}

enum QuestionStatus: String, Codable, CaseIterable, Hashable, Sendable {
    case notStarted, attempted, done, stuck
}
