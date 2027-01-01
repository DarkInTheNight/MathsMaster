import Foundation

/// Which deck(s) a review session draws from.
enum ReviewScope: Hashable, Sendable {
    case all
    case course(UUID)
}

/// Scheduled FSRS-6 review vs Quizlet-style Free Study (which never modifies FSRS state).
enum ReviewMode: String, Hashable, Codable, Sendable {
    case scheduled
    case freeStudy
}

/// Subset selection for Free Study mode.
enum FreeStudyFilter: Hashable, Sendable {
    case all
    case starred
    case struggling
    /// Cambridge Tripos bookwork (`Definition` + `Theorem`).
    case bookwork
    /// Riders / Practice (`Practice` + `Synthesis` or rider-tagged cards).
    case riders
    case tag(String)
    case custom([UUID])

    var shortTitle: String {
        switch self {
        case .all: return "All cards"
        case .starred: return "Starred"
        case .struggling: return "Struggling"
        case .bookwork: return "Bookwork"
        case .riders: return "Riders / Practice"
        case .tag(let tag): return "#\(tag)"
        case .custom: return "Custom set"
        }
    }
}

/// Everything `ReviewSessionView` needs to launch a scheduled or Free Study session.
struct ReviewSessionRequest: Hashable, Sendable {
    var scope: ReviewScope
    var mode: ReviewMode = .scheduled
    var filter: FreeStudyFilter = .all
    var shuffled: Bool = false
    /// "In Course Order": sort by `Card.courseOrder` (#1 onwards) instead of FSRS/shuffle/relevance order.
    /// Defaults to `true` across all single-course and subset practice (v0.34 §5.1).
    var inOrder: Bool = true
    var title: String? = nil

    static func scheduled(_ scope: ReviewScope) -> ReviewSessionRequest {
        ReviewSessionRequest(scope: scope, mode: .scheduled)
    }

    static func freeStudy(_ scope: ReviewScope, filter: FreeStudyFilter = .all,
                          shuffled: Bool = false, inOrder: Bool? = nil, title: String? = nil) -> ReviewSessionRequest {
        let resolvedInOrder = inOrder ?? !shuffled
        return ReviewSessionRequest(scope: scope, mode: .freeStudy, filter: filter, shuffled: shuffled, inOrder: resolvedInOrder, title: title)
    }

    static func customCards(_ cardIDs: [UUID], scope: ReviewScope = .all,
                            title: String, shuffled: Bool = false, inOrder: Bool? = nil) -> ReviewSessionRequest {
        let resolvedInOrder = inOrder ?? !shuffled
        return ReviewSessionRequest(scope: scope, mode: .freeStudy, filter: .custom(cardIDs), shuffled: shuffled, inOrder: resolvedInOrder, title: title)
    }

    /// Opens a single card in non-destructive Free Study / practice view (used when tapping a card in Browse Cards).
    static func singleCard(_ card: Card, courseName: String? = nil) -> ReviewSessionRequest {
        let base = courseName.flatMap { $0.isEmpty ? nil : $0 } ?? "Card"
        let title = card.courseOrder.map { "\(base) · #\($0)" } ?? base
        return ReviewSessionRequest(
            scope: .course(card.courseID),
            mode: .freeStudy,
            filter: .custom([card.id]),
            shuffled: false,
            inOrder: true,
            title: title
        )
    }
}

/// Cards skipped ("buried") for the current study day (auto-resets at 4 AM rollover).
struct BuriedCards: Codable, Hashable, Sendable {
    var studyDay: CalendarDate?
    var cardIDs: Set<UUID> = []

    mutating func prune(at now: Date = Date(), calendar: Calendar = .current) {
        let today = StudyDay.day(of: now, calendar: calendar)
        if studyDay != today {
            studyDay = today
            cardIDs = []
        }
    }

    mutating func bury(_ id: UUID, at now: Date = Date(), calendar: Calendar = .current) {
        prune(at: now, calendar: calendar)
        cardIDs.insert(id)
    }

    mutating func unbury(_ id: UUID) {
        cardIDs.remove(id)
    }

    func activeIDs(at now: Date = Date(), calendar: Calendar = .current) -> Set<UUID> {
        let today = StudyDay.day(of: now, calendar: calendar)
        return studyDay == today ? cardIDs : []
    }

