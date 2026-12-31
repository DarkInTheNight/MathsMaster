import Foundation

/// One flashcard (design plan §4.1). Fields are Anki-compatible HTML + MathJax:
/// `front` is plain text with `\( … \)` / `\[ … \]`; `back` is the guidelines' HTML subset
/// (`<b> <i> <br> <ul> <li>` + inline `<svg>`).
struct Card: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var courseID: UUID
    var front: String
    var back: String
    var label: CardLabel
    var lecture: Int?
    /// Stable chronological position within the course (1, 2, 3 …), shown as `#34`.
    var courseOrder: Int?
    /// v0.25: 1-indexed page in the course's unified lecture-notes PDF this card came from / was linked to, and its section.
    /// (`lecture` is the lecture number.) Link metadata only: never part of the card's content.
    var sourcePage: Int?
    var section: String?
    var tags: [String] = []
    var source: Anchor?
    /// Relative path inside the course's `cards-media/` folder.
    var image: String?
    var frontInk: String?
    var backInk: String?
    var flagged: Bool = false
    var starred: Bool = false
    var suspended: Bool = false
    /// v0.34: Two-Phase Exam Mastery pool membership. `nil` resolves via `effectivePoolTier(courseIsInitialised:)`.
    var poolTier: CardPoolTier? = nil
    var origin: CardOrigin
    var revisions: [CardRevision] = []
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
    /// v0.27: extra review days an accepted "repeat before" schedule asked for (start of each study day). Never alters FSRS state:
    /// the queue just shows the card on those days, and a date is satisfied once the card has been reviewed on/after it.
    var repeatDates: [Date]?

    var isDeleted: Bool { deletedAt != nil }

    /// True when this card is reserved for 100% Full Course runs (or legacy v0.33 `suspended` with no explicit `poolTier`).
    var isFullCourseOnly: Bool {
        if let poolTier { return poolTier == .fullCourseOnly }
        return suspended
    }

    /// Resolves effective Two-Phase pool tier with zero migration from v0.33 cards.
    func effectivePoolTier(courseIsInitialised: Bool) -> CardPoolTier {
        if let poolTier { return poolTier }
        if suspended { return .fullCourseOnly }
        return courseIsInitialised ? .mainPool : .uninitialised
    }

    /// Updates `poolTier` and clears legacy `suspended` so Full Course (100%) always sees `.fullCourseOnly` cards.
    mutating func setPoolTier(_ tier: CardPoolTier, now: Date = Date()) {
        poolTier = tier
        suspended = false
        updatedAt = now
    }

    /// Cambridge Tripos bookwork: definitions and theorems/lemmas/proofs.
    var isBookwork: Bool { label == .definition || label == .theorem }

    /// Riders / practice problems / synthesis cards (or non-bookwork cards tagged rider/practice/exercise).
    var isRiderOrPractice: Bool {
        if label == .practice || label == .synthesis { return true }
        guard !isBookwork else { return false }
        let riderTags: Set<String> = ["rider", "riders", "practice", "example-sheet", "exercise", "problem"]
        return tags.contains { riderTags.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
    }

    static func new(courseID: UUID, front: String, back: String, origin: CardOrigin = CardOrigin(kind: .you), now: Date = Date()) -> Card {
        Card(id: UUID(), courseID: courseID, front: front, back: back, label: CardLabel.infer(fromFront: front),
             origin: origin, createdAt: now, updatedAt: now)
    }
}

extension Card {
    enum CodingKeys: String, CodingKey {
        case id, courseID, front, back, label, lecture, courseOrder, sourcePage, section, tags, source, image, frontInk, backInk
        case flagged, starred, suspended, poolTier, origin, revisions, createdAt, updatedAt, deletedAt, repeatDates
    }

