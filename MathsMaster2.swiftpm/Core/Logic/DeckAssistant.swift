import Foundation

// v0.27: the pure logic behind Antigravity's deck assistant, sheet mining and "add to flashcards".
//
// Golden rule: nothing here runs until the owner taps Add / Apply on a previewed proposal, and nothing ever deletes a
// card or rewrites review history. Edits go through `Card.edit` (the old text is kept as a revision), schedule changes
// are appended as `reschedule` review-log lines (FSRS stability/difficulty are untouched) or stored as `repeatDates`,
// and pausing is the existing `suspended` flag (reversible with Resume).

enum DeckAssistant {
    // MARK: Payload for deck-chat

    /// Compact card metadata + text for the server (capped so a 2,000-card deck can't blow the request up).
    static func chatCards(
        _ cards: [Card],
        states: [UUID: CardSchedule],
        masteryStates: [UUID: CardMasterySchedule] = [:],
        masteryConfigs: [UUID: CourseMasteryConfig] = [:],
        limit: Int = 1200,
        maxText: Int = 600,
        calendar: Calendar = .current
    ) -> [VPSDeckChatCard] {
        cards.filter { !$0.isDeleted }
            .sorted { ($0.courseOrder ?? Int.max, $0.createdAt) < ($1.courseOrder ?? Int.max, $1.createdAt) }
            .prefix(limit)
            .map { card in
                let cfg = masteryConfigs[card.courseID]
                let isInit = cfg?.isInitialised ?? false
                let currentPass = max(1, cfg?.currentPass ?? 1)
                let ms = masteryStates[card.id] ?? .empty
                let fsrsState = states[card.id]
                let spotDue = ms.effectiveSpotDue(for: card, lastReview: fsrsState?.lastReview, calendar: calendar)
                return VPSDeckChatCard(
                    id: card.id.uuidString,
                    front: String(card.front.prefix(maxText)),
                    back: String(card.back.prefix(maxText)),
                    lectureNumber: card.lecture,
                    tags: card.tags,
                    dueDate: fsrsState?.due.map { CalendarDate($0, calendar: calendar).description },
                    suspended: card.suspended,
                    courseOrder: card.courseOrder,
                    poolTier: card.effectivePoolTier(courseIsInitialised: isInit).rawValue,
                    starred: card.starred,
                    flagged: card.flagged,
                    label: card.label.rawValue,
                    sourcePage: card.sourcePage,
                    section: card.section,
                    clearedCurrentPass: ms.clearedThroughPass >= currentPass,
                    spotRepeatDue: spotDue?.description
                )
            }
    }

    static func masteryContext(from summary: CourseMasterySummary) -> VPSDeckMasteryContext {
        VPSDeckMasteryContext(
            phase: summary.isInitialised ? "active" : "initialising",
            currentPass: summary.currentPass,
            targetPasses: summary.targetPasses,
            targetDate: summary.targetDate.description,
            mainPoolCount: summary.mainPoolCount,
            clearedInPassCount: summary.clearedInPassCount,
            fullCourseOnlyCount: summary.fullCourseOnlyCount,
            uninitialisedCount: summary.uninitialisedCount,
            dailyPace: summary.dailyPassTarget
        )
    }

    // MARK: New cards (from deck-chat, mined sheets and chats)

    /// Builds real cards from accepted proposals. Numbering (`courseOrder`) is assigned by `CardStore.saveMany`
    /// (sequential after the course's last card); existing cards are never touched. Cards whose front already exists are dropped.
    static func makeCards(courseID: UUID, proposals: [(front: String, back: String, tags: [String], lecture: Int?)],
                          existing: [Card], extraTags: [String] = [], now: Date = Date()) -> [Card] {
        makePlacedCards(courseID: courseID,
                        proposals: proposals.map { (front: $0.front, back: $0.back, tags: $0.tags, lecture: $0.lecture, courseOrder: nil, insertAfter: nil) },
                        existing: existing, extraTags: extraTags, now: now).map(\.card)
    }

    /// Like `makeCards`, but keeps each card's requested slot (`course_order` / `insert_after_card_id`) for `CourseOrder.insert`.
    static func makePlacedCards(courseID: UUID,
                                proposals: [(front: String, back: String, tags: [String], lecture: Int?, courseOrder: Int?, insertAfter: String?)],
                                existing: [Card], extraTags: [String] = [], now: Date = Date()) -> [CourseOrder.Placement] {
        var seen = Set(existing.filter { !$0.isDeleted }.map { InboxLogic.fingerprint(front: $0.front) })
        var out: [CourseOrder.Placement] = []
        for p in proposals {
            let front = p.front.trimmingCharacters(in: .whitespacesAndNewlines)
            let back = p.back.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !front.isEmpty, !back.isEmpty, seen.insert(InboxLogic.fingerprint(front: front)).inserted else { continue }
            var card = Card.new(courseID: courseID, front: front, back: back, origin: CardOrigin(kind: .claude), now: now)
            card.lecture = p.lecture
            var tags: [String] = []
            for t in p.tags + extraTags {
                let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty, !tags.contains(clean) { tags.append(clean) }
            }
            card.tags = tags
            out.append(CourseOrder.Placement(card: card, order: p.courseOrder.flatMap { $0 >= 1 ? $0 : nil }, insertAfter: p.insertAfter))
        }
        return out
    }

