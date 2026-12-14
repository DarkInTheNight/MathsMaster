import Foundation
import Testing
@testable import MathsMasterCore

struct V027Tests {
    private func utc() -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }

    private let now = Date(timeIntervalSince1970: 1_797_246_000) // 2026-12-14T11:00:00Z
    private let course = UUID()

    private func card(_ front: String = "F", order: Int? = nil, suspended: Bool = false) -> Card {
        var c = Card.new(courseID: course, front: front, back: "B", now: now)
        c.courseOrder = order
        c.suspended = suspended
        return c
    }

    private func learned(_ card: Card, daysAgo: Double = 3, rating: Rating = .good) -> (ReviewEntry, CardSchedule) {
        let f = FSRS(FSRSParameters(enableFuzz: false), calendar: utc())
        let e = ReviewEntry(card: card.id, t: now.addingTimeInterval(-daysAgo * 86_400), rating: rating, ms: 1000, kind: .review)
        return (e, f.apply(e, to: .new))
    }

    private func reviewState(daysAgo: Double, dueInDays: Double) -> CardSchedule {
        CardSchedule(phase: .review, stability: 10, difficulty: 5,
                     due: now.addingTimeInterval(dueInDays * 86_400), lastReview: now.addingTimeInterval(-daysAgo * 86_400),
                     intervalDays: 10, reps: 3)
    }

    // MARK: Card decoding

    @Test func suspendedDecodesWhenMissingAndWhenPresent() throws {
        let id = UUID().uuidString
        let old = try JSONCoding.decode(Card.self, from: Data("{\"id\":\"\(id)\",\"front\":\"x\",\"back\":\"y\"}".utf8))
        #expect(old.suspended == false)
        #expect(old.repeatDates == nil)
        let paused = try JSONCoding.decode(Card.self, from: Data("{\"id\":\"\(id)\",\"suspended\":true}".utf8))
        #expect(paused.suspended)
        // Round trip keeps the plan.
        var c = card()
        c.repeatDates = [now]
        let back = try JSONCoding.decode(Card.self, from: try JSONCoding.encode(c))
        #expect(back.repeatDates == [now])
    }

    // MARK: Queue

    @Test func pausedCardsAreNotDue() {
        let live = card("live"), paused = card("paused", suspended: true)
        let s1 = reviewState(daysAgo: 12, dueInDays: -2), s2 = reviewState(daysAgo: 12, dueInDays: -2)
        let q = ReviewQueue(fsrs: FSRS(FSRSParameters(enableFuzz: false), calendar: utc()), now: now, calendar: utc())
        let built = q.build(cards: [live, paused], states: [live.id: s1, paused.id: s2], newLimit: 0, allowsNew: { _ in true })
        #expect(built.map(\.front) == ["live"])
        let counts = q.counts(cards: [live, paused], states: [live.id: s1, paused.id: s2], newLimit: 0, allowsNew: { _ in true })
        #expect(counts.review == 1)
    }

    @Test func repeatPlanMakesCardDueUntilReviewed() {
        var c = card("plan")
        let s = reviewState(daysAgo: 1, dueInDays: 9)   // reviewed yesterday, due in days
        let q = ReviewQueue(fsrs: FSRS(FSRSParameters(enableFuzz: false), calendar: utc()), now: now, calendar: utc())
        #expect(q.isDueReview(s) == false)
        c.repeatDates = [StudyDay.start(of: now, calendar: utc())]
        #expect(q.isPlanDue(c, s))
        #expect(q.build(cards: [c], states: [c.id: s], newLimit: 0, allowsNew: { _ in true }).count == 1)
        // Once reviewed after the planned day began, it is no longer due.
        var after = s
        after.lastReview = now.addingTimeInterval(60)
        #expect(q.isPlanDue(c, after) == false)
    }

    // MARK: Schedule

    @Test func pauseAndResume() {
        let a = card("a"), b = card("b", suspended: true)
        let out = DeckAssistant.applySchedule([
            VPSScheduleAction(cardID: a.id.uuidString, action: .pause),
            VPSScheduleAction(cardID: b.id.uuidString, action: .resume),
            VPSScheduleAction(cardID: UUID().uuidString, action: .pause),   // unknown card
        ], cards: [a, b], states: [:], now: now, calendar: utc())
        #expect(out.paused == 1 && out.resumed == 1 && out.skipped == 1)
        #expect(out.updatedCards.first { $0.id == a.id }?.suspended == true)
        #expect(out.updatedCards.first { $0.id == b.id }?.suspended == false)
        #expect(out.entries.isEmpty)
    }

    @Test func setDueAppendsRescheduleWithoutTouchingStability() throws {
        let c = card()
        let (e, s) = learned(c)
        let f = FSRS(FSRSParameters(enableFuzz: false), calendar: utc())
        let out = DeckAssistant.applySchedule([VPSScheduleAction(cardID: c.id.uuidString, action: .setDue, dueDate: "2026-12-18")],
                                              cards: [c], states: [c.id: s], now: now, calendar: utc())
        #expect(out.rescheduled == 1)
        let entry = try #require(out.entries.first)
        #expect(entry.kind == .reschedule && entry.rating == nil)
        let replayed = f.replay([e, entry])[c.id]!
        #expect(replayed.stability == s.stability)
        #expect(replayed.difficulty == s.difficulty)
        #expect(replayed.reps == s.reps)
        #expect(CalendarDate(replayed.due!, calendar: utc()).description == "2026-12-18")
    }

    @Test func setDueOnNewCardPlansAReview() {
        let c = card()
        let out = DeckAssistant.applySchedule([VPSScheduleAction(cardID: c.id.uuidString, action: .setDue, dueDate: "2026-12-16")],
                                              cards: [c], states: [:], now: now, calendar: utc())
        #expect(out.entries.isEmpty && out.planned == 1)
        #expect(out.updatedCards.first?.repeatDates?.count == 1)
    }

    @Test func repeatBeforeSpreadsRepsEvenly() {
        let today = CalendarDate(year: 2026, month: 12, day: 14)
        let target = CalendarDate(year: 2026, month: 12, day: 23)
        let days = DeckAssistant.repeatDays(from: today, to: target, reps: 2, calendar: utc()).map { CalendarDate($0, calendar: utc()).description }
        #expect(days == ["2026-12-17", "2026-12-20"])
        #expect(DeckAssistant.repeatDays(from: today, to: today, reps: 3, calendar: utc()).count == 1)
        let c = card()
        let out = DeckAssistant.applySchedule([VPSScheduleAction(cardID: c.id.uuidString, action: .repeatBefore, targetDate: "2026-12-23", targetReps: 2)],
                                              cards: [c], states: [:], now: now, calendar: utc())
        #expect(out.updatedCards.first?.repeatDates?.count == 2)
        #expect(out.entries.isEmpty)
    }

    // MARK: Edits

    @Test func editKeepsRevisionAndReviewHistory() {
        let c = card("Old front")
        let (e, s) = learned(c)
        let edit = VPSProposedEdit(cardID: c.id.uuidString, oldFront: "Old front", newFront: "New front", oldBack: "B", newBack: "B2", reason: "clearer")
        let updated = DeckAssistant.applyEdit(edit, to: c, now: now)!
        #expect(updated.front == "New front" && updated.back == "B2")
        #expect(updated.id == c.id && updated.courseOrder == c.courseOrder)
        #expect(updated.revisions.count == 1 && updated.revisions[0].front == "Old front")
        // Review log is keyed by card id, which didn't change: the schedule replays identically.
        let f = FSRS(FSRSParameters(enableFuzz: false), calendar: utc())
        #expect(f.replay([e])[updated.id] == s)
        #expect(DeckAssistant.applyEdit(VPSProposedEdit(cardID: UUID().uuidString, newFront: "x"), to: c) == nil)
    }

    // MARK: New cards

    @Test func newCardsAreAppendedWithoutDuplicates() {
        let existing = [card("Existing front", order: 7)]
        let made = DeckAssistant.makeCards(courseID: course,
                                           proposals: [("Existing front", "b", [], nil), ("Brand new front", "b", ["x"], 3), ("", "b", [], nil)],
                                           existing: existing, extraTags: ["example-sheet"], now: now)
        #expect(made.count == 1)
        #expect(made[0].lecture == 3 && made[0].tags == ["x", "example-sheet"] && made[0].origin.kind == .claude)
        var all = made
        CourseOrder.assign(&all, after: existing)
        #expect(all[0].courseOrder == 8)
    }

    // MARK: Wire format

    @Test func fromSheetResponseDecodes() throws {
        let json = """
        {"cards":[{"front":"F","back":"B","tags":["t"],"source_sheet":"Sheet 1","source_question":"3","why_important":"key lemma"},{"front":"","back":"x"}],
         "summary":"1 card","provider":"agy"}
        """
        let r = try JSONCoding.decode(VPSSheetMiningResponse.self, from: Data(json.utf8))
        #expect(r.cards.count == 1)
        #expect(r.cards[0].sourceQuestion == "3" && r.cards[0].whyImportant == "key lemma")
        let empty = try JSONCoding.decode(VPSSheetMiningResponse.self, from: Data("{}".utf8))
        #expect(empty.cards.isEmpty)
        let req = VPSSheetMiningRequest(courseName: "LA", sheetName: "S1",
                                        questions: [VPSSheetMiningQuestion(number: "1", promptText: "p", solutionText: nil)],
                                        existingCardFronts: ["f"], sheetPDFBase64: nil)
        let text = String(decoding: try JSONCoding.encode(req, pretty: false), as: UTF8.self)
        #expect(text.contains("\"solution_text\":null") && text.contains("\"course_name\":\"LA\"") && text.contains("existing_card_fronts"))
    }

    @Test func deckChatResponseDecodes() throws {
        let id = UUID().uuidString
        let json = """
        {"reply":"Done","proposed_new_cards":[{"front":"F","back":"B","tags":[],"lecture_number":4}],
         "proposed_edits":[{"card_id":"\(id)","old_front":"a","new_front":"b","old_back":"c","new_back":"d","reason":"r"}],
         "proposed_schedule":{"summary":"Twice before Fri","actions":[
           {"card_id":"\(id)","action":"repeat_before","target_date":"2026-12-18","target_reps":2,"reason":"r"},
           {"card_id":"\(id)","action":"bogus"}]}}
        """
        let r = try JSONCoding.decode(VPSDeckChatResponse.self, from: Data(json.utf8))
        #expect(r.proposedNewCards.first?.lectureNumber == 4)
        #expect(r.proposedEdits.first?.newBack == "d")
        #expect(r.proposedSchedule?.actions.count == 1)
        #expect(r.proposedSchedule?.actions.first?.action == .repeatBefore)
        let bare = try JSONCoding.decode(VPSDeckChatResponse.self, from: Data("{\"reply\":\"hi\"}".utf8))
        #expect(bare.proposedSchedule == nil && bare.proposedEdits.isEmpty)
    }

    @Test func proposedCardsAreOptionalOnExistingResponses() throws {
        let plain = try JSONCoding.decode(VPSSocraticHintResponse.self, from: Data("{\"hint\":\"h\",\"hintLevel\":1}".utf8))
        #expect(plain.proposedCards == nil)
        let withCards = try JSONCoding.decode(VPSSocraticHintResponse.self, from:
            Data("{\"hint\":\"h\",\"hintLevel\":1,\"proposed_cards\":[{\"front\":\"f\",\"back\":\"b\",\"tags\":[],\"source_ref\":\"Q2\"}]}".utf8))
        #expect(withCards.proposedCards?.first?.sourceRef == "Q2")
        let eval = try JSONCoding.decode(VPSEvaluatePracticeResponse.self, from:
            Data("{\"verdict\":\"correct\",\"feedbackMarkdown\":\"ok\",\"proposed_cards\":[{\"front\":\"f\",\"back\":\"b\"}]}".utf8))
        #expect(eval.proposedCards?.count == 1)
    }

    @Test func questionTextIsCutByBands() {
        let pages = [SheetPageText(lines: [
            SheetTextLine("1. First question", x: 50, y: 100), SheetTextLine("more of one", x: 50, y: 120),
            SheetTextLine("2. Second question", x: 50, y: 300),
        ])]
        let layout = SheetLayout(pages: [SheetPageBand(width: 595, height: 842, left: 40, right: 555, top: 40, bottom: 800)], bands: [
            QuestionBand(number: 1, regions: [QuestionRegion(page: 0, rect: Rect(x: 0, y: 90, width: 595, height: 150))]),
            QuestionBand(number: 2, regions: [QuestionRegion(page: 0, rect: Rect(x: 0, y: 290, width: 595, height: 100))]),
        ])
        let texts = DeckAssistant.questionTexts(layout: layout, pages: pages)
        #expect(texts.map(\.number) == ["1", "2"])
        #expect(texts[0].text.contains("more of one") && !texts[0].text.contains("Second"))
    }
}
