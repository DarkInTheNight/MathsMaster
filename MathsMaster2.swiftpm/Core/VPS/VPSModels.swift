import Foundation

// Wire types for the VPS API (server/API.md, server/openapi.json). Foundation only.
// Decoding goes through `JSONCoding.decoder()` (ISO-8601 with or without fractions).
// Everything the server may add later is optional or kept as `JSONValue`, so a newer server never breaks an older app.

/// Any JSON value: job params, card objects and results whose exact shape depends on the job kind.
enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value") }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    var stringValue: String? { if case .string(let s) = self { return s } else { return nil } }
    subscript(key: String) -> JSONValue? { if case .object(let o) = self { return o[key] } else { return nil } }

    /// Converts any Encodable (e.g. a `Card`) into a JSON value.
    static func from<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONCoding.decode(JSONValue.self, from: JSONCoding.encode(value, pretty: false))
    }

    /// Decodes this value into a typed model.
    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONCoding.decode(type, from: JSONCoding.encode(self, pretty: false))
    }
}

// MARK: Meta

struct VPSHealth: Codable, Hashable, Sendable {
    var ok: Bool
}

/// `GET /v1/status`: what Settings › Server shows.
struct VPSStatus: Codable, Hashable, Sendable {
    struct Device: Codable, Hashable, Sendable { var id: String?; var name: String? }
    struct Mirror: Codable, Hashable, Sendable { var files: Int?; var bytes: Int?; var lastUpload: Date? }
    struct Claude: Codable, Hashable, Sendable { var runner: String?; var available: Bool?; var model: String? }
    struct Jobs: Codable, Hashable, Sendable { var queued: Int?; var running: Int? }

    var version: String
    var device: Device?
    var mirror: Mirror?
    /// `library.json` is in the mirror.
    var library: Bool?
    /// `AI/card-guidelines.md` is in the mirror.
    var guidelines: Bool?
    var claude: Claude?
    var jobs: Jobs?
    /// `renderer`: the server can read scanned PDFs (poppler-utils installed).
    struct PDF: Codable, Hashable, Sendable { var renderer: Bool? }
    var pdf: PDF?
    /// Vision-based example sheet question detection capability.
    struct Sheets: Codable, Hashable, Sendable { var aiDetect: Bool?; var provider: String? }
    var sheets: Sheets?
    /// Fast AI study helpers (`POST /v1/cards/gather-topic`, `POST /v1/sheets/theory-cards`).
    var aiStudy: Bool?
    /// Hidden per-sheet `solutions.json` caching (`POST /v1/sheets/prepare-solutions`, `GET /v1/sheets/solutions-status`).
    var solutionsCache: Bool?
    /// Deeply Socratic multi-method hints (`POST /v1/sheets/hint`).
    var socraticHints: Bool?
    /// AI coaching & blind practice (`POST /v1/coaching/blind-practice`, `POST /v1/coaching/evaluate-practice`).
    var coaching: Bool?
    /// Fast PDF lecture outline extraction (`POST /v1/docs/extract-outline`).
    var docOutline: Bool?
    /// Voice-to-text transcription (`POST /v1/audio/transcribe`).
    var voiceTranscribe: Bool?
    /// Natural-language supervision scheduling (`POST /v1/schedule/apply-natural`).
    var scheduleAI: Bool?
    /// Google Calendar supervisions `.ics` subscription feed (`PUT /v1/calendar/supervisions`).
    var supervisionsFeed: Bool?

    /// Claude features need a signed-in Claude Code plus the mirrored library and guidelines.
    var claudeReady: Bool { (claude?.available ?? false) && (library ?? false) && (guidelines ?? false) }
}

// MARK: Backup mirror

struct MirrorEntry: Codable, Hashable, Sendable {
    var path: String
    var size: Int
    var sha256: String?
    var modified: Date?
    var uploaded: Date?
}

struct MirrorManifest: Codable, Hashable, Sendable {
    var files: [MirrorEntry]
    var fileCount: Int?
    var bytes: Int?
    var lastUpload: Date?
}

// MARK: Attachments

/// An image/PDF/text sent with a job or thread message (base64, at most 8 per request, 25 MB each).
struct VPSAttachment: Codable, Hashable, Sendable {
    var name: String
    var mediaType: String
    var data: String

    init(name: String, mediaType: String, data: Data) {
        self.name = name
        self.mediaType = mediaType
        self.data = data.base64EncodedString()
    }

    static func png(_ data: Data, name: String = "attempt.png") -> VPSAttachment {
        VPSAttachment(name: name, mediaType: "image/png", data: data)
    }
}

// MARK: Jobs

enum VPSJobKind: String, Codable, Hashable, Sendable {
    case generateCards = "generate_cards"
    case enhanceCards = "enhance_cards"
    case explain
    case checkAttempt = "check_attempt"
    case transcribe
    case prepareSolutions = "prepare_solutions"
}

/// `POST /v1/jobs`.
struct VPSJobRequest: Codable, Hashable, Sendable {
    var kind: VPSJobKind
    var courseId: String
    var params: [String: JSONValue] = [:]
    var attachments: [VPSAttachment] = []

    static func generateCards(courseId: String, lectures: String? = nil, documents: [String]? = nil, instructions: String? = nil) -> VPSJobRequest {
        var params: [String: JSONValue] = [:]
        if let lectures { params["lectures"] = .string(lectures) }
        if let documents { params["documents"] = .array(documents.map { .string($0) }) }
        if let instructions { params["instructions"] = .string(instructions) }
        return VPSJobRequest(kind: .generateCards, courseId: courseId, params: params)
    }

