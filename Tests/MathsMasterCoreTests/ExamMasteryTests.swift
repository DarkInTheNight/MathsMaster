import Foundation
import Testing
@testable import MathsMasterCore

struct ExamMasteryTests {
    static var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    static func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 10, _ minute: Int = 0) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func makeCard(
        course: UUID,
        order: Int,
        front: String? = nil,
        label: CardLabel = .theorem,
        starred: Bool = false,
        suspended: Bool = false,
        poolTier: CardPoolTier? = nil,
        deleted: Bool = false
    ) -> Card {
        var c = Card.new(courseID: course, front: front ?? "Card #\(order)", back: "Proof #\(order)", now: Self.utcDate(2026, 12, 1))
        c.courseOrder = order
        c.label = label
        c.starred = starred
        c.suspended = suspended
        c.poolTier = poolTier
        if deleted { c.deletedAt = Self.utcDate(2026, 12, 2) }
        return c
    }

    // MARK: 1. Legacy v0.33 JSON Backward Compatibility

    @Test func legacyV033JSONDecodesCleanlyAndResolvesPoolTiers() throws {
        let cardID = UUID()
        let courseID = UUID()
        let legacyCardJSON = """
        {
          "id": "\(cardID.uuidString)",
          "courseID": "\(courseID.uuidString)",
          "front": "Sturm-Liouville Orthogonality",
          "back": "Proof",
          "suspended": true,
          "starred": true
        }
        """
        var paused = try JSONCoding.decode(Card.self, from: Data(legacyCardJSON.utf8))
        #expect(paused.poolTier == nil)
        #expect(paused.suspended == true)
        #expect(paused.isFullCourseOnly == true)
        #expect(paused.effectivePoolTier(courseIsInitialised: false) == .fullCourseOnly)
        #expect(paused.effectivePoolTier(courseIsInitialised: true) == .fullCourseOnly)

        // setPoolTier clears legacy `suspended` so Full Course (100%) always sees it
        paused.setPoolTier(.fullCourseOnly, now: Self.utcDate(2026, 12, 31))
        #expect(paused.poolTier == .fullCourseOnly)
        #expect(paused.suspended == false)
        #expect(paused.isFullCourseOnly == true)

        let activeJSON = """
        {
          "id": "\(UUID().uuidString)",
          "courseID": "\(courseID.uuidString)",
          "front": "Green's Function",
          "back": "Proof"
        }
        """
        let active = try JSONCoding.decode(Card.self, from: Data(activeJSON.utf8))
        #expect(active.effectivePoolTier(courseIsInitialised: false) == .uninitialised)
        #expect(active.effectivePoolTier(courseIsInitialised: true) == .mainPool)

        // Legacy DeckFile without `mastery`
        let legacyDeckJSON = """
        {"schemaVersion": 1, "courseID": "\(courseID.uuidString)", "cards": []}
        """
        let deck = try JSONCoding.decode(DeckFile.self, from: Data(legacyDeckJSON.utf8))
        #expect(deck.mastery == nil)

        // Legacy LibrarySettings without Exam Mastery fields
        let legacySettingsJSON = """
        {"schemaVersion": 1, "newCardsPerDay": 20, "desiredRetention": 0.92}
        """
        let settings = try JSONCoding.decode(LibrarySettings.self, from: Data(legacySettingsJSON.utf8))
        #expect(settings.newCardsPerDay == 20)
        #expect(settings.desiredRetention == 0.92)
        #expect(settings.defaultTargetPasses == 3)
        #expect(settings.examTargetDate == nil)

        // ReviewEntry round-trip with `.mastery`
        let entry = ExamMastery.spotRepeatEntry(
            cardID: cardID,
            epoch: 2,
            pass: 1,
            intervalDays: 7,
            dueDay: CalendarDate(year: 2027, month: 1, day: 7),
            ms: 14_000,
            session: UUID(),
            at: Self.utcDate(2026, 12, 31)
        )
        let encoded = try JSONCoding.encode(entry)
        let decoded = try JSONCoding.decode(ReviewEntry.self, from: encoded)
        #expect(decoded == entry)
        #expect(decoded.kind == .mastery)
        #expect(decoded.rating == .hard)
        #expect(decoded.mastery?.action == .spotRepeat)
        #expect(decoded.mastery?.dueDay == CalendarDate(year: 2027, month: 1, day: 7))
    }

    // MARK: 2. 1-Tap Bootstrap Presets

    @Test func bootstrapPresetsAssignTiersAndConfig() {
        let course = UUID()
        let now = Self.utcDate(2026, 12, 31)
        let target = CalendarDate(year: 2027, month: 4, day: 15)
        let c1 = makeCard(course: course, order: 1, starred: true)
        let c2 = makeCard(course: course, order: 2, starred: false)
        let c3 = makeCard(course: course, order: 3, starred: true, suspended: true)
        let cDeleted = makeCard(course: course, order: 4, deleted: true)
        let all = [c1, c2, c3, cDeleted]

        // Default Methods preset: Active → Main Pool, Paused → Full-course only
        let (activeOut, cfg1) = ExamMastery.bootstrapCards(
            all, courseID: course, preset: .activeToMainPausedToFullCourse,
            targetPasses: 3, targetDate: target, startPass: 1, now: now
        )
        #expect(activeOut.count == 3)
        #expect(activeOut.first { $0.id == c1.id }?.poolTier == .mainPool)
        #expect(activeOut.first { $0.id == c2.id }?.poolTier == .mainPool)
        #expect(activeOut.first { $0.id == c3.id }?.poolTier == .fullCourseOnly)
        #expect(activeOut.first { $0.id == c3.id }?.suspended == false)
        #expect(cfg1.isInitialised)
        #expect(cfg1.targetPasses == 3)
        #expect(cfg1.targetDate == target)
        #expect(cfg1.currentPass == 1)

        // Starred only preset
        let (starredOut, cfg2) = ExamMastery.bootstrapCards(
            all, courseID: course, preset: .starredOnlyToMain,
            targetPasses: 2, startPass: 2, now: now
        )
        #expect(starredOut.first { $0.id == c1.id }?.poolTier == .mainPool)
        #expect(starredOut.first { $0.id == c2.id }?.poolTier == .fullCourseOnly)
        #expect(starredOut.first { $0.id == c3.id }?.poolTier == .mainPool)
        #expect(cfg2.currentPass == 2)

        // All to Main Pool preset
        let (allOut, _) = ExamMastery.bootstrapCards(all, courseID: course, preset: .allToMainPool, now: now)
        #expect(allOut.allSatisfy { $0.poolTier == .mainPool })
    }

    // MARK: 3. 4-State Partition, Replay, Undo, Shadow Ratings & Epoch Isolation

    @Test func replayHandlesClearUnclearSpotRepeatUndoAndEpochs() {
        let cal = Self.utcCalendar
        let course = UUID()
        let c1 = makeCard(course: course, order: 1, poolTier: .mainPool)
        let c2 = makeCard(course: course, order: 2, poolTier: .mainPool)
        let c3 = makeCard(course: course, order: 3, poolTier: .mainPool)
        let c4 = makeCard(course: course, order: 4, poolTier: .mainPool)

        let day1 = Self.utcDate(2027, 1, 1, 10, 0)
        let day2 = Self.utcDate(2027, 1, 2, 10, 0)
        let day3 = Self.utcDate(2027, 1, 3, 10, 0)

        // c1 cleared in Pass 1
        let e1 = ExamMastery.clearPassEntry(cardID: c1.id, epoch: 1, pass: 1, ms: 9_000, session: nil, at: day1)
        #expect(e1.rating == .good)

        // c2 scheduled for spot-repeat tomorrow (due Jan 2) → due on Jan 2
        let e2 = ExamMastery.spotRepeatEntry(
            cardID: c2.id, epoch: 1, pass: 1, intervalDays: 1,
            dueDay: CalendarDate(year: 2027, month: 1, day: 2),
            ms: 12_000, session: nil, at: day1
        )
        #expect(e2.rating == .again)

        // c3 scheduled for spot-repeat in 7 days (due Jan 8) → future on Jan 2
        let e3 = ExamMastery.spotRepeatEntry(
            cardID: c3.id, epoch: 1, pass: 1, intervalDays: 7,
            dueDay: CalendarDate(year: 2027, month: 1, day: 8),
            ms: 10_000, session: nil, at: day1
        )
        #expect(e3.rating == .hard)

        // c4 cleared then undone → stays unseenInPass
        let e4 = ExamMastery.clearPassEntry(cardID: c4.id, epoch: 1, pass: 1, ms: 5_000, session: nil, at: day1)
        let e4Undo = ReviewEntry.undo(of: e4, at: day1.addingTimeInterval(30))

        // AI bulk action writes rating: nil, ms: 0
        let aiEntry = ExamMastery.clearPassEntry(cardID: c1.id, epoch: 1, pass: 1, ms: 0, session: nil, source: "antigravity", at: day1)
        #expect(aiEntry.rating == nil)
        #expect(aiEntry.ms == 0)

        let states = ExamMastery.replay([e1, e2, e3, e4, e4Undo], courseEpochOfCard: { _ in 1 }, calendar: cal)
        let cfg = CourseMasteryConfig(initialisedAt: day1, targetPasses: 3, targetDate: CalendarDate(year: 2027, month: 4, day: 15), currentPass: 1, epoch: 1)
        let summary = ExamMastery.evaluate(
            courseID: course,
            cards: [c1, c2, c3, c4],
            masteryStates: states,
            config: cfg,
            now: day2,
            calendar: cal
        )

        #expect(summary.dueSpotRepeat.map(\.id) == [c2.id])
        #expect(summary.futureSpotRepeat.map(\.id) == [c3.id])
        #expect(summary.clearedInPass.map(\.id) == [c1.id])
        #expect(summary.unseenInPass.map(\.id) == [c4.id])

        // Unclear c1 + clear spot-repeat on c3
        let eUnclear = ExamMastery.unclearPassEntry(cardID: c1.id, epoch: 1, pass: 1, at: day3)
        let eClearSpot = ExamMastery.clearSpotRepeatEntry(cardID: c3.id, epoch: 1, at: day3)
        let statesAfter = ExamMastery.replay([e1, e2, e3, e4, e4Undo, eUnclear, eClearSpot], courseEpochOfCard: { _ in 1 }, calendar: cal)
        #expect(statesAfter[c1.id]?.clearedThroughPass == 0)
        #expect(statesAfter[c3.id]?.spotRepeatDueDay == nil)

        // Epoch 2 ignores epoch 1 entries cleanly
        let epoch2States = ExamMastery.replay([e1, e2, e3], courseEpochOfCard: { _ in 2 }, calendar: cal)
        #expect(epoch2States.isEmpty)
    }

    // MARK: 4. Deadlock-Free Rollover & Frontier-Aware Carry-Over Credit

    @Test func deadlockFreePassRolloverAndFrontierAwareClearance() {
        let cal = Self.utcCalendar
        let course = UUID()
        let cards = (1...50).map { makeCard(course: course, order: $0, poolTier: .mainPool) }
        let day1 = Self.utcDate(2027, 1, 10, 10, 0)
        let day8 = Self.utcDate(2027, 1, 17, 10, 0)

        // Cards #1..#49 cleared in Pass 1; card #50 has a +7d future spot-repeat (due Jan 17).
        var entries: [ReviewEntry] = []
        for c in cards.dropLast() {
            entries.append(ExamMastery.clearPassEntry(cardID: c.id, epoch: 1, pass: 1, ms: 5_000, session: nil, at: day1))
        }
        let c50 = cards.last!
        entries.append(ExamMastery.spotRepeatEntry(
            cardID: c50.id, epoch: 1, pass: 1, intervalDays: 7,
            dueDay: CalendarDate(year: 2027, month: 1, day: 17),
            ms: 8_000, session: nil, at: day1
        ))

        let states = ExamMastery.replay(entries, courseEpochOfCard: { _ in 1 }, calendar: cal)
        let cfg = CourseMasteryConfig(
            initialisedAt: Self.utcDate(2027, 1, 1),
            targetPasses: 3,
            targetDate: CalendarDate(year: 2027, month: 4, day: 15),
            currentPass: 1,
            epoch: 1
        )

        // Deadlock-free auto-rollover advances Pass 1 → Pass 2 immediately even though #50 has a future spot-repeat!
        #expect(ExamMastery.shouldRolloverPass(config: cfg, cards: cards, masteryStates: states, now: day1, calendar: cal) == 2)
        let summary = ExamMastery.evaluate(courseID: course, cards: cards, masteryStates: states, config: cfg, now: day1, calendar: cal)
        #expect(summary.shouldAutoRollover == true)
        #expect(summary.currentPass == 2)
        #expect(summary.futureSpotRepeat.map(\.id) == [c50.id])
        #expect(summary.unseenInPass.count == 49)
        #expect(summary.unseenInPass.first?.courseOrder == 1)

        // On Jan 17, #50 is due as a carry-over spot-repeat from Pass 1 while Pass 2 frontier is still at #1 (dailyPassTarget ~2).
        // Because #50 > 1 + max(6, 3 * dailyPassTarget), clearing #50 credits Pass 1 (Q), NOT Pass 2!
        let cfgPass2 = CourseMasteryConfig(
            initialisedAt: Self.utcDate(2027, 1, 1),
            targetPasses: 3,
            targetDate: CalendarDate(year: 2027, month: 4, day: 15),
            currentPass: 2,
            epoch: 1
        )
        let summaryDay8 = ExamMastery.evaluate(courseID: course, cards: cards, masteryStates: states, config: cfgPass2, now: day8, calendar: cal)
        #expect(summaryDay8.dueSpotRepeat.map(\.id) == [c50.id])
        let farCredit = ExamMastery.targetPassForClearance(
            card: c50,
            schedule: states[c50.id] ?? .empty,
            currentPass: summaryDay8.currentPass,
            frontierOrder: summaryDay8.frontierOrder,
            dailyPassTarget: summaryDay8.dailyPassTarget
        )
        #expect(farCredit == 1)

        // If Pass 2's frontier is already near #50 (e.g. frontierOrder = 46), clearing #50 credits Pass 2 directly!
        let nearCredit = ExamMastery.targetPassForClearance(
            card: c50,
            schedule: states[c50.id] ?? .empty,
            currentPass: 2,
            frontierOrder: 46,
            dailyPassTarget: 3
        )
        #expect(nearCredit == 2)
    }

    // MARK: 5. Zeno-Free Daily Pacing, 4 AM StudyDay, Skip/Binge & Cram Mode

    @Test func zenoFreePacingIsInvariantWithinStudyDayAndHandlesSkipBingeCram() {
        let cal = Self.utcCalendar
        let course = UUID()
        let cards = (1...20).map { makeCard(course: course, order: $0, poolTier: .mainPool) }
        // Target date 10 days inclusive: Jan 1..Jan 10 → D = 10, K = 2, M = 20 → R_start = 40 → dailyPassTarget = ceil(40/10) = 4.
        let cfg = CourseMasteryConfig(
            initialisedAt: Self.utcDate(2026, 12, 31),
            targetPasses: 2,
            targetDate: CalendarDate(year: 2027, month: 1, day: 10),
            currentPass: 1,
            epoch: 1
        )
        let morning = Self.utcDate(2027, 1, 1, 9, 0)
        let s0 = ExamMastery.evaluate(courseID: course, cards: cards, masteryStates: [:], config: cfg, now: morning, calendar: cal)
        #expect(s0.daysRemaining == 10)
        #expect(s0.dailyPassTarget == 4)
        #expect(s0.todayQueue.map(\.courseOrder) == [1, 2, 3, 4])

        // Clear 2 cards during the same study day (including one at 02:30 AM Jan 2, which is still Jan 1 study day!).
        let lateNight = Self.utcDate(2027, 1, 2, 2, 30)
        let entries = [
            ExamMastery.clearPassEntry(cardID: cards[0].id, epoch: 1, pass: 1, ms: 4_000, session: nil, at: morning),
            ExamMastery.clearPassEntry(cardID: cards[1].id, epoch: 1, pass: 1, ms: 4_000, session: nil, at: lateNight),
        ]
        let statesAfter2 = ExamMastery.replay(entries, courseEpochOfCard: { _ in 1 }, calendar: cal)
        let sMid = ExamMastery.evaluate(courseID: course, cards: cards, masteryStates: statesAfter2, config: cfg, now: lateNight, calendar: cal)
        #expect(sMid.clearedToday == 2)
        // Zeno-free invariant: dailyPassTarget stays 4, remaining unseen needed decrements cleanly to 2 (#3, #4)!
        #expect(sMid.dailyPassTarget == 4)
        #expect(sMid.todayQueue.map(\.courseOrder) == [3, 4])

        // Clear #3 and #4 → today's queue is empty (`isTodayDone == true`), continuePassQueue offers #5..#14.
        let all4 = entries + [
            ExamMastery.clearPassEntry(cardID: cards[2].id, epoch: 1, pass: 1, ms: 4_000, session: nil, at: lateNight),
            ExamMastery.clearPassEntry(cardID: cards[3].id, epoch: 1, pass: 1, ms: 4_000, session: nil, at: lateNight),
        ]
        let statesAfter4 = ExamMastery.replay(all4, courseEpochOfCard: { _ in 1 }, calendar: cal)
        let sDone = ExamMastery.evaluate(courseID: course, cards: cards, masteryStates: statesAfter4, config: cfg, now: lateNight, calendar: cal)
        #expect(sDone.isTodayDone == true)
        #expect(ExamMastery.continuePassQueue(from: sDone, count: 5).map(\.courseOrder) == [5, 6, 7, 8, 9])

        // Skip Jan 2 completely: on Jan 3 (D = 8), remaining R = 36 → ceil(36 / 8) = 5 (smooth adjustment, zero overdue avalanche).
        let day3 = Self.utcDate(2027, 1, 3, 9, 0)
        let sSkipped = ExamMastery.evaluate(courseID: course, cards: cards, masteryStates: statesAfter4, config: cfg, now: day3, calendar: cal)
        #expect(sSkipped.daysRemaining == 8)
        #expect(sSkipped.dailyPassTarget == 5)
        #expect(sSkipped.todayQueue.map(\.courseOrder) == [5, 6, 7, 8, 9])

        // Post-target cram mode (Jan 12 → D = -1): min(uncleared=16, max(15, ceil(20/5)=4)) = 15.
        let afterTarget = Self.utcDate(2027, 1, 12, 9, 0)
        let sCram = ExamMastery.evaluate(courseID: course, cards: cards, masteryStates: statesAfter4, config: cfg, now: afterTarget, calendar: cal)
        #expect(sCram.isCramMode == true)
        #expect(sCram.dailyPassTarget == 15)
        #expect(sCram.todayQueue.count == 15)
    }

    @Test func defaultTargetDateFallsBackToApr15ThenJun1() {
        #expect(ExamMastery.defaultTargetDate(for: CalendarDate(year: 2026, month: 11, day: 15)) == CalendarDate(year: 2027, month: 4, day: 15))
        #expect(ExamMastery.defaultTargetDate(for: CalendarDate(year: 2027, month: 2, day: 10)) == CalendarDate(year: 2027, month: 4, day: 15))
        #expect(ExamMastery.defaultTargetDate(for: CalendarDate(year: 2027, month: 4, day: 20)) == CalendarDate(year: 2027, month: 6, day: 1))
        #expect(ExamMastery.defaultTargetDate(for: CalendarDate(year: 2027, month: 7, day: 5)) == CalendarDate(year: 2028, month: 4, day: 15))
    }

    // MARK: 6. Universal `courseOrder` Default in `FreeStudyBuilder`

    @Test func freeStudyDefaultsToCourseOrderAndRespectsFullCourseOnlyTiers() {
        let course = UUID()
        let c3 = makeCard(course: course, order: 3, label: .theorem, starred: false, poolTier: .mainPool)
        let c1 = makeCard(course: course, order: 1, label: .definition, starred: true, poolTier: .fullCourseOnly)
        let c2 = makeCard(course: course, order: 2, label: .practice, starred: true, poolTier: .mainPool)
        let cards = [c3, c1, c2]

        // ReviewSessionRequest defaults `inOrder = true`, and `shuffled: true` flips `inOrder = false` unless overridden
        #expect(ReviewSessionRequest.freeStudy(.course(course), filter: .all).inOrder == true)
        #expect(ReviewSessionRequest.freeStudy(.course(course), filter: .all, shuffled: true).inOrder == false)
        #expect(ReviewSessionRequest.freeStudy(.course(course), filter: .all, shuffled: true, inOrder: true).inOrder == true)

        // Full Course (All) includes `.fullCourseOnly` and runs #1 → #3
        let all = FreeStudyBuilder.build(cards: cards, states: [:], scope: .course(course), filter: .all)
        #expect(all.map(\.courseOrder) == [1, 2, 3])

        // Starred includes `.fullCourseOnly` (orthogonal ★) and runs #1 → #2
        let starred = FreeStudyBuilder.build(cards: cards, states: [:], scope: .course(course), filter: .starred)
        #expect(starred.map(\.courseOrder) == [1, 2])

        // Bookwork excludes `.fullCourseOnly` (#1) and runs in course order (#3 only)
        let bookwork = FreeStudyBuilder.build(cards: cards, states: [:], scope: .course(course), filter: .bookwork)
        #expect(bookwork.map(\.courseOrder) == [3])

        // Riders excludes `.fullCourseOnly` and runs in course order (#2)
        let riders = FreeStudyBuilder.build(cards: cards, states: [:], scope: .course(course), filter: .riders)
        #expect(riders.map(\.courseOrder) == [2])
    }

    // MARK: 7. DeckMerge & LibrarySettings Conflict Merging

    @Test func deckMergeMergesCourseMasteryConfigDeterministically() {
        let courseID = UUID()
        let t1 = Self.utcDate(2027, 1, 1, 10, 0)
        let t2 = Self.utcDate(2027, 1, 2, 10, 0)

        let cfgA = CourseMasteryConfig(
            initialisedAt: t1,
            targetPasses: 3,
            targetDate: CalendarDate(year: 2027, month: 4, day: 15),
            currentPass: 1,
            epoch: 1,
            updatedAt: t1
        )
        let cfgB = CourseMasteryConfig(
            initialisedAt: nil,
            targetPasses: 4,
            targetDate: CalendarDate(year: 2027, month: 5, day: 1),
            currentPass: 2,
            epoch: 1,
            updatedAt: t2
        )

        let merged = DeckMerge.merge(
            DeckFile(courseID: courseID, cards: [], mastery: cfgA),
            DeckFile(courseID: courseID, cards: [], mastery: cfgB)
        )
        // Preserves `initialisedAt` from A while taking newer targetPasses/targetDate/currentPass from B
        #expect(merged.mastery?.initialisedAt == t1)
        #expect(merged.mastery?.targetPasses == 4)
        #expect(merged.mastery?.targetDate == CalendarDate(year: 2027, month: 5, day: 1))
        #expect(merged.mastery?.currentPass == 2)

        // Higher epoch wins outright
        let cfgReset = CourseMasteryConfig(initialisedAt: t2, targetPasses: 2, currentPass: 1, epoch: 2, updatedAt: t1)
        let mergedEpoch = CourseMasteryConfig.merge(cfgB, cfgReset)
        #expect(mergedEpoch?.epoch == 2)
        #expect(mergedEpoch?.currentPass == 1)

        // LibrarySettings merge by updatedAt
        let sOld = LibrarySettings(defaultTargetPasses: 3, examTargetDate: CalendarDate(year: 2027, month: 4, day: 15), updatedAt: t1)
        let sNew = LibrarySettings(defaultTargetPasses: 4, examTargetDate: CalendarDate(year: 2027, month: 5, day: 1), updatedAt: t2)
        let sMerged = LibrarySettings.merge(sOld, sNew)
        #expect(sMerged.defaultTargetPasses == 4)
        #expect(sMerged.examTargetDate == CalendarDate(year: 2027, month: 5, day: 1))
    }

    // MARK: 8. LocalIndexCache v2 Round-Trip & Epoch Watermarking

    @Test func localIndexCacheV2RoundTripsMasterySnapshotsAndEpochWatermarks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mm-mastery-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("cache.sqlite")
        let cache = try LocalIndexCache(databaseURL: dbURL)
        defer { cache.close() }

        #expect(LocalIndexCache.schemaVersion == 2)

        let courseID = UUID()
        let cardID = UUID()
        let stamps = [ReviewFileStamp(relativePath: "Reviews/dev/2027-01.jsonl", size: 512, mtimeMillis: 1_798_761_600_000)]

        let wmEpoch1 = LocalIndexCache.computeReviewWatermark(
            files: stamps, desiredRetention: 0.9, schedulers: [:], courseEpochs: [courseID: 1], timeZoneID: "UTC"
        )
        let wmEpoch2 = LocalIndexCache.computeReviewWatermark(
            files: stamps, desiredRetention: 0.9, schedulers: [:], courseEpochs: [courseID: 2], timeZoneID: "UTC"
        )
        #expect(wmEpoch1.hasPrefix("v2|"))
        #expect(wmEpoch1 != wmEpoch2)

        let now = Self.utcDate(2027, 1, 5, 11, 0)
        let fsrsState = CardSchedule(phase: .review, stability: 12.0, difficulty: 5.0, due: now.addingTimeInterval(86_400), lastReview: now, intervalDays: 1, reps: 2, lapses: 0, firstReview: now, totalMs: 8_000)
        let masteryState = CardMasterySchedule(
            clearedThroughPass: 1,
            lastClearedDay: CalendarDate(year: 2027, month: 1, day: 5),
            spotRepeatDueDay: CalendarDate(year: 2027, month: 1, day: 12),
            spotRepeatOriginPass: 1,
            spotRepeatScheduledDay: CalendarDate(year: 2027, month: 1, day: 5),
            lastActionAt: now
        )

        let snapshot = CachedFSRSSnapshot(
            watermark: wmEpoch1,
            states: [cardID: fsrsState],
            masteryStates: [cardID: masteryState],
            reviewedStudyDays: [CalendarDate(year: 2027, month: 1, day: 5)],
            latestEffectiveTime: now,
            entryCount: 3
        )
        cache.saveFSRSSnapshot(snapshot)

        let hit = try #require(cache.loadFSRSSnapshot(matchingWatermark: wmEpoch1))
        #expect(hit.states[cardID] == fsrsState)
        #expect(hit.masteryStates[cardID] == masteryState)
        #expect(cache.loadFSRSSnapshot(matchingWatermark: wmEpoch2) == nil)

        // O(1) incremental dual write via updateFSRSCard
        let updatedMastery = CardMasterySchedule(
            clearedThroughPass: 2,
            lastClearedDay: CalendarDate(year: 2027, month: 1, day: 6),
            spotRepeatDueDay: nil,
            spotRepeatOriginPass: nil,
            spotRepeatScheduledDay: nil,
            lastActionAt: now.addingTimeInterval(86_400)
        )
        cache.updateFSRSCard(
            cardID,
            schedule: fsrsState,
            mastery: updatedMastery,
            reviewedStudyDays: [CalendarDate(year: 2027, month: 1, day: 5), CalendarDate(year: 2027, month: 1, day: 6)],
            latestEffectiveTime: now.addingTimeInterval(86_400),
            entryCount: 4,
            watermark: wmEpoch2
        )
        let hit2 = try #require(cache.loadFSRSSnapshot(matchingWatermark: wmEpoch2))
        #expect(hit2.masteryStates[cardID] == updatedMastery)
    }
}
