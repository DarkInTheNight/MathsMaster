import Foundation

// v0.34: Unified AI card & deck mutation engine shared by BOTH Per-Card Chat (`CardThreadView`)
// and Deck Chat (`DeckChatSheet`). Pure Foundation so every normalization, field-by-field diff
// description, execution, and atomic undo path is 100% unit-testable in `MathsMasterCoreTests`.

enum AIMutationPassClearance: String, Codable, Hashable, Sendable {
    case clear
    case unclear
}

struct AIMutationRepeatBefore: Codable, Hashable, Sendable {
    var target: CalendarDate
    var reps: Int
}

/// Canonical mutation normalized from either `CardProposal` (per-card thread) or `VPSDeckChatResponse` (deck chat).
struct AIMutation: Codable, Hashable, Identifiable, Sendable {
    enum Action: String, Codable, Hashable, Sendable {
        case edit
        case create
        case delete
        case deck
    }

    var id: String
    var action: Action

    // Target card (for edit / delete)
    var cardID: UUID? = nil
    var cardIDString: String? = nil

    // 1. Card Content
    var front: String? = nil
    var back: String? = nil
    var originalFront: String? = nil
    var originalBack: String? = nil

    // 2. Card Kind & Tags
    var label: CardLabel? = nil
    var rawKind: String? = nil
    var setTags: [String]? = nil
    var addTags: [String] = []
    var removeTags: [String] = []

    // 3. Lecture & Source Link
    var lecture: Int? = nil
    var clearLecture: Bool = false
    var sourcePage: Int? = nil
    var section: String? = nil
    var sourceDocument: String? = nil
    var clearSource: Bool = false

    // 4. Star & Flag
    var starred: Bool? = nil
    var flagged: Bool? = nil

    // 5 & 8. Placement / Ordering
    var courseOrder: Int? = nil
    var insertAfterCardID: UUID? = nil
    var insertBeforeCardID: UUID? = nil
    var moveBeforeCardID: UUID? = nil
    var moveAfterCardID: UUID? = nil

    // 7. Cross-course move
    var targetCourseID: UUID? = nil
    var targetCourseName: String? = nil

    // 9. Pool tier
    var poolTier: CardPoolTier? = nil

    // 10. Exam Schedule & Pass State
    var spotRepeatDays: Int? = nil
    var spotRepeatDate: CalendarDate? = nil
    var repeatBefore: AIMutationRepeatBefore? = nil
    var clearSpotRepeat: Bool = false
    var passClearance: AIMutationPassClearance? = nil

    // 11. Deck Settings & Lifecycle
    var courseID: UUID? = nil
    var applyGlobally: Bool = false
    var markInitialised: Bool? = nil
    var targetPasses: Int? = nil
    var targetDate: CalendarDate? = nil
    var currentPass: Int? = nil
    var resetCurrentPass: Bool = false
    var resetPasses: Bool = false

    // Explanation & server lint notes
    var reason: String? = nil
    var serverLint: [String] = []
}

struct AIMutationBatch: Codable, Hashable, Sendable {
    var mutations: [AIMutation]
    var summary: String? = nil
    var sourceThreadID: String? = nil

    var isEmpty: Bool { mutations.isEmpty }
}

/// Lightweight course reference for `AIMutationContext` (avoids UI/Service dependencies in Core).
struct AIMutationCourseInfo: Hashable, Sendable {
    var id: UUID
    var name: String
    var examDate: CalendarDate? = nil
}

/// Lightweight document reference for resolving `sourceDocument` + `sourcePage` into an `Anchor`.
struct AIMutationDocumentInfo: Hashable, Sendable {
    var id: UUID
    var courseID: UUID
    var title: String
    var relativePath: String
    var pageIDs: [UUID]
}

/// Live snapshot of library state used to describe and execute `AIMutationBatch` deterministically.
struct AIMutationContext: Sendable {
    var cards: [Card]
    var masteryStates: [UUID: CardMasterySchedule] = [:]
    var masteryConfigs: [UUID: CourseMasteryConfig] = [:]
    var buriedCardIDs: Set<UUID> = []
    var courses: [AIMutationCourseInfo] = []
    var documents: [AIMutationDocumentInfo] = []
    var settings: LibrarySettings = LibrarySettings()
    var defaultCourseID: UUID? = nil
    var now: Date = Date()
    var calendar: Calendar = .current

    func liveCard(id: UUID) -> Card? {
        cards.first { $0.id == id && !$0.isDeleted }
    }

    func courseName(for id: UUID) -> String {
        courses.first(where: { $0.id == id })?.name ?? "Course"
    }

    func resolveCourseID(id: UUID?, name: String?) -> UUID? {
        if let id, courses.isEmpty || courses.contains(where: { $0.id == id }) {
            return id
        }
        if let name {
            let needle = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let exact = courses.first(where: { $0.name.lowercased() == needle }) {
                return exact.id
            }
            if let partial = courses.first(where: { $0.name.lowercased().contains(needle) }) {
                return partial.id
            }
        }
        return id
    }

    func resolveAnchor(courseID: UUID, documentQuery: String?, page: Int?, fallbackAnchor: Anchor?) -> (anchor: Anchor?, docLabel: String?) {
        let courseDocs = documents.filter { $0.courseID == courseID }
        var matchedDoc: AIMutationDocumentInfo?
        if let q = documentQuery?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            let lower = q.lowercased()
            matchedDoc = courseDocs.first(where: { $0.relativePath.lowercased() == lower || $0.title.lowercased() == lower })
                ?? courseDocs.first(where: { $0.relativePath.lowercased().hasSuffix(lower) || $0.relativePath.lowercased().contains(lower) || $0.title.lowercased().contains(lower) })
        } else if let fallbackAnchor {
            matchedDoc = courseDocs.first(where: { $0.id == fallbackAnchor.documentID })
        } else if page != nil {
            matchedDoc = courseDocs.first
        }
        guard let doc = matchedDoc else {
            return (fallbackAnchor, documentQuery)
        }
        let targetPageIndex = max(0, (page ?? 1) - 1)
        let pageID: UUID?
        if targetPageIndex < doc.pageIDs.count {
            pageID = doc.pageIDs[targetPageIndex]
        } else {
            pageID = doc.pageIDs.first ?? fallbackAnchor?.pageID
        }
        let anchor = pageID.map { Anchor(documentID: doc.id, pageID: $0, rect: nil) } ?? fallbackAnchor
        return (anchor, doc.title)
    }
}

/// One deterministic `Before → After` field row for UI change communication.
struct AIMutationFieldChange: Hashable, Sendable {
    enum Tone: String, Hashable, Sendable {
        case neutral
        case positive
        case warning
        case destructive
    }

    var field: String
    var before: String
    var after: String
    var tone: Tone = .neutral
}

/// Complete change report for a single `AIMutation` evaluated against live state.
struct AIMutationItemReport: Hashable, Identifiable, Sendable {
    var id: String
    var mutation: AIMutation
    var header: String
    var actionBadge: String
    var reason: String?
    var fieldChanges: [AIMutationFieldChange]
    var frontDiff: TextDiff.Result?
    var backDiff: TextDiff.Result?
    var proposedFront: String?
    var proposedBack: String?
    var lintProblems: [String]
    var cardChangedSinceProposal: Bool
    var hasEffectiveChanges: Bool
    var isAdditionsOnly: Bool

    var needsLintConfirmation: Bool { !lintProblems.isEmpty }
    var removedCount: Int { (frontDiff?.removedCount ?? 0) + (backDiff?.removedCount ?? 0) }
    var addedCount: Int { (frontDiff?.addedCount ?? 0) + (backDiff?.addedCount ?? 0) }
}

/// Complete change report for an `AIMutationBatch`.
struct AIMutationReport: Hashable, Sendable {
    var items: [AIMutationItemReport]