    /// Tolerant decoding: only `id` is required, so cards written by other tools (or older builds) still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        courseID = (try? c.decodeIfPresent(UUID.self, forKey: .courseID)) ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        front = (try? c.decodeIfPresent(String.self, forKey: .front)) ?? ""
        back = (try? c.decodeIfPresent(String.self, forKey: .back)) ?? ""
        label = (try? c.decodeIfPresent(CardLabel.self, forKey: .label)) ?? CardLabel.infer(fromFront: front)
        lecture = try? c.decodeIfPresent(Int.self, forKey: .lecture)
        courseOrder = try? c.decodeIfPresent(Int.self, forKey: .courseOrder)
        sourcePage = try? c.decodeIfPresent(Int.self, forKey: .sourcePage)
        section = try? c.decodeIfPresent(String.self, forKey: .section)
        tags = (try? c.decodeIfPresent([String].self, forKey: .tags)) ?? []
        source = try? c.decodeIfPresent(Anchor.self, forKey: .source)
        image = try? c.decodeIfPresent(String.self, forKey: .image)
        frontInk = try? c.decodeIfPresent(String.self, forKey: .frontInk)
        backInk = try? c.decodeIfPresent(String.self, forKey: .backInk)
        flagged = (try? c.decodeIfPresent(Bool.self, forKey: .flagged)) ?? false
        starred = (try? c.decodeIfPresent(Bool.self, forKey: .starred)) ?? false
        suspended = (try? c.decodeIfPresent(Bool.self, forKey: .suspended)) ?? false
        poolTier = try? c.decodeIfPresent(CardPoolTier.self, forKey: .poolTier)
        origin = (try? c.decodeIfPresent(CardOrigin.self, forKey: .origin)) ?? CardOrigin(kind: .you)
        revisions = (try? c.decodeIfPresent([CardRevision].self, forKey: .revisions)) ?? []
        let created = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date(timeIntervalSince1970: 0)
        createdAt = created
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? created
        deletedAt = try? c.decodeIfPresent(Date.self, forKey: .deletedAt)
        repeatDates = try? c.decodeIfPresent([Date].self, forKey: .repeatDates)
    }

    /// Applies an edit, keeping the previous text as a revision (design plan §4.5: edits are reversible).
    mutating func edit(front newFront: String, back newBack: String, by: CardOrigin.Kind = .you, note: String? = nil, now: Date = Date()) {
        guard newFront != front || newBack != back else { return }
        revisions.append(CardRevision(at: updatedAt, by: by, front: front, back: back, note: note))
        front = newFront
        back = newBack
        updatedAt = now
    }
}

enum CardLabel: String, Codable, CaseIterable, Hashable, Sendable {
    case definition, theorem, practice, synthesis, other

    /// Accepts any case ("Theorem" from Claude jobs, "theorem" on disk); unknown values become `.other`.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = CardLabel(rawValue: raw.lowercased()) ?? .other
    }

    var displayName: String { rawValue.capitalized }

    /// Derive the label from the guidelines' front patterns.
    static func infer(fromFront front: String) -> CardLabel {
        let f = front.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if f.hasPrefix("practice") { return .practice }
        if f.hasPrefix("synthesis") { return .synthesis }
        if f.hasPrefix("definition") { return .definition }
        if f.hasPrefix("statement and proof") || f.hasPrefix("statement of") || f.contains("theorem") || f.contains("lemma") { return .theorem }
        return .other
    }
}

struct CardOrigin: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable { case you, claude, anki }
    var kind: Kind
    var jobID: String?
    var threadID: String?
    var ankiNoteID: Int64?
    var ankiGUID: String?
}

/// An earlier version of a card. Every edit appends one, so AI edits are reversible.
struct CardRevision: Codable, Hashable, Sendable {
    var at: Date
    var by: CardOrigin.Kind
    var front: String
    var back: String
    var note: String?
}

/// Two-Phase Exam Mastery pool membership (v0.34).
enum CardPoolTier: String, Codable, CaseIterable, Hashable, Sendable {
    case uninitialised = "uninitialised"
    case mainPool = "main_pool"
    case fullCourseOnly = "full_course_only"
}

/// Per-course Two-Phase Exam Mastery configuration stored in `Courses/<course>/cards.json` (v0.34).
struct CourseMasteryConfig: Codable, Hashable, Sendable {
    var initialisedAt: Date? = nil          // nil = Phase 1 Initialising; non-nil = Phase 2 Active
    var targetPasses: Int? = nil            // nil = inherit LibrarySettings.defaultTargetPasses (3)
    var targetDate: CalendarDate? = nil     // nil = inherit course.examDate ?? LibrarySettings.examTargetDate ?? Apr 15
    var currentPass: Int = 1                // 1-indexed active pass
    var epoch: Int = 1                      // bumped ONLY on explicit full pass-cycle reset
    var initResumeCardID: UUID? = nil       // Phase 1 walk resume bookmark
    var paceAnchorDate: CalendarDate? = nil
    var paceAnchorRemaining: Int? = nil
    var updatedAt: Date = Date()

