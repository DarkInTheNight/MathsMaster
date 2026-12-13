import Foundation
import Testing
@testable import MathsMasterCore

private func v22UTC(_ y: Int, _ m: Int, _ d: Int, _ hour: Int = 0, _ min: Int = 0) -> Date {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    return cal.date(from: DateComponents(year: y, month: m, day: d, hour: hour, minute: min, second: 0))!
}

private func v22Calendar() -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    return cal
}

private func v22Supo(title: String = "Groups Supervision", start: Date, handIn: Date? = nil) -> ScheduleEvent {
    ScheduleEvent(kind: .supervision, title: title, start: start, end: start.addingTimeInterval(3600), handInDeadline: handIn)
}

// MARK: - Hand-in deadline on supervisions

@Suite struct HandInDeadlineTests {
    @Test func oldScheduleJSONWithoutHandInStillDecodes() throws {
        let json = """
        {"id":"11111111-1111-1111-1111-111111111111","kind":"supervision","title":"Old supo",
         "start":"2026-12-17T14:00:00Z","end":"2026-12-17T15:00:00Z"}
        """
        let event = try JSONCoding.decode(ScheduleEvent.self, from: Data(json.utf8))
        #expect(event.handInDeadline == nil)
        #expect(!event.hasHandIn)
        // A nil hand-in is not written at all, so older builds read the file unchanged.
        let again = String(decoding: try JSONCoding.encode(event), as: UTF8.self)
        #expect(!again.contains("handInDeadline"))
    }

    @Test func handInRoundTrips() throws {
        let event = v22Supo(start: v22UTC(2026, 12, 17, 14), handIn: v22UTC(2026, 12, 15, 17))
        let decoded = try JSONCoding.decode(ScheduleEvent.self, from: try JSONCoding.encode(event))
        #expect(decoded.handInDeadline == v22UTC(2026, 12, 15, 17))
        #expect(decoded == event)
        #expect(decoded.hasHandIn)
    }

    @Test func onlySupervisionsKeepAHandIn() {
        let exam = ScheduleEvent(kind: .exam, title: "Exam", start: v22UTC(2027, 6, 1, 9), end: v22UTC(2027, 6, 1, 12),
                                 handInDeadline: v22UTC(2027, 5, 30))
        #expect(exam.handInDeadline == nil)
    }

    @Test func defaultHandInIs5pmTwoDaysBefore() {
        let cal = v22Calendar()
        let handIn = ScheduleEvent.defaultHandIn(forSupervisionStart: v22UTC(2026, 12, 17, 14), calendar: cal)
        #expect(handIn == v22UTC(2026, 12, 15, 17))
    }

    @Test func wireEventCarriesISOHandIn() throws {
        let event = v22Supo(start: v22UTC(2026, 12, 17, 14), handIn: v22UTC(2026, 12, 15, 17))
        let wire = VPSSupervisionWireEvent(event: event)
        #expect(wire.handInDeadline == "2026-12-15T17:00:00Z")
        let none = VPSSupervisionWireEvent(event: v22Supo(start: v22UTC(2026, 12, 17, 14)))
        #expect(none.handInDeadline == nil)
        let json = String(decoding: try JSONCoding.encode(none), as: UTF8.self)
        #expect(!json.contains("handInDeadline"))
    }