    // MARK: Reordering (v0.31)

    /// The cards whose `courseOrder` changes when `reorder` is applied (already renumbered 1…N per course).
    /// Text, tags and review history are untouched.
    static func applyReorder(_ reorder: VPSProposedReorder, cards: [Card]) -> [Card] {
        CourseOrder.move(reorder.moves.map { (cardID: $0.cardID, order: $0.courseOrder) }, in: cards)
    }

    // MARK: Edits

    /// The card with the proposed edit applied (old text kept in `revisions`; review history untouched), or nil when it
    /// doesn't apply: unknown card, deleted card, or nothing changes.
    static func applyEdit(_ edit: VPSProposedEdit, to card: Card, now: Date = Date()) -> Card? {
        guard !card.isDeleted, edit.cardID.lowercased() == card.id.uuidString.lowercased() else { return nil }
        let newFront = edit.newFront.isEmpty ? card.front : edit.newFront
        let newBack = edit.newBack.isEmpty ? card.back : edit.newBack
        guard newFront != card.front || newBack != card.back else { return nil }
        var updated = card
        updated.edit(front: newFront, back: newBack, by: .claude, note: edit.reason.isEmpty ? "Antigravity edit" : edit.reason, now: now)
        return updated
    }

    // MARK: Schedule

    struct ScheduleOutcome {
        /// Cards to store (suspend flag / repeat dates changed).
        var updatedCards: [Card] = []
        /// Review-log lines to append (`reschedule`; rating nil).
        var entries: [ReviewEntry] = []
        var paused = 0
        var resumed = 0
        var rescheduled = 0
        var planned = 0
        var skipped = 0

        var message: String {
            var parts: [String] = []
            if rescheduled > 0 { parts.append("rescheduled \(rescheduled)") }
            if planned > 0 { parts.append("planned extra reviews for \(planned)") }
            if paused > 0 { parts.append("paused \(paused)") }
            if resumed > 0 { parts.append("resumed \(resumed)") }
            if skipped > 0 { parts.append("skipped \(skipped)") }
            return parts.isEmpty ? "Nothing to change." : parts.joined(separator: ", ").capitalizedFirst + "."
        }
    }

