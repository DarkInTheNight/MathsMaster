import Foundation

/// A suggested change to a card, from a thread reply (`proposals[]` in server/API.md).
/// `cardId == nil` means a new card. The server's `checks` and `additionsOnly` are ignored on purpose:
/// the app recomputes the diff against the card as it is now (see `ProposalPolicy`).
struct CardProposal: Codable, Hashable, Identifiable, Sendable {
    struct Original: Codable, Hashable, Sendable {
        var front: String?
        var back: String?
    }
    var id: String
    var cardId: String?
    var front: String?
    var back: String?
    var label: String?
    var summary: String?
    var original: Original?
    /// What the server claimed (shown nowhere; kept for the log).
    var serverAdditionsOnly: Bool?
    var lint: [String] = []

    var isNewCard: Bool { cardId == nil }

    /// Decodes the server's proposal object. Tolerant: anything missing is nil.
    static func from(json: JSONValue) -> CardProposal? {
        guard let id = json["id"]?.stringValue else { return nil }
        func text(_ key: String) -> String? { json[key]?.stringValue }
        var original: Original?
        if let o = json["original"], case .object = o { original = Original(front: o["front"]?.stringValue, back: o["back"]?.stringValue) }
        var serverFlag: Bool?
        if case .bool(let b)? = json["additionsOnly"] { serverFlag = b }
        var lint: [String] = []
        if case .array(let items)? = json["lint"] {
            lint = items.compactMap { $0.stringValue ?? $0["message"]?.stringValue ?? $0["text"]?.stringValue }
        }
        return CardProposal(id: id, cardId: text("cardId"), front: text("front"), back: text("back"), label: text("label"),
                            summary: text("summary"), original: original, serverAdditionsOnly: serverFlag, lint: lint)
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
