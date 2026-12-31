import Foundation

// Wire types for Question AI Chat (`/v1/sheets/question-chat/*`) and AI-synthesized gap theory cards.
// Foundation-only so `MathsMasterCore` compiles cleanly on macOS CI.

/// One AI-synthesized standalone gap theory flashcard returned by `POST /v1/sheets/theory-cards`
/// (`generateMissingCards: true`) or inline `<!-- mm:theory_cards [...] -->` in Question AI Chat.
struct VPSGeneratedTheoryCard: Codable, Hashable, Sendable {
    var front: String
    var back: String
    var label: String?
    var kind: String?
    var tags: [String]
    var concept: String?

    enum CodingKeys: String, CodingKey {
        case front, back, label, kind, tags, concept
    }

    init(
        front: String,
        back: String,
        label: String? = "Theorem",
        kind: String? = nil,
        tags: [String] = [],
        concept: String? = nil
    ) {
        self.front = front
        self.back = back
        self.label = label
        self.kind = kind
        self.tags = tags
        self.concept = concept
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        front = (try? c.decode(String.self, forKey: .front)) ?? ""
        back = (try? c.decode(String.self, forKey: .back)) ?? ""
        label = try? c.decodeIfPresent(String.self, forKey: .label)
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        tags = (try? c.decodeIfPresent([String].self, forKey: .tags)) ?? []
        concept = try? c.decodeIfPresent(String.self, forKey: .concept)
    }

    var effectiveLabel: CardLabel {
        QuestionTheoryCard.parseLabel(label ?? kind)
    }

    func toQuestionTheoryCard(now: Date = Date()) -> QuestionTheoryCard {
        QuestionTheoryCard(
            id: UUID(),
            linkedCourseCardID: nil,
            linkedCourseID: nil,
            front: front,
            back: back,
            label: effectiveLabel,
            tags: tags,
            conceptNote: concept,
            updatedAt: now,
            deletedAt: nil
        )
    }
}

/// Live canvas handwritten working snapshot attached to `POST /v1/sheets/question-chat/{thread_id}`.
struct VPSQuestionWorkingImage: Codable, Hashable, Sendable {
    var name: String?
    var mediaType: String
    var data: String
    var strokeCount: Int?
    var pageCount: Int?

    init(
        name: String? = nil,
        mediaType: String = "image/jpeg",
        data: Data,
        strokeCount: Int? = nil,
        pageCount: Int? = nil
    ) {
        self.name = name
        self.mediaType = mediaType
        self.data = data.base64EncodedString()
        self.strokeCount = strokeCount
        self.pageCount = pageCount
    }
}

/// Request body for `POST /v1/sheets/question-chat/{thread_id}`.
struct VPSQuestionChatRequest: Codable, Hashable, Sendable {
    var courseId: String?
    var courseName: String?
    var documentKind: String
    var documentTitle: String?
    var filename: String
    var sheetHash: String?
    var questionNumber: Int
    var questionLabel: String?
    var triposQuestionId: String?
    var examCitation: String?
    var selfGrade: String?
    var isPostMockReview: Bool
    var answerFormat: String?
    var message: String
    var questionText: String?
    var questionPages: [VPSSheetTheoryPage]
    /// `"updated" | "unchanged" | "blank" | "omitted"`
    var workingStatus: String
    var workingImage: VPSQuestionWorkingImage?
    var noteAttachments: [VPSAttachment]

    init(
        courseId: String? = nil,
        courseName: String? = nil,
        documentKind: String = "exampleSheet",
        documentTitle: String? = nil,
        filename: String,
        sheetHash: String? = nil,
        questionNumber: Int,
        questionLabel: String? = nil,
        triposQuestionId: String? = nil,
        examCitation: String? = nil,
        selfGrade: String? = nil,
        isPostMockReview: Bool = false,
        answerFormat: String? = nil,
        message: String,
        questionText: String? = nil,
        questionPages: [VPSSheetTheoryPage] = [],
        workingStatus: String = "blank",
        workingImage: VPSQuestionWorkingImage? = nil,
        noteAttachments: [VPSAttachment] = []
    ) {
        self.courseId = courseId
        self.courseName = courseName
        self.documentKind = documentKind
        self.documentTitle = documentTitle
        self.filename = filename
        self.sheetHash = sheetHash
        self.questionNumber = max(1, questionNumber)
        self.questionLabel = questionLabel
        self.triposQuestionId = triposQuestionId
        self.examCitation = examCitation
        self.selfGrade = selfGrade
        self.isPostMockReview = isPostMockReview
        self.answerFormat = answerFormat
        self.message = message
        self.questionText = questionText
        self.questionPages = questionPages
        self.workingStatus = workingStatus
        self.workingImage = workingImage
        self.noteAttachments = noteAttachments
    }
}

/// One persisted or final streamed message in a Question AI Chat thread.
struct VPSQuestionChatEntry: Codable, Hashable, Sendable {
    var id: String
    var role: String
    var runId: String?
    var at: Date?
    var text: String
    var attachments: [String]?
    var lint: [JSONValue]?
    var proposals: [JSONValue]?
    var theoryCards: [VPSGeneratedTheoryCard]?
    var detectedWeaknesses: [VPSDetectedWeakness]?
    var error: VPSRemoteFailure?

    func toThreadMessage(fallbackDate: Date = Date()) -> ThreadMessage {
        ThreadMessage(
            id: id,
            role: role == "user" ? .user : .assistant,
            text: text,
            at: fallbackDate,
            intent: "chat",
            runId: runId,
            attachments: attachments ?? [],
            proposals: (proposals ?? []).compactMap(CardProposal.from(json:)),
            lint: (lint ?? []).compactMap { $0.stringValue ?? $0["message"]?.stringValue }
        )
    }
}

/// Response body for `GET /v1/sheets/question-chat/{thread_id}`.
struct VPSQuestionChatThread: Codable, Hashable, Sendable {
    var id: String
    var courseId: String?
    var courseName: String?
    var documentKind: String?
    var documentTitle: String?
    var filename: String?
    var questionNumber: Int?
    var questionLabel: String?
    var triposQuestionId: String?
    var activeRunId: String?
    var messages: [VPSQuestionChatEntry]
}

/// Server-sent events streamed by `POST /v1/sheets/question-chat/{thread_id}` and `/runs/{run_id}/events`.
enum VPSQuestionChatEvent: Hashable, Sendable {
    case run(runId: String, threadId: String?)
    case status(String)
    case delta(String)
    case done(VPSQuestionChatEntry)
    case error(code: String, message: String)
}

extension SSEParser {
    /// Maps a Question AI Chat SSE event onto `VPSQuestionChatEvent`.
    static func questionChatEvent(name: String, data: String) -> VPSQuestionChatEvent? {
        guard let json = try? JSONCoding.decode(JSONValue.self, from: Data(data.utf8)) else { return nil }
        switch name {
        case "run":
            guard let runId = json["runId"]?.stringValue else { return nil }
            return .run(runId: runId, threadId: json["threadId"]?.stringValue)
        case "status":
            return json["text"]?.stringValue.map { .status($0) }
        case "delta":
            return json["text"]?.stringValue.map { .delta($0) }
        case "done":
            guard let message = json["message"], let entry = try? message.decode(VPSQuestionChatEntry.self) else { return nil }
            return .done(entry)
        case "error":
            return .error(code: json["code"]?.stringValue ?? "error", message: json["message"]?.stringValue ?? "")
        default:
            return nil
        }
    }
}
