import Foundation

/// A suggested change to a card, a new card to add, a soft-delete, or a deck-level mastery/goal change,
/// from a thread reply (`proposals[]` in server/API.md).
/// Supports `"action": "edit" | "create" | "delete" | "deck"` as well as the legacy `cardId == nil` form.
/// The server's `checks` and `additionsOnly` are ignored on purpose:
/// the app recomputes the diff against the card as it is now (see `ProposalPolicy` & `AIMutationEngine`).
struct CardProposal: Codable, Hashable, Identifiable, Sendable {
    enum Action: String, Codable, Hashable, Sendable {
        case edit
        case create
        case delete
        case deck
    }

    struct Original: Codable, Hashable, Sendable {
        var front: String?
        var back: String?
    }

    var id: String
    var action: Action?
    var cardId: String?
    var front: String?
    var back: String?
    /// Legacy label field (or alias of `kind`).
    var label: String?
    /// Card kind (`Definition`, `Theorem`, `Practice`, `Synthesis`, `Other`, `Bookwork`, `Rider`).
    var kind: String?
    /// Tags for `create` (or legacy `edit`) proposals.
    var tags: [String] = []
    /// Legacy summary field (or alias of `reason`).
    var summary: String?
    /// Short explanation of why this edit or new card helps.
    var reason: String?
    var original: Original?
    /// What the server claimed (shown nowhere; kept for the log).
    var serverAdditionsOnly: Bool?
    var lint: [String] = []

    // v0.34: Unified card/deck mutation fields (all optional for full backward compatibility).
    var setTags: [String]? = nil
    var addTags: [String] = []
    var removeTags: [String] = []
    var lecture: Int? = nil
    var clearLecture: Bool = false
    var sourcePage: Int? = nil
    var section: String? = nil
    var sourceDocument: String? = nil
    var clearSource: Bool = false
    var starred: Bool? = nil
    var flagged: Bool? = nil
    var poolTier: String? = nil
    var courseOrder: Int? = nil
    var insertAfterCardId: String? = nil
    var insertBeforeCardId: String? = nil
    var moveBeforeCardId: String? = nil
    var moveAfterCardId: String? = nil
    var targetCourseId: String? = nil
    var targetCourseName: String? = nil
    var spotRepeatDays: Int? = nil
    var spotRepeatDate: String? = nil
    var clearSpotRepeat: Bool = false
    var passClearance: String? = nil
    var courseId: String? = nil
    var applyGlobally: Bool = false
    var markInitialised: Bool? = nil
    var targetPasses: Int? = nil
    var targetDate: String? = nil
    var currentPass: Int? = nil
    var resetCurrentPass: Bool = false
    var resetPasses: Bool = false

    init(
        id: String,
        action: Action? = nil,
        cardId: String? = nil,
        front: String? = nil,
        back: String? = nil,
        label: String? = nil,
        kind: String? = nil,
        tags: [String] = [],
        summary: String? = nil,
        reason: String? = nil,
        original: Original? = nil,
        serverAdditionsOnly: Bool? = nil,
        lint: [String] = [],
        setTags: [String]? = nil,
        addTags: [String] = [],
        removeTags: [String] = [],
        lecture: Int? = nil,
        clearLecture: Bool = false,
        sourcePage: Int? = nil,
        section: String? = nil,
        sourceDocument: String? = nil,
        clearSource: Bool = false,
        starred: Bool? = nil,
        flagged: Bool? = nil,
        poolTier: String? = nil,
        courseOrder: Int? = nil,
        insertAfterCardId: String? = nil,
        insertBeforeCardId: String? = nil,
        moveBeforeCardId: String? = nil,
        moveAfterCardId: String? = nil,
        targetCourseId: String? = nil,
        targetCourseName: String? = nil,
        spotRepeatDays: Int? = nil,
        spotRepeatDate: String? = nil,
        clearSpotRepeat: Bool = false,
        passClearance: String? = nil,
        courseId: String? = nil,
        applyGlobally: Bool = false,
        markInitialised: Bool? = nil,
        targetPasses: Int? = nil,
        targetDate: String? = nil,
        currentPass: Int? = nil,
        resetCurrentPass: Bool = false,
        resetPasses: Bool = false
    ) {
        self.id = id
        self.action = action
        self.cardId = (action == .create || action == .deck) ? nil : cardId
        self.front = front
        self.back = back
        self.label = label
        self.kind = kind
        self.tags = tags
        self.summary = summary
        self.reason = reason
        self.original = original
        self.serverAdditionsOnly = serverAdditionsOnly
        self.lint = lint
        self.setTags = setTags
        self.addTags = addTags
        self.removeTags = removeTags
        self.lecture = lecture
        self.clearLecture = clearLecture
        self.sourcePage = sourcePage
        self.section = section
        self.sourceDocument = sourceDocument
        self.clearSource = clearSource
        self.starred = starred
        self.flagged = flagged
        self.poolTier = poolTier
        self.courseOrder = courseOrder
        self.insertAfterCardId = insertAfterCardId
        self.insertBeforeCardId = insertBeforeCardId
        self.moveBeforeCardId = moveBeforeCardId
        self.moveAfterCardId = moveAfterCardId
        self.targetCourseId = targetCourseId
        self.targetCourseName = targetCourseName
        self.spotRepeatDays = spotRepeatDays
        self.spotRepeatDate = spotRepeatDate
        self.clearSpotRepeat = clearSpotRepeat
        self.passClearance = passClearance
        self.courseId = courseId
        self.applyGlobally = applyGlobally
        self.markInitialised = markInitialised
        self.targetPasses = targetPasses
        self.targetDate = targetDate
        self.currentPass = currentPass
        self.resetCurrentPass = resetCurrentPass
        self.resetPasses = resetPasses
    }

