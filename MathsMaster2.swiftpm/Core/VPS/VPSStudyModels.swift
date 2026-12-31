import Foundation

// VPS wire types: example sheets, AI study helpers, Socratic hints and cached solutions (split from VPSModels.swift).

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

/// Optional hint for expected question numbers/labels from a parent Example Sheet.
struct VPSExpectedQuestion: Codable, Hashable, Sendable {
    var number: Int
    var label: String?
}

/// Request body for `POST /v1/sheets/detect-questions`.
struct VPSSheetDetectRequest: Codable, Hashable, Sendable {
    var filename: String
    var pages: [VPSSheetPageImage]
    var mode: String? = nil
    var expectedQuestions: [VPSExpectedQuestion]? = nil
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
    var generateMissingCards: Bool?

    init(
        filename: String,
        questionNumber: Int? = nil,
        questionText: String? = nil,
        pages: [VPSSheetTheoryPage],
        cards: [VPSStudyCardSummary],
        sheetHash: String? = nil,
        courseId: String? = nil,
        generateMissingCards: Bool? = nil
    ) {
        self.filename = filename
        self.questionNumber = questionNumber
        self.questionText = questionText
        self.pages = pages
        self.cards = cards
        self.sheetHash = sheetHash
        self.courseId = courseId
        self.generateMissingCards = generateMissingCards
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
    var generatedCards: [VPSGeneratedTheoryCard]?

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, cardIds, summary, missingConcepts, usedCachedSolutions, generatedCards
    }

    init(provider: String? = nil, model: String? = nil, durationMs: Int? = nil,
         cardIds: [String], summary: String, missingConcepts: [String] = [],
         usedCachedSolutions: Bool? = nil, generatedCards: [VPSGeneratedTheoryCard]? = nil) {
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.cardIds = cardIds
        self.summary = summary
        self.missingConcepts = missingConcepts
        self.usedCachedSolutions = usedCachedSolutions
        self.generatedCards = generatedCards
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
        generatedCards = try? c.decodeIfPresent([VPSGeneratedTheoryCard].self, forKey: .generatedCards)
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
    /// v0.27: flashcards the student asked for in this chat ("add a flashcard about this"). Optional and backward-compatible.
    var proposedCards: [VPSProposedCard]?

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, hint, hintLevel, referencedCachedSolution
        case proposedCards = "proposed_cards"
    }

    init(
        provider: String? = nil,
        model: String? = nil,
        durationMs: Int? = nil,
        hint: String,
        hintLevel: Int = 1,
        referencedCachedSolution: Bool? = nil,
        proposedCards: [VPSProposedCard]? = nil
    ) {
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.hint = hint
        self.hintLevel = min(3, max(1, hintLevel))
        self.referencedCachedSolution = referencedCachedSolution
        self.proposedCards = proposedCards
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        hint = (try? c.decode(String.self, forKey: .hint)) ?? ""
        hintLevel = min(3, max(1, (try? c.decode(Int.self, forKey: .hintLevel)) ?? 1))
        referencedCachedSolution = try c.decodeIfPresent(Bool.self, forKey: .referencedCachedSolution)
        proposedCards = try? c.decodeIfPresent([VPSProposedCard].self, forKey: .proposedCards)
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