    var applicableCount: Int { items.filter(\.hasEffectiveChanges).count }
    var hasLintProblems: Bool { items.contains(where: \.needsLintConfirmation) }
    var isEmpty: Bool { items.isEmpty }
}

/// Complete atomic undo snapshot captured when applying an `AIMutationBatch`.
struct AIMutationUndoSnapshot: Codable, Hashable, Sendable {
    struct CourseConfigSnapshot: Codable, Hashable, Sendable {
        var courseID: UUID
        var config: CourseMasteryConfig?
    }

    var priorCards: [Card]
    var createdCardIDs: [UUID]
    var priorMasteryConfigs: [CourseConfigSnapshot]
    var priorSettings: LibrarySettings?
    var appendedReviewEntries: [ReviewEntry]
    var affectedCourseIDs: [UUID]

    var isEmpty: Bool {
        priorCards.isEmpty && createdCardIDs.isEmpty && priorMasteryConfigs.isEmpty && priorSettings == nil && appendedReviewEntries.isEmpty
    }
}

/// Result of pure execution of an `AIMutationBatch` against an `AIMutationContext`.
struct AIMutationExecutionResult: Sendable {
    var updatedCards: [Card]
    var createdCardIDs: [UUID]
    var deletedCardIDs: [UUID]
    var updatedMasteryConfigs: [UUID: CourseMasteryConfig]
    var updatedSettings: LibrarySettings?
    var appendedReviewEntries: [ReviewEntry]
    var cardIDsToUnbury: Set<UUID> = []
    var courseIDsToUnbury: Set<UUID> = []
    var affectedCourseIDs: Set<UUID>
    var undoSnapshot: AIMutationUndoSnapshot
    var appliedCount: Int
}

/// Result of pure undo of an `AIMutationUndoSnapshot`.
struct AIMutationUndoResult: Sendable {
    var cardsToRestore: [Card]
    var cardIDsToPurge: [UUID]
    var masteryConfigsToRestore: [UUID: CourseMasteryConfig?]
    var settingsToRestore: LibrarySettings?
    var undoReviewEntries: [ReviewEntry]
}

enum AIMutationEngine {

    // MARK: Parsers

