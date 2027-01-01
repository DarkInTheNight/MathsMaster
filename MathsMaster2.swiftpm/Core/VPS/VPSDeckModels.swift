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
    /// v0.34: Live card metadata & Two-Phase Exam Mastery state.
    var poolTier: String? = nil
    var starred: Bool? = nil
    var flagged: Bool? = nil
    var label: String? = nil
    var sourcePage: Int? = nil
    var section: String? = nil
    var clearedCurrentPass: Bool? = nil
    var spotRepeatDue: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, front, back, tags, suspended, starred, flagged, label, section
        case lectureNumber = "lecture_number", dueDate = "due_date", courseOrder = "course_order"
        case poolTier = "pool_tier", sourcePage = "source_page"
        case clearedCurrentPass = "cleared_current_pass", spotRepeatDue = "spot_repeat_due"
    }

    init(
        id: String,
        front: String,
        back: String,
        lectureNumber: Int? = nil,
        tags: [String] = [],
        dueDate: String? = nil,
        suspended: Bool = false,
        courseOrder: Int? = nil,
        poolTier: String? = nil,
        starred: Bool? = nil,
        flagged: Bool? = nil,
        label: String? = nil,
        sourcePage: Int? = nil,
        section: String? = nil,
        clearedCurrentPass: Bool? = nil,
        spotRepeatDue: String? = nil
    ) {
        self.id = id
        self.front = front
        self.back = back
        self.lectureNumber = lectureNumber
        self.tags = tags
        self.dueDate = dueDate
        self.suspended = suspended
        self.courseOrder = courseOrder
        self.poolTier = poolTier
        self.starred = starred
        self.flagged = flagged
        self.label = label
        self.sourcePage = sourcePage
        self.section = section
        self.clearedCurrentPass = clearedCurrentPass
        self.spotRepeatDue = spotRepeatDue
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
        try c.encodeIfPresent(poolTier, forKey: .poolTier)
        try c.encodeIfPresent(starred, forKey: .starred)
        try c.encodeIfPresent(flagged, forKey: .flagged)
        try c.encodeIfPresent(label, forKey: .label)
        try c.encodeIfPresent(sourcePage, forKey: .sourcePage)
        try c.encodeIfPresent(section, forKey: .section)
        try c.encodeIfPresent(clearedCurrentPass, forKey: .clearedCurrentPass)
        try c.encodeIfPresent(spotRepeatDue, forKey: .spotRepeatDue)
    }
}

struct VPSDeckMasteryContext: Codable, Hashable, Sendable {
    var phase: String
    var currentPass: Int
    var targetPasses: Int
    var targetDate: String
    var mainPoolCount: Int
    var clearedInPassCount: Int
    var fullCourseOnlyCount: Int
    var uninitialisedCount: Int
    var dailyPace: Int

    enum CodingKeys: String, CodingKey {
        case phase
        case currentPass = "current_pass"
        case targetPasses = "target_passes"
        case targetDate = "target_date"
        case mainPoolCount = "main_pool_count"
        case clearedInPassCount = "cleared_in_pass_count"
        case fullCourseOnlyCount = "full_course_only_count"
        case uninitialisedCount = "uninitialised_count"
        case dailyPace = "daily_pace"
    }
}

struct VPSDeckCourseRef: Codable, Hashable, Sendable {
    var id: String
    var name: String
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
    /// v0.34: Live Two-Phase Exam Mastery context & sibling courses for cross-course moves.
    var masteryContext: VPSDeckMasteryContext? = nil
    var otherCourses: [VPSDeckCourseRef]? = nil

    enum CodingKeys: String, CodingKey {
        case messages, cards, today
        case courseName = "course_name", upcomingEvents = "upcoming_events"
        case masteryContext = "mastery_context", otherCourses = "other_courses"
    }