    static func checkAttempt(courseId: String, cardId: String, attempt: VPSAttachment, instructions: String? = nil) -> VPSJobRequest {
        var params: [String: JSONValue] = ["cardId": .string(cardId)]
        if let instructions { params["instructions"] = .string(instructions) }
        return VPSJobRequest(kind: .checkAttempt, courseId: courseId, params: params, attachments: [attempt])
    }

    static func transcribe(courseId: String, image: VPSAttachment, mode: String = "card") -> VPSJobRequest {
        VPSJobRequest(kind: .transcribe, courseId: courseId, params: ["mode": .string(mode)], attachments: [image])
    }
}

enum VPSJobStatus: String, Codable, Hashable, Sendable {
    case queued, running, succeeded, failed, cancelled
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = VPSJobStatus(rawValue: raw) ?? .unknown
    }

    var isFinished: Bool { self == .succeeded || self == .failed || self == .cancelled }
}

/// `{code, message}` reported by the server inside a job or an import.
struct VPSRemoteFailure: Codable, Hashable, Sendable {
    var code: String
    var message: String
}

/// Live progress of a scanned or handwritten PDF (`job.scan`): the server renders its pages to images and reads them a few at a time.
struct VPSScanProgress: Codable, Hashable, Sendable {
    struct Current: Codable, Hashable, Sendable { var label: String?; var first: Int?; var last: Int? }

    /// Why the server is doing this ("… has no text layer …, so the server is reading its page images instead.").
    var note: String?
    var pagesTotal: Int?
    var pagesDone: Int?
    var partsTotal: Int?
    var partsDone: Int?
    /// Estimate from the parts finished so far; nil before the first.
    var etaSeconds: Int?
    var current: Current?

    /// 0...1 over pages, or nil when the page count isn't known.
    var fraction: Double? {
        guard let total = pagesTotal, total > 0 else { return nil }
        return min(1, max(0, Double(pagesDone ?? 0) / Double(total)))
    }

    /// "24 of 66 pages read".
    var summary: String? {
        guard let total = pagesTotal, total > 0 else { return nil }
        return "\(pagesDone ?? 0) of \(total) pages read"
    }

    /// "about 30 min left", "about 1 h 10 min left", or nil.
    var etaText: String? {
        guard let seconds = etaSeconds, seconds > 0 else { return nil }
        let minutes = max(1, Int((Double(seconds) / 60).rounded()))
        if minutes < 60 { return "about \(minutes) min left" }
        let (h, m) = (minutes / 60, minutes % 60)
        return m == 0 ? "about \(h) h left" : "about \(h) h \(m) min left"
    }

    /// "24 of 66 pages read · about 30 min left".
    var line: String? {
        guard let summary else { return nil }
        return [summary, etaText].compactMap { $0 }.joined(separator: " · ")
    }
}

struct VPSJob: Codable, Hashable, Sendable {
    struct Progress: Codable, Hashable, Sendable { var t: Date?; var text: String }
    struct Checks: Codable, Hashable, Sendable { var passed: Bool; var problems: [JSONValue]? }
    struct Usage: Codable, Hashable, Sendable { var costUsd: Double?; var durationMs: Int?; var numTurns: Int? }

    var id: String
    var kind: String
    var courseId: String?
    var courseName: String?
    var status: VPSJobStatus
    var queuePosition: Int?
    var createdAt: Date?
    var startedAt: Date?
    var finishedAt: Date?
    var attempts: Int?
    var progress: [Progress]?
    var result: JSONValue?
    var checks: Checks?
    var error: VPSRemoteFailure?
    var usage: Usage?
    /// Set for scanned-PDF card generation (see `VPSScanProgress`).
    var scan: VPSScanProgress?
    var device: String?

    /// The line to show as the job's status.
    var statusLine: String? { progress?.last?.text }

    /// Decodes `result` into the shape for this kind (e.g. `GenerateCardsResult`).
    func decodeResult<T: Decodable>(_ type: T.Type) throws -> T {
        guard let result else { throw VPSError.badResponse("The job has no result yet.") }
        return try result.decode(type)
    }
}

/// `generate_cards` result: the Inbox job (DESIGN.md §4.5). Card objects stay JSON so they decode as `Card` where the schema matches.
struct VPSGenerateCardsResult: Codable, Hashable, Sendable {
    var cards: [JSONValue]
    var report: JSONValue?
}

struct VPSExplainResult: Codable, Hashable, Sendable {
    var html: String
    var unclear: [JSONValue]?
}

struct VPSDetectedWeakness: Codable, Hashable, Sendable {
    var category: String
    var concept: String
    var summary: String
}

struct VPSCheckAttemptResult: Codable, Hashable, Sendable {
    struct Issue: Codable, Hashable, Sendable { var quote: String?; var problem: String?; var suggestion: String? }
    var verdict: String
    var summary: String?
    var html: String?
    var issues: [Issue]?
    var detectedWeaknesses: [VPSDetectedWeakness]?
}

// MARK: Threads

enum VPSThreadIntent: String, Codable, Hashable, Sendable {
    case chat, explain
    case checkAttempt = "check_attempt"
}

/// `POST /v1/threads/{id}` body.
struct VPSThreadMessage: Codable, Hashable, Sendable {
    var courseId: String
    var cardId: String?
    var message: String
    var intent: VPSThreadIntent = .chat
    /// The card as the app has it now (send whenever it may differ from the mirror).
    var card: JSONValue?
    var attachments: [VPSAttachment] = []
}

/// One message of a thread (user or assistant). `proposals` stays JSON until the per-card chat UI decodes it.
struct VPSThreadEntry: Codable, Hashable, Sendable {
    var id: String
    var role: String
    var runId: String?
    var at: Date?
    var text: String
    var intent: String?
    var lint: [JSONValue]?
    var proposals: [JSONValue]?
    var detectedWeaknesses: [VPSDetectedWeakness]?
    var error: VPSRemoteFailure?
}