    enum CodingKeys: String, CodingKey {
        case id, action, cardId, front, back, label, kind, tags, summary, reason, original, serverAdditionsOnly, lint
        case setTags, addTags, removeTags, lecture, clearLecture, sourcePage, section, sourceDocument, clearSource
        case starred, flagged, poolTier, courseOrder, insertAfterCardId, insertBeforeCardId, moveBeforeCardId, moveAfterCardId
        case targetCourseId, targetCourseName, spotRepeatDays, spotRepeatDate, clearSpotRepeat, passClearance
        case courseId, applyGlobally, markInitialised, targetPasses, targetDate, currentPass, resetCurrentPass, resetPasses
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        if let rawAction = try? c.decodeIfPresent(String.self, forKey: .action)?.lowercased() {
            action = Action(rawValue: rawAction)
        } else {
            action = nil
        }
        let decodedCardId = try? c.decodeIfPresent(String.self, forKey: .cardId)
        cardId = (action == .create || action == .deck) ? nil : decodedCardId
        front = try? c.decodeIfPresent(String.self, forKey: .front)
        back = try? c.decodeIfPresent(String.self, forKey: .back)
        label = try? c.decodeIfPresent(String.self, forKey: .label)
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        tags = (try? c.decodeIfPresent([String].self, forKey: .tags)) ?? []
        summary = try? c.decodeIfPresent(String.self, forKey: .summary)
        reason = try? c.decodeIfPresent(String.self, forKey: .reason)
        original = try? c.decodeIfPresent(Original.self, forKey: .original)
        serverAdditionsOnly = try? c.decodeIfPresent(Bool.self, forKey: .serverAdditionsOnly)
        lint = (try? c.decodeIfPresent([String].self, forKey: .lint)) ?? []
        setTags = try? c.decodeIfPresent([String].self, forKey: .setTags)
        addTags = (try? c.decodeIfPresent([String].self, forKey: .addTags)) ?? []
        removeTags = (try? c.decodeIfPresent([String].self, forKey: .removeTags)) ?? []
        lecture = try? c.decodeIfPresent(Int.self, forKey: .lecture)
        clearLecture = (try? c.decodeIfPresent(Bool.self, forKey: .clearLecture)) ?? false
        sourcePage = try? c.decodeIfPresent(Int.self, forKey: .sourcePage)
        section = try? c.decodeIfPresent(String.self, forKey: .section)
        sourceDocument = try? c.decodeIfPresent(String.self, forKey: .sourceDocument)
        clearSource = (try? c.decodeIfPresent(Bool.self, forKey: .clearSource)) ?? false
        starred = try? c.decodeIfPresent(Bool.self, forKey: .starred)
        flagged = try? c.decodeIfPresent(Bool.self, forKey: .flagged)
        poolTier = try? c.decodeIfPresent(String.self, forKey: .poolTier)
        courseOrder = try? c.decodeIfPresent(Int.self, forKey: .courseOrder)
        insertAfterCardId = try? c.decodeIfPresent(String.self, forKey: .insertAfterCardId)
        insertBeforeCardId = try? c.decodeIfPresent(String.self, forKey: .insertBeforeCardId)
        moveBeforeCardId = try? c.decodeIfPresent(String.self, forKey: .moveBeforeCardId)
        moveAfterCardId = try? c.decodeIfPresent(String.self, forKey: .moveAfterCardId)
        targetCourseId = try? c.decodeIfPresent(String.self, forKey: .targetCourseId)
        targetCourseName = try? c.decodeIfPresent(String.self, forKey: .targetCourseName)
        spotRepeatDays = try? c.decodeIfPresent(Int.self, forKey: .spotRepeatDays)
        spotRepeatDate = try? c.decodeIfPresent(String.self, forKey: .spotRepeatDate)
        clearSpotRepeat = (try? c.decodeIfPresent(Bool.self, forKey: .clearSpotRepeat)) ?? false
        passClearance = try? c.decodeIfPresent(String.self, forKey: .passClearance)
        courseId = try? c.decodeIfPresent(String.self, forKey: .courseId)
        applyGlobally = (try? c.decodeIfPresent(Bool.self, forKey: .applyGlobally)) ?? false
        markInitialised = try? c.decodeIfPresent(Bool.self, forKey: .markInitialised)
        targetPasses = try? c.decodeIfPresent(Int.self, forKey: .targetPasses)
        targetDate = try? c.decodeIfPresent(String.self, forKey: .targetDate)
        currentPass = try? c.decodeIfPresent(Int.self, forKey: .currentPass)
        resetCurrentPass = (try? c.decodeIfPresent(Bool.self, forKey: .resetCurrentPass)) ?? false
        resetPasses = (try? c.decodeIfPresent(Bool.self, forKey: .resetPasses)) ?? false
    }