    init(
        courseName: String?,
        messages: [VPSDeckChatMessage],
        cards: [VPSDeckChatCard],
        upcomingEvents: [VPSDeckChatEvent],
        today: String,
        masteryContext: VPSDeckMasteryContext? = nil,
        otherCourses: [VPSDeckCourseRef]? = nil
    ) {
        self.courseName = courseName
        self.messages = messages
        self.cards = cards
        self.upcomingEvents = upcomingEvents
        self.today = today
        self.masteryContext = masteryContext
        self.otherCourses = otherCourses
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(courseName, forKey: .courseName)
        try c.encode(messages, forKey: .messages)
        try c.encode(cards, forKey: .cards)
        try c.encode(upcomingEvents, forKey: .upcomingEvents)
        try c.encode(today, forKey: .today)
        try c.encodeIfPresent(masteryContext, forKey: .masteryContext)
        try c.encodeIfPresent(otherCourses, forKey: .otherCourses)
    }
}

struct VPSProposedNewCard: Codable, Hashable, Sendable {
    var front: String
    var back: String
    var tags: [String]
    var lectureNumber: Int?
    var courseOrder: Int?
    var insertAfterCardID: String?
    /// v0.34: Extended metadata & placement fields.
    var kind: String? = nil
    var sourcePage: Int? = nil
    var section: String? = nil
    var sourceDocument: String? = nil
    var starred: Bool? = nil
    var poolTier: String? = nil
    var insertBeforeCardID: String? = nil
    var targetCourseID: String? = nil
    var targetCourseName: String? = nil

    enum CodingKeys: String, CodingKey {
        case front, back, tags, kind, section, starred
        case lectureNumber = "lecture_number"
        case courseOrder = "course_order", insertAfterCardID = "insert_after_card_id"
        case sourcePage = "source_page", sourceDocument = "source_document"
        case poolTier = "pool_tier", insertBeforeCardID = "insert_before_card_id"
        case targetCourseID = "target_course_id", targetCourseName = "target_course_name"
    }

    init(
        front: String,
        back: String,
        tags: [String] = [],
        lectureNumber: Int? = nil,
        courseOrder: Int? = nil,
        insertAfterCardID: String? = nil,
        kind: String? = nil,
        sourcePage: Int? = nil,
        section: String? = nil,
        sourceDocument: String? = nil,
        starred: Bool? = nil,
        poolTier: String? = nil,
        insertBeforeCardID: String? = nil,
        targetCourseID: String? = nil,
        targetCourseName: String? = nil
    ) {
        self.front = front
        self.back = back
        self.tags = tags
        self.lectureNumber = lectureNumber
        self.courseOrder = courseOrder
        self.insertAfterCardID = insertAfterCardID
        self.kind = kind
        self.sourcePage = sourcePage
        self.section = section
        self.sourceDocument = sourceDocument
        self.starred = starred
        self.poolTier = poolTier
        self.insertBeforeCardID = insertBeforeCardID
        self.targetCourseID = targetCourseID
        self.targetCourseName = targetCourseName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        front = (try? c.decode(String.self, forKey: .front)) ?? ""
        back = (try? c.decode(String.self, forKey: .back)) ?? ""
        tags = (try? c.decode([String].self, forKey: .tags)) ?? []
        lectureNumber = try? c.decodeIfPresent(Int.self, forKey: .lectureNumber)
        courseOrder = try? c.decodeIfPresent(Int.self, forKey: .courseOrder)
        insertAfterCardID = try? c.decodeIfPresent(String.self, forKey: .insertAfterCardID)
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        sourcePage = try? c.decodeIfPresent(Int.self, forKey: .sourcePage)
        section = try? c.decodeIfPresent(String.self, forKey: .section)
        sourceDocument = try? c.decodeIfPresent(String.self, forKey: .sourceDocument)
        starred = try? c.decodeIfPresent(Bool.self, forKey: .starred)
        poolTier = try? c.decodeIfPresent(String.self, forKey: .poolTier)
        insertBeforeCardID = try? c.decodeIfPresent(String.self, forKey: .insertBeforeCardID)
        targetCourseID = try? c.decodeIfPresent(String.self, forKey: .targetCourseID)
        targetCourseName = try? c.decodeIfPresent(String.self, forKey: .targetCourseName)
    }
}

