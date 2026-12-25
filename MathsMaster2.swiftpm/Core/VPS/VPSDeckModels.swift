import Foundation

// v0.27 (server/API.md): `POST /v1/cards/from-sheet`, `POST /v1/cards/deck-chat` and the universal `proposed_cards` field.
// Wire format is snake_case, spelled out in CodingKeys. Every response model decodes tolerantly (missing → empty).
// Nothing here ever changes a card by itself: every proposal is previewed and applied with a tap (see `DeckAssistant`).

/// A flashcard the student asked for in a chat ("add a flashcard about this"). `source_ref` says where it came from.
struct VPSProposedCard: Codable, Hashable, Sendable {
    var front: String
    var back: String
    var tags: [String]
    var sourceRef: String?
    /// v0.31: optional 1-indexed slot in the course deck (later cards shift down).
    var courseOrder: Int?
    /// v0.31: optional anchor, "put it right after card X" (wins over `courseOrder`).
    var insertAfterCardID: String?

    enum CodingKeys: String, CodingKey {
        case front, back, tags, sourceRef = "source_ref"
        case courseOrder = "course_order", insertAfterCardID = "insert_after_card_id"
    }

    init(front: String, back: String, tags: [String] = [], sourceRef: String? = nil,
         courseOrder: Int? = nil, insertAfterCardID: String? = nil) {
        self.front = front; self.back = back; self.tags = tags; self.sourceRef = sourceRef
        self.courseOrder = courseOrder; self.insertAfterCardID = insertAfterCardID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        front = (try? c.decode(String.self, forKey: .front)) ?? ""
        back = (try? c.decode(String.self, forKey: .back)) ?? ""
        tags = (try? c.decode([String].self, forKey: .tags)) ?? []
        sourceRef = try? c.decodeIfPresent(String.self, forKey: .sourceRef)
        courseOrder = try? c.decodeIfPresent(Int.self, forKey: .courseOrder)
        insertAfterCardID = try? c.decodeIfPresent(String.self, forKey: .insertAfterCardID)
    }

    var isUsable: Bool {
        !front.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !back.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: Mine example sheets

struct VPSSheetMiningQuestion: Codable, Hashable, Sendable {
    var number: String
    var promptText: String
    /// nil / empty: the server solves the question on the fly.
    var solutionText: String?

    enum CodingKeys: String, CodingKey { case number, promptText = "prompt_text", solutionText = "solution_text" }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(number, forKey: .number)
        try c.encode(promptText, forKey: .promptText)
        try c.encode(solutionText, forKey: .solutionText)   // explicit null when unsolved
    }
}

struct VPSSheetMiningRequest: Codable, Hashable, Sendable {
    var courseName: String
    var sheetName: String
    var questions: [VPSSheetMiningQuestion]
    var existingCardFronts: [String]
    var sheetPDFBase64: String?

    enum CodingKeys: String, CodingKey {
        case questions
        case courseName = "course_name", sheetName = "sheet_name", existingCardFronts = "existing_card_fronts"
        case sheetPDFBase64 = "sheet_pdf_base64"
    }
}

struct VPSMinedCard: Codable, Hashable, Sendable {
    var front: String
    var back: String
    var tags: [String]
    var sourceSheet: String
    var sourceQuestion: String
    var whyImportant: String

    enum CodingKeys: String, CodingKey {
        case front, back, tags
        case sourceSheet = "source_sheet", sourceQuestion = "source_question", whyImportant = "why_important"
    }

