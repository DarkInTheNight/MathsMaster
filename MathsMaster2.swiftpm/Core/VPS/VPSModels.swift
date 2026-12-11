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

struct VPSCheckAttemptResult: Codable, Hashable, Sendable {
    struct Issue: Codable, Hashable, Sendable { var quote: String?; var problem: String?; var suggestion: String? }
    var verdict: String
    var summary: String?
    var html: String?
    var issues: [Issue]?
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
}

/// Shared response body for `POST /v1/cards/gather-topic` and `POST /v1/sheets/theory-cards`.
struct VPSStudyCardsResponse: Codable, Hashable, Sendable {
    var provider: String?
    var model: String?
    var durationMs: Int?
    var cardIds: [String]
    var summary: String
    var missingConcepts: [String]

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, cardIds, summary, missingConcepts
    }

    init(provider: String? = nil, model: String? = nil, durationMs: Int? = nil,
         cardIds: [String], summary: String, missingConcepts: [String] = []) {
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.cardIds = cardIds
        self.summary = summary
        self.missingConcepts = missingConcepts
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        cardIds = (try? c.decode([String].self, forKey: .cardIds)) ?? []
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        missingConcepts = (try? c.decode([String].self, forKey: .missingConcepts)) ?? []
    }
}