/// v0.31/v0.34: one "move this card to slot N / before X / after Y" instruction.
struct VPSProposedCardMove: Codable, Hashable, Sendable {
    var cardID: String
    var courseOrder: Int
    var beforeCardID: String? = nil
    var afterCardID: String? = nil
    var reason: String

    enum CodingKeys: String, CodingKey {
        case reason
        case cardID = "card_id", courseOrder = "course_order"
        case beforeCardID = "before_card_id", afterCardID = "after_card_id"
    }

    init(cardID: String, courseOrder: Int = 0, beforeCardID: String? = nil, afterCardID: String? = nil, reason: String = "") {
        self.cardID = cardID
        self.courseOrder = courseOrder
        self.beforeCardID = beforeCardID
        self.afterCardID = afterCardID
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cardID = try c.decode(String.self, forKey: .cardID)
        courseOrder = (try? c.decodeIfPresent(Int.self, forKey: .courseOrder)) ?? 0
        beforeCardID = try? c.decodeIfPresent(String.self, forKey: .beforeCardID)
        afterCardID = try? c.decodeIfPresent(String.self, forKey: .afterCardID)
        reason = (try? c.decode(String.self, forKey: .reason)) ?? ""
    }
}

/// v0.31/v0.34: `proposed_reorder`. Only ever changes `courseOrder`; never card text or review history.
struct VPSProposedReorder: Codable, Hashable, Sendable {
    var summary: String
    var moves: [VPSProposedCardMove]

    enum CodingKeys: String, CodingKey { case summary, moves }

    init(summary: String = "", moves: [VPSProposedCardMove] = []) { self.summary = summary; self.moves = moves }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        // Tolerant: skip malformed moves without any valid slot or relative anchor.
        let raw = (try? c.decode([FailableMove].self, forKey: .moves)) ?? []
        moves = raw.compactMap(\.move).filter { $0.courseOrder >= 1 || $0.beforeCardID != nil || $0.afterCardID != nil }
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
    /// v0.34: Metadata, pool tier & cross-course transfer fields (allow metadata-only edits when newFront/newBack are empty).
    var kind: String? = nil
    var setTags: [String]? = nil
    var addTags: [String] = []
    var removeTags: [String] = []
    var lectureNumber: Int? = nil
    var clearLecture: Bool = false
    var sourcePage: Int? = nil
    var section: String? = nil
    var sourceDocument: String? = nil
    var clearSource: Bool = false
    var starred: Bool? = nil
    var flagged: Bool? = nil
    var poolTier: String? = nil
    var targetCourseID: String? = nil
    var targetCourseName: String? = nil

    enum CodingKeys: String, CodingKey {
        case reason, kind, section, starred, flagged
        case cardID = "card_id", oldFront = "old_front", newFront = "new_front", oldBack = "old_back", newBack = "new_back"
        case setTags = "set_tags", addTags = "add_tags", removeTags = "remove_tags"
        case lectureNumber = "lecture_number", clearLecture = "clear_lecture"
        case sourcePage = "source_page", sourceDocument = "source_document", clearSource = "clear_source"
        case poolTier = "pool_tier", targetCourseID = "target_course_id", targetCourseName = "target_course_name"
    }