struct VPSThread: Codable, Hashable, Sendable {
    var id: String
    var courseId: String?
    var cardId: String?
    var activeRunId: String?
    var messages: [VPSThreadEntry]
}

/// Server-sent events of a thread reply.
enum VPSThreadEvent: Hashable, Sendable {
    case run(runId: String, threadId: String?)
    case status(String)
    case delta(String)
    /// The finished assistant message (replace the streamed text with `text`).
    case done(VPSThreadEntry)
    case error(code: String, message: String)
}

// MARK: Anki import

struct VPSImportStatus: Codable, Hashable, Sendable {
    struct Summary: Codable, Hashable, Sendable {
        var decks: Int?; var cards: Int?; var notes: Int?; var reviews: Int?
        var media: Int?; var suspended: Int?; var cardsWithWarnings: Int?
    }
    struct Deck: Codable, Hashable, Sendable {
        var id: String; var name: String; var cardCount: Int?; var reviewCount: Int?; var suggestedCourseId: String?
    }
    var id: String
    var status: VPSJobStatus
    var filename: String?
    var size: Int?
    var summary: Summary?
    var decks: [Deck]?
    var warnings: [JSONValue]?
    var error: VPSRemoteFailure?
}

// MARK: Example sheet question detection

/// One rendered page of an example sheet sent to `POST /v1/sheets/detect-questions`.
struct VPSSheetPageImage: Codable, Hashable, Sendable {
    var pageIndex: Int
    var widthPt: Double
    var heightPt: Double
    var mediaType: String
    var data: String

    init(pageIndex: Int, widthPt: Double, heightPt: Double, jpegData: Data) {
        self.pageIndex = pageIndex
        self.widthPt = widthPt
        self.heightPt = heightPt
        self.mediaType = "image/jpeg"
        self.data = jpegData.base64EncodedString()
    }
}

/// Request body for `POST /v1/sheets/detect-questions`.
struct VPSSheetDetectRequest: Codable, Hashable, Sendable {
    var filename: String
    var pages: [VPSSheetPageImage]
}

struct VPSSheetDetectedRegion: Codable, Hashable, Sendable {
    var page: Int
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

struct VPSSheetDetectedQuestion: Codable, Hashable, Sendable {
    var number: Int
    var label: String?
    var regions: [VPSSheetDetectedRegion]
}

/// Response body from `POST /v1/sheets/detect-questions`.
struct VPSSheetDetectResponse: Codable, Hashable, Sendable {
    var provider: String?
    var model: String?
    var durationMs: Int?
    var questions: [VPSSheetDetectedQuestion]

    /// Converts the server's detected bounding boxes into a `SheetLayout` clamped to each page's dimensions.
    func toSheetLayout(pageBands: [SheetPageBand]) -> SheetLayout {
        let bands: [QuestionBand] = questions.compactMap { q in
            let valid: [QuestionRegion] = q.regions.compactMap { r in
                guard pageBands.indices.contains(r.page) else { return nil }
                let page = pageBands[r.page]
                let x = max(0, min(page.width - 4, r.x))
                let y = max(0, min(page.height - 4, r.y))
                let width = max(4, min(page.width - x, r.width))
                let height = max(4, min(page.height - y, r.height))
                return QuestionRegion(page: r.page, rect: Rect(x: x, y: y, width: width, height: height))
            }.sorted { ($0.page, $0.rect.y) < ($1.page, $1.rect.y) }
            guard !valid.isEmpty else { return nil }
            let cleanLabel: String? = {
                guard let raw = q.label?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
                // Omit trivial labels like "1", "1.", "Q1" so the UI uses standard "Q1" unless specially marked (e.g. "11*").
                let stripped = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".)"))
                if stripped == "\(q.number)" || stripped.lowercased() == "q\(q.number)" { return nil }
                return stripped
            }()
            return QuestionBand(number: q.number, label: cleanLabel, regions: valid)
        }.sorted { $0.number < $1.number }
        return SheetLayout(pages: pageBands, bands: bands, edited: false, source: .ai)
    }
}

// MARK: AI study helpers (topic gather & example-sheet theory cards)

/// Compact flashcard summary sent to `/v1/cards/gather-topic` and `/v1/sheets/theory-cards`.
struct VPSStudyCardSummary: Codable, Hashable, Sendable {
    var id: String
    var courseId: String?
    var front: String
    var tags: [String]

    init(id: String, courseId: String? = nil, front: String, tags: [String] = []) {
        self.id = String(id.prefix(128))
        self.courseId = courseId.map { String($0.prefix(128)) }
        self.front = String(front.prefix(2000))
        self.tags = Array(tags.prefix(50))
    }

    init(card: Card) {
        self.init(
            id: card.id.uuidString,
            courseId: card.courseID.uuidString,
            front: card.front,
            tags: card.tags
        )
    }
}

/// Request body for `POST /v1/cards/gather-topic`.
struct VPSTopicGatherRequest: Codable, Hashable, Sendable {
    var topic: String
    var courseName: String?
    var cards: [VPSStudyCardSummary]
}

/// One cropped question image or sheet page sent to `POST /v1/sheets/theory-cards`.
struct VPSSheetTheoryPage: Codable, Hashable, Sendable {
    var pageIndex: Int
    var mediaType: String
    var data: String

    init(pageIndex: Int = 0, mediaType: String = "image/jpeg", data: String) {
        self.pageIndex = pageIndex
        self.mediaType = mediaType
        self.data = data
    }

    init(pageIndex: Int = 0, jpegData: Data) {
        self.pageIndex = pageIndex
        self.mediaType = "image/jpeg"
        self.data = jpegData.base64EncodedString()
    }