    /// Turns an accepted `proposed_schedule` into card changes + log lines. FSRS stability/difficulty are never altered:
    /// - `set_due` on a learned card appends a `reschedule` line (due = that day); on a new card (or "today") it plans a review that day.
    /// - `repeat_before` plans `target_reps` reviews spread evenly from today to the day before `target_date` (`repeatDates`).
    /// - `pause` / `resume` flip `suspended`.
    static func applySchedule(_ actions: [VPSScheduleAction], cards: [Card], states: [UUID: CardSchedule],
                              now: Date = Date(), calendar: Calendar = .current) -> ScheduleOutcome {
        var out = ScheduleOutcome()
        let byID = Dictionary(cards.map { ($0.id.uuidString.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        let today = StudyDay.day(of: now, calendar: calendar)
        var working: [UUID: Card] = [:]
        var order: [UUID] = []
        func edit(_ card: Card, _ change: (inout Card) -> Void) {
            var c = working[card.id] ?? card
            change(&c)
            if working[card.id] == nil { order.append(card.id) }
            working[card.id] = c
        }
        for a in actions {
            guard let card = byID[a.cardID.lowercased()], !card.isDeleted else { out.skipped += 1; continue }
            let state = states[card.id] ?? .new
            switch a.action {
            case .pause:
                guard !(working[card.id] ?? card).suspended else { out.skipped += 1; continue }
                edit(card) { $0.suspended = true }; out.paused += 1
            case .resume:
                guard (working[card.id] ?? card).suspended else { out.skipped += 1; continue }
                edit(card) { $0.suspended = false }; out.resumed += 1
            case .setDue:
                guard let due = a.dueDate.flatMap({ CalendarDate(string: $0) }) else { out.skipped += 1; continue }
                let days = max(0, today.days(to: due, calendar: calendar))
                if !state.isNew && days > 0 {
                    out.entries.append(ReviewEntry(card: card.id, t: now, rating: nil, ms: 0, kind: .reschedule, source: "antigravity",
                                                   anki: AnkiRevlogInfo(intervalDays: days)))
                    out.rescheduled += 1
                    // A reschedule moves the due date; any older plan would now be misleading.
                    if card.repeatDates != nil { edit(card) { $0.repeatDates = nil } }
                } else {
                    let day = StudyDay.start(of: max(due, today), calendar: calendar)
                    edit(card) { $0.repeatDates = [day] }
                    out.planned += 1
                }
            case .repeatBefore:
                guard let target = a.targetDate.flatMap({ CalendarDate(string: $0) }) else { out.skipped += 1; continue }
                let dates = repeatDays(from: today, to: target, reps: a.targetReps ?? 2, calendar: calendar)
                guard !dates.isEmpty else { out.skipped += 1; continue }
                edit(card) { $0.repeatDates = dates }
                out.planned += 1
            case .fullCourseOnly:
                edit(card) { $0.setPoolTier(.fullCourseOnly, now: now) }; out.paused += 1
            case .mainPool:
                edit(card) { $0.setPoolTier(.mainPool, now: now) }; out.resumed += 1
            case .uninitialised:
                edit(card) { $0.setPoolTier(.uninitialised, now: now) }; out.resumed += 1
            case .clearPass:
                out.entries.append(ExamMastery.clearPassEntry(cardID: card.id, epoch: 1, pass: 1, ms: 0, session: nil, source: "antigravity", at: now))
                out.rescheduled += 1
            case .unclearPass:
                out.entries.append(ExamMastery.unclearPassEntry(cardID: card.id, epoch: 1, pass: 1, source: "antigravity", at: now))
                out.rescheduled += 1
            case .clearSpotRepeat:
                if card.repeatDates != nil { edit(card) { $0.repeatDates = nil } }
                out.entries.append(ExamMastery.clearSpotRepeatEntry(cardID: card.id, epoch: 1, source: "antigravity", at: now))
                out.rescheduled += 1
            case .star:
                edit(card) { $0.starred = true }; out.rescheduled += 1
            case .unstar:
                edit(card) { $0.starred = false }; out.rescheduled += 1
            }
        }
        out.updatedCards = order.compactMap { working[$0] }
        return out
    }

    /// `reps` study-day starts spread evenly between `today` and the day before `target` (always at least today; deduplicated).
    static func repeatDays(from today: CalendarDate, to target: CalendarDate, reps: Int, calendar: Calendar = .current) -> [Date] {
        let n = min(max(reps, 1), 10)
        let span = max(today.days(to: target, calendar: calendar), 0)
        var offsets: [Int] = []
        if span <= 1 {
            offsets = [0]
        } else {
            for i in 1...n {
                let o = Int((Double(span) * Double(i) / Double(n + 1)).rounded())
                offsets.append(min(max(o, 0), span - 1))
            }
        }
        var seen = Set<Int>()
        return offsets.filter { seen.insert($0).inserted }.sorted()
            .map { StudyDay.start(of: today.adding(days: $0, calendar: calendar), calendar: calendar) }
    }

    /// Cards currently paused, so the deck header can offer "Resume paused cards".
    static func pausedCards(_ cards: [Card]) -> [Card] { cards.filter { !$0.isDeleted && $0.suspended } }

    // MARK: Upcoming events payload

    static func chatEvents(_ events: [ScheduleEvent], from now: Date, limit: Int = 40, calendar: Calendar = .current) -> [VPSDeckChatEvent] {
        events.filter { $0.start >= now.addingTimeInterval(-86_400) && ($0.kind == .supervision || $0.kind == .exam) }
            .sorted { $0.start < $1.start }
            .prefix(limit)
            .map { VPSDeckChatEvent(title: $0.title, date: CalendarDate($0.start, calendar: calendar).description, kind: $0.kind.rawValue) }
    }

    // MARK: Example-sheet question text

    /// The text of each detected question, cut from PDF lines by the layout's bands (so a question's text never mixes in the next one).
    /// Questions with no extractable text are omitted.
    static func questionTexts(layout: SheetLayout, pages: [SheetPageText]) -> [(number: String, text: String)] {
        var result: [(String, String)] = []
        for band in layout.resolvedBands.sorted(by: { $0.number < $1.number }) {
            var parts: [String] = []
            for region in band.regions where region.page >= 0 && region.page < pages.count {
                let lines = pages[region.page].lines.filter { line in
                    let mid = line.y + line.height / 2
                    return mid >= region.rect.y && mid <= region.rect.y + region.rect.height
                }
                .sorted { ($0.y, $0.x) < ($1.y, $1.x) }
                parts.append(lines.map(\.text).joined(separator: "\n"))
            }
            let text = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let label = band.label?.trimmingCharacters(in: .whitespaces)
            result.append(((label?.isEmpty == false ? label! : String(band.number)), String(text.prefix(6000))))
        }
        return result
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