    init(
        cardID: String,
        oldFront: String = "",
        newFront: String = "",
        oldBack: String = "",
        newBack: String = "",
        reason: String = "",
        kind: String? = nil,
        setTags: [String]? = nil,
        addTags: [String] = [],
        removeTags: [String] = [],
        lectureNumber: Int? = nil,
        clearLecture: Bool = false,
        sourcePage: Int? = nil,
        section: String? = nil,
        sourceDocument: String? = nil,
        clearSource: Bool = false,
        starred: Bool? = nil,
        flagged: Bool? = nil,
        poolTier: String? = nil,
        targetCourseID: String? = nil,
        targetCourseName: String? = nil
    ) {
        self.cardID = cardID
        self.oldFront = oldFront
        self.newFront = newFront
        self.oldBack = oldBack
        self.newBack = newBack
        self.reason = reason
        self.kind = kind
        self.setTags = setTags
        self.addTags = addTags
        self.removeTags = removeTags
        self.lectureNumber = lectureNumber
        self.clearLecture = clearLecture
        self.sourcePage = sourcePage
        self.section = section
        self.sourceDocument = sourceDocument
        self.clearSource = clearSource
        self.starred = starred
        self.flagged = flagged
        self.poolTier = poolTier
        self.targetCourseID = targetCourseID
        self.targetCourseName = targetCourseName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cardID = (try? c.decode(String.self, forKey: .cardID)) ?? ""
        oldFront = (try? c.decode(String.self, forKey: .oldFront)) ?? ""
        newFront = (try? c.decode(String.self, forKey: .newFront)) ?? ""
        oldBack = (try? c.decode(String.self, forKey: .oldBack)) ?? ""
        newBack = (try? c.decode(String.self, forKey: .newBack)) ?? ""
        reason = (try? c.decode(String.self, forKey: .reason)) ?? ""
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        setTags = try? c.decodeIfPresent([String].self, forKey: .setTags)
        addTags = (try? c.decodeIfPresent([String].self, forKey: .addTags)) ?? []
        removeTags = (try? c.decodeIfPresent([String].self, forKey: .removeTags)) ?? []
        lectureNumber = try? c.decodeIfPresent(Int.self, forKey: .lectureNumber)
        clearLecture = (try? c.decodeIfPresent(Bool.self, forKey: .clearLecture)) ?? false
        sourcePage = try? c.decodeIfPresent(Int.self, forKey: .sourcePage)
        section = try? c.decodeIfPresent(String.self, forKey: .section)
        sourceDocument = try? c.decodeIfPresent(String.self, forKey: .sourceDocument)
        clearSource = (try? c.decodeIfPresent(Bool.self, forKey: .clearSource)) ?? false
        starred = try? c.decodeIfPresent(Bool.self, forKey: .starred)
        flagged = try? c.decodeIfPresent(Bool.self, forKey: .flagged)
        poolTier = try? c.decodeIfPresent(String.self, forKey: .poolTier)
        targetCourseID = try? c.decodeIfPresent(String.self, forKey: .targetCourseID)
        targetCourseName = try? c.decodeIfPresent(String.self, forKey: .targetCourseName)
    }
}

enum VPSScheduleActionKind: String, Codable, Hashable, Sendable {
    case setDue = "set_due", repeatBefore = "repeat_before", pause, resume
    case fullCourseOnly = "full_course_only", mainPool = "main_pool", uninitialised
    case clearPass = "clear_pass", unclearPass = "unclear_pass", clearSpotRepeat = "clear_spot_repeat"
    case star, unstar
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

/// v0.34: Soft-delete proposal (`proposed_deletes`).
struct VPSProposedDelete: Codable, Hashable, Sendable {
    var cardID: String
    var reason: String

    enum CodingKeys: String, CodingKey {
        case cardID = "card_id", reason
    }

    init(cardID: String, reason: String = "") {
        self.cardID = cardID
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cardID = try c.decode(String.self, forKey: .cardID)
        reason = (try? c.decode(String.self, forKey: .reason)) ?? ""
    }
}

/// v0.34: Deck-level Two-Phase Exam Mastery lifecycle & goal proposal (`proposed_deck_settings`).
struct VPSProposedDeckSettings: Codable, Hashable, Sendable {
    var summary: String
    var courseID: String?
    var applyGlobally: Bool
    var markInitialised: Bool?
    var targetPasses: Int?
    var targetDate: String?
    var currentPass: Int?
    var resetCurrentPass: Bool
    var resetPasses: Bool