    func isBuried(_ id: UUID, at now: Date = Date(), calendar: Calendar = .current) -> Bool {
        activeIDs(at: now, calendar: calendar).contains(id)
    }
}

/// Local Quizlet-style progress for a single Free Study session (never persisted to FSRS logs).
struct FreeStudyProgress: Hashable, Sendable {
    enum Mark: String, Hashable, Sendable {
        case gotIt
        case stillLearning
        case skipped
    }

    private(set) var marks: [UUID: Mark] = [:]

    mutating func set(_ mark: Mark?, for cardID: UUID) {
        if let mark {
            marks[cardID] = mark
        } else {
            marks.removeValue(forKey: cardID)
        }
    }

    func mark(for cardID: UUID) -> Mark? { marks[cardID] }

    var gotItCount: Int { marks.values.filter { $0 == .gotIt }.count }
    var stillLearningCount: Int { marks.values.filter { $0 == .stillLearning }.count }
    var skippedCount: Int { marks.values.filter { $0 == .skipped }.count }
    var answeredCount: Int { gotItCount + stillLearningCount }

    func stillLearningIDs(from queue: [Card]) -> [UUID] {
        var seen = Set<UUID>()
        return queue.compactMap { card in
            guard marks[card.id] == .stillLearning, seen.insert(card.id).inserted else { return nil }
            return card.id
        }
    }
}

/// Deterministic splitmix64 PRNG for unit-testable shuffling.
struct SeededGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Pure queue builder for Free Study mode (all, starred, struggling, tag-filtered, or custom AI list).
enum FreeStudyBuilder {
    static func isStruggling(_ state: CardSchedule) -> Bool {
        state.lapses > 0 || (state.difficulty ?? 0) >= 7.0
    }

    static func build(
        cards: [Card],
        states: [UUID: CardSchedule],
        scope: ReviewScope,
        filter: FreeStudyFilter,
        shuffled: Bool = false,
        inOrder: Bool? = nil,
        seed: UInt64? = nil
    ) -> [Card] {
        var result: [Card]
        let effectiveInOrder = inOrder ?? !shuffled

        switch filter {
        case .custom(let ids):
            let byID = Dictionary(cards.filter { !$0.isDeleted }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var seen = Set<UUID>()
            result = ids.compactMap { id in
                guard seen.insert(id).inserted else { return nil }
                return byID[id]
            }

        case .all, .starred:
            // Full Course (All) and Starred (★) include 100% of live cards across all pool tiers (v0.34 §5.1).
            let liveScoped = cards.filter { card in
                guard !card.isDeleted else { return false }
                if case .course(let id) = scope { return card.courseID == id }
                return true
            }
            switch filter {
            case .all:
                result = liveScoped.sorted { ($0.lecture ?? Int.max, $0.createdAt) < ($1.lecture ?? Int.max, $1.createdAt) }
            case .starred:
                result = liveScoped
                    .filter(\.starred)
                    .sorted { ($0.lecture ?? Int.max, $0.updatedAt) < ($1.lecture ?? Int.max, $1.updatedAt) }
            default:
                result = []
            }

        case .struggling, .bookwork, .riders, .tag:
            // Active subset drills exclude `.fullCourseOnly` (and legacy `suspended`) cards by default (v0.34 §5.1).
            let activeScoped = cards.filter { card in
                guard !card.isDeleted && !card.isFullCourseOnly else { return false }
                if case .course(let id) = scope { return card.courseID == id }
                return true
            }
            switch filter {
            case .struggling:
                result = activeScoped
                    .filter { isStruggling(states[$0.id] ?? .new) }
                    .sorted { a, b in
                        let sa = states[a.id] ?? .new
                        let sb = states[b.id] ?? .new
                        if sa.lapses != sb.lapses { return sa.lapses > sb.lapses }
                        return (sa.difficulty ?? 0) > (sb.difficulty ?? 0)
                    }
            case .bookwork:
                result = activeScoped
                    .filter(\.isBookwork)
                    .sorted { ($0.lecture ?? Int.max, $0.createdAt) < ($1.lecture ?? Int.max, $1.createdAt) }
            case .riders:
                result = activeScoped
                    .filter(\.isRiderOrPractice)
                    .sorted { ($0.lecture ?? Int.max, $0.createdAt) < ($1.lecture ?? Int.max, $1.createdAt) }
            case .tag(let tag):
                let needle = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                result = activeScoped.filter { card in
                    card.tags.contains { $0.lowercased() == needle || $0.lowercased().contains(needle) }
                }
                .sorted { ($0.lecture ?? Int.max, $0.createdAt) < ($1.lecture ?? Int.max, $1.createdAt) }
            default:
                result = []
            }
        }

        if effectiveInOrder {
            return CourseOrder.sorted(result)
        }
        if shuffled, result.count > 1 {
            if let seed {
                var rng = SeededGenerator(seed: seed)
                result.shuffle(using: &rng)
            } else {
                result.shuffle()
            }
        }
        return result
    }
}

/// Offline / unconfigured fallback for AI topic-gather and sheet-theory lookup: local keyword + tag matching.
enum LocalCardGatherer {
    private static let stopWords: Set<String> = [
        "the", "and", "for", "with", "that", "this", "from", "into", "about", "what", "when", "where",
        "which", "show", "prove", "find", "give", "state", "define", "using", "hence", "then", "than",
        "have", "has", "are", "was", "were", "can", "may", "let", "suppose", "consider", "question",
        "sheet", "example", "part", "all", "any", "not", "but", "its", "their", "there", "such", "some"
    ]

