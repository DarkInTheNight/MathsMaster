import Foundation

/// Persisted UI state for a single `DeckChatSheet` assistant proposal batch so applied/undone status
/// and 1-tap Undo survive closing and reopening Deck Chat.
struct DeckChatProposalState: Codable, Hashable, Sendable {
    var skippedIDs: [String] = []
    var appliedCount: Int? = nil
    var undone: Bool = false
    var undoSnapshot: AIMutationUndoSnapshot? = nil
}

/// One persisted turn in Course Deck Chat (`Courses/<Course>/deck-chat.json`) or Global Deck Chat (`AI/deck-chat.json`).
struct DeckChatTurn: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var role: String
    var content: String
    var at: Date
    var response: VPSDeckChatResponse?
    var proposalState: DeckChatProposalState?

    init(
        id: UUID = UUID(),
        role: String,
        content: String,
        at: Date = Date(),
        response: VPSDeckChatResponse? = nil,
        proposalState: DeckChatProposalState? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.at = at
        self.response = response
        self.proposalState = proposalState
    }
}

/// Persisted Deck Chat conversation history with zombie-proof `clearedAt` tombstone for iCloud conflict merges.
struct DeckChatHistory: Codable, Hashable, Sendable {
    var schemaVersion: Int = 1
    var updatedAt: Date = Date()
    var clearedAt: Date? = nil
    var turns: [DeckChatTurn] = []

    /// Deterministic merge across iCloud conflict copies: preserves the latest `clearedAt` watermark,
    /// unions turns newer than `clearedAt`, prefers turns with applied/undone proposal state on ID collision,
    /// and orders chronologically.
    static func merge(_ a: DeckChatHistory, _ b: DeckChatHistory) -> DeckChatHistory {
        let clearDate: Date? = {
            switch (a.clearedAt, b.clearedAt) {
            case (nil, nil): return nil
            case let (x?, nil): return x
            case let (nil, y?): return y
            case let (x?, y?): return max(x, y)
            }
        }()

        var byID: [UUID: DeckChatTurn] = [:]
        for turn in a.turns + b.turns {
            if let clearDate, turn.at <= clearDate { continue }
            if let existing = byID[turn.id] {
                if existing.proposalState?.appliedCount == nil && turn.proposalState?.appliedCount != nil {
                    byID[turn.id] = turn
                } else if existing.proposalState?.undone == false && turn.proposalState?.undone == true {
                    byID[turn.id] = turn
                }
            } else {
                byID[turn.id] = turn
            }
        }

        let sorted = byID.values.sorted {
            if $0.at != $1.at { return $0.at < $1.at }
            return $0.id.uuidString < $1.id.uuidString
        }

        return DeckChatHistory(
            schemaVersion: max(a.schemaVersion, b.schemaVersion),
            updatedAt: max(a.updatedAt, b.updatedAt),
            clearedAt: clearDate,
            turns: sorted
        )
    }

    /// Returns a cleared history with a zombie-proof `clearedAt` marker.
    func cleared(at now: Date = Date()) -> DeckChatHistory {
        DeckChatHistory(
            schemaVersion: schemaVersion,
            updatedAt: now,
            clearedAt: now,
            turns: []
        )
    }
}