    enum CodingKeys: String, CodingKey {
        case summary
        case courseID = "course_id"
        case applyGlobally = "apply_globally"
        case markInitialised = "mark_initialised"
        case targetPasses = "target_passes"
        case targetDate = "target_date"
        case currentPass = "current_pass"
        case resetCurrentPass = "reset_current_pass"
        case resetPasses = "reset_passes"
    }

    init(
        summary: String = "",
        courseID: String? = nil,
        applyGlobally: Bool = false,
        markInitialised: Bool? = nil,
        targetPasses: Int? = nil,
        targetDate: String? = nil,
        currentPass: Int? = nil,
        resetCurrentPass: Bool = false,
        resetPasses: Bool = false
    ) {
        self.summary = summary
        self.courseID = courseID
        self.applyGlobally = applyGlobally
        self.markInitialised = markInitialised
        self.targetPasses = targetPasses
        self.targetDate = targetDate
        self.currentPass = currentPass
        self.resetCurrentPass = resetCurrentPass
        self.resetPasses = resetPasses
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        courseID = try? c.decodeIfPresent(String.self, forKey: .courseID)
        applyGlobally = (try? c.decodeIfPresent(Bool.self, forKey: .applyGlobally)) ?? false
        markInitialised = try? c.decodeIfPresent(Bool.self, forKey: .markInitialised)
        targetPasses = try? c.decodeIfPresent(Int.self, forKey: .targetPasses)
        targetDate = try? c.decodeIfPresent(String.self, forKey: .targetDate)
        currentPass = try? c.decodeIfPresent(Int.self, forKey: .currentPass)
        resetCurrentPass = (try? c.decodeIfPresent(Bool.self, forKey: .resetCurrentPass)) ?? false
        resetPasses = (try? c.decodeIfPresent(Bool.self, forKey: .resetPasses)) ?? false
    }

    var hasAnySetting: Bool {
        markInitialised != nil || targetPasses != nil || targetDate != nil || currentPass != nil || resetCurrentPass || resetPasses
    }
}

struct VPSDeckChatResponse: Codable, Hashable, Sendable {
    var reply: String
    var proposedNewCards: [VPSProposedNewCard]
    var proposedEdits: [VPSProposedEdit]
    var proposedSchedule: VPSProposedSchedule?
    var proposedReorder: VPSProposedReorder?
    var proposedDeletes: [VPSProposedDelete]
    var proposedDeckSettings: VPSProposedDeckSettings?
    var provider: String?
    var model: String?

    enum CodingKeys: String, CodingKey {
        case reply, provider, model
        case proposedNewCards = "proposed_new_cards", proposedEdits = "proposed_edits", proposedSchedule = "proposed_schedule"
        case proposedReorder = "proposed_reorder"
        case proposedDeletes = "proposed_deletes", proposedDeckSettings = "proposed_deck_settings"
    }

    init(reply: String = "", proposedNewCards: [VPSProposedNewCard] = [], proposedEdits: [VPSProposedEdit] = [],
         proposedSchedule: VPSProposedSchedule? = nil, proposedReorder: VPSProposedReorder? = nil,
         proposedDeletes: [VPSProposedDelete] = [], proposedDeckSettings: VPSProposedDeckSettings? = nil,
         provider: String? = nil, model: String? = nil) {
        self.reply = reply; self.proposedNewCards = proposedNewCards; self.proposedEdits = proposedEdits
        self.proposedSchedule = proposedSchedule; self.proposedReorder = proposedReorder
        self.proposedDeletes = proposedDeletes; self.proposedDeckSettings = proposedDeckSettings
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
        proposedDeletes = (try? c.decode([VPSProposedDelete].self, forKey: .proposedDeletes)) ?? []
        let deckSettings = try? c.decodeIfPresent(VPSProposedDeckSettings.self, forKey: .proposedDeckSettings)
        proposedDeckSettings = (deckSettings?.hasAnySetting ?? false) ? deckSettings : nil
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