    init(front: String, back: String, tags: [String] = [], sourceSheet: String = "", sourceQuestion: String = "", whyImportant: String = "") {
        self.front = front; self.back = back; self.tags = tags
        self.sourceSheet = sourceSheet; self.sourceQuestion = sourceQuestion; self.whyImportant = whyImportant
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        front = (try? c.decode(String.self, forKey: .front)) ?? ""
        back = (try? c.decode(String.self, forKey: .back)) ?? ""
        tags = (try? c.decode([String].self, forKey: .tags)) ?? []
        sourceSheet = (try? c.decode(String.self, forKey: .sourceSheet)) ?? ""
        sourceQuestion = (try? c.decode(String.self, forKey: .sourceQuestion)) ?? ""
        whyImportant = (try? c.decode(String.self, forKey: .whyImportant)) ?? ""
    }
}

struct VPSSheetMiningResponse: Codable, Hashable, Sendable {
    var cards: [VPSMinedCard]
    var summary: String
    var provider: String?
    var model: String?

    init(cards: [VPSMinedCard] = [], summary: String = "", provider: String? = nil, model: String? = nil) {
        self.cards = cards; self.summary = summary; self.provider = provider; self.model = model
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cards = ((try? c.decode([VPSMinedCard].self, forKey: .cards)) ?? []).filter { !$0.front.isEmpty && !$0.back.isEmpty }
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        provider = try? c.decodeIfPresent(String.self, forKey: .provider)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
    }
}

// MARK: Deck chat

struct VPSDeckChatMessage: Codable, Hashable, Sendable {
    var role: String
    var content: String
}

struct VPSDeckChatCard: Codable, Hashable, Sendable {
    var id: String
    var front: String
    var back: String
    var lectureNumber: Int?
    var tags: [String]
    var dueDate: String?
    var suspended: Bool
    var courseOrder: Int?

    enum CodingKeys: String, CodingKey {
        case id, front, back, tags, suspended
        case lectureNumber = "lecture_number", dueDate = "due_date", courseOrder = "course_order"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(front, forKey: .front)
        try c.encode(back, forKey: .back)
        try c.encode(lectureNumber, forKey: .lectureNumber)
        try c.encode(tags, forKey: .tags)
        try c.encode(dueDate, forKey: .dueDate)
        try c.encode(suspended, forKey: .suspended)
        try c.encode(courseOrder, forKey: .courseOrder)
    }
}

struct VPSDeckChatEvent: Codable, Hashable, Sendable {
    var title: String
    var date: String
    var kind: String
}

struct VPSDeckChatRequest: Codable, Hashable, Sendable {
    var courseName: String?
    var messages: [VPSDeckChatMessage]
    var cards: [VPSDeckChatCard]
    var upcomingEvents: [VPSDeckChatEvent]
    var today: String

    enum CodingKeys: String, CodingKey {
        case messages, cards, today
        case courseName = "course_name", upcomingEvents = "upcoming_events"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(courseName, forKey: .courseName)
        try c.encode(messages, forKey: .messages)
        try c.encode(cards, forKey: .cards)
        try c.encode(upcomingEvents, forKey: .upcomingEvents)
        try c.encode(today, forKey: .today)
    }
}

struct VPSProposedNewCard: Codable, Hashable, Sendable {
    var front: String
    var back: String
    var tags: [String]
    var lectureNumber: Int?
    var courseOrder: Int?
    var insertAfterCardID: String?

    enum CodingKeys: String, CodingKey {
        case front, back, tags, lectureNumber = "lecture_number"
        case courseOrder = "course_order", insertAfterCardID = "insert_after_card_id"
    }

    init(front: String, back: String, tags: [String] = [], lectureNumber: Int? = nil,
         courseOrder: Int? = nil, insertAfterCardID: String? = nil) {
        self.front = front; self.back = back; self.tags = tags; self.lectureNumber = lectureNumber
        self.courseOrder = courseOrder; self.insertAfterCardID = insertAfterCardID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        front = (try? c.decode(String.self, forKey: .front)) ?? ""
        back = (try? c.decode(String.self, forKey: .back)) ?? ""
        tags = (try? c.decode([String].self, forKey: .tags)) ?? []
        lectureNumber = try? c.decodeIfPresent(Int.self, forKey: .lectureNumber)
        courseOrder = try? c.decodeIfPresent(Int.self, forKey: .courseOrder)
        insertAfterCardID = try? c.decodeIfPresent(String.self, forKey: .insertAfterCardID)
    }
}

/// v0.31: one "move this card to slot N" instruction.
struct VPSProposedCardMove: Codable, Hashable, Sendable {
    var cardID: String
    var courseOrder: Int
    var reason: String