    struct Result: Hashable, Sendable {
        var cards: [Card]
        var summary: String
    }

    static func search(query: String, in cards: [Card], limit: Int = 40) -> Result {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Result(cards: [], summary: "Enter a topic or keywords to search your cards.")
        }
        let tokens = tokenize(trimmed)
        let lowerPhrase = trimmed.lowercased()
        let live = cards.filter { !$0.isDeleted }

        var scored: [(card: Card, score: Int)] = []
        for card in live {
            let frontPlain = stripFormatting(card.front).lowercased()
            let backPlain = stripFormatting(card.back).lowercased()
            let tagsLower = card.tags.map { $0.lowercased() }

            var score = 0
            if lowerPhrase.count >= 3 && frontPlain.contains(lowerPhrase) { score += 10 }
            if lowerPhrase.count >= 3 && backPlain.contains(lowerPhrase) { score += 4 }

            for token in tokens {
                if tagsLower.contains(where: { $0 == token }) {
                    score += 6
                } else if tagsLower.contains(where: { $0.contains(token) }) {
                    score += 3
                }
                if frontPlain.contains(token) { score += 4 }
                if backPlain.contains(token) { score += 1 }
            }
            if score > 0 {
                scored.append((card, score))
            }
        }

        scored.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.card.updatedAt > b.card.updatedAt
        }
        let matched = Array(scored.prefix(limit).map(\.card))
        let summary: String
        if matched.isEmpty {
            summary = "Offline keyword search found no cards matching \"\(trimmed)\"."
        } else {
            summary = "Offline keyword search matched \(matched.count) card\(matched.count == 1 ? "" : "s") for \"\(trimmed)\"."
        }
        return Result(cards: matched, summary: summary)
    }

    static func tokenize(_ text: String) -> [String] {
        let cleaned = stripFormatting(text).lowercased()
        let parts = cleaned.components(separatedBy: CharacterSet.alphanumerics.inverted)
        var seen = Set<String>()
        var out: [String] = []
        for raw in parts {
            guard raw.count >= 2, !stopWords.contains(raw), seen.insert(raw).inserted else { continue }
            out.append(raw)
            if out.count >= 24 { break }
        }
        // If everything was filtered as stop words, keep the longest original token(s).
        if out.isEmpty {
            for raw in parts where !raw.isEmpty && seen.insert(raw).inserted {
                out.append(raw)
                if out.count >= 6 { break }
            }
        }
        return out
    }

    private static func stripFormatting(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var inTag = false
        for ch in text {
            if ch == "<" { inTag = true; result.append(" "); continue }
            if ch == ">" { inTag = false; result.append(" "); continue }
            if !inTag { result.append(ch) }
        }
        return result
    }
}