    init(pageIndex: Int = 0, pngData: Data) {
        self.pageIndex = pageIndex
        self.mediaType = "image/png"
        self.data = pngData.base64EncodedString()
    }
}

/// Request body for `POST /v1/sheets/theory-cards`.
struct VPSSheetTheoryRequest: Codable, Hashable, Sendable {
    var filename: String
    var questionNumber: Int?
    var questionText: String?
    var pages: [VPSSheetTheoryPage]
    var cards: [VPSStudyCardSummary]
    var sheetHash: String?
    var courseId: String?

    init(
        filename: String,
        questionNumber: Int? = nil,
        questionText: String? = nil,
        pages: [VPSSheetTheoryPage],
        cards: [VPSStudyCardSummary],
        sheetHash: String? = nil,
        courseId: String? = nil
    ) {
        self.filename = filename
        self.questionNumber = questionNumber
        self.questionText = questionText
        self.pages = pages
        self.cards = cards
        self.sheetHash = sheetHash
        self.courseId = courseId
    }
}

/// Shared response body for `POST /v1/cards/gather-topic` and `POST /v1/sheets/theory-cards`.
struct VPSStudyCardsResponse: Codable, Hashable, Sendable {
    var provider: String?
    var model: String?
    var durationMs: Int?
    var cardIds: [String]
    var summary: String
    var missingConcepts: [String]
    var usedCachedSolutions: Bool?

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, cardIds, summary, missingConcepts, usedCachedSolutions
    }

    init(provider: String? = nil, model: String? = nil, durationMs: Int? = nil,
         cardIds: [String], summary: String, missingConcepts: [String] = [],
         usedCachedSolutions: Bool? = nil) {
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.cardIds = cardIds
        self.summary = summary
        self.missingConcepts = missingConcepts
        self.usedCachedSolutions = usedCachedSolutions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        cardIds = (try? c.decode([String].self, forKey: .cardIds)) ?? []
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        missingConcepts = (try? c.decode([String].self, forKey: .missingConcepts)) ?? []
        usedCachedSolutions = try c.decodeIfPresent(Bool.self, forKey: .usedCachedSolutions)
    }
}

// MARK: Socratic Multi-Method Hints & Cached Solutions (`POST /v1/sheets/hint`, `/v1/sheets/prepare-solutions`, `/v1/sheets/solutions-status`)

/// Progressive Socratic hint depth matching `POST /v1/sheets/hint` (`hintLevel`: 1, 2, or 3).
enum SocraticHintLevel: Int, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case gentleNudge = 1
    case deeperClue = 2
    case nextMilestone = 3

    var id: Int { rawValue }

    var shortTitle: String {
        switch self {
        case .gentleNudge: return "Hint 1"
        case .deeperClue: return "Hint 2"
        case .nextMilestone: return "Hint 3"
        }
    }

    var title: String {
        switch self {
        case .gentleNudge: return "Hint 1: Gentle nudge"
        case .deeperClue: return "Hint 2: Deeper clue"
        case .nextMilestone: return "Hint 3: Next milestone"
        }
    }

    var subtitle: String {
        switch self {
        case .gentleNudge: return "Minimum guiding question or concept"
        case .deeperClue: return "Key structural idea or subtle gap in your working"
        case .nextMilestone: return "Concrete next milestone without giving away the algebra"
        }
    }

    var symbol: String {
        switch self {
        case .gentleNudge: return "lightbulb"
        case .deeperClue: return "lightbulb.max"
        case .nextMilestone: return "signpost.right"
        }
    }
}

/// Request body for `POST /v1/sheets/hint`.
struct VPSSocraticHintRequest: Codable, Hashable, Sendable {
    var filename: String
    var questionNumber: Int
    var hintLevel: Int
    var questionPages: [VPSSheetTheoryPage]
    /// Optional base64-encoded PNG/JPEG/WebP snapshot of the student's handwritten partial working.
    var attemptImage: String?
    var attemptMediaType: String?
    var questionText: String?
    var studentMessage: String?
    var sheetHash: String?
    var courseId: String?

    init(
        filename: String,
        questionNumber: Int,
        hintLevel: Int,
        questionPages: [VPSSheetTheoryPage] = [],
        attemptImage: String? = nil,
        attemptMediaType: String? = nil,
        questionText: String? = nil,
        studentMessage: String? = nil,
        sheetHash: String? = nil,
        courseId: String? = nil
    ) {
        self.filename = filename
        self.questionNumber = max(1, questionNumber)
        self.hintLevel = min(3, max(1, hintLevel))
        self.questionPages = questionPages
        self.attemptImage = attemptImage
        self.attemptMediaType = attemptMediaType
        self.questionText = questionText
        self.studentMessage = studentMessage
        self.sheetHash = sheetHash
        self.courseId = courseId
    }
}

/// Response body from `POST /v1/sheets/hint`.
struct VPSSocraticHintResponse: Codable, Hashable, Sendable {
    var provider: String?
    var model: String?
    var durationMs: Int?
    var hint: String
    var hintLevel: Int
    var referencedCachedSolution: Bool?

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, hint, hintLevel, referencedCachedSolution
    }

    init(
        provider: String? = nil,
        model: String? = nil,
        durationMs: Int? = nil,
        hint: String,
        hintLevel: Int = 1,
        referencedCachedSolution: Bool? = nil
    ) {
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.hint = hint
        self.hintLevel = min(3, max(1, hintLevel))
        self.referencedCachedSolution = referencedCachedSolution
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        hint = (try? c.decode(String.self, forKey: .hint)) ?? ""
        hintLevel = min(3, max(1, (try? c.decode(Int.self, forKey: .hintLevel)) ?? 1))
        referencedCachedSolution = try c.decodeIfPresent(Bool.self, forKey: .referencedCachedSolution)
    }
}

