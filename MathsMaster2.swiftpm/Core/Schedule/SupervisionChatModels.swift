import Foundation

/// One persisted turn in the Antigravity Supervision Assistant (`AI/supervision-chat.json`).
struct SupervisionChatTurn: Codable, Hashable, Identifiable, Sendable {
    enum Status: String, Codable, Hashable, Sendable {
        case pending
        case applied
        case dismissed
    }

    var id: UUID
    var instruction: String
    var at: Date
    var response: VPSScheduleApplyNaturalResponse
    var status: Status
    var appliedSummary: String?

    init(
        id: UUID = UUID(),
        instruction: String,
        at: Date = Date(),
        response: VPSScheduleApplyNaturalResponse,
        status: Status = .pending,
        appliedSummary: String? = nil
    ) {
        self.id = id
        self.instruction = instruction
        self.at = at
        self.response = response
        self.status = status
        self.appliedSummary = appliedSummary
    }
}

/// Persisted Supervision AI chat log with zombie-proof `clearedAt` watermark.
struct SupervisionChatHistory: Codable, Hashable, Sendable {
    var schemaVersion: Int = 1
    var updatedAt: Date = Date()
    var clearedAt: Date? = nil
    var turns: [SupervisionChatTurn] = []

    static func merge(_ a: SupervisionChatHistory, _ b: SupervisionChatHistory) -> SupervisionChatHistory {
        let clearDate: Date? = {
            switch (a.clearedAt, b.clearedAt) {
            case (nil, nil): return nil
            case let (x?, nil): return x
            case let (nil, y?): return y
            case let (x?, y?): return max(x, y)
            }
        }()

        var byID: [UUID: SupervisionChatTurn] = [:]
        for turn in a.turns + b.turns {
            if let clearDate, turn.at <= clearDate { continue }
            if let existing = byID[turn.id] {
                if existing.status == .pending && turn.status != .pending {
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

        return SupervisionChatHistory(
            schemaVersion: max(a.schemaVersion, b.schemaVersion),
            updatedAt: max(a.updatedAt, b.updatedAt),
            clearedAt: clearDate,
            turns: sorted
        )
    }

    func cleared(at now: Date = Date()) -> SupervisionChatHistory {
        SupervisionChatHistory(
            schemaVersion: schemaVersion,
            updatedAt: now,
            clearedAt: now,
            turns: []
        )
    }
}