    var isInitialised: Bool { initialisedAt != nil }

    init(
        initialisedAt: Date? = nil,
        targetPasses: Int? = nil,
        targetDate: CalendarDate? = nil,
        currentPass: Int = 1,
        epoch: Int = 1,
        initResumeCardID: UUID? = nil,
        paceAnchorDate: CalendarDate? = nil,
        paceAnchorRemaining: Int? = nil,
        updatedAt: Date = Date()
    ) {
        self.initialisedAt = initialisedAt
        self.targetPasses = targetPasses
        self.targetDate = targetDate
        self.currentPass = max(1, currentPass)
        self.epoch = max(1, epoch)
        self.initResumeCardID = initResumeCardID
        self.paceAnchorDate = paceAnchorDate
        self.paceAnchorRemaining = paceAnchorRemaining
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case initialisedAt, targetPasses, targetDate, currentPass, epoch
        case initResumeCardID, paceAnchorDate, paceAnchorRemaining, updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        initialisedAt = try? c.decodeIfPresent(Date.self, forKey: .initialisedAt)
        targetPasses = try? c.decodeIfPresent(Int.self, forKey: .targetPasses)
        targetDate = try? c.decodeIfPresent(CalendarDate.self, forKey: .targetDate)
        currentPass = max(1, (try? c.decodeIfPresent(Int.self, forKey: .currentPass)) ?? 1)
        epoch = max(1, (try? c.decodeIfPresent(Int.self, forKey: .epoch)) ?? 1)
        initResumeCardID = try? c.decodeIfPresent(UUID.self, forKey: .initResumeCardID)
        paceAnchorDate = try? c.decodeIfPresent(CalendarDate.self, forKey: .paceAnchorDate)
        paceAnchorRemaining = try? c.decodeIfPresent(Int.self, forKey: .paceAnchorRemaining)
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date(timeIntervalSince1970: 0)
    }

    /// Deterministic conflict merge for iCloud Drive: higher `epoch` wins outright;
    /// within the same `epoch`, preserves `initialisedAt` once initialised and resolves
    /// `targetPasses`/`targetDate`/`currentPass`/bookmarks by newest `updatedAt`.
    static func merge(_ a: CourseMasteryConfig?, _ b: CourseMasteryConfig?) -> CourseMasteryConfig? {
        switch (a, b) {
        case (nil, nil): return nil
        case let (x?, nil): return x
        case let (nil, y?): return y
        case let (x?, y?):
            if x.epoch != y.epoch {
                return x.epoch > y.epoch ? x : y
            }
            let xIsNewer = x.updatedAt >= y.updatedAt
            let newer = xIsNewer ? x : y
            let older = xIsNewer ? y : x
            var merged = newer
            if merged.initialisedAt == nil, let olderInit = older.initialisedAt {
                merged.initialisedAt = olderInit
            } else if let aInit = x.initialisedAt, let bInit = y.initialisedAt {
                merged.initialisedAt = min(aInit, bInit)
            }
            merged.updatedAt = max(x.updatedAt, y.updatedAt)
            return merged
        }
    }
}

/// `cards.json` in each course folder: the course deck.
struct DeckFile: Codable, Hashable, Sendable {
    static let currentSchema = 1
    var schemaVersion: Int = DeckFile.currentSchema
    var courseID: UUID
    var cards: [Card]
    /// Per-deck scheduler overrides, e.g. the FSRS parameters from an imported Anki preset (design plan §4.6).
    var scheduler: DeckScheduler?
    /// v0.34: Per-course Two-Phase Exam Mastery configuration.
    var mastery: CourseMasteryConfig? = nil
}

/// Matches the `scheduler` object of the VPS's Anki import result (server/API.md).
struct DeckScheduler: Codable, Hashable, Sendable {
    var fsrsParams: [Double]?
    var fsrsVersion: Int?
    var desiredRetention: Double?
}