    /// Parses label/kind strings including aliases (`bookwork`, `rider`, `lemma`, `proof`, etc.).
    static func parseLabel(_ raw: String?, frontHint: String? = nil) -> CardLabel? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if let exact = CardLabel(rawValue: lower) { return exact }
        switch lower {
        case "bookwork":
            if let frontHint, frontHint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("definition") {
                return .definition
            }
            return .theorem
        case "rider", "riders", "exercise", "problem", "example", "example-sheet":
            return .practice
        case "lemma", "proposition", "corollary", "proof":
            return .theorem
        case "def", "defn":
            return .definition
        default:
            return nil
        }
    }

    static func parsePoolTier(_ raw: String?) -> CardPoolTier? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        if let exact = CardPoolTier(rawValue: lower) { return exact }
        switch lower {
        case "uninitialized": return .uninitialised
        case "mainpool", "main", "active", "resume": return .mainPool
        case "fullcourseonly", "full_course", "pause", "paused", "retire", "retired": return .fullCourseOnly
        default: return nil
        }
    }

    static func parsePassClearance(_ raw: String?) -> AIMutationPassClearance? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !trimmed.isEmpty else { return nil }
        if let exact = AIMutationPassClearance(rawValue: trimmed) { return exact }
        switch trimmed {
        case "clear_pass", "cleared": return .clear
        case "unclear_pass", "uncleared": return .unclear
        default: return nil
        }
    }

    static func parseUUID(_ raw: String?) -> UUID? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return UUID(uuidString: s)
    }

    // MARK: Normalization (Per-Card Chat -> AIMutationBatch)

    static func normalize(
        proposals: [CardProposal],
        defaultCardID: UUID?,
        defaultCourseID: UUID?,
        threadID: String? = nil
    ) -> AIMutationBatch {
        let items = proposals.map { normalize(proposal: $0, defaultCardID: defaultCardID, defaultCourseID: defaultCourseID) }
        return AIMutationBatch(mutations: items, summary: nil, sourceThreadID: threadID)
    }

    static func normalize(
        proposal p: CardProposal,
        defaultCardID: UUID?,
        defaultCourseID: UUID?
    ) -> AIMutation {
        let action: AIMutation.Action
        switch p.effectiveAction {
        case .edit: action = .edit
        case .create: action = .create
        case .delete: action = .delete
        case .deck: action = .deck
        }
        let resolvedCardID: UUID? = (action == .create || action == .deck) ? nil : (parseUUID(p.cardId) ?? defaultCardID)
        var addTags = p.addTags
        if action == .edit && p.setTags == nil && addTags.isEmpty && !p.tags.isEmpty {
            addTags = p.tags
        } else if action == .create && p.setTags == nil && !p.tags.isEmpty {
            addTags = p.tags
        }
        return AIMutation(
            id: p.id,
            action: action,
            cardID: resolvedCardID,
            cardIDString: p.cardId ?? resolvedCardID?.uuidString,
            front: p.front,
            back: p.back,
            originalFront: p.original?.front,
            originalBack: p.original?.back,
            label: parseLabel(p.effectiveLabel, frontHint: p.front),
            rawKind: p.effectiveLabel,
            setTags: p.setTags,
            addTags: addTags,
            removeTags: p.removeTags,
            lecture: p.lecture,
            clearLecture: p.clearLecture,
            sourcePage: p.sourcePage,
            section: p.section,
            sourceDocument: p.sourceDocument,
            clearSource: p.clearSource,
            starred: p.starred,
            flagged: p.flagged,
            courseOrder: p.courseOrder.flatMap { $0 >= 1 ? $0 : nil },
            insertAfterCardID: parseUUID(p.insertAfterCardId),
            insertBeforeCardID: parseUUID(p.insertBeforeCardId),
            moveBeforeCardID: parseUUID(p.moveBeforeCardId),
            moveAfterCardID: parseUUID(p.moveAfterCardId),
            targetCourseID: parseUUID(p.targetCourseId),
            targetCourseName: p.targetCourseName,
            poolTier: parsePoolTier(p.poolTier),
            spotRepeatDays: p.spotRepeatDays.flatMap { $0 >= 1 ? $0 : nil },
            spotRepeatDate: p.spotRepeatDate.flatMap { CalendarDate(string: $0) },
            repeatBefore: nil,
            clearSpotRepeat: p.clearSpotRepeat,
            passClearance: parsePassClearance(p.passClearance),
            courseID: parseUUID(p.courseId) ?? defaultCourseID,
            applyGlobally: p.applyGlobally,
            markInitialised: p.markInitialised,
            targetPasses: p.targetPasses,
            targetDate: p.targetDate.flatMap { CalendarDate(string: $0) },
            currentPass: p.currentPass,
            resetCurrentPass: p.resetCurrentPass,
            resetPasses: p.resetPasses,
            reason: p.effectiveReason,
            serverLint: p.lint
        )
    }

    // MARK: Normalization (Deck Chat -> AIMutationBatch)

    static func normalize(
        deckResponse r: VPSDeckChatResponse,
        defaultCourseID: UUID?
    ) -> AIMutationBatch {
        var out: [AIMutation] = []

        // 1. Edits (content + metadata + pool tier + cross-course transfer)
        for (i, e) in r.proposedEdits.enumerated() {
            let cid = parseUUID(e.cardID)
            let newFront = e.newFront.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : e.newFront
            let newBack = e.newBack.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : e.newBack
            out.append(AIMutation(
                id: "deck-edit-\(i + 1)-\(e.cardID)",
                action: .edit,
                cardID: cid,
                cardIDString: e.cardID,
                front: newFront,
                back: newBack,
                originalFront: e.oldFront.isEmpty ? nil : e.oldFront,
                originalBack: e.oldBack.isEmpty ? nil : e.oldBack,
                label: parseLabel(e.kind, frontHint: newFront),
                rawKind: e.kind,
                setTags: e.setTags,
                addTags: e.addTags,
                removeTags: e.removeTags,
                lecture: e.lectureNumber,
                clearLecture: e.clearLecture,
                sourcePage: e.sourcePage,
                section: e.section,
                sourceDocument: e.sourceDocument,
                clearSource: e.clearSource,
                starred: e.starred,
                flagged: e.flagged,
                targetCourseID: parseUUID(e.targetCourseID),
                targetCourseName: e.targetCourseName,
                poolTier: parsePoolTier(e.poolTier),
                courseID: defaultCourseID,
                reason: e.reason.isEmpty ? nil : e.reason
            ))
        }

        // 2. New cards
        for (i, c) in r.proposedNewCards.enumerated() {
            out.append(AIMutation(
                id: "deck-create-\(i + 1)",
                action: .create,
                front: c.front,
                back: c.back,
                label: parseLabel(c.kind, frontHint: c.front),
                rawKind: c.kind,
                addTags: c.tags,
                lecture: c.lectureNumber,
                sourcePage: c.sourcePage,
                section: c.section,
                sourceDocument: c.sourceDocument,
                starred: c.starred,
                courseOrder: c.courseOrder.flatMap { $0 >= 1 ? $0 : nil },
                insertAfterCardID: parseUUID(c.insertAfterCardID),
                insertBeforeCardID: parseUUID(c.insertBeforeCardID),
                targetCourseID: parseUUID(c.targetCourseID),
                targetCourseName: c.targetCourseName,
                poolTier: parsePoolTier(c.poolTier),
                courseID: parseUUID(c.targetCourseID) ?? defaultCourseID
            ))
        }

        // 3. Reorder moves
        if let reorder = r.proposedReorder {
            for (i, m) in reorder.moves.enumerated() {
                out.append(AIMutation(
                    id: "deck-move-\(i + 1)-\(m.cardID)",
                    action: .edit,
                    cardID: parseUUID(m.cardID),
                    cardIDString: m.cardID,
                    courseOrder: m.courseOrder >= 1 ? m.courseOrder : nil,
                    moveBeforeCardID: parseUUID(m.beforeCardID),
                    moveAfterCardID: parseUUID(m.afterCardID),
                    courseID: defaultCourseID,
                    reason: m.reason.isEmpty ? (reorder.summary.isEmpty ? nil : reorder.summary) : m.reason
                ))
            }
        }

        // 4. Schedule / pool / pass / star actions
        if let sched = r.proposedSchedule {
            for (i, a) in sched.actions.enumerated() {
                var m = AIMutation(
                    id: "deck-sched-\(i + 1)-\(a.cardID)-\(a.action.rawValue)",
                    action: .edit,
                    cardID: parseUUID(a.cardID),
                    cardIDString: a.cardID,
                    courseID: defaultCourseID,
                    reason: a.reason.isEmpty ? (sched.summary.isEmpty ? nil : sched.summary) : a.reason
                )
                switch a.action {
                case .pause, .fullCourseOnly:
                    m.poolTier = .fullCourseOnly
                case .resume, .mainPool:
                    m.poolTier = .mainPool
                case .uninitialised:
                    m.poolTier = .uninitialised
                case .setDue:
                    m.spotRepeatDate = a.dueDate.flatMap { CalendarDate(string: $0) }
                case .repeatBefore:
                    if let target = a.targetDate.flatMap({ CalendarDate(string: $0) }) {
                        m.repeatBefore = AIMutationRepeatBefore(target: target, reps: max(1, a.targetReps ?? 2))
                    }
                case .clearPass:
                    m.passClearance = .clear
                case .unclearPass:
                    m.passClearance = .unclear
                case .clearSpotRepeat:
                    m.clearSpotRepeat = true
                case .star:
                    m.starred = true
                case .unstar:
                    m.starred = false
                }
                out.append(m)
            }
        }

        // 5. Soft deletes
        for (i, d) in r.proposedDeletes.enumerated() {
            out.append(AIMutation(
                id: "deck-delete-\(i + 1)-\(d.cardID)",
                action: .delete,
                cardID: parseUUID(d.cardID),
                cardIDString: d.cardID,
                courseID: defaultCourseID,
                reason: d.reason.isEmpty ? nil : d.reason
            ))
        }

        // 6. Deck settings / lifecycle
        if let ds = r.proposedDeckSettings, ds.hasAnySetting {
            out.append(AIMutation(
                id: "deck-settings-1",
                action: .deck,
                courseID: parseUUID(ds.courseID) ?? defaultCourseID,
                applyGlobally: ds.applyGlobally,
                markInitialised: ds.markInitialised,
                targetPasses: ds.targetPasses,
                targetDate: ds.targetDate.flatMap { CalendarDate(string: $0) },
                currentPass: ds.currentPass,
                resetCurrentPass: ds.resetCurrentPass,
                resetPasses: ds.resetPasses,
                reason: ds.summary.isEmpty ? nil : ds.summary
            ))
        }

        return AIMutationBatch(mutations: out, summary: r.proposedDeckSettings?.summary ?? r.proposedSchedule?.summary ?? r.proposedReorder?.summary)
    }

    // MARK: Deterministic Field-by-Field Change Communication (§2.4)

    static func describe(_ batch: AIMutationBatch, context: AIMutationContext) -> AIMutationReport {
        AIMutationReport(items: batch.mutations.map { describe($0, context: context) })
    }

    static func describe(_ m: AIMutation, context: AIMutationContext) -> AIMutationItemReport {
        switch m.action {
        case .create:
            return describeCreate(m, context: context)
        case .delete:
            return describeDelete(m, context: context)
        case .deck:
            return describeDeck(m, context: context)
        case .edit:
            return describeEdit(m, context: context)
        }
    }

    private static func describeCreate(_ m: AIMutation, context: AIMutationContext) -> AIMutationItemReport {
        let front = (m.front ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let back = (m.back ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let targetCourse = context.resolveCourseID(id: m.targetCourseID ?? m.courseID, name: m.targetCourseName) ?? context.defaultCourseID
        let placementDesc = describeCreatePlacement(m, targetCourseID: targetCourse, context: context)
        let label = m.label ?? CardLabel.infer(fromFront: front)
        var changes: [AIMutationFieldChange] = []
        if let targetCourse, targetCourse != context.defaultCourseID {
            changes.append(.init(field: "Course Deck", before: "New", after: context.courseName(for: targetCourse), tone: .positive))
        }
        changes.append(.init(field: "Position", before: "New", after: placementDesc, tone: .positive))
        changes.append(.init(field: "Kind / Label", before: "—", after: labelDisplay(label), tone: .neutral))
        let tags = cleanedTags(m.setTags ?? m.addTags)
        if !tags.isEmpty {
            changes.append(.init(field: "Tags", before: "—", after: tags.map { "#\($0)" }.joined(separator: ", "), tone: .positive))
        }
        if m.lecture != nil || m.sourcePage != nil || m.section != nil || m.sourceDocument != nil {
            changes.append(.init(field: "Lecture / Source", before: "Unlinked", after: formatSource(lecture: m.lecture, doc: m.sourceDocument, page: m.sourcePage, section: m.section), tone: .positive))
        }
        if m.starred == true {
            changes.append(.init(field: "Star", before: "☆", after: "★ Starred", tone: .positive))
        }
        let tier = m.poolTier ?? .mainPool
        changes.append(.init(field: "Pool", before: "New", after: poolDisplay(tier), tone: .neutral))

        let lint = CardText.lint(front: front, back: back).map(\.message)
        return AIMutationItemReport(
            id: m.id,
            mutation: m,
            header: "+ New Card → \(placementDesc)",
            actionBadge: "+ \(label.displayName)",
            reason: m.reason,
            fieldChanges: changes,
            frontDiff: nil,
            backDiff: nil,
            proposedFront: front.isEmpty ? nil : front,
            proposedBack: back.isEmpty ? nil : back,
            lintProblems: lint,
            cardChangedSinceProposal: false,
            hasEffectiveChanges: !front.isEmpty,
            isAdditionsOnly: true
        )
    }

    private static func describeDelete(_ m: AIMutation, context: AIMutationContext) -> AIMutationItemReport {
        guard let cid = m.cardID, let card = context.liveCard(id: cid) else {
            return AIMutationItemReport(
                id: m.id,
                mutation: m,
                header: "Move card to Trash",
                actionBadge: "Not found",
                reason: m.reason,
                fieldChanges: [],
                frontDiff: nil,
                backDiff: nil,
                proposedFront: nil,
                proposedBack: nil,
                lintProblems: [],
                cardChangedSinceProposal: false,
                hasEffectiveChanges: false,
                isAdditionsOnly: false
            )
        }
        let num = card.courseOrder.map { "#\($0)" } ?? "Card"
        let changes = [
            AIMutationFieldChange(field: "Status", before: "Active in deck (\(num))", after: "Recently Deleted (60-day Trash · reversible)", tone: .destructive)
        ]
        return AIMutationItemReport(
            id: m.id,
            mutation: m,
            header: "Move \(num) to Trash · \(shortPreview(card.front))",
            actionBadge: "Trash",
            reason: m.reason,
            fieldChanges: changes,
            frontDiff: nil,
            backDiff: nil,
            proposedFront: nil,
            proposedBack: nil,
            lintProblems: [],
            cardChangedSinceProposal: false,
            hasEffectiveChanges: true,
            isAdditionsOnly: false
        )
    }

    private static func describeDeck(_ m: AIMutation, context: AIMutationContext) -> AIMutationItemReport {
        var changes: [AIMutationFieldChange] = []
        let header: String
        if m.applyGlobally {
            header = "Global Exam Mastery Settings"
            let beforePasses = "\(context.settings.defaultTargetPasses)× passes"
            let afterPasses = m.targetPasses.map { "\($0)× passes" } ?? beforePasses
            let beforeDate = context.settings.examTargetDate.map(formatDate) ?? "Default (15 Apr)"
            let afterDate = m.targetDate.map(formatDate) ?? beforeDate
            if m.targetPasses != nil && m.targetPasses != context.settings.defaultTargetPasses {
                changes.append(.init(field: "Target Passes", before: beforePasses, after: afterPasses, tone: .positive))
            }
            if m.targetDate != nil && m.targetDate != context.settings.examTargetDate {
                changes.append(.init(field: "Target Date", before: beforeDate, after: afterDate, tone: .positive))
            }
        } else {
            let cid = m.courseID ?? context.defaultCourseID
            let name = cid.map { context.courseName(for: $0) } ?? "Course"
            header = "\(name) Deck Settings"
            let current = cid.flatMap { context.masteryConfigs[$0] } ?? CourseMasteryConfig()
            let beforePhase = current.isInitialised ? "Phase 2 Active" : "Phase 1 Initialising"
            let afterInit = m.markInitialised ?? current.isInitialised
            let afterPhase = afterInit ? "Phase 2 Active" : "Phase 1 Initialising"
            if m.markInitialised != nil && afterInit != current.isInitialised {
                changes.append(.init(field: "Deck Phase", before: beforePhase, after: afterPhase, tone: .positive))
            }
            let effectiveBeforePasses = current.targetPasses ?? context.settings.defaultTargetPasses
            if let tp = m.targetPasses, tp != current.targetPasses {
                changes.append(.init(field: "Target Passes", before: "\(effectiveBeforePasses)× passes", after: "\(tp)× passes", tone: .positive))
            }
            if let td = m.targetDate, td != current.targetDate {
                let beforeDate = current.targetDate.map(formatDate) ?? "Inherited"
                changes.append(.init(field: "Target Date", before: beforeDate, after: formatDate(td), tone: .positive))
            }
            if m.resetPasses {
                let targetPass = max(1, m.currentPass ?? 1)
                changes.append(.init(field: "Pass Cycle", before: "Pass \(current.currentPass) (epoch \(current.epoch))", after: "Reset to Pass \(targetPass) (fresh cycle)", tone: .warning))
            } else if m.resetCurrentPass {
                let targetPass = max(1, m.currentPass ?? current.currentPass)
                let clearedCount = cid.map { courseID in
                    context.cards.filter {
                        $0.courseID == courseID && !$0.isDeleted && (context.masteryStates[$0.id]?.clearedThroughPass ?? 0) >= targetPass
                    }.count
                } ?? 0
                let buriedCount = cid.map { courseID in
                    context.cards.filter {
                        $0.courseID == courseID && !$0.isDeleted && context.buriedCardIDs.contains($0.id)
                    }.count
                } ?? 0
                var beforeParts: [String] = ["Pass \(current.currentPass)"]
                if clearedCount > 0 { beforeParts.append("\(clearedCount) cleared") }
                if buriedCount > 0 { beforeParts.append("\(buriedCount) skipped") }
                changes.append(.init(
                    field: "Current Pass",
                    before: beforeParts.joined(separator: " · "),
                    after: "Reset Pass \(targetPass) to #1 (keep pass history)",
                    tone: .warning
                ))
            } else if let cp = m.currentPass, max(1, cp) != current.currentPass {
                changes.append(.init(field: "Current Pass", before: "Pass \(current.currentPass)", after: "Pass \(max(1, cp))", tone: .positive))
            }
        }
        return AIMutationItemReport(
            id: m.id,
            mutation: m,
            header: header,
            actionBadge: "Deck Settings",
            reason: m.reason,
            fieldChanges: changes,
            frontDiff: nil,
            backDiff: nil,
            proposedFront: nil,
            proposedBack: nil,
            lintProblems: [],
            cardChangedSinceProposal: false,
            hasEffectiveChanges: !changes.isEmpty,
            isAdditionsOnly: true
        )
    }

    private static func describeEdit(_ m: AIMutation, context: AIMutationContext) -> AIMutationItemReport {
        guard let cid = m.cardID, let card = context.liveCard(id: cid) else {
            return AIMutationItemReport(
                id: m.id,
                mutation: m,
                header: "Edit card",
                actionBadge: "Not found",
                reason: m.reason,
                fieldChanges: [],
                frontDiff: nil,
                backDiff: nil,
                proposedFront: nil,
                proposedBack: nil,
                lintProblems: [],
                cardChangedSinceProposal: false,
                hasEffectiveChanges: false,
                isAdditionsOnly: true
            )
        }

        let num = card.courseOrder.map { "#\($0)" } ?? "Card"
        let header = "\(num) · \(shortPreview(card.front))"
        var changes: [AIMutationFieldChange] = []

        // Cross-course transfer
        let destCourseID = context.resolveCourseID(id: m.targetCourseID, name: m.targetCourseName)
        if let destCourseID, destCourseID != card.courseID {
            let destCount = context.cards.filter { $0.courseID == destCourseID && !$0.isDeleted }.count
            let slotStr = m.courseOrder.map { "#\($0)" } ?? "#\(destCount + 1)"
            changes.append(.init(
                field: "Course Deck",
                before: context.courseName(for: card.courseID),
                after: "\(context.courseName(for: destCourseID)) (\(slotStr))",
                tone: .warning
            ))
        }

        // Ordering within course
        if m.courseOrder != nil || m.moveBeforeCardID != nil || m.moveAfterCardID != nil {
            let targetCourse = destCourseID ?? card.courseID
            if let posChange = describeMove(m, card: card, targetCourseID: targetCourse, context: context) {
                changes.append(posChange)
            }
        }

        // Kind / Label
        if let newLabel = m.label, newLabel != card.label {
            changes.append(.init(field: "Kind / Label", before: labelDisplay(card.label), after: labelDisplay(newLabel), tone: .neutral))
        }

        // Lecture & Source
        let lectureChanged = (m.clearLecture && card.lecture != nil) || (m.lecture != nil && m.lecture != card.lecture)
        let sourceChanged = (m.clearSource && (card.source != nil || card.sourcePage != nil || card.section != nil))
            || (m.sourcePage != nil && m.sourcePage != card.sourcePage)
            || (m.section != nil && m.section != card.section)
            || (m.sourceDocument != nil)
        if lectureChanged || sourceChanged {
            let beforeDoc = card.source.flatMap { anchor in context.documents.first(where: { $0.id == anchor.documentID })?.title }
            let beforeStr = formatSource(lecture: card.lecture, doc: beforeDoc, page: card.sourcePage, section: card.section)
            let afterLecture = m.clearLecture ? nil : (m.lecture ?? card.lecture)
            let afterPage = m.clearSource ? nil : (m.sourcePage ?? card.sourcePage)
            let afterSection = m.clearSource ? nil : (m.section ?? card.section)
            let afterDoc: String?
            if m.clearSource {
                afterDoc = nil
            } else if let docQ = m.sourceDocument {
                afterDoc = context.resolveAnchor(courseID: destCourseID ?? card.courseID, documentQuery: docQ, page: afterPage, fallbackAnchor: card.source).docLabel ?? docQ
            } else {
                afterDoc = beforeDoc
            }
            let afterStr = formatSource(lecture: afterLecture, doc: afterDoc, page: afterPage, section: afterSection)
            if beforeStr != afterStr {
                changes.append(.init(field: "Lecture / Source", before: beforeStr, after: afterStr, tone: .neutral))
            }
        }

        // Tags
        let updatedTags = computeUpdatedTags(existing: card.tags, setTags: m.setTags, addTags: m.addTags, removeTags: m.removeTags)
        if updatedTags != card.tags {
            let oldLower = Set(card.tags.map { $0.lowercased() })
            let newLower = Set(updatedTags.map { $0.lowercased() })
            let removed = card.tags.filter { !newLower.contains($0.lowercased()) }
            let added = updatedTags.filter { !oldLower.contains($0.lowercased()) }
            var diffParts: [String] = []
            if !removed.isEmpty { diffParts.append("− " + removed.map { "#\($0)" }.joined(separator: ", ")) }
            if !added.isEmpty { diffParts.append("+ " + added.map { "#\($0)" }.joined(separator: ", ")) }
            let beforeTags = card.tags.isEmpty ? "None" : card.tags.map { "#\($0)" }.joined(separator: ", ")
            let afterTags = diffParts.isEmpty ? (updatedTags.isEmpty ? "None" : updatedTags.map { "#\($0)" }.joined(separator: ", ")) : diffParts.joined(separator: "   ")
            changes.append(.init(field: "Tags", before: beforeTags, after: afterTags, tone: .neutral))
        }

        // Star & Flag
        if let s = m.starred, s != card.starred {
            changes.append(.init(field: "Star", before: card.starred ? "★ Starred" : "☆", after: s ? "★ Starred" : "☆ Unstarred", tone: s ? .positive : .neutral))
        }
        if let f = m.flagged, f != card.flagged {
            changes.append(.init(field: "Flag", before: card.flagged ? "Flagged" : "Unflagged", after: f ? "Flagged" : "Unflagged", tone: f ? .warning : .neutral))
        }

        // Pool Tier
        let courseInit = context.masteryConfigs[card.courseID]?.isInitialised ?? false
        let currentTier = card.effectivePoolTier(courseIsInitialised: courseInit)
        if let newTier = m.poolTier, newTier != currentTier || card.poolTier != newTier {
            changes.append(.init(field: "Pool", before: poolDisplay(currentTier), after: poolDisplay(newTier), tone: newTier == .mainPool ? .positive : .neutral))
        }

        // Schedule & Pass State
        let scheduleState = context.masteryStates[card.id] ?? .empty
        let currentPass = max(1, context.masteryConfigs[card.courseID]?.currentPass ?? 1)
        let today = StudyDay.day(of: context.now, calendar: context.calendar)
        let isBuried = context.buriedCardIDs.contains(card.id)
        let beforeSched = isBuried
            ? "Skipped / hidden today"
            : formatScheduleState(scheduleState, currentPass: currentPass, today: today, calendar: context.calendar)
        if let days = m.spotRepeatDays {
            let due = today.adding(days: max(1, days), calendar: context.calendar)
            changes.append(.init(field: "Schedule", before: beforeSched, after: "Spot-repeat \(formatRelativeDay(due, today: today, calendar: context.calendar))", tone: .positive))
        } else if let due = m.spotRepeatDate {
            changes.append(.init(field: "Schedule", before: beforeSched, after: "Spot-repeat \(formatRelativeDay(due, today: today, calendar: context.calendar))", tone: .positive))
        } else if let rb = m.repeatBefore {
            changes.append(.init(field: "Schedule", before: beforeSched, after: "\(rb.reps)× reviews before \(formatDate(rb.target))", tone: .positive))
        } else if m.clearSpotRepeat {
            changes.append(.init(field: "Schedule", before: beforeSched, after: "Spot-repeat cleared", tone: .neutral))
        }
        if let pc = m.passClearance {
            switch pc {
            case .clear:
                changes.append(.init(field: "Pass State", before: beforeSched, after: "Cleared for Pass \(currentPass) ✓", tone: .positive))
            case .unclear:
                changes.append(.init(field: "Pass State", before: beforeSched, after: "Back in Pass \(currentPass) (uncleared)", tone: .warning))
            }
        }

        // Content Diff & Lint
        let frontDiff = m.front.map { TextDiff.evaluate(original: card.front, proposed: $0) }
        let backDiff = m.back.map { TextDiff.evaluate(original: card.back, proposed: $0) }
        let frontChanged = frontDiff.map { !$0.isUnchanged } ?? false
        let backChanged = backDiff.map { !$0.isUnchanged } ?? false
        var lint: [String] = []
        if frontChanged, let f = m.front { lint += CardText.lint(f, field: .front).map(\.message) }
        if backChanged, let b = m.back { lint += CardText.lint(b, field: .back).map(\.message) }
        let changedSince = (m.originalFront != nil && m.originalFront != card.front) || (m.originalBack != nil && m.originalBack != card.back)
        let isAdditionsOnly = [frontDiff, backDiff].allSatisfy { $0?.additionsOnly ?? true }
        let hasEffective = frontChanged || backChanged || !changes.isEmpty

        let badge: String
        if !hasEffective {
            badge = "No change"
        } else if !frontChanged && !backChanged {
            badge = "Metadata"
        } else if isAdditionsOnly {
            badge = "✓ Additions only"
        } else {
            let rem = (frontDiff?.removedCount ?? 0) + (backDiff?.removedCount ?? 0)
            let add = (frontDiff?.addedCount ?? 0) + (backDiff?.addedCount ?? 0)
            badge = "✎ Rewrites wording (-\(rem) / +\(add) chars)"
        }

        return AIMutationItemReport(
            id: m.id,
            mutation: m,
            header: header,
            actionBadge: badge,
            reason: m.reason,
            fieldChanges: changes,
            frontDiff: frontChanged ? frontDiff : nil,
            backDiff: backChanged ? backDiff : nil,
            proposedFront: frontChanged ? m.front : nil,
            proposedBack: backChanged ? m.back : nil,
            lintProblems: lint,
            cardChangedSinceProposal: changedSince,
            hasEffectiveChanges: hasEffective,
            isAdditionsOnly: isAdditionsOnly
        )
    }

    // MARK: Pure Execution & Atomic Undo

    static func execute(_ batch: AIMutationBatch, context: AIMutationContext) -> AIMutationExecutionResult {
        var workingCards = context.cards
        let originalByID = Dictionary(context.cards.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var workingConfigs = context.masteryConfigs
        var priorConfigSnapshots: [UUID: CourseMasteryConfig?] = [:]
        var workingSettings: LibrarySettings? = nil
        var priorSettings: LibrarySettings? = nil
        var createdIDs: [UUID] = []
        var deletedIDs: [UUID] = []
        var reviewEntries: [ReviewEntry] = []
        var cardIDsToUnbury = Set<UUID>()
        var courseIDsToUnbury = Set<UUID>()
        var affectedCourses = Set<UUID>()
        var explicitPoolTierCardIDs = Set<UUID>()
        var coursesToInitialise = Set<UUID>()
        var appliedCount = 0

        let today = StudyDay.day(of: context.now, calendar: context.calendar)

        func snapshotConfig(for courseID: UUID) {
            if priorConfigSnapshots[courseID] == nil {
                priorConfigSnapshots[courseID] = context.masteryConfigs[courseID]
            }
        }

        for m in batch.mutations {
            switch m.action {
            case .create:
                let front = (m.front ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !front.isEmpty else { continue }
                let targetCourse = context.resolveCourseID(id: m.targetCourseID ?? m.courseID, name: m.targetCourseName) ?? context.defaultCourseID
                guard let targetCourse else { continue }
                var newCard = Card.new(
                    courseID: targetCourse,
                    front: front,
                    back: m.back ?? "",
                    origin: CardOrigin(kind: .claude, jobID: nil, threadID: batch.sourceThreadID),
                    now: context.now
                )
                if let label = m.label { newCard.label = label }
                let tags = cleanedTags(m.setTags ?? m.addTags)
                newCard.tags = tags
                newCard.lecture = m.lecture
                newCard.sourcePage = m.sourcePage
                newCard.section = m.section
                if m.sourceDocument != nil || m.sourcePage != nil {
                    newCard.source = context.resolveAnchor(courseID: targetCourse, documentQuery: m.sourceDocument, page: m.sourcePage, fallbackAnchor: nil).anchor
                }
                if let starred = m.starred { newCard.starred = starred }
                if let flagged = m.flagged { newCard.flagged = flagged }
                let tier = m.poolTier ?? .mainPool
                newCard.setPoolTier(tier, now: context.now)
                explicitPoolTierCardIDs.insert(newCard.id)

                insertCard(&workingCards, newCard: newCard, courseID: targetCourse, order: m.courseOrder, afterID: m.insertAfterCardID, beforeID: m.insertBeforeCardID)
                createdIDs.append(newCard.id)
                affectedCourses.insert(targetCourse)
                appliedCount += 1

            case .delete:
                guard let cid = m.cardID, let idx = workingCards.firstIndex(where: { $0.id == cid && !$0.isDeleted }) else { continue }
                let courseID = workingCards[idx].courseID
                workingCards[idx] = CardTrash.deleted(workingCards[idx], at: context.now)
                renumberCourse(&workingCards, courseID: courseID)
                deletedIDs.append(cid)
                affectedCourses.insert(courseID)
                appliedCount += 1

            case .deck:
                if m.applyGlobally {
                    if priorSettings == nil { priorSettings = context.settings }
                    var s = workingSettings ?? context.settings
                    if let tp = m.targetPasses { s.defaultTargetPasses = min(max(tp, 1), 20) }
                    if let td = m.targetDate { s.examTargetDate = td }
                    s.updatedAt = context.now
                    workingSettings = s
                    appliedCount += 1
                } else if let cid = m.courseID ?? context.defaultCourseID {
                    snapshotConfig(for: cid)
                    var cfg = workingConfigs[cid] ?? CourseMasteryConfig()
                    if let tp = m.targetPasses { cfg.targetPasses = min(max(tp, 1), 20) }
                    if let td = m.targetDate { cfg.targetDate = td }
                    if let mi = m.markInitialised {
                        cfg.initialisedAt = mi ? (cfg.initialisedAt ?? context.now) : nil
                        if mi { coursesToInitialise.insert(cid) }
                    }
                    if m.resetPasses {
                        cfg.epoch += 1
                        cfg.currentPass = max(1, m.currentPass ?? 1)
                        courseIDsToUnbury.insert(cid)
                    } else if m.resetCurrentPass {
                        let targetPass = max(1, m.currentPass ?? cfg.currentPass)
                        cfg.currentPass = targetPass
                        let epoch = max(1, cfg.epoch)
                        for card in workingCards where card.courseID == cid && !card.isDeleted {
                            let ms = context.masteryStates[card.id] ?? .empty
                            if ms.clearedThroughPass >= targetPass {
                                reviewEntries.append(ExamMastery.unclearPassEntry(
                                    cardID: card.id,
                                    epoch: epoch,
                                    pass: targetPass,
                                    source: "antigravity",
                                    at: context.now
                                ))
                            }
                        }
                        courseIDsToUnbury.insert(cid)
                    } else if let cp = m.currentPass {
                        cfg.currentPass = max(1, cp)
                    }
                    cfg.updatedAt = context.now
                    workingConfigs[cid] = cfg
                    affectedCourses.insert(cid)
                    appliedCount += 1
                }

            case .edit:
                guard let cid = m.cardID, let idx = workingCards.firstIndex(where: { $0.id == cid && !$0.isDeleted }) else { continue }
                var card = workingCards[idx]
                let oldCourseID = card.courseID
                var didChangeCard = false

                // Content
                let newFront = m.front ?? card.front
                let newBack = m.back ?? card.back
                if newFront != card.front || newBack != card.back {
                    let note = "[proposal:\(m.id)]" + (m.reason.map { " \($0)" } ?? "")
                    card.edit(front: newFront, back: newBack, by: .claude, note: note, now: context.now)
                    if let tid = batch.sourceThreadID { card.origin.threadID = tid }
                    didChangeCard = true
                }

                // Label
                if let label = m.label, label != card.label {
                    card.label = label
                    didChangeCard = true
                }

                // Tags
                let nextTags = computeUpdatedTags(existing: card.tags, setTags: m.setTags, addTags: m.addTags, removeTags: m.removeTags)
                if nextTags != card.tags {
                    card.tags = nextTags
                    didChangeCard = true
                }

                // Lecture & Source
                if m.clearLecture && card.lecture != nil {
                    card.lecture = nil
                    didChangeCard = true
                } else if let lec = m.lecture, lec != card.lecture {
                    card.lecture = lec
                    didChangeCard = true
                }
                if m.clearSource {
                    if card.source != nil || card.sourcePage != nil || card.section != nil {
                        card.source = nil
                        card.sourcePage = nil
                        card.section = nil
                        didChangeCard = true
                    }
                } else {
                    if let sp = m.sourcePage, sp != card.sourcePage {
                        card.sourcePage = sp
                        didChangeCard = true
                    }
                    if let sec = m.section, sec != card.section {
                        card.section = sec
                        didChangeCard = true
                    }
                    if m.sourceDocument != nil || m.sourcePage != nil {
                        let resolved = context.resolveAnchor(courseID: card.courseID, documentQuery: m.sourceDocument, page: card.sourcePage, fallbackAnchor: card.source).anchor
                        if resolved != card.source {
                            card.source = resolved
                            didChangeCard = true
                        }
                    }
                }

                // Star & Flag
                if let s = m.starred, s != card.starred {
                    card.starred = s
                    didChangeCard = true
                }
                if let f = m.flagged, f != card.flagged {
                    card.flagged = f
                    didChangeCard = true
                }

                // Pool Tier
                if let tier = m.poolTier {
                    card.setPoolTier(tier, now: context.now)
                    explicitPoolTierCardIDs.insert(card.id)
                    didChangeCard = true
                }

                // Schedule & Pass State (append-only review log entries)
                let cfg = workingConfigs[card.courseID] ?? CourseMasteryConfig()
                let epoch = max(1, cfg.epoch)
                let currentPass = max(1, cfg.currentPass)
                var didChangeSchedule = false

                if let days = m.spotRepeatDays {
                    let d = max(1, days)
                    let due = today.adding(days: d, calendar: context.calendar)
                    reviewEntries.append(ExamMastery.spotRepeatEntry(
                        cardID: card.id, epoch: epoch, pass: currentPass, intervalDays: d, dueDay: due,
                        ms: 0, session: nil, source: "antigravity", at: context.now
                    ))
                    cardIDsToUnbury.insert(card.id)
                    didChangeSchedule = true
                } else if let due = m.spotRepeatDate {
                    let d = max(1, today.days(to: due, calendar: context.calendar))
                    reviewEntries.append(ExamMastery.spotRepeatEntry(
                        cardID: card.id, epoch: epoch, pass: currentPass, intervalDays: d, dueDay: due,
                        ms: 0, session: nil, source: "antigravity", at: context.now
                    ))
                    cardIDsToUnbury.insert(card.id)
                    didChangeSchedule = true
                } else if let rb = m.repeatBefore {
                    let dates = DeckAssistant.repeatDays(from: today, to: rb.target, reps: rb.reps, calendar: context.calendar)
                    if !dates.isEmpty {
                        card.repeatDates = dates
                        didChangeCard = true
                        let firstDue = StudyDay.day(of: dates[0], calendar: context.calendar)
                        let d = max(1, today.days(to: firstDue, calendar: context.calendar))
                        reviewEntries.append(ExamMastery.spotRepeatEntry(
                            cardID: card.id, epoch: epoch, pass: currentPass, intervalDays: d, dueDay: firstDue,
                            ms: 0, session: nil, source: "antigravity", at: context.now
                        ))
                        cardIDsToUnbury.insert(card.id)
                        didChangeSchedule = true
                    }
                } else if m.clearSpotRepeat {
                    if card.repeatDates != nil {
                        card.repeatDates = nil
                        didChangeCard = true
                    }
                    reviewEntries.append(ExamMastery.clearSpotRepeatEntry(
                        cardID: card.id, epoch: epoch, source: "antigravity", at: context.now
                    ))
                    didChangeSchedule = true
                }

                if let pc = m.passClearance {
                    switch pc {
                    case .clear:
                        reviewEntries.append(ExamMastery.clearPassEntry(
                            cardID: card.id, epoch: epoch, pass: currentPass, ms: 0, session: nil, source: "antigravity", at: context.now
                        ))
                    case .unclear:
                        reviewEntries.append(ExamMastery.unclearPassEntry(
                            cardID: card.id, epoch: epoch, pass: currentPass, source: "antigravity", at: context.now
                        ))
                        cardIDsToUnbury.insert(card.id)
                    }
                    didChangeSchedule = true
                }

                if didChangeCard {
                    card.updatedAt = context.now
                }
                workingCards[idx] = card

                // Cross-course transfer + Ordering
                let destCourseID = context.resolveCourseID(id: m.targetCourseID, name: m.targetCourseName)
                let movedCourse = destCourseID != nil && destCourseID != oldCourseID
                if movedCourse, let dest = destCourseID {
                    workingCards[idx].courseID = dest
                    workingCards[idx].courseOrder = nil
                    workingCards[idx].updatedAt = context.now
                    moveCard(&workingCards, cardID: card.id, in: dest, order: m.courseOrder, beforeID: m.moveBeforeCardID, afterID: m.moveAfterCardID)
                    renumberCourse(&workingCards, courseID: oldCourseID)
                    affectedCourses.insert(oldCourseID)
                    affectedCourses.insert(dest)
                    didChangeCard = true
                } else if m.courseOrder != nil || m.moveBeforeCardID != nil || m.moveAfterCardID != nil {
                    moveCard(&workingCards, cardID: card.id, in: oldCourseID, order: m.courseOrder, beforeID: m.moveBeforeCardID, afterID: m.moveAfterCardID)
                    affectedCourses.insert(oldCourseID)
                    didChangeCard = true
                } else if didChangeCard {
                    affectedCourses.insert(oldCourseID)
                }

                if didChangeCard || didChangeSchedule {
                    appliedCount += 1
                }
            }
        }

        // If a deck mutation marked a course initialised, assign pool tiers to any remaining uninitialised cards
        // in that course that weren't explicitly assigned a pool tier in the same batch.
        for courseID in coursesToInitialise {
            for i in workingCards.indices where workingCards[i].courseID == courseID && !workingCards[i].isDeleted {
                guard !explicitPoolTierCardIDs.contains(workingCards[i].id) else { continue }
                if workingCards[i].poolTier == nil || workingCards[i].poolTier == .uninitialised {
                    let tier: CardPoolTier = workingCards[i].suspended ? .fullCourseOnly : .mainPool
                    workingCards[i].setPoolTier(tier, now: context.now)
                    affectedCourses.insert(courseID)
                }
            }
        }

        // Collect all changed or newly created cards and exact prior snapshots for atomic undo.
        let createdSet = Set(createdIDs)
        var changedCards: [Card] = []
        var priorCards: [Card] = []
        for card in workingCards {
            if createdSet.contains(card.id) {
                changedCards.append(card)
            } else if let prior = originalByID[card.id], prior != card {
                changedCards.append(card)
                priorCards.append(prior)
            }
        }

        var updatedConfigsOut: [UUID: CourseMasteryConfig] = [:]
        var configSnapshotsOut: [AIMutationUndoSnapshot.CourseConfigSnapshot] = []
        for (cid, priorCfg) in priorConfigSnapshots {
            if let nextCfg = workingConfigs[cid], nextCfg != priorCfg {
                updatedConfigsOut[cid] = nextCfg
                configSnapshotsOut.append(.init(courseID: cid, config: priorCfg))
            }
        }

        let snapshot = AIMutationUndoSnapshot(
            priorCards: priorCards,
            createdCardIDs: createdIDs,
            priorMasteryConfigs: configSnapshotsOut,
            priorSettings: priorSettings,
            appendedReviewEntries: reviewEntries,
            affectedCourseIDs: Array(affectedCourses)
        )

        return AIMutationExecutionResult(
            updatedCards: changedCards,
            createdCardIDs: createdIDs,
            deletedCardIDs: deletedIDs,
            updatedMasteryConfigs: updatedConfigsOut,
            updatedSettings: workingSettings,
            appendedReviewEntries: reviewEntries,
            cardIDsToUnbury: cardIDsToUnbury,
            courseIDsToUnbury: courseIDsToUnbury,
            affectedCourseIDs: affectedCourses,
            undoSnapshot: snapshot,
            appliedCount: appliedCount
        )
    }

    static func undo(_ snapshot: AIMutationUndoSnapshot, now: Date = Date()) -> AIMutationUndoResult {
        var configs: [UUID: CourseMasteryConfig?] = [:]
        for item in snapshot.priorMasteryConfigs {
            configs[item.courseID] = item.config
        }
        let undoEntries = snapshot.appendedReviewEntries.map { ReviewEntry.undo(of: $0, at: now) }
        return AIMutationUndoResult(
            cardsToRestore: snapshot.priorCards,
            cardIDsToPurge: snapshot.createdCardIDs,
            masteryConfigsToRestore: configs,
            settingsToRestore: snapshot.priorSettings,
            undoReviewEntries: undoEntries
        )
    }

    // MARK: Ordering Helpers

    private static func orderedLiveIndices(in cards: [Card], courseID: UUID) -> [Int] {
        cards.indices.filter { cards[$0].courseID == courseID && !cards[$0].isDeleted }
            .sorted { a, b in
                let ca = cards[a], cb = cards[b]
                let oa = ca.courseOrder ?? Int.max, ob = cb.courseOrder ?? Int.max
                if oa != ob { return oa < ob }
                if ca.createdAt != cb.createdAt { return ca.createdAt < cb.createdAt }
                return a < b
            }
    }

    private static func renumberCourse(_ cards: inout [Card], courseID: UUID) {
        let indices = orderedLiveIndices(in: cards, courseID: courseID)
        for (offset, idx) in indices.enumerated() {
            if cards[idx].courseOrder != offset + 1 {
                cards[idx].courseOrder = offset + 1
            }
        }
    }

    private static func insertCard(
        _ cards: inout [Card],
        newCard: Card,
        courseID: UUID,
        order: Int?,
        afterID: UUID?,
        beforeID: UUID?
    ) {
        var seq = orderedLiveIndices(in: cards, courseID: courseID).map { cards[$0] }
        let insertIdx: Int
        if let afterID, let at = seq.firstIndex(where: { $0.id == afterID }) {
            insertIdx = at + 1
        } else if let beforeID, let at = seq.firstIndex(where: { $0.id == beforeID }) {
            insertIdx = at
        } else if let order {
            insertIdx = min(max(order - 1, 0), seq.count)
        } else {
            insertIdx = seq.count
        }
        seq.insert(newCard, at: insertIdx)
        cards.append(newCard)
        let byID = Dictionary(uniqueKeysWithValues: seq.enumerated().map { ($0.element.id, $0.offset + 1) })
        for i in cards.indices where cards[i].courseID == courseID && !cards[i].isDeleted {
            if let num = byID[cards[i].id] {
                cards[i].courseOrder = num
            }
        }
    }

    private static func moveCard(
        _ cards: inout [Card],
        cardID: UUID,
        in courseID: UUID,
        order: Int?,
        beforeID: UUID?,
        afterID: UUID?
    ) {
        var seq = orderedLiveIndices(in: cards, courseID: courseID).map { cards[$0] }
        guard let currentPos = seq.firstIndex(where: { $0.id == cardID }) else { return }
        let moving = seq.remove(at: currentPos)
        let targetIdx: Int
        if let beforeID, let at = seq.firstIndex(where: { $0.id == beforeID }) {
            targetIdx = at
        } else if let afterID, let at = seq.firstIndex(where: { $0.id == afterID }) {
            targetIdx = at + 1
        } else if let order {
            targetIdx = min(max(order - 1, 0), seq.count)
        } else {
            targetIdx = seq.count
        }
        seq.insert(moving, at: targetIdx)
        let byID = Dictionary(uniqueKeysWithValues: seq.enumerated().map { ($0.element.id, $0.offset + 1) })
        for i in cards.indices where cards[i].courseID == courseID && !cards[i].isDeleted {
            if let num = byID[cards[i].id] {
                cards[i].courseOrder = num
            }
        }
    }

    // MARK: Formatting Helpers

    private static func cleanedTags(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for t in raw {
            let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty, seen.insert(clean.lowercased()).inserted {
                out.append(clean)
            }
        }
        return out
    }

    private static func computeUpdatedTags(existing: [String], setTags: [String]?, addTags: [String], removeTags: [String]) -> [String] {
        var result = setTags.map(cleanedTags) ?? existing
        if !removeTags.isEmpty {
            let toRemove = Set(removeTags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            result.removeAll { toRemove.contains($0.lowercased()) }
        }
        if !addTags.isEmpty {
            var seen = Set(result.map { $0.lowercased() })
            for raw in addTags {
                let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty, seen.insert(clean.lowercased()).inserted {
                    result.append(clean)
                }
            }
        }
        return result
    }

    private static func describeCreatePlacement(_ m: AIMutation, targetCourseID: UUID?, context: AIMutationContext) -> String {
        guard let targetCourseID else { return "End of deck" }
        let seq = orderedLiveIndices(in: context.cards, courseID: targetCourseID).map { context.cards[$0] }
        if let afterID = m.insertAfterCardID, let idx = seq.firstIndex(where: { $0.id == afterID }) {
            let anchorNum = seq[idx].courseOrder ?? (idx + 1)
            return "#\(anchorNum + 1) (right after #\(anchorNum))"
        }
        if let beforeID = m.insertBeforeCardID, let idx = seq.firstIndex(where: { $0.id == beforeID }) {
            let anchorNum = seq[idx].courseOrder ?? (idx + 1)
            return "#\(anchorNum) (right before #\(anchorNum))"
        }
        if let order = m.courseOrder {
            let clamped = min(max(order, 1), seq.count + 1)
            return "#\(clamped)"
        }
        return "#\(seq.count + 1)"
    }

    private static func describeMove(_ m: AIMutation, card: Card, targetCourseID: UUID, context: AIMutationContext) -> AIMutationFieldChange? {
        let seq = orderedLiveIndices(in: context.cards, courseID: targetCourseID).map { context.cards[$0] }
        let oldNum = card.courseOrder
        var without = seq.filter { $0.id != card.id }
        let targetIdx: Int
        let anchorNote: String?
        if let beforeID = m.moveBeforeCardID, let at = without.firstIndex(where: { $0.id == beforeID }) {
            targetIdx = at
            let num = without[at].courseOrder ?? (at + 1)
            anchorNote = "before #\(num)"
        } else if let afterID = m.moveAfterCardID, let at = without.firstIndex(where: { $0.id == afterID }) {
            targetIdx = at + 1
            let num = without[at].courseOrder ?? (at + 1)
            anchorNote = "after #\(num)"
        } else if let order = m.courseOrder {
            targetIdx = min(max(order - 1, 0), without.count)
            anchorNote = nil
        } else {
            return nil
        }
        let newNum = targetIdx + 1
        if targetCourseID == card.courseID && oldNum == newNum { return nil }
        without.insert(card, at: targetIdx)
        let beforeStr = oldNum.map { "#\($0)" } ?? "Unnumbered"
        var afterParts = ["#\(newNum)"]
        if let anchorNote { afterParts.append("(\(anchorNote))") }
        return AIMutationFieldChange(field: "Position", before: beforeStr, after: afterParts.joined(separator: " "), tone: .neutral)
    }

    private static func labelDisplay(_ label: CardLabel) -> String {
        switch label {
        case .definition: return "Definition (Bookwork)"
        case .theorem: return "Theorem (Bookwork)"
        case .practice: return "Practice (Rider)"
        case .synthesis: return "Synthesis"
        case .other: return "Other"
        }
    }

    private static func poolDisplay(_ tier: CardPoolTier) -> String {
        switch tier {
        case .uninitialised: return "Needs Init"
        case .mainPool: return "Main Pool"
        case .fullCourseOnly: return "Full-Course Only"
        }
    }

    private static func formatSource(lecture: Int?, doc: String?, page: Int?, section: String?) -> String {
        var parts: [String] = []
        if let lecture { parts.append("Lecture \(lecture)") }
        var loc: [String] = []
        if let doc, !doc.isEmpty { loc.append(doc) }
        if let page { loc.append("p. \(page)") }
        if let section, !section.isEmpty { loc.append("§\(section)") }
        if !loc.isEmpty {
            let joined = loc.joined(separator: ", ")
            if parts.isEmpty { parts.append(joined) } else { parts.append("(\(joined))") }
        }
        return parts.isEmpty ? "Unlinked" : parts.joined(separator: " ")
    }

    private static func formatScheduleState(_ s: CardMasterySchedule, currentPass: Int, today: CalendarDate, calendar: Calendar) -> String {
        if let due = s.spotRepeatDueDay {
            return "Spot-repeat \(formatRelativeDay(due, today: today, calendar: calendar))"
        }
        if s.clearedThroughPass >= currentPass {
            return "Cleared for Pass \(currentPass)"
        }
        return "Unseen in Pass \(currentPass)"
    }

    private static func formatRelativeDay(_ day: CalendarDate, today: CalendarDate, calendar: Calendar) -> String {
        let delta = today.days(to: day, calendar: calendar)
        if delta <= 0 { return "Today (\(formatDate(day)))" }
        if delta == 1 { return "Tomorrow (\(formatDate(day)))" }
        return "in \(delta)d (\(formatDate(day)))"
    }

    private static func formatDate(_ day: CalendarDate) -> String {
        let months = ["", "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let m = (day.month >= 1 && day.month <= 12) ? months[day.month] : "\(day.month)"
        return "\(day.day) \(m) \(day.year)"
    }

    private static func shortPreview(_ text: String, maxLen: Int = 72) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count > maxLen ? String(flat.prefix(maxLen)) + "…" : flat
    }
}