    var isNewCard: Bool { action == .create || (action == nil && cardId == nil) }
    var effectiveAction: Action {
        if let action { return action }
        return cardId == nil ? .create : .edit
    }

    /// Preferred card label/kind string (`kind` if present, otherwise `label`).
    var effectiveLabel: String? {
        for candidate in [kind, label] {
            if let s = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return nil
    }

    /// Preferred explanation text (`reason` if present, otherwise `summary`).
    var effectiveReason: String? {
        for candidate in [reason, summary] {
            if let s = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return nil
    }

    /// Decodes the server's proposal object. Tolerant: anything missing is nil.
    static func from(json: JSONValue) -> CardProposal? {
        guard let id = json["id"]?.stringValue else { return nil }
        func text(_ keys: String...) -> String? {
            for k in keys {
                if let s = json[k]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
            }
            return nil
        }
        func rawText(_ keys: String...) -> String? {
            for k in keys {
                if let s = json[k]?.stringValue { return s }
            }
            return nil
        }
        func intVal(_ keys: String...) -> Int? {
            for k in keys {
                if case .number(let n)? = json[k] { return Int(n) }
            }
            return nil
        }
        func boolVal(_ keys: String...) -> Bool? {
            for k in keys {
                if case .bool(let b)? = json[k] { return b }
            }
            return nil
        }
        func stringArray(_ keys: String...) -> [String]? {
            for k in keys {
                if case .array(let items)? = json[k] {
                    return items.compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                }
            }
            return nil
        }

        let action: Action? = text("action").flatMap { Action(rawValue: $0.lowercased()) }
        var original: Original?
        if let o = json["original"], case .object = o { original = Original(front: o["front"]?.stringValue, back: o["back"]?.stringValue) }
        let serverFlag = boolVal("additionsOnly")
        var lint: [String] = []
        if case .array(let items)? = json["lint"] {
            lint = items.compactMap { $0.stringValue ?? $0["message"]?.stringValue ?? $0["text"]?.stringValue }
        }
        let tags = stringArray("tags") ?? []
        let kind = text("kind")
        let label = text("label")
        let reason = text("reason")
        let summary = text("summary")
        let rawCardId = text("cardId", "card_id")
        return CardProposal(
            id: id,
            action: action,
            cardId: (action == .create || action == .deck) ? nil : rawCardId,
            front: rawText("front"),
            back: rawText("back"),
            label: label ?? kind,
            kind: kind ?? label,
            tags: tags,
            summary: summary ?? reason,
            reason: reason ?? summary,
            original: original,
            serverAdditionsOnly: serverFlag,
            lint: lint,
            setTags: stringArray("setTags", "set_tags"),
            addTags: stringArray("addTags", "add_tags") ?? [],
            removeTags: stringArray("removeTags", "remove_tags") ?? [],
            lecture: intVal("lecture", "lecture_number"),
            clearLecture: boolVal("clearLecture", "clear_lecture") ?? false,
            sourcePage: intVal("sourcePage", "source_page"),
            section: text("section"),
            sourceDocument: text("sourceDocument", "source_document"),
            clearSource: boolVal("clearSource", "clear_source") ?? false,
            starred: boolVal("starred"),
            flagged: boolVal("flagged"),
            poolTier: text("poolTier", "pool_tier"),
            courseOrder: intVal("courseOrder", "course_order"),
            insertAfterCardId: text("insertAfterCardId", "insert_after_card_id"),
            insertBeforeCardId: text("insertBeforeCardId", "insert_before_card_id"),
            moveBeforeCardId: text("moveBeforeCardId", "move_before_card_id"),
            moveAfterCardId: text("moveAfterCardId", "move_after_card_id"),
            targetCourseId: text("targetCourseId", "target_course_id"),
            targetCourseName: text("targetCourseName", "target_course_name"),
            spotRepeatDays: intVal("spotRepeatDays", "spot_repeat_days"),
            spotRepeatDate: text("spotRepeatDate", "spot_repeat_date"),
            clearSpotRepeat: boolVal("clearSpotRepeat", "clear_spot_repeat") ?? false,
            passClearance: text("passClearance", "pass_clearance"),
            courseId: text("courseId", "course_id"),
            applyGlobally: boolVal("applyGlobally", "apply_globally") ?? false,
            markInitialised: boolVal("markInitialised", "mark_initialised"),
            targetPasses: intVal("targetPasses", "target_passes"),
            targetDate: text("targetDate", "target_date"),
            currentPass: intVal("currentPass", "current_pass"),
            resetCurrentPass: boolVal("resetCurrentPass", "reset_current_pass") ?? false,
            resetPasses: boolVal("resetPasses", "reset_passes") ?? false
        )
    }
}

/// One message in a card's thread, as kept in the library.
struct ThreadMessage: Codable, Hashable, Identifiable, Sendable {
    enum Role: String, Codable, Hashable, Sendable { case user, assistant }
    var id: String
    var role: Role
    var text: String
    var at: Date
    /// `chat`, `explain` or `check_attempt`.
    var intent: String?
    var runId: String?
    /// The line of the card the user pointed at.
    var quote: String?
    /// File names inside `attempts/<cardID>/` (Pencil questions and attempts).
    var attachments: [String] = []
    var proposals: [CardProposal] = []
    var lint: [String] = []

    init(id: String, role: Role, text: String, at: Date, intent: String? = nil, runId: String? = nil, quote: String? = nil,
         attachments: [String] = [], proposals: [CardProposal] = [], lint: [String] = []) {
        self.id = id; self.role = role; self.text = text; self.at = at; self.intent = intent; self.runId = runId
        self.quote = quote; self.attachments = attachments; self.proposals = proposals; self.lint = lint
    }

    enum CodingKeys: String, CodingKey { case id, role, text, at, intent, runId, quote, attachments, proposals, lint }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        role = try c.decode(Role.self, forKey: .role)
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        at = (try? c.decodeIfPresent(Date.self, forKey: .at)) ?? Date(timeIntervalSince1970: 0)
        intent = try? c.decodeIfPresent(String.self, forKey: .intent)
        runId = try? c.decodeIfPresent(String.self, forKey: .runId)
        quote = try? c.decodeIfPresent(String.self, forKey: .quote)
        attachments = (try? c.decodeIfPresent([String].self, forKey: .attachments)) ?? []
        proposals = (try? c.decodeIfPresent([CardProposal].self, forKey: .proposals)) ?? []
        lint = (try? c.decodeIfPresent([String].self, forKey: .lint)) ?? []
    }

    /// Builds the stored assistant message from the server's reply. It is stamped with the time it arrived here, so it always sorts after the question (device and server clocks may differ).
    init(reply: VPSThreadEntry, fallbackDate: Date = Date()) {
        self.init(id: reply.id, role: .assistant, text: reply.text, at: fallbackDate, intent: reply.intent, runId: reply.runId,
                  proposals: (reply.proposals ?? []).compactMap(CardProposal.from(json:)),
                  lint: (reply.lint ?? []).compactMap { $0.stringValue ?? $0["message"]?.stringValue })
    }
}

/// What the owner did with a proposal. Kept as its own log line so the message lines never change.
struct ProposalDecision: Codable, Hashable, Sendable {
    enum Outcome: String, Codable, Hashable, Sendable { case applied, addedAsNew, dismissed }
    var proposalId: String
    var outcome: Outcome
    var at: Date
    /// When `outcome == .addedAsNew`, the UUID of the newly created card so it can be undone cleanly.
    var createdCardID: UUID?
    /// v0.34: Complete atomic undo snapshot for 1-tap `undoAIMutations`.
    var undoSnapshot: AIMutationUndoSnapshot? = nil

