import Foundation
import Testing
@testable import MathsMasterCore

@Suite struct V036MasteryAndChatFixesTests {
    static var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    static func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 10) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func makeCard(
        id: UUID = UUID(),
        courseID: UUID,
        order: Int,
        poolTier: CardPoolTier? = .mainPool
    ) -> Card {
        var c = Card(
            id: id,
            courseID: courseID,
            front: "Statement #\(order)",
            back: "Proof #\(order)",
            label: .theorem,
            courseOrder: order,
            poolTier: poolTier,
            origin: CardOrigin(kind: .you),
            createdAt: Self.utcDate(2026, 12, 1),
            updatedAt: Self.utcDate(2026, 12, 1)
        )
        c.suspended = false
        return c
    }

    // MARK: 1. Today Mastery Counter Matches Daily Queue

    @Test func todayCountsExcludeUninitialisedCoursesAndMatchTodayQueue() {
        let activeCourse = UUID()
        let uninitCourse = UUID()
        let now = Self.utcDate(2027, 1, 1)
        let today = StudyDay.day(of: now, calendar: Self.utcCalendar)

        // Active Phase 2 course: 2 cards in Main Pool (1 spot-repeat due today, 1 unseen), target Apr 15.
        let a1 = makeCard(courseID: activeCourse, order: 1, poolTier: .mainPool)
        let a2 = makeCard(courseID: activeCourse, order: 2, poolTier: .mainPool)
        let activeConfig = CourseMasteryConfig(
            initialisedAt: Self.utcDate(2026, 12, 20),
            targetPasses: 3,
            targetDate: CalendarDate(year: 2027, month: 4, day: 15),
            currentPass: 1
        )
        var masteryStates: [UUID: CardMasterySchedule] = [:]
        masteryStates[a1.id] = CardMasterySchedule(spotRepeatDueDay: today, spotRepeatOriginPass: 1)

        // Uninitialised course with 25 legacy cards — must NOT inflate Today counts!
        let uninitCards = (1...25).map { makeCard(courseID: uninitCourse, order: $0, poolTier: nil) }
        let uninitConfig = CourseMasteryConfig(initialisedAt: nil)

        let allCards = [a1, a2] + uninitCards

        let activeSummary = ExamMastery.evaluate(
            courseID: activeCourse,
            cards: allCards,
            masteryStates: masteryStates,
            config: activeConfig,
            now: now,
            calendar: Self.utcCalendar
        )
        let uninitSummary = ExamMastery.evaluate(
            courseID: uninitCourse,
            cards: allCards,
            masteryStates: masteryStates,
            config: uninitConfig,
            now: now,
            calendar: Self.utcCalendar
        )

        let counts = ExamMastery.todayCounts(from: [activeSummary, uninitSummary])
        let combinedTodayQueue = activeSummary.todayQueue + uninitSummary.todayQueue

        #expect(uninitSummary.todayQueue.isEmpty)
        #expect(counts.total == combinedTodayQueue.count)
        #expect(counts.total == activeSummary.todayQueue.count)
        #expect(counts.spotRepeatsDue == 1)
        #expect(counts.spotRepeatsDue + counts.dailyPassQuota == counts.total)
        #expect(counts.activeCourseCount == 1)
        #expect(counts.uninitialisedCourseCount == 1)

        // Future day spot-repeat count only counts initialised Main Pool cards.
        let tomorrow = today.adding(days: 1, calendar: Self.utcCalendar)
        masteryStates[a2.id] = CardMasterySchedule(spotRepeatDueDay: tomorrow, spotRepeatOriginPass: 1)
        masteryStates[uninitCards[0].id] = CardMasterySchedule(spotRepeatDueDay: tomorrow, spotRepeatOriginPass: 1)
        let futureCount = ExamMastery.scheduledSpotRepeatCount(
            on: tomorrow,
            cards: allCards,
            masteryStates: masteryStates,
            masteryConfigs: [activeCourse: activeConfig, uninitCourse: uninitConfig],
            calendar: Self.utcCalendar
        )
        #expect(futureCount == 1)
    }

    // MARK: 2. Skip Never Marks Cards Done or Removes Them from Pass

    @Test func skipCardForNowMovesToEndWithoutCompletingOrDroppingFromQueue() {
        let courseID = UUID()
        let c1 = makeCard(courseID: courseID, order: 1)
        let c2 = makeCard(courseID: courseID, order: 2)
        let c3 = makeCard(courseID: courseID, order: 3)

        let skipped = ExamMastery.skipCardForNow(queue: [c1, c2, c3], at: 0)
        #expect(skipped.movedToEnd == true)
        #expect(skipped.queue.map(\.id) == [c2.id, c3.id, c1.id])

        // Skipping the last remaining card does not loop infinitely and keeps the card untouched.
        let skippedLast = ExamMastery.skipCardForNow(queue: [c1, c2, c3], at: 2)
        #expect(skippedLast.movedToEnd == false)
        #expect(skippedLast.queue.map(\.id) == [c1.id, c2.id, c3.id])

        // Verify pass state is completely unchanged (0 cleared, c1 still unseen in pass).
        let now = Self.utcDate(2027, 1, 1)
        let cfg = CourseMasteryConfig(initialisedAt: Self.utcDate(2026, 12, 20), targetPasses: 3, currentPass: 1)
        let summary = ExamMastery.evaluate(
            courseID: courseID,
            cards: [c1, c2, c3],
            masteryStates: [:],
            config: cfg,
            now: now,
            calendar: Self.utcCalendar
        )
        #expect(summary.clearedInPassCount == 0)
        #expect(summary.unseenInPass.map(\.id) == [c1.id, c2.id, c3.id])
    }

    // MARK: 3. AIMutationEngine Pass-Reset, Unmark & Unbury

    @Test func resetCurrentPassClearsPassMarkersPreservesHistoryAndUnburies() {
        let courseID = UUID()
        let c1 = makeCard(courseID: courseID, order: 1)
        let c2 = makeCard(courseID: courseID, order: 2)
        let c3 = makeCard(courseID: courseID, order: 3)
        let now = Self.utcDate(2027, 1, 1)

        // Pass 2 in progress: c1 & c2 cleared in Pass 2, c3 buried (skipped under v0.35).
        let cfg = CourseMasteryConfig(
            initialisedAt: Self.utcDate(2026, 12, 1),
            targetPasses: 3,
            currentPass: 2,
            epoch: 1
        )
        let masteryStates: [UUID: CardMasterySchedule] = [
            c1.id: CardMasterySchedule(clearedThroughPass: 2, lastClearedDay: StudyDay.day(of: now, calendar: Self.utcCalendar)),
            c2.id: CardMasterySchedule(clearedThroughPass: 2, lastClearedDay: StudyDay.day(of: now, calendar: Self.utcCalendar)),
            c3.id: CardMasterySchedule(clearedThroughPass: 1),
        ]

        let response = VPSDeckChatResponse(
            reply: "I'll reset Pass 2 back to card #1 while keeping your Pass 1 completion.",
            proposedDeckSettings: VPSProposedDeckSettings(
                summary: "Reset Pass 2 to #1",
                currentPass: 2,
                resetCurrentPass: true
            )
        )
        let batch = AIMutationEngine.normalize(deckResponse: response, defaultCourseID: courseID)
        let ctx = AIMutationContext(
            cards: [c1, c2, c3],
            masteryStates: masteryStates,
            masteryConfigs: [courseID: cfg],
            buriedCardIDs: [c3.id],
            courses: [AIMutationCourseInfo(id: courseID, name: "Methods")],
            defaultCourseID: courseID,
            now: now,
            calendar: Self.utcCalendar
        )

        let report = AIMutationEngine.describe(batch, context: ctx)
        #expect(report.items.count == 1)
        #expect(report.items[0].hasEffectiveChanges == true)
        #expect(report.items[0].fieldChanges.first?.field == "Current Pass")

        let exec = AIMutationEngine.execute(batch, context: ctx)
        #expect(exec.appliedCount == 1)
        #expect(exec.courseIDsToUnbury.contains(courseID))
        // Epoch must NOT be bumped (Pass 1 history preserved).
        #expect(exec.updatedMasteryConfigs[courseID]?.epoch ?? cfg.epoch == 1)
        // Both c1 and c2 get unclearPass entries for Pass 2.
        let unclearedIDs = Set(exec.appendedReviewEntries.map(\.card))
        #expect(unclearedIDs == Set([c1.id, c2.id]))

        // Replaying the unclear entries brings c1 & c2 back to clearedThroughPass == 1 (unseen in Pass 2).
        var replayed = masteryStates
        for entry in exec.appendedReviewEntries {
            replayed[entry.card] = ExamMastery.apply(entry, to: replayed[entry.card] ?? .empty, courseEpoch: 1, calendar: Self.utcCalendar)
        }
        #expect(replayed[c1.id]?.clearedThroughPass == 1)
        #expect(replayed[c2.id]?.clearedThroughPass == 1)

        // 1-tap Undo produces undo review entries for both unclearPass entries.
        let undoPlan = AIMutationEngine.undo(exec.undoSnapshot, now: now.addingTimeInterval(5))
        #expect(undoPlan.undoReviewEntries.count == 2)
    }

    @Test func unclearPassOnBuriedCardUnburiesAndIsEffective() {
        let courseID = UUID()
        let c1 = makeCard(courseID: courseID, order: 1)
        let now = Self.utcDate(2027, 1, 1)
        let cfg = CourseMasteryConfig(initialisedAt: Self.utcDate(2026, 12, 1), currentPass: 1)

        let json = JSONValue.object([
            "id": .string("p-unclear"),
            "action": .string("edit"),
            "cardId": .string(c1.id.uuidString),
            "passClearance": .string("unclear"),
            "reason": .string("Bring #1 back into Pass 1"),
        ])
        let proposal = CardProposal.from(json: json)
        #expect(proposal != nil)

        let batch = AIMutationEngine.normalize(proposals: [proposal!], defaultCardID: c1.id, defaultCourseID: courseID)
        let ctx = AIMutationContext(
            cards: [c1],
            masteryStates: [:],
            masteryConfigs: [courseID: cfg],
            buriedCardIDs: [c1.id],
            courses: [AIMutationCourseInfo(id: courseID, name: "Methods")],
            defaultCourseID: courseID,
            now: now,
            calendar: Self.utcCalendar
        )

        let report = AIMutationEngine.describe(batch, context: ctx)
        #expect(report.items[0].hasEffectiveChanges == true)
        #expect(report.items[0].fieldChanges.first?.before == "Skipped / hidden today")

        let exec = AIMutationEngine.execute(batch, context: ctx)
        #expect(exec.appliedCount == 1)
        #expect(exec.cardIDsToUnbury.contains(c1.id))
    }

    @Test func cardProposalDecodesResetCurrentPassFromSnakeAndCamelCase() {
        let snake = JSONValue.object([
            "id": .string("p-deck-snake"),
            "action": .string("deck"),
            "reset_current_pass": .bool(true),
            "reason": .string("Restart current pass"),
        ])
        let camel = JSONValue.object([
            "id": .string("p-deck-camel"),
            "action": .string("deck"),
            "resetCurrentPass": .bool(true),
            "reason": .string("Restart current pass"),
        ])
        #expect(CardProposal.from(json: snake)?.resetCurrentPass == true)
        #expect(CardProposal.from(json: camel)?.resetCurrentPass == true)
    }

    // MARK: 4. Deck Chat & Supervision Chat History Persistence

    @Test func deckChatHistoryRoundTripMergeAndClear() throws {
        let t1 = Self.utcDate(2027, 1, 1, 9)
        let t2 = Self.utcDate(2027, 1, 1, 10)
        let t3 = Self.utcDate(2027, 1, 1, 11)

        let userTurn = DeckChatTurn(role: "user", content: "Reset my Methods pass to #1", at: t1)
        let assistantID = UUID()
        let response = VPSDeckChatResponse(
            reply: "I can reset Pass 1 to #1.",
            proposedDeckSettings: VPSProposedDeckSettings(summary: "Reset Pass 1", resetCurrentPass: true)
        )
        let pendingAssistant = DeckChatTurn(id: assistantID, role: "assistant", content: response.reply, at: t2, response: response)
        let appliedAssistant = DeckChatTurn(
            id: assistantID,
            role: "assistant",
            content: response.reply,
            at: t2,
            response: response,
            proposalState: DeckChatProposalState(skippedIDs: [], appliedCount: 1, undone: false, undoSnapshot: nil)
        )

        let h1 = DeckChatHistory(updatedAt: t2, turns: [userTurn, pendingAssistant])
        let data = try JSONCoding.encode(h1)
        let decoded = try JSONCoding.decode(DeckChatHistory.self, from: data)
        #expect(decoded.turns.count == 2)
        #expect(decoded.turns[1].response?.proposedDeckSettings?.resetCurrentPass == true)

        // Merging conflict copy prefers the applied proposal state.
        let h2 = DeckChatHistory(updatedAt: t3, turns: [userTurn, appliedAssistant])
        let merged = DeckChatHistory.merge(h1, h2)
        #expect(merged.turns.count == 2)
        #expect(merged.turns[1].proposalState?.appliedCount == 1)

        // Zombie-proof clear drops older turns even when merged with a stale copy.
        let cleared = merged.cleared(at: t3)
        let afterStaleSync = DeckChatHistory.merge(cleared, h1)
        #expect(afterStaleSync.turns.isEmpty)
        #expect(afterStaleSync.clearedAt == t3)
    }

    @Test func supervisionChatHistoryRoundTripMergeAndClear() throws {
        let t1 = Self.utcDate(2027, 1, 1, 9)
        let t2 = Self.utcDate(2027, 1, 1, 10)
        let turnID = UUID()
        let resp = VPSScheduleApplyNaturalResponse(summary: "Moved Methods supo to Thu 4pm", operations: [])
        let pending = SupervisionChatTurn(id: turnID, instruction: "Move Methods supo to Thu 4pm", at: t1, response: resp, status: .pending)
        let applied = SupervisionChatTurn(id: turnID, instruction: "Move Methods supo to Thu 4pm", at: t1, response: resp, status: .applied, appliedSummary: "1 updated")

        let h1 = SupervisionChatHistory(updatedAt: t1, turns: [pending])
        let data = try JSONCoding.encode(h1)
        let decoded = try JSONCoding.decode(SupervisionChatHistory.self, from: data)
        #expect(decoded.turns.count == 1)
        #expect(decoded.turns[0].instruction == "Move Methods supo to Thu 4pm")

        let h2 = SupervisionChatHistory(updatedAt: t2, turns: [applied])
        let merged = SupervisionChatHistory.merge(h1, h2)
        #expect(merged.turns.count == 1)
        #expect(merged.turns[0].status == .applied)

        let cleared = merged.cleared(at: t2)
        #expect(SupervisionChatHistory.merge(cleared, h1).turns.isEmpty)
    }

    // MARK: 5. Single-Card Browse Preview Request

    @Test func singleCardBrowseRequestIsolatesOnlyThatCardInFreeStudyMode() {
        let courseID = UUID()
        let c1 = makeCard(courseID: courseID, order: 1, poolTier: .mainPool)
        let c2 = makeCard(courseID: courseID, order: 2, poolTier: .fullCourseOnly)
        let c3 = makeCard(courseID: courseID, order: 3, poolTier: .uninitialised)

        let req = ReviewSessionRequest.singleCard(c2, courseName: "Methods")
        #expect(req.mode == .freeStudy)
        #expect(req.title == "Methods · #2")
        #expect(req.scope == .course(courseID))

        let queue = FreeStudyBuilder.build(
            cards: [c1, c2, c3],
            states: [:],
            scope: req.scope,
            filter: req.filter,
            shuffled: req.shuffled,
            inOrder: req.inOrder
        )
        #expect(queue.map(\.id) == [c2.id])
    }
}