    enum CodingKeys: String, CodingKey { case reason, cardID = "card_id", courseOrder = "course_order" }

    init(cardID: String, courseOrder: Int, reason: String = "") {
        self.cardID = cardID; self.courseOrder = courseOrder; self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cardID = try c.decode(String.self, forKey: .cardID)
        courseOrder = try c.decode(Int.self, forKey: .courseOrder)
        reason = (try? c.decode(String.self, forKey: .reason)) ?? ""
    }
}

/// v0.31: `proposed_reorder`. Only ever changes `courseOrder`; never card text or review history.
struct VPSProposedReorder: Codable, Hashable, Sendable {
    var summary: String
    var moves: [VPSProposedCardMove]

    enum CodingKeys: String, CodingKey { case summary, moves }

    init(summary: String = "", moves: [VPSProposedCardMove] = []) { self.summary = summary; self.moves = moves }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        // Tolerant: skip malformed moves and slots below 1.
        let raw = (try? c.decode([FailableMove].self, forKey: .moves)) ?? []
        moves = raw.compactMap(\.move).filter { $0.courseOrder >= 1 }
    }

    private struct FailableMove: Decodable {
        let move: VPSProposedCardMove?
        init(from decoder: Decoder) throws { move = try? VPSProposedCardMove(from: decoder) }
    }
}

struct VPSProposedEdit: Codable, Hashable, Sendable {
    var cardID: String
    var oldFront: String
    var newFront: String
    var oldBack: String
    var newBack: String
    var reason: String

    enum CodingKeys: String, CodingKey {
        case reason
        case cardID = "card_id", oldFront = "old_front", newFront = "new_front", oldBack = "old_back", newBack = "new_back"
    }

    init(cardID: String, oldFront: String = "", newFront: String = "", oldBack: String = "", newBack: String = "", reason: String = "") {
        self.cardID = cardID; self.oldFront = oldFront; self.newFront = newFront
        self.oldBack = oldBack; self.newBack = newBack; self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cardID = (try? c.decode(String.self, forKey: .cardID)) ?? ""
        oldFront = (try? c.decode(String.self, forKey: .oldFront)) ?? ""
        newFront = (try? c.decode(String.self, forKey: .newFront)) ?? ""
        oldBack = (try? c.decode(String.self, forKey: .oldBack)) ?? ""
        newBack = (try? c.decode(String.self, forKey: .newBack)) ?? ""
        reason = (try? c.decode(String.self, forKey: .reason)) ?? ""
    }
}

enum VPSScheduleActionKind: String, Codable, Hashable, Sendable {
    case setDue = "set_due", repeatBefore = "repeat_before", pause, resume
}

struct VPSScheduleAction: Codable, Hashable, Sendable {
    var cardID: String
    var action: VPSScheduleActionKind
    /// `yyyy-MM-dd`
    var dueDate: String?
    var targetDate: String?
    var targetReps: Int?
    var reason: String

    enum CodingKeys: String, CodingKey {
        case action, reason
        case cardID = "card_id", dueDate = "due_date", targetDate = "target_date", targetReps = "target_reps"
    }

    init(cardID: String, action: VPSScheduleActionKind, dueDate: String? = nil, targetDate: String? = nil,
         targetReps: Int? = nil, reason: String = "") {
        self.cardID = cardID; self.action = action; self.dueDate = dueDate
        self.targetDate = targetDate; self.targetReps = targetReps; self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cardID = try c.decode(String.self, forKey: .cardID)
        action = try c.decode(VPSScheduleActionKind.self, forKey: .action)
        dueDate = try? c.decodeIfPresent(String.self, forKey: .dueDate)
        targetDate = try? c.decodeIfPresent(String.self, forKey: .targetDate)
        targetReps = try? c.decodeIfPresent(Int.self, forKey: .targetReps)
        reason = (try? c.decode(String.self, forKey: .reason)) ?? ""
    }
}

