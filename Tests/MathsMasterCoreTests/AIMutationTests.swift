import Foundation
import Testing
@testable import MathsMasterCore

@Suite struct AIMutationTests {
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
        front: String? = nil,
        back: String? = nil,
        label: CardLabel = .theorem,
        tags: [String] = [],
        lecture: Int? = nil,
        starred: Bool = false,
        poolTier: CardPoolTier? = .mainPool
    ) -> Card {
        var c = Card(
            id: id,
            courseID: courseID,
            front: front ?? "Statement #\(order)",
            back: back ?? "Proof #\(order)",
            label: label,
            lecture: lecture,
            courseOrder: order,
            tags: tags,
            starred: starred,
            poolTier: poolTier,
            origin: CardOrigin(kind: .you),
            createdAt: Self.utcDate(2026, 12, 1),
            updatedAt: Self.utcDate(2026, 12, 1)
        )
        c.suspended = false
        return c
    }

    // MARK: 1. Metadata-Only Edit, Kind/Label Aliases, Tags, Lecture & Source Link

    @Test func metadataOnlyEditUpdatesLabelTagsLectureSourceStarAndPoolTier() throws {
        let courseID = UUID()
        let docID = UUID()
        let p1 = UUID(), p2 = UUID()
        let c1 = makeCard(courseID: courseID, order: 1, front: "Sturm-Liouville", back: "Orthogonality proof", label: .other, tags: ["misc", "ode"], lecture: nil, starred: false, poolTier: .mainPool)

        let proposal = CardProposal(
            id: "p-meta",
            action: .edit,
            cardId: c1.id.uuidString,
            kind: "Rider",
            reason: "Classify as rider, update tags, link lecture/page, star, and retire to full-course only",
            addTags: ["sturm-liouville"],
            removeTags: ["misc"],
            lecture: 8,
            sourcePage: 2,
            section: "3.2",
            sourceDocument: "Lecture notes/Methods notes.pdf",
            starred: true,
            poolTier: "full_course_only"
        )

        let ctx = AIMutationContext(
            cards: [c1],
            masteryConfigs: [courseID: CourseMasteryConfig(initialisedAt: Self.utcDate(2026, 12, 1))],
            courses: [AIMutationCourseInfo(id: courseID, name: "Methods")],
            documents: [AIMutationDocumentInfo(id: docID, courseID: courseID, title: "Methods notes.pdf", relativePath: "Lecture notes/Methods notes.pdf", pageIDs: [p1, p2])],
            defaultCourseID: courseID,
            now: Self.utcDate(2026, 12, 31),
            calendar: Self.utcCalendar
        )

        let batch = AIMutationEngine.normalize(proposals: [proposal], defaultCardID: c1.id, defaultCourseID: courseID)
        let report = AIMutationEngine.describe(batch, context: ctx)
        #expect(report.applicableCount == 1)
        #expect(!report.hasLintProblems)
        let item = try #require(report.items.first)
        #expect(item.actionBadge == "Metadata")
        #expect(item.fieldChanges.contains { $0.field == "Kind / Label" && $0.after.contains("Practice") })
        #expect(item.fieldChanges.contains { $0.field == "Tags" && $0.after.contains("− #misc") && $0.after.contains("+ #sturm-liouville") })
        #expect(item.fieldChanges.contains { $0.field == "Lecture / Source" && $0.after.contains("Lecture 8") && $0.after.contains("p. 2") })
        #expect(item.fieldChanges.contains { $0.field == "Star" && $0.after.contains("★") })
        #expect(item.fieldChanges.contains { $0.field == "Pool" && $0.after == "Full-Course Only" })

        let exec = AIMutationEngine.execute(batch, context: ctx)
        #expect(exec.appliedCount == 1)
        let updated = try #require(exec.updatedCards.first(where: { $0.id == c1.id }))
        #expect(updated.front == c1.front)
        #expect(updated.back == c1.back)
        #expect(updated.label == .practice)
        #expect(updated.tags == ["ode", "sturm-liouville"])
        #expect(updated.lecture == 8)
        #expect(updated.sourcePage == 2)
        #expect(updated.section == "3.2")
        #expect(updated.source == Anchor(documentID: docID, pageID: p2, rect: nil))
        #expect(updated.starred == true)
        #expect(updated.poolTier == .fullCourseOnly)

        // Atomic undo restores exact original card
        let undoPlan = AIMutationEngine.undo(exec.undoSnapshot, now: Self.utcDate(2026, 12, 31, 11))
        #expect(undoPlan.cardsToRestore == [c1])
    }

    // MARK: 2. Create / Split with Exact Placement & Contiguous Renumbering 1...N

    @Test func splitAndInsertAfterAndBeforeRenumbersDeckAndUndoesAtomically() throws {
        let courseID = UUID()
        let c1 = makeCard(courseID: courseID, order: 1, front: "Card 1")
        let c2 = makeCard(courseID: courseID, order: 2, front: "Card 2")
        let c3 = makeCard(courseID: courseID, order: 3, front: "Card 3")

        let afterProp = CardProposal(
            id: "p-after",
            action: .create,
            front: "Worked example after #1",
            back: "Solution \\(x = 1\\)",
            kind: "Practice",
            tags: ["bessel"],
            lecture: 4,
            starred: true,
            poolTier: "main_pool",
            insertAfterCardId: c1.id.uuidString
        )
        let beforeProp = CardProposal(
            id: "p-before",
            action: .create,
            front: "Prerequisite lemma before #3",
            back: "Lemma proof",
            kind: "Bookwork",
            insertBeforeCardId: c3.id.uuidString
        )

        let ctx = AIMutationContext(
            cards: [c1, c2, c3],
            courses: [AIMutationCourseInfo(id: courseID, name: "Methods")],
            defaultCourseID: courseID,
            now: Self.utcDate(2026, 12, 31),
            calendar: Self.utcCalendar
        )
        let batch = AIMutationEngine.normalize(proposals: [afterProp, beforeProp], defaultCardID: c1.id, defaultCourseID: courseID, threadID: c1.id.uuidString)
        let report = AIMutationEngine.describe(batch, context: ctx)
        #expect(report.items[0].header.contains("#2 (right after #1)"))
        #expect(report.items[1].header.contains("#3 (right before #3)"))

        let exec = AIMutationEngine.execute(batch, context: ctx)
        #expect(exec.createdCardIDs.count == 2)
        let byID = Dictionary(uniqueKeysWithValues: exec.updatedCards.map { ($0.id, $0) })
        let createdAfter = try #require(byID[exec.createdCardIDs[0]])
        let createdBefore = try #require(byID[exec.createdCardIDs[1]])
        #expect(createdAfter.courseOrder == 2)
        #expect(createdAfter.starred == true)
        #expect(createdAfter.poolTier == .mainPool)
        #expect(byID[c2.id]?.courseOrder == 3)
        #expect(createdBefore.courseOrder == 4)
        #expect(createdBefore.label == .theorem)
        #expect(byID[c3.id]?.courseOrder == 5)

        // Undo purges both created cards and restores shifted orders of c2 & c3
        let undo = AIMutationEngine.undo(exec.undoSnapshot)
        #expect(Set(undo.cardIDsToPurge) == Set(exec.createdCardIDs))
        #expect(undo.cardsToRestore.first(where: { $0.id == c2.id })?.courseOrder == 2)
        #expect(undo.cardsToRestore.first(where: { $0.id == c3.id })?.courseOrder == 3)
    }

    // MARK: 3. Soft Delete to CardTrash, Cross-Course Move, and Relative Reorder

    @Test func deleteMoveAcrossCoursesAndRelativeReorder() throws {
        let methods = UUID()
        let qm = UUID()
        let m1 = makeCard(courseID: methods, order: 1, front: "M1")
        let m2 = makeCard(courseID: methods, order: 2, front: "M2 (duplicate)")
        let m3 = makeCard(courseID: methods, order: 3, front: "M3 (belongs in QM)")
        let m4 = makeCard(courseID: methods, order: 4, front: "M4 (move before M1)")
        let q1 = makeCard(courseID: qm, order: 1, front: "Q1")

        let resp = VPSDeckChatResponse(
            reply: "Cleaned up duplicates, moved M3 to Quantum Mechanics, and reordered M4.",
            proposedEdits: [
                VPSProposedEdit(cardID: m3.id.uuidString, reason: "Belongs in QM", targetCourseName: "Quantum Mechanics")
            ],
            proposedReorder: VPSProposedReorder(summary: "Put M4 first", moves: [
                VPSProposedCardMove(cardID: m4.id.uuidString, beforeCardID: m1.id.uuidString, reason: "Prerequisite")
            ]),
            proposedDeletes: [
                VPSProposedDelete(cardID: m2.id.uuidString, reason: "Duplicate of M1")
            ]
        )

        let ctx = AIMutationContext(
            cards: [m1, m2, m3, m4, q1],
            courses: [
                AIMutationCourseInfo(id: methods, name: "Methods"),
                AIMutationCourseInfo(id: qm, name: "Quantum Mechanics"),
            ],
            defaultCourseID: methods,
            now: Self.utcDate(2026, 12, 31),
            calendar: Self.utcCalendar
        )

        let batch = AIMutationEngine.normalize(deckResponse: resp, defaultCourseID: methods)
        let report = AIMutationEngine.describe(batch, context: ctx)
        #expect(report.applicableCount == 3)
        #expect(report.items.contains { $0.fieldChanges.contains { $0.field == "Course Deck" && $0.after.contains("Quantum Mechanics") } })
        #expect(report.items.contains { $0.fieldChanges.contains { $0.field == "Position" && $0.after.contains("#1") } })
        #expect(report.items.contains { $0.actionBadge == "Trash" })

        let exec = AIMutationEngine.execute(batch, context: ctx)
        let updatedByID = Dictionary(uniqueKeysWithValues: exec.updatedCards.map { ($0.id, $0) })
        #expect(updatedByID[m2.id]?.isDeleted == true)
        #expect(updatedByID[m3.id]?.courseID == qm)
        #expect(updatedByID[m3.id]?.courseOrder == 2)
        #expect(updatedByID[m4.id]?.courseOrder == 1)
        #expect(updatedByID[m1.id]?.courseOrder == 2)

        let undo = AIMutationEngine.undo(exec.undoSnapshot)
        #expect(undo.cardsToRestore.first(where: { $0.id == m2.id })?.isDeleted == false)
        #expect(undo.cardsToRestore.first(where: { $0.id == m3.id })?.courseID == methods)
        #expect(undo.cardsToRestore.first(where: { $0.id == m4.id })?.courseOrder == 4)
    }

    // MARK: 4. Spot-Repeats, Pass Clearance & Deck Goals/Bootstrap

    @Test func spotRepeatPassClearanceAndDeckGoalsExecuteAndUndoCleanly() throws {
        let courseID = UUID()
        let c1 = makeCard(courseID: courseID, order: 1, front: "Card 1", poolTier: .uninitialised)
        let c2 = makeCard(courseID: courseID, order: 2, front: "Card 2", poolTier: .uninitialised)
        let now = Self.utcDate(2026, 12, 31, 12)

        let resp = VPSDeckChatResponse(
            reply: "Initialised Methods, retired #2 to Full-course only, spot-repeated #1 tomorrow, and set 3 passes by 15 Apr 2027.",
            proposedSchedule: VPSProposedSchedule(summary: "Schedule & pool", actions: [
                VPSScheduleAction(cardID: c1.id.uuidString, action: .setDue, dueDate: "2027-01-01", reason: "Tomorrow"),
                VPSScheduleAction(cardID: c2.id.uuidString, action: .fullCourseOnly, reason: "Known cold"),
                VPSScheduleAction(cardID: c1.id.uuidString, action: .clearPass, reason: "Cleared pass 1"),
            ]),
            proposedDeckSettings: VPSProposedDeckSettings(
                summary: "Bootstrap Methods: 3 passes by 15 Apr 2027",
                courseID: courseID.uuidString,
                markInitialised: true,
                targetPasses: 3,
                targetDate: "2027-04-15",
                currentPass: 1
            )
        )

        let ctx = AIMutationContext(
            cards: [c1, c2],
            masteryConfigs: [courseID: CourseMasteryConfig()],
            courses: [AIMutationCourseInfo(id: courseID, name: "Methods")],
            defaultCourseID: courseID,
            now: now,
            calendar: Self.utcCalendar
        )

        let batch = AIMutationEngine.normalize(deckResponse: resp, defaultCourseID: courseID)
        let report = AIMutationEngine.describe(batch, context: ctx)
        #expect(report.applicableCount == 4)

        let exec = AIMutationEngine.execute(batch, context: ctx)
        let updatedByID = Dictionary(uniqueKeysWithValues: exec.updatedCards.map { ($0.id, $0) })
        // c2 explicitly set to fullCourseOnly; c1 auto-initialised to mainPool when deck marked initialised
        #expect(updatedByID[c2.id]?.poolTier == .fullCourseOnly)
        #expect(updatedByID[c1.id]?.poolTier == .mainPool)

        let cfg = try #require(exec.updatedMasteryConfigs[courseID])
        #expect(cfg.isInitialised == true)
        #expect(cfg.targetPasses == 3)
        #expect(cfg.targetDate == CalendarDate(year: 2027, month: 4, day: 15))

        // Appended review entries are non-interactive ("antigravity", ms: 0, rating: nil)
        #expect(exec.appendedReviewEntries.count == 2)
        #expect(exec.appendedReviewEntries.allSatisfy { $0.source == "antigravity" && $0.rating == nil && $0.ms == 0 })

        // Undo generates ReviewEntry.undo lines and restores prior CourseMasteryConfig
        let undo = AIMutationEngine.undo(exec.undoSnapshot, now: now.addingTimeInterval(60))
        #expect(undo.undoReviewEntries.count == 2)
        #expect(undo.undoReviewEntries.allSatisfy { $0.kind == .undo })
        #expect(undo.masteryConfigsToRestore[courseID]??.isInitialised == false)
    }

    // MARK: 5. ThreadTranscriptHTML Parallel-PR Compatibility & Multi-Proposal Apply-All Rendering

    @Test func transcriptHTMLRemainsSourceCompatibleAndRendersFieldDiffsAndApplyAll() {
        let courseID = UUID()
        let c1 = makeCard(courseID: courseID, order: 34, front: "Sturm-Liouville", back: "Proof")
        let p1 = CardProposal(id: "p1", action: .edit, cardId: c1.id.uuidString, reason: "Star and retire", starred: true, poolTier: "full_course_only")
        let p2 = CardProposal(id: "p2", action: .create, front: "Worked example", back: "Steps", insertAfterCardId: c1.id.uuidString)
        let msg = ThreadMessage(id: "m1", role: .assistant, text: "Proposed two changes.", at: Self.utcDate(2026, 12, 31), proposals: [p1, p2])

        // Parallel-PR compatibility check: calling with `currentCard: nil` and no `mutationContext` compiles & works.
        let compatPayload = ThreadTranscriptHTML.buildPayload(
            messages: [msg],
            decisions: [:],
            currentCard: nil,
            live: .init(kind: .idle),
            scrollRequest: 0
        )
        #expect(compatPayload.messages.count == 1)

        let ctx = AIMutationContext(cards: [c1], defaultCourseID: courseID, now: Self.utcDate(2026, 12, 31), calendar: Self.utcCalendar)
        let richPayload = ThreadTranscriptHTML.buildPayload(
            messages: [msg],
            decisions: [:],
            currentCard: c1,
            live: .init(kind: .idle),
            scrollRequest: 1,
            mutationContext: ctx
        )
        let html = richPayload.messages[0].html
        #expect(html.contains("field-diff-table"))
        #expect(html.contains("Full-Course Only"))
        #expect(html.contains("Apply all 2 changes"))
        #expect(html.contains("data-action=\"applyAll\""))
    }
}