/// Request body for `POST /v1/sheets/prepare-solutions`.
struct VPSPrepareSolutionsRequest: Codable, Hashable, Sendable {
    var filename: String
    var sheetHash: String?
    var courseId: String?
    var documentPath: String?
    var questionText: String?
    var questionNumbers: [Int]?
    var pages: [VPSSheetTheoryPage]
    var force: Bool

    init(
        filename: String,
        sheetHash: String? = nil,
        courseId: String? = nil,
        documentPath: String? = nil,
        questionText: String? = nil,
        questionNumbers: [Int]? = nil,
        pages: [VPSSheetTheoryPage] = [],
        force: Bool = false
    ) {
        self.filename = filename
        self.sheetHash = sheetHash
        self.courseId = courseId
        self.documentPath = documentPath
        self.questionText = questionText
        self.questionNumbers = questionNumbers
        self.pages = pages
        self.force = force
    }
}

/// Response body from `POST /v1/sheets/prepare-solutions` (200 if already cached, 202 when queued/running).
struct VPSPrepareSolutionsResponse: Codable, Hashable, Sendable {
    var status: String
    var cached: Bool
    var sheetHash: String?
    var filename: String?
    var provider: String?
    var model: String?
    var generatedAt: Date?
    var questionCount: Int?
    var jobId: String?
    var job: VPSJob?

    enum CodingKeys: String, CodingKey {
        case status, cached, sheetHash, filename, provider, model, generatedAt, questionCount, jobId, job
    }

    init(
        status: String,
        cached: Bool,
        sheetHash: String? = nil,
        filename: String? = nil,
        provider: String? = nil,
        model: String? = nil,
        generatedAt: Date? = nil,
        questionCount: Int? = nil,
        jobId: String? = nil,
        job: VPSJob? = nil
    ) {
        self.status = status
        self.cached = cached
        self.sheetHash = sheetHash
        self.filename = filename
        self.provider = provider
        self.model = model
        self.generatedAt = generatedAt
        self.questionCount = questionCount
        self.jobId = jobId
        self.job = job
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = (try? c.decode(String.self, forKey: .status)) ?? "queued"
        cached = (try? c.decode(Bool.self, forKey: .cached)) ?? false
        sheetHash = try c.decodeIfPresent(String.self, forKey: .sheetHash)
        filename = try c.decodeIfPresent(String.self, forKey: .filename)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        generatedAt = try? c.decodeIfPresent(Date.self, forKey: .generatedAt)
        questionCount = try c.decodeIfPresent(Int.self, forKey: .questionCount)
        jobId = try c.decodeIfPresent(String.self, forKey: .jobId)
        job = try? c.decodeIfPresent(VPSJob.self, forKey: .job)
    }

    var isReady: Bool { cached || status == "ready" || status == "succeeded" }
    var isRunning: Bool { status == "queued" || status == "running" }
}

/// Safe metadata summary for one question in `GET /v1/sheets/solutions-status` (never exposes raw solution by default).
struct VPSSolutionsQuestionSummary: Codable, Hashable, Sendable {
    var questionNumber: Int
    var keyTheorems: [String]
    var hintCount: Int
    var isAIReference: Bool
    var model: String?
    var generatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case questionNumber, keyTheorems, hintCount, isAIReference, model, generatedAt
    }

    init(
        questionNumber: Int,
        keyTheorems: [String] = [],
        hintCount: Int = 0,
        isAIReference: Bool = true,
        model: String? = nil,
        generatedAt: Date? = nil
    ) {
        self.questionNumber = questionNumber
        self.keyTheorems = keyTheorems
        self.hintCount = hintCount
        self.isAIReference = isAIReference
        self.model = model
        self.generatedAt = generatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        questionNumber = (try? c.decode(Int.self, forKey: .questionNumber)) ?? 1
        keyTheorems = (try? c.decode([String].self, forKey: .keyTheorems)) ?? []
        hintCount = (try? c.decode(Int.self, forKey: .hintCount)) ?? 0
        isAIReference = (try? c.decode(Bool.self, forKey: .isAIReference)) ?? true
        model = try c.decodeIfPresent(String.self, forKey: .model)
        generatedAt = try? c.decodeIfPresent(Date.self, forKey: .generatedAt)
    }
}

/// Response body from `GET /v1/sheets/solutions-status`.
struct VPSSolutionsStatusResponse: Codable, Hashable, Sendable {
    var ready: Bool
    var status: String
    var sheetHash: String?
    var filename: String?
    var courseId: String?
    var provider: String?
    var model: String?
    var generatedAt: Date?
    var jobId: String?
    var questionCount: Int
    var questions: [VPSSolutionsQuestionSummary]

    enum CodingKeys: String, CodingKey {
        case ready, status, sheetHash, filename, courseId, provider, model, generatedAt, jobId, questionCount, questions
    }