struct VPSProposedSchedule: Codable, Hashable, Sendable {
    var summary: String
    var actions: [VPSScheduleAction]

    init(summary: String = "", actions: [VPSScheduleAction] = []) { self.summary = summary; self.actions = actions }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        // Actions the app can't decode (unknown kind, no card id) are dropped, never fatal.
        var out: [VPSScheduleAction] = []
        if var list = try? c.nestedUnkeyedContainer(forKey: .actions) {
            while !list.isAtEnd {
                if let a = try? list.decode(VPSScheduleAction.self) { out.append(a) } else { _ = try? list.decode(AnyDiscard.self) }
            }
        }
        actions = out
    }

    private struct AnyDiscard: Decodable { init(from decoder: Decoder) throws {} }
}

struct VPSDeckChatResponse: Codable, Hashable, Sendable {
    var reply: String
    var proposedNewCards: [VPSProposedNewCard]
    var proposedEdits: [VPSProposedEdit]
    var proposedSchedule: VPSProposedSchedule?
    var proposedReorder: VPSProposedReorder?
    var provider: String?
    var model: String?

    enum CodingKeys: String, CodingKey {
        case reply, provider, model
        case proposedNewCards = "proposed_new_cards", proposedEdits = "proposed_edits", proposedSchedule = "proposed_schedule"
        case proposedReorder = "proposed_reorder"
    }

    init(reply: String = "", proposedNewCards: [VPSProposedNewCard] = [], proposedEdits: [VPSProposedEdit] = [],
         proposedSchedule: VPSProposedSchedule? = nil, proposedReorder: VPSProposedReorder? = nil,
         provider: String? = nil, model: String? = nil) {
        self.reply = reply; self.proposedNewCards = proposedNewCards; self.proposedEdits = proposedEdits
        self.proposedSchedule = proposedSchedule; self.proposedReorder = proposedReorder
        self.provider = provider; self.model = model
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reply = (try? c.decode(String.self, forKey: .reply)) ?? ""
        proposedNewCards = ((try? c.decode([VPSProposedNewCard].self, forKey: .proposedNewCards)) ?? [])
            .filter { !$0.front.isEmpty && !$0.back.isEmpty }
        proposedEdits = (try? c.decode([VPSProposedEdit].self, forKey: .proposedEdits)) ?? []
        let schedule = try? c.decodeIfPresent(VPSProposedSchedule.self, forKey: .proposedSchedule)
        proposedSchedule = (schedule?.actions.isEmpty ?? true) ? nil : schedule
        let reorder = try? c.decodeIfPresent(VPSProposedReorder.self, forKey: .proposedReorder)
        proposedReorder = (reorder?.moves.isEmpty ?? true) ? nil : reorder
        provider = try? c.decodeIfPresent(String.self, forKey: .provider)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
    }
}

extension VPSClient {
    /// `POST /v1/cards/from-sheet`. The server may solve unsolved questions first, so allow several minutes.
    func mineSheetForCards(_ request: VPSSheetMiningRequest, timeout: TimeInterval = 600) async throws -> VPSSheetMiningResponse {
        try await json(
            VPSSheetMiningResponse.self, "POST", "/v1/cards/from-sheet",
            body: .data(try JSONCoding.encode(request, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    /// `POST /v1/cards/deck-chat`: Antigravity deck & schedule assistant. Proposals only: nothing is applied server-side.
    func deckChat(_ request: VPSDeckChatRequest, timeout: TimeInterval = 180) async throws -> VPSDeckChatResponse {
        try await json(
            VPSDeckChatResponse.self, "POST", "/v1/cards/deck-chat",
            body: .data(try JSONCoding.encode(request, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }
}