    init(
        proposalId: String,
        outcome: Outcome,
        at: Date,
        createdCardID: UUID? = nil,
        undoSnapshot: AIMutationUndoSnapshot? = nil
    ) {
        self.proposalId = proposalId
        self.outcome = outcome
        self.at = at
        self.createdCardID = createdCardID
        self.undoSnapshot = undoSnapshot
    }

    enum CodingKeys: String, CodingKey { case proposalId, outcome, at, createdCardID, undoSnapshot }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        proposalId = try c.decode(String.self, forKey: .proposalId)
        outcome = try c.decode(Outcome.self, forKey: .outcome)
        at = try c.decode(Date.self, forKey: .at)
        createdCardID = try? c.decodeIfPresent(UUID.self, forKey: .createdCardID)
        undoSnapshot = try? c.decodeIfPresent(AIMutationUndoSnapshot.self, forKey: .undoSnapshot)
    }
}

/// One line of `threads/<cardID>….jsonl`.
struct ThreadRecord: Codable, Hashable, Sendable {
    /// `message`, `decision` or `run` (anything else is ignored, so newer files never break an older app).
    var kind: String
    var message: ThreadMessage?
    var decision: ProposalDecision?
    var messageId: String?
    var runId: String?

    static func message(_ m: ThreadMessage) -> ThreadRecord { ThreadRecord(kind: "message", message: m) }
    static func decision(_ d: ProposalDecision) -> ThreadRecord { ThreadRecord(kind: "decision", decision: d) }
    static func run(messageId: String, runId: String) -> ThreadRecord { ThreadRecord(kind: "run", messageId: messageId, runId: runId) }
}