    init(
        ready: Bool,
        status: String,
        sheetHash: String? = nil,
        filename: String? = nil,
        courseId: String? = nil,
        provider: String? = nil,
        model: String? = nil,
        generatedAt: Date? = nil,
        jobId: String? = nil,
        questionCount: Int = 0,
        questions: [VPSSolutionsQuestionSummary] = []
    ) {
        self.ready = ready
        self.status = status
        self.sheetHash = sheetHash
        self.filename = filename
        self.courseId = courseId
        self.provider = provider
        self.model = model
        self.generatedAt = generatedAt
        self.jobId = jobId
        self.questionCount = questionCount
        self.questions = questions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ready = (try? c.decode(Bool.self, forKey: .ready)) ?? false
        status = (try? c.decode(String.self, forKey: .status)) ?? (ready ? "ready" : "missing")
        sheetHash = try c.decodeIfPresent(String.self, forKey: .sheetHash)
        filename = try c.decodeIfPresent(String.self, forKey: .filename)
        courseId = try c.decodeIfPresent(String.self, forKey: .courseId)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        generatedAt = try? c.decodeIfPresent(Date.self, forKey: .generatedAt)
        jobId = try c.decodeIfPresent(String.self, forKey: .jobId)
        questionCount = (try? c.decode(Int.self, forKey: .questionCount)) ?? 0
        questions = (try? c.decode([VPSSolutionsQuestionSummary].self, forKey: .questions)) ?? []
    }

    var isReady: Bool { ready || status == "ready" }
    var isRunning: Bool { status == "queued" || status == "running" }
}

// MARK: AI Coaching & Blind Practice (#8)

/// Weakness payload sent to `POST /v1/coaching/blind-practice`.
struct VPSWeaknessIn: Codable, Hashable, Sendable {
    var id: String
    var category: String
    var concept: String
    var summary: String
    var count: Int

    init(id: String, category: String, concept: String, summary: String, count: Int = 1) {
        self.id = String(id.prefix(128))
        self.category = String(category.prefix(100))
        self.concept = String(concept.prefix(200))
        self.summary = String(summary.prefix(1000))
        self.count = max(1, count)
    }

    init(item: WeaknessItem) {
        self.init(
            id: item.id,
            category: item.category,
            concept: item.concept,
            summary: item.summary,
            count: item.count
        )
    }
}

/// Request body for `POST /v1/coaching/blind-practice`.
struct VPSBlindPracticeRequest: Codable, Hashable, Sendable {
    var courseName: String
    var weaknesses: [VPSWeaknessIn]
    var recentQuestionSnippets: [String]
    var difficulty: String
}

/// Response body from `POST /v1/coaching/blind-practice`.
struct VPSBlindPracticeResponse: Codable, Hashable, Sendable {
    var provider: String?
    var model: String?
    var durationMs: Int?
    var practiceId: String
    var questionMarkdown: String
    var targetWeaknessIds: [String]
    var hiddenTrapNote: String
    var hints: [String]

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, practiceId, questionMarkdown, targetWeaknessIds, hiddenTrapNote, hints
    }

    init(
        provider: String? = nil,
        model: String? = nil,
        durationMs: Int? = nil,
        practiceId: String,
        questionMarkdown: String,
        targetWeaknessIds: [String],
        hiddenTrapNote: String,
        hints: [String]
    ) {
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.practiceId = practiceId
        self.questionMarkdown = questionMarkdown
        self.targetWeaknessIds = targetWeaknessIds
        self.hiddenTrapNote = hiddenTrapNote
        self.hints = hints
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        practiceId = (try? c.decode(String.self, forKey: .practiceId)) ?? "prac_\(UUID().uuidString.prefix(8).lowercased())"
        questionMarkdown = try c.decode(String.self, forKey: .questionMarkdown)
        targetWeaknessIds = (try? c.decode([String].self, forKey: .targetWeaknessIds)) ?? []
        hiddenTrapNote = (try? c.decode(String.self, forKey: .hiddenTrapNote)) ?? ""
        hints = (try? c.decode([String].self, forKey: .hints)) ?? []
    }
}

/// Request body for `POST /v1/coaching/evaluate-practice`.
struct VPSEvaluatePracticeRequest: Codable, Hashable, Sendable {
    var courseName: String
    var questionMarkdown: String
    var targetWeaknessIds: [String]
    var hiddenTrapNote: String
    var attemptImage: String?
    var attemptMediaType: String?
    var attemptText: String?
}

/// Response body from `POST /v1/coaching/evaluate-practice`.
struct VPSEvaluatePracticeResponse: Codable, Hashable, Sendable {
    var provider: String?
    var model: String?
    var durationMs: Int?
    var verdict: String
    var feedbackMarkdown: String
    var resolvedWeaknessIds: [String]
    var newWeaknesses: [VPSDetectedWeakness]

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, verdict, feedbackMarkdown, resolvedWeaknessIds, newWeaknesses
    }

    init(
        provider: String? = nil,
        model: String? = nil,
        durationMs: Int? = nil,
        verdict: String,
        feedbackMarkdown: String,
        resolvedWeaknessIds: [String] = [],
        newWeaknesses: [VPSDetectedWeakness] = []
    ) {
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.verdict = verdict
        self.feedbackMarkdown = feedbackMarkdown
        self.resolvedWeaknessIds = resolvedWeaknessIds
        self.newWeaknesses = newWeaknesses
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        verdict = try c.decode(String.self, forKey: .verdict)
        feedbackMarkdown = try c.decode(String.self, forKey: .feedbackMarkdown)
        resolvedWeaknessIds = (try? c.decode([String].self, forKey: .resolvedWeaknessIds)) ?? []
        newWeaknesses = (try? c.decode([VPSDetectedWeakness].self, forKey: .newWeaknesses)) ?? []
    }
}

// MARK: Documents & PDF Outlines (#7)

/// Request body for `POST /v1/docs/extract-outline`.
struct VPSExtractOutlineRequest: Codable, Hashable, Sendable {
    var courseId: String?
    var relativePath: String?
    var pages: [String]?
    var outlineText: String?
}

/// Response body from `POST /v1/docs/extract-outline`.
struct VPSExtractOutlineResponse: Codable, Hashable, Sendable {
    var entries: [DocumentOutlineEntry]
    var source: String
    var pageCount: Int

    enum CodingKeys: String, CodingKey {
        case entries, source, pageCount
    }