    @Test func scheduleOperationDecodesHandIn() throws {
        let json = """
        {"op":"add","title":"Groups supo","start":"2026-12-17T14:00:00Z","end":"2026-12-17T15:00:00Z",
         "handInDeadline":"2026-12-15T17:00:00Z"}
        """
        let op = try JSONCoding.decode(VPSScheduleOperation.self, from: Data(json.utf8))
        #expect(op.handInDeadline == v22UTC(2026, 12, 15, 17))
        let plain = try JSONCoding.decode(VPSScheduleOperation.self, from: Data(#"{"op":"add","start":"2026-12-17T14:00:00Z"}"#.utf8))
        #expect(plain.handInDeadline == nil)
        let nullHandIn = try JSONCoding.decode(VPSScheduleOperation.self, from: Data(#"{"op":"update","eventId":"x","handInDeadline":null}"#.utf8))
        #expect(nullHandIn.handInDeadline == nil)
    }

    @Test func applierAddsAndUpdatesHandIn() throws {
        let supo = v22Supo(start: v22UTC(2026, 12, 17, 14), handIn: v22UTC(2026, 12, 15, 17))
        let ops = [
            VPSScheduleOperation(op: .add, title: "Groups supo", start: v22UTC(2026, 12, 18, 14),
                                 handInDeadline: v22UTC(2026, 12, 16, 17)),
            // "Move Algebra hand-in to Wednesday noon": a hand-in-only update must leave the supervision where it is.
            VPSScheduleOperation(op: .update, eventId: supo.id.uuidString, handInDeadline: v22UTC(2026, 12, 16, 12)),
        ]
        let previews = ScheduleAIApplier.preview(operations: ops, existing: [supo])
        #expect(previews[0].handInDeadline == v22UTC(2026, 12, 16, 17))
        #expect(previews[1].kind == .update)
        #expect(previews[1].handInDeadline == v22UTC(2026, 12, 16, 12))

        let applied = ScheduleAIApplier.apply(operations: ops, to: [supo], courses: [])
        #expect(applied.added == 1)
        #expect(applied.updated == 1)
        let moved = try #require(applied.events.first { $0.id == supo.id })
        #expect(moved.start == supo.start)
        #expect(moved.handInDeadline == v22UTC(2026, 12, 16, 12))
        let added = try #require(applied.events.first { $0.id != supo.id })
        #expect(added.handInDeadline == v22UTC(2026, 12, 16, 17))
    }

    @Test func updateWithoutHandInKeepsTheExistingOne() throws {
        let supo = v22Supo(start: v22UTC(2026, 12, 17, 14), handIn: v22UTC(2026, 12, 15, 17))
        let ops = [VPSScheduleOperation(op: .update, eventId: supo.id.uuidString, start: v22UTC(2026, 12, 17, 16))]
        let applied = ScheduleAIApplier.apply(operations: ops, to: [supo], courses: [])
        let moved = try #require(applied.events.first)
        #expect(moved.start == v22UTC(2026, 12, 17, 16))
        #expect(moved.handInDeadline == v22UTC(2026, 12, 15, 17))
    }

    @Test func planningListsHandInsAndFlagsOverdue() {
        let cal = v22Calendar()
        let now = v22UTC(2026, 12, 14, 10)
        let soon = v22Supo(title: "Groups", start: v22UTC(2026, 12, 17, 14), handIn: v22UTC(2026, 12, 15, 17))
        let overdue = v22Supo(title: "Analysis", start: v22UTC(2026, 12, 16, 14), handIn: v22UTC(2026, 12, 14, 9))
        let past = v22Supo(title: "Old", start: v22UTC(2026, 12, 10, 14), handIn: v22UTC(2026, 12, 8, 17))
        let none = v22Supo(title: "No hand-in", start: v22UTC(2026, 12, 18, 14))
        let items = HandInPlanning.items(events: [soon, overdue, past, none], courses: [], now: now, calendar: cal)
        #expect(items.map { $0.event.title } == ["Analysis", "Groups"])
        #expect(items[0].isOverdue)
        #expect(!items[1].isOverdue)
        #expect(items[1].daysUntil == 1)
        #expect(items[1].label == "Hand-in: Tue 17:00")
        #expect(items[1].countdown == "due in 1d")
        #expect(items[0].countdown == "overdue by 1h")
    }

    @Test func agendaPutsHandInOnItsOwnDay() throws {
        let cal = v22Calendar()
        let supo = v22Supo(start: v22UTC(2026, 12, 17, 14), handIn: v22UTC(2026, 12, 15, 17))
        let days = HandInPlanning.agenda(events: [supo], includePast: true, startOfToday: v22UTC(2026, 12, 14), calendar: cal)
        #expect(days.count == 2)
        #expect(days[0].day == CalendarDate(v22UTC(2026, 12, 15), calendar: cal))
        let first = try #require(days[0].entries.first)
        #expect(first.supervision?.id == supo.id)
        #expect(days[1].entries.first?.supervision == nil)
        // Past hand-ins stay hidden unless asked for.
        let hidden = HandInPlanning.agenda(events: [supo], includePast: false, startOfToday: v22UTC(2026, 12, 16), calendar: cal)
        #expect(hidden.count == 1)
    }

    @Test func miniCalendarMarksHandInDay() {
        let cal = v22Calendar()
        let supo = v22Supo(start: v22UTC(2026, 12, 17, 14), handIn: v22UTC(2026, 12, 15, 17))
        let days = MiniCalendarLogic.weekDays(containing: CalendarDate(v22UTC(2026, 12, 15), calendar: cal), calendar: cal)
        let markers = MiniCalendarLogic.markers(for: days, events: [supo], calendar: cal)
        #expect(markers[CalendarDate(v22UTC(2026, 12, 15), calendar: cal)]?.hasHandIn == true)
        #expect(markers[CalendarDate(v22UTC(2026, 12, 17), calendar: cal)]?.hasSupervision == true)
        #expect(markers[CalendarDate(v22UTC(2026, 12, 17), calendar: cal)]?.hasHandIn != true)
    }
}

// MARK: - Scratchpad geometry, reflips, weaknesses

@Suite struct ScratchpadGeometryTests {
    @Test func startsGenerousAndGrowsInSteps() {
        // max(1400, viewport × 2.5)
        #expect(ScratchpadGeometry.initialContentHeight(viewportHeight: 400) == 1400)
        #expect(ScratchpadGeometry.initialContentHeight(viewportHeight: 800) == 2000)
        // Fresh canvas, no ink.
        #expect(ScratchpadGeometry.contentHeight(viewportHeight: 400, currentHeight: 0, lowestInkY: 0) == 1400)
        // Ink more than 450 pt from the bottom: no growth.
        #expect(ScratchpadGeometry.contentHeight(viewportHeight: 400, currentHeight: 1400, lowestInkY: 900) == 1400)
        // Ink within 450 pt of the bottom: +900.
        #expect(ScratchpadGeometry.contentHeight(viewportHeight: 400, currentHeight: 1400, lowestInkY: 1000) == 2300)
        // Far below: several steps at once, and it never shrinks.
        #expect(ScratchpadGeometry.contentHeight(viewportHeight: 400, currentHeight: 1400, lowestInkY: 4000) == 5000)
        #expect(ScratchpadGeometry.contentHeight(viewportHeight: 400, currentHeight: 5000, lowestInkY: 10) == 5000)
    }

    @Test func cropRectPadsBy24AndClampsToTheCanvas() throws {
        let canvas = CGSize(width: 800, height: 1400)
        let ink = CGRect(x: 100, y: 200, width: 300, height: 120)
        let crop = try #require(ScratchpadGeometry.cropRect(inkBounds: ink, canvasSize: canvas))
        #expect(crop == CGRect(x: 76, y: 176, width: 348, height: 168))

        let corner = CGRect(x: 5, y: 10, width: 100, height: 50)
        let clamped = try #require(ScratchpadGeometry.cropRect(inkBounds: corner, canvasSize: canvas))
        #expect(clamped.minX == 0)
        #expect(clamped.minY == 0)
        #expect(clamped.maxX == 129)
        #expect(clamped.maxY == 84)

        let bottom = CGRect(x: 700, y: 1380, width: 90, height: 20)
        let atEdge = try #require(ScratchpadGeometry.cropRect(inkBounds: bottom, canvasSize: canvas))
        #expect(atEdge.maxX == 800)
        #expect(atEdge.maxY == 1400)
    }

    @Test func cropRectIsNilWithoutInk() {
        let canvas = CGSize(width: 800, height: 1400)
        #expect(ScratchpadGeometry.cropRect(inkBounds: .null, canvasSize: canvas) == nil)
        #expect(ScratchpadGeometry.cropRect(inkBounds: .zero, canvasSize: canvas) == nil)
        #expect(ScratchpadGeometry.cropRect(inkBounds: .infinite, canvasSize: canvas) == nil)
    }
}

@Suite struct ReflipTrackerTests {
    @Test func reflipCountsAndKeysAFreshScratchpadEachTime() {
        var tracker = ReflipTracker()
        #expect(tracker.count == 0)
        let g0 = tracker.scratchpadGeneration
        tracker.reflip()
        tracker.reflip()
        #expect(tracker.count == 2)
        #expect(tracker.scratchpadGeneration == g0 + 2)
        // A new card starts from zero but still gets a new scratchpad key.
        tracker.newCard()
        #expect(tracker.count == 0)
        #expect(tracker.scratchpadGeneration == g0 + 3)
    }

    @Test func reviewEntryLogsReflipsOnlyWhenPositive() throws {
        let zero = ReviewEntry(card: UUID(), t: Date(timeIntervalSince1970: 1_800_000_000), rating: .good, ms: 4000, reflips: 0)
        #expect(zero.reflips == nil)
        #expect(!String(decoding: try JSONCoding.encode(zero), as: UTF8.self).contains("reflips"))

        let two = ReviewEntry(card: UUID(), t: Date(timeIntervalSince1970: 1_800_000_000), rating: .good, ms: 4000, reflips: 2)
        let decoded = try JSONCoding.decode(ReviewEntry.self, from: try JSONCoding.encode(two))
        #expect(decoded.reflips == 2)
        #expect(decoded == two)

        // Log lines written before v0.22 still decode.
        let old = """
        {"id":"11111111-1111-1111-1111-111111111111","card":"22222222-2222-2222-2222-222222222222",
         "t":"2026-12-01T10:00:00Z","rating":3,"ms":1000}
        """
        #expect(try JSONCoding.decode(ReviewEntry.self, from: Data(old.utf8)).reflips == nil)
    }
}

@Suite struct FlashcardWeaknessPolicyTests {
    private func w(_ concept: String, severity: String? = nil) -> VPSDetectedWeakness {
        VPSDetectedWeakness(category: "sign_error", concept: concept, summary: "Dropped a sign", severity: severity)
    }

    @Test func majorOnlyDropsMinorButKeepsUnknownSeverity() {
        let detected = [w("A", severity: "minor"), w("B", severity: "major"), w("C")]
        let strict = FlashcardWeaknessPolicy.proposals(from: detected, majorOnly: true)
        #expect(strict.map(\.concept) == ["B", "C"])
        let all = FlashcardWeaknessPolicy.proposals(from: detected, majorOnly: false)
        #expect(all.map(\.concept) == ["A", "B", "C"])
    }

    @Test func duplicatesAndIncompleteItemsAreDropped() {
        let existing = [w("Rank-nullity")]
        let detected = [w("rank-nullity"), w("Determinant"), w("Determinant"),
                        VPSDetectedWeakness(category: "x", concept: " ", summary: "empty concept")]
        let result = FlashcardWeaknessPolicy.proposals(from: detected, majorOnly: true, excluding: existing)
        #expect(result.map(\.concept) == ["Determinant"])
    }

    @Test func majorOnlyDefaultsToOn() {
        let defaults = UserDefaults(suiteName: "mm-v022-\(UUID().uuidString)")!
        #expect(FlashcardWeaknessPolicy.majorOnly(defaults))
        defaults.set(false, forKey: FlashcardWeaknessPolicy.majorOnlyKey)
        #expect(!FlashcardWeaknessPolicy.majorOnly(defaults))
    }

    @Test func oldDetectedWeaknessJSONStillDecodes() throws {
        let json = #"{"category":"edge_case","concept":"Empty set","summary":"Assumed non-empty"}"#
        let decoded = try JSONCoding.decode(VPSDetectedWeakness.self, from: Data(json.utf8))
        #expect(decoded.severity == nil)
    }
}