/// A card's thread, rebuilt from every file for the card (this install's, the other install's, iCloud conflict copies).
struct ThreadState: Hashable, Sendable {
    var messages: [ThreadMessage] = []
    var decisions: [String: ProposalDecision] = [:]

    /// The last message when it's the owner's and Claude hasn't answered it (a failed or interrupted send).
    var unanswered: ThreadMessage? {
        guard let last = messages.last, last.role == .user else { return nil }
        return last
    }
}

enum ThreadLog {
    /// `<cardID>.<install>.jsonl`: each install appends only to its own file, so two app copies never write the same file.
    static func fileName(cardID: String, installID: String) -> String {
        "\(cardID).\(String(installID.prefix(8))).jsonl"
    }

    /// This install's file, the plain `<cardID>.jsonl` written by other tools, and iCloud conflict copies of either.
    static func isThreadFile(_ fileName: String, cardID: String) -> Bool {
        fileName.hasPrefix(cardID) && fileName.hasSuffix(".jsonl")
    }

    /// Where Pencil images for a card live: `attempts/<cardID>/`.
    static func attachmentFolder(cardID: String) -> String { "\(LibraryLayout.attemptsDir)/\(cardID)" }

    /// Merges the files' lines: messages de-duplicated by id and ordered by time, runs attached, latest decision wins.
    static func merge(_ files: [Data]) -> ThreadState {
        var byID: [String: ThreadMessage] = [:]
        var runs: [String: String] = [:]
        var decisions: [String: ProposalDecision] = [:]
        for data in files {
            for record in JSONCoding.decodeLines(ThreadRecord.self, from: data) {
                switch record.kind {
                case "message":
                    if let m = record.message, byID[m.id] == nil { byID[m.id] = m }
                case "decision":
                    if let d = record.decision, d.at >= (decisions[d.proposalId]?.at ?? .distantPast) { decisions[d.proposalId] = d }
                case "run":
                    if let id = record.messageId, let run = record.runId { runs[id] = run }
                default: break
                }
            }
        }
        for (id, run) in runs where byID[id] != nil && byID[id]?.runId == nil { byID[id]?.runId = run }
        let ordered = byID.values.sorted { ($0.at, $0.id) < ($1.at, $1.id) }
        return ThreadState(messages: ordered, decisions: decisions)
    }
}