    init(entries: [DocumentOutlineEntry], source: String, pageCount: Int) {
        self.entries = entries
        self.source = source
        self.pageCount = pageCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entries = (try? c.decode([DocumentOutlineEntry].self, forKey: .entries)) ?? []
        source = (try? c.decode(String.self, forKey: .source)) ?? "none"
        pageCount = (try? c.decode(Int.self, forKey: .pageCount)) ?? 0
    }
}

// MARK: v0.16 — Live .ical Fetch, AI Supervision Manager, Supervisions Feed & Voice Transcription

/// Request body for `POST /v1/schedule/fetch-ical`.
struct VPSFetchICalRequest: Codable, Hashable, Sendable {
    var url: String
}

/// Response body from `POST /v1/schedule/fetch-ical`.
struct VPSFetchICalResponse: Codable, Hashable, Sendable {
    var ical: String
    var bytes: Int?

    enum CodingKeys: String, CodingKey { case ical, bytes }

    init(ical: String, bytes: Int? = nil) {
        self.ical = ical
        self.bytes = bytes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ical = try c.decode(String.self, forKey: .ical)
        bytes = try c.decodeIfPresent(Int.self, forKey: .bytes)
    }
}

/// Compact course descriptor sent to `POST /v1/schedule/apply-natural`.
struct VPSScheduleCourseRef: Codable, Hashable, Sendable {
    var id: String
    var name: String

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    init(course: Course) {
        self.id = course.id.uuidString
        self.name = course.name
    }
}

/// Wire representation of one supervision sent to `POST /v1/schedule/apply-natural`
/// and `PUT /v1/calendar/supervisions`.
struct VPSSupervisionWireEvent: Codable, Hashable, Sendable {
    var id: String
    var title: String
    var courseId: String?
    var start: String
    var end: String
    var location: String?
    var notes: String?

    init(
        id: String,
        title: String,
        courseId: String? = nil,
        start: String,
        end: String,
        location: String? = nil,
        notes: String? = nil
    ) {
        self.id = id
        self.title = title
        self.courseId = courseId
        self.start = start
        self.end = end
        self.location = location
        self.notes = notes
    }

    init(event: ScheduleEvent) {
        self.id = event.id.uuidString
        self.title = event.title
        self.courseId = event.courseID?.uuidString
        self.start = VPSWireDate.string(from: event.start)
        self.end = VPSWireDate.string(from: event.end)
        self.location = event.location
        if let sheet = event.linkedSheetName, let notes = event.notes {
            self.notes = "\(sheet) · \(notes)"
        } else {
            self.notes = event.notes ?? event.linkedSheetName
        }
    }
}

/// Request body for `POST /v1/schedule/apply-natural`.
struct VPSScheduleApplyNaturalRequest: Codable, Hashable, Sendable {
    var instruction: String
    var nowISO: String
    var timezone: String
    var courses: [VPSScheduleCourseRef]
    var existingSupervisions: [VPSSupervisionWireEvent]
}

/// One proposed change returned by `POST /v1/schedule/apply-natural`.
struct VPSScheduleOperation: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case add
        case update
        case delete
    }

    var op: Kind
    var eventId: String?
    var title: String?
    var courseId: String?
    var start: Date?
    var end: Date?
    var location: String?
    var notes: String?

    var id: String {
        let eventPart: String = eventId ?? "new"
        let titlePart: String = title ?? ""
        var startSeconds: Double = 0
        if let start = start { startSeconds = start.timeIntervalSince1970 }
        return op.rawValue + "-" + eventPart + "-" + titlePart + "-" + String(startSeconds)
    }

    enum CodingKeys: String, CodingKey {
        case op, eventId, title, courseId, start, end, location, notes
    }

    init(
        op: Kind,
        eventId: String? = nil,
        title: String? = nil,
        courseId: String? = nil,
        start: Date? = nil,
        end: Date? = nil,
        location: String? = nil,
        notes: String? = nil
    ) {
        self.op = op
        self.eventId = eventId
        self.title = title
        self.courseId = courseId
        self.start = start
        self.end = end
        self.location = location
        self.notes = notes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawOp = (try c.decode(String.self, forKey: .op)).lowercased()
        switch rawOp {
        case "add": op = .add
        case "update", "reschedule", "move", "swap": op = .update
        case "delete", "remove", "cancel": op = .delete
        default:
            throw DecodingError.dataCorruptedError(forKey: .op, in: c, debugDescription: "Unknown schedule op: \(rawOp)")
        }
        eventId = try c.decodeIfPresent(String.self, forKey: .eventId)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        courseId = try c.decodeIfPresent(String.self, forKey: .courseId)
        if let startStr = try c.decodeIfPresent(String.self, forKey: .start) {
            start = JSONCoding.parseISODate(startStr)
        } else {
            start = nil
        }
        if let endStr = try c.decodeIfPresent(String.self, forKey: .end) {
            end = JSONCoding.parseISODate(endStr)
        } else {
            end = nil
        }
        location = try c.decodeIfPresent(String.self, forKey: .location)
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
    }
}

/// Response body from `POST /v1/schedule/apply-natural`.
struct VPSScheduleApplyNaturalResponse: Codable, Hashable, Sendable {
    var provider: String?
    var model: String?
    var durationMs: Int?
    var summary: String
    var operations: [VPSScheduleOperation]

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, summary, operations
    }

    init(
        provider: String? = nil,
        model: String? = nil,
        durationMs: Int? = nil,
        summary: String,
        operations: [VPSScheduleOperation]
    ) {
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.summary = summary
        self.operations = operations
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        operations = (try? c.decode([VPSScheduleOperation].self, forKey: .operations)) ?? []
    }
}

/// Request body for `PUT /v1/calendar/supervisions`.
struct VPSSupervisionsSyncRequest: Codable, Hashable, Sendable {
    var events: [VPSSupervisionWireEvent]
}

/// Response body from `PUT /v1/calendar/supervisions`.
struct VPSSupervisionsSyncResponse: Codable, Hashable, Sendable {
    var saved: Int
    var eventCount: Int
    var feedPath: String
    var updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case saved, eventCount, feedPath, updatedAt
    }

    init(saved: Int, eventCount: Int, feedPath: String, updatedAt: Date? = nil) {
        self.saved = saved
        self.eventCount = eventCount
        self.feedPath = feedPath
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        saved = (try? c.decode(Int.self, forKey: .saved)) ?? 0
        eventCount = (try? c.decode(Int.self, forKey: .eventCount)) ?? saved
        feedPath = (try? c.decode(String.self, forKey: .feedPath)) ?? ""
        updatedAt = try? c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    func fullFeedURL(baseURL: URL) -> URL? {
        VPSSupervisionsFeedInfo.resolveFeedURL(baseURL: baseURL, feedPath: feedPath)
    }
}

/// Response body from `GET /v1/calendar/supervisions-feed-info`.
struct VPSSupervisionsFeedInfo: Codable, Hashable, Sendable {
    var feedPath: String
    var eventCount: Int
    var updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case feedPath, eventCount, updatedAt
    }

    init(feedPath: String, eventCount: Int = 0, updatedAt: Date? = nil) {
        self.feedPath = feedPath
        self.eventCount = eventCount
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        feedPath = try c.decode(String.self, forKey: .feedPath)
        eventCount = (try? c.decode(Int.self, forKey: .eventCount)) ?? 0
        updatedAt = try? c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    func fullFeedURL(baseURL: URL) -> URL? {
        Self.resolveFeedURL(baseURL: baseURL, feedPath: feedPath)
    }

    static func resolveFeedURL(baseURL: URL, feedPath: String) -> URL? {
        let trimmed = feedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
            return URL(string: trimmed)
        }
        var base = baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        let suffix = trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
        return URL(string: base + suffix)
    }
}

/// Request body for `POST /v1/audio/transcribe`.
struct VPSAudioTranscribeRequest: Codable, Hashable, Sendable {
    var mediaType: String
    var data: String
    var contextHint: String?
}

/// Response body from `POST /v1/audio/transcribe`.
struct VPSAudioTranscribeResponse: Codable, Hashable, Sendable {
    var provider: String?
    var model: String?
    var durationMs: Int?
    var text: String

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, text
    }

    init(provider: String? = nil, model: String? = nil, durationMs: Int? = nil, text: String) {
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.text = text
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
    }
}

// MARK: Instant ~1s Google Calendar Push Sync (`GET /v1/calendar/gcal-status`, `POST /v1/calendar/gcal-sync`)

/// Response body from `GET /v1/calendar/gcal-status`.
struct VPSGoogleCalendarStatus: Codable, Hashable, Sendable {
    var configured: Bool
    /// `"apps_script" | "service_account" | "none"`
    var mode: String
    var calendarName: String?

    enum CodingKeys: String, CodingKey {
        case configured, mode, calendarName
    }

    init(configured: Bool, mode: String = "none", calendarName: String? = nil) {
        self.configured = configured
        self.mode = mode
        self.calendarName = calendarName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configured = (try? c.decode(Bool.self, forKey: .configured)) ?? false
        mode = (try? c.decode(String.self, forKey: .mode)) ?? "none"
        calendarName = try c.decodeIfPresent(String.self, forKey: .calendarName)
    }
}

/// Request body for `POST /v1/calendar/gcal-sync`.
struct VPSGoogleCalendarSyncRequest: Codable, Hashable, Sendable {
    var supervisions: [VPSSupervisionWireEvent]
}

/// Response body from `POST /v1/calendar/gcal-sync`.
struct VPSGoogleCalendarSyncResponse: Codable, Hashable, Sendable {
    var ok: Bool
    var configured: Bool
    var mode: String
    var created: Int
    var updated: Int
    var deleted: Int
    var unchanged: Int
    var syncedAt: Date?
    var error: String?

    enum CodingKeys: String, CodingKey {
        case ok, configured, mode, created, updated, deleted, unchanged, syncedAt, error
    }

    init(
        ok: Bool,
        configured: Bool,
        mode: String = "none",
        created: Int = 0,
        updated: Int = 0,
        deleted: Int = 0,
        unchanged: Int = 0,
        syncedAt: Date? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.configured = configured
        self.mode = mode
        self.created = created
        self.updated = updated
        self.deleted = deleted
        self.unchanged = unchanged
        self.syncedAt = syncedAt
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        configured = (try? c.decode(Bool.self, forKey: .configured)) ?? false
        mode = (try? c.decode(String.self, forKey: .mode)) ?? "none"
        created = (try? c.decode(Int.self, forKey: .created)) ?? 0
        updated = (try? c.decode(Int.self, forKey: .updated)) ?? 0
        deleted = (try? c.decode(Int.self, forKey: .deleted)) ?? 0
        unchanged = (try? c.decode(Int.self, forKey: .unchanged)) ?? 0
        syncedAt = try? c.decodeIfPresent(Date.self, forKey: .syncedAt)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    /// Brief human-readable sync result, e.g. `"Synced: +1 / ~0 / -0"`.
    var deltaSummary: String {
        "Synced: +\(created) / ~\(updated) / -\(deleted)"
    }
}

/// Plain `ISO8601DateFormatter` wrapper for wire timestamps (v0.15-style Foundation, no `Date.ISO8601Format`).
enum VPSWireDate {
    static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
