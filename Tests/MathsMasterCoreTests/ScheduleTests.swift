import Foundation
import Testing
@testable import MathsMasterCore

private func makeCourse(
    id: UUID = UUID(),
    name: String,
    term: TermName = .michaelmas,
    archived: Bool = false
) -> Course {
    Course(
        id: id,
        name: name,
        yearID: UUID(uuidString: "22222222-2222-2222-2222-222222222026")!,
        term: term,
        colour: .teal,
        folder: "Courses/\(name)",
        lectures: 24,
        examDate: nil,
        order: 0,
        archived: archived,
        part: .partIB
    )
}

private func londonCalendar() -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Europe/London")!
    return cal
}

private func utcDate(_ y: Int, _ m: Int, _ d: Int, _ hour: Int = 0, _ min: Int = 0) -> Date {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    return cal.date(from: DateComponents(year: y, month: m, day: d, hour: hour, minute: min, second: 0))!
}

private func londonDate(_ y: Int, _ m: Int, _ d: Int, _ hour: Int = 0, _ min: Int = 0) -> Date {
    londonCalendar().date(from: DateComponents(year: y, month: m, day: d, hour: hour, minute: min, second: 0))!
}

@Suite struct ScheduleTests {

    // MARK: - ICS Line Unfolding, Escaping & VALARM Isolation

    @Test func unfoldsFoldedLinesUnescapesAndIgnoresVAlarm() throws {
        let ics = [
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "PRODID:-//Cambridge Timetable//EN",
            "BEGIN:VEVENT",
            "UID:cam-la-001@timetable.cam.ac.uk",
            "DTSTART:20261008T090000Z",
            "DTEND:20261008T100000Z",
            "SUMMARY:Part IB: Linear ",
            " Algebra\\, Lecture 1",
            "LOCATION:MR2\\; Centre for ",
            "\tMathematical Sciences",
            "DESCRIPTION:Vector spaces\\nBasis and dimension",
            "BEGIN:VALARM",
            "ACTION:DISPLAY",
            "SUMMARY:Alarm summary must be ignored",
            "DESCRIPTION:Reminder 10m before",
            "END:VALARM",
            "END:VEVENT",
            "END:VCALENDAR",
        ].joined(separator: "\r\n")

        let la = makeCourse(name: "Linear Algebra")
        let events = ICSParser.parse(ics, courses: [la])
        #expect(events.count == 1)

        let event = try #require(events.first)
        #expect(event.kind == .lecture)
        #expect(event.title == "Part IB: Linear Algebra, Lecture 1")
        #expect(event.location == "MR2; Centre for Mathematical Sciences")
        #expect(event.notes == "Vector spaces\nBasis and dimension")
        #expect(event.sourceICSUID == "cam-la-001@timetable.cam.ac.uk")
        #expect(event.courseID == la.id)
        #expect(event.start == utcDate(2026, 10, 8, 9, 0))
        #expect(event.end == utcDate(2026, 10, 8, 10, 0))
    }

    // MARK: - Date / TimeZone / Duration Parsing

    @Test func parsesUTCTZIDQuotedTZIDAndDuration() throws {
        let ics = """
        BEGIN:VCALENDAR
        BEGIN:VEVENT
        UID:bst-lecture
        DTSTART;TZID=Europe/London:20261015T100000
        DURATION:PT50M
        SUMMARY:Analysis II
        END:VEVENT
        BEGIN:VEVENT
        UID:gmt-lecture
        DTSTART;TZID="Europe/London":20261105T100000
        DTEND;TZID="Europe/London":20261105T110000
        SUMMARY:Quantum Mechanics
        END:VEVENT
        BEGIN:VEVENT
        UID:all-day-event
        DTSTART;VALUE=DATE:20260602
        SUMMARY:Part IB Paper 1
        END:VEVENT
        END:VCALENDAR
        """

        let events = ICSParser.parse(ics, defaultTimeZone: TimeZone(identifier: "Europe/London")!)
        #expect(events.count == 3)

        // 15 Oct 2026 is BST (UTC+1), so 10:00 Europe/London == 09:00 UTC.
        let bst = try #require(events.first { $0.sourceICSUID == "bst-lecture" })
        #expect(bst.start == utcDate(2026, 10, 15, 9, 0))
        #expect(bst.end == utcDate(2026, 10, 15, 9, 50))

        // 5 Nov 2026 is GMT (UTC+0), so 10:00 Europe/London == 10:00 UTC.
        let gmt = try #require(events.first { $0.sourceICSUID == "gmt-lecture" })
        #expect(gmt.start == utcDate(2026, 11, 5, 10, 0))
        #expect(gmt.end == utcDate(2026, 11, 5, 11, 0))

        // All-day date defaults to 24h in defaultTimeZone.
        let allDay = try #require(events.first { $0.sourceICSUID == "all-day-event" })
        #expect(allDay.duration == 86_400)
    }

    // MARK: - RRULE Weekly Expansion (Cambridge Timetable + DST + EXDATE + RECURRENCE-ID)

    @Test func expandsWeeklyByDayWithCount() {
        // Mon 12 Oct 2026, MWF 10:00-11:00, 6 lectures -> 12, 14, 16, 19, 21, 23 Oct.
        let ics = """
        BEGIN:VCALENDAR
        BEGIN:VEVENT
        UID:mwf-methods@timetable.cam.ac.uk
        DTSTART;TZID=Europe/London:20261012T100000
        DTEND;TZID=Europe/London:20261012T110000
        RRULE:FREQ=WEEKLY;BYDAY=MO,WE,FR;COUNT=6
        SUMMARY:Methods
        LOCATION:Babbage Lecture Theatre
        END:VEVENT
        END:VCALENDAR
        """

        let events = ICSParser.parse(ics)
        #expect(events.count == 6)

        let cal = londonCalendar()
        let expectedDays = [12, 14, 16, 19, 21, 23]
        for (event, expectedDay) in zip(events, expectedDays) {
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: event.start)
            #expect(comps.year == 2026)
            #expect(comps.month == 10)
            #expect(comps.day == expectedDay)
            #expect(comps.hour == 10)
            #expect(comps.minute == 0)
            #expect(event.location == "Babbage Lecture Theatre")
        }
        // Every expanded occurrence gets its own deterministic sourceICSUID.
        #expect(Set(events.compactMap(\.sourceICSUID)).count == 6)
    }

    @Test func expandsWeeklyAcrossUKDSTWithUntilExdateAndRecurrenceOverride() throws {
        // UK clocks go back on Sun 25 Oct 2026 (BST -> GMT).
        // Tu/Th 11:00 London time from Thu 22 Oct to Thu 29 Oct:
        // Raw occurrences: Thu 22 Oct (BST), Tue 27 Oct (GMT), Thu 29 Oct (GMT).
        // Exclude Tue 27 Oct via EXDATE, and move Thu 29 Oct to MR3 at 12:00 via RECURRENCE-ID.
        let ics = """
        BEGIN:VCALENDAR
        BEGIN:VEVENT
        UID:qm-series@timetable.cam.ac.uk
        DTSTART;TZID=Europe/London:20261022T110000
        DTEND;TZID=Europe/London:20261022T120000
        RRULE:FREQ=WEEKLY;BYDAY=TU,TH;UNTIL=20261030T000000Z
        EXDATE;TZID=Europe/London:20261027T110000
        SUMMARY:Quantum Mechanics
        LOCATION:MR2
        END:VEVENT
        BEGIN:VEVENT
        UID:qm-series@timetable.cam.ac.uk
        RECURRENCE-ID;TZID=Europe/London:20261029T110000
        DTSTART;TZID=Europe/London:20261029T120000
        DTEND;TZID=Europe/London:20261029T130000
        SUMMARY:Quantum Mechanics
        LOCATION:MR3
        END:VEVENT
        END:VCALENDAR
        """

        let events = ICSParser.parse(ics)
        #expect(events.count == 2)

        let cal = londonCalendar()
        let first = events[0]
        let second = events[1]

        // Thu 22 Oct at 11:00 BST (= 10:00 UTC)
        #expect(first.start == londonDate(2026, 10, 22, 11, 0))
        #expect(first.location == "MR2")

        // Thu 29 Oct overridden to 12:00 GMT (= 12:00 UTC) in MR3
        let secondComps = cal.dateComponents([.year, .month, .day, .hour], from: second.start)
        #expect(secondComps.day == 29)
        #expect(secondComps.hour == 12)
        #expect(second.location == "MR3")
    }

    // MARK: - Cambridge Course Auto-Matching

    @Test func matchesCambridgeCourseTitlesAccurately() {
        let analysisI = makeCourse(name: "Analysis I", term: .lent)
        let analysisII = makeCourse(name: "Analysis II", term: .michaelmas)
        let methods = makeCourse(name: "Methods", term: .michaelmas)
        let complexMethods = makeCourse(name: "Complex Methods", term: .lent)
        let grm = makeCourse(name: "Groups, Rings and Modules", term: .lent)
        let linearAlg = makeCourse(name: "Linear Algebra", term: .michaelmas)

        let courses = [analysisI, analysisII, methods, complexMethods, grm, linearAlg]

        #expect(ICSParser.matchCourse(title: "Part IB: Linear Algebra (24L)", courses: courses)?.id == linearAlg.id)
        // Word-boundary check: Analysis II must not match Analysis I!
        #expect(ICSParser.matchCourse(title: "Mathematics Part IB - Analysis II", courses: courses)?.id == analysisII.id)
        #expect(ICSParser.matchCourse(title: "Analysis I (Lecture)", courses: courses)?.id == analysisI.id)
        // Longest phrase wins: Complex Methods must beat Methods!
        #expect(ICSParser.matchCourse(title: "Part IB: Complex Methods (16L)", courses: courses)?.id == complexMethods.id)
        #expect(ICSParser.matchCourse(title: "Methods - Dr. Jones", courses: courses)?.id == methods.id)
        // Ampersand & punctuation normalization
        #expect(ICSParser.matchCourse(title: "Groups, Rings & Modules", courses: courses)?.id == grm.id)
        // Legacy alias from CourseTemplate.renamedFrom ("Analysis and Topology" -> "Analysis II")
        #expect(ICSParser.matchCourse(title: "Analysis and Topology (Part IB)", courses: courses)?.id == analysisII.id)
        // Unrelated title returns nil
        #expect(ICSParser.matchCourse(title: "College Formal Hall", courses: courses) == nil)
    }

    // MARK: - Idempotent Re-import

    @Test func reimportingICSUpdatesLecturesWithoutDuplicatingOrTouchingManualEvents() throws {
        let la = makeCourse(name: "Linear Algebra")
        let prob = makeCourse(name: "Probability", term: .lent)

        let initialICS = """
        BEGIN:VCALENDAR
        BEGIN:VEVENT
        UID:la-1@cam
        DTSTART:20261008T090000Z
        DTEND:20261008T100000Z
        SUMMARY:Linear Algebra
        LOCATION:MR2
        END:VEVENT
        END:VCALENDAR
        """

        let firstBatch = ICSParser.parse(initialICS, courses: [la, prob])
        let firstMerge = ICSParser.mergeImported(firstBatch, into: [])
        #expect(firstMerge.events.count == 1)
        #expect(firstMerge.summary.addedCount == 1)
        #expect(firstMerge.summary.updatedCount == 0)
        #expect(firstMerge.summary.matchedCourseCount == 1)
        #expect(firstMerge.summary.headline == "Imported 1 lecture across 1 course")

        // User adds notes to the imported lecture plus manual supervision & exam.
        var existing = firstMerge.events
        let originalLectureID = existing[0].id
        existing[0].notes = "Bring example sheet 1"

        let manualSupo = ScheduleEvent(
            kind: .supervision,
            title: "Probability Supervision",
            courseID: prob.id,
            start: utcDate(2026, 10, 15, 14, 0),
            end: utcDate(2026, 10, 15, 15, 0),
            linkedSheetName: "Example Sheet 1"
        )
        let manualExam = ScheduleEvent(
            kind: .exam,
            title: "Part IB Paper 1",
            courseID: la.id,
            start: utcDate(2027, 6, 1, 9, 0),
            end: utcDate(2027, 6, 1, 12, 0)
        )
        existing.append(contentsOf: [manualSupo, manualExam])

        // Updated ICS: room changed for la-1, plus a new lecture la-2.
        let updatedICS = """
        BEGIN:VCALENDAR
        BEGIN:VEVENT
        UID:la-1@cam
        DTSTART:20261008T090000Z
        DTEND:20261008T100000Z
        SUMMARY:Linear Algebra
        LOCATION:Babbage Theatre
        END:VEVENT
        BEGIN:VEVENT
        UID:la-2@cam
        DTSTART:20261010T090000Z
        DTEND:20261010T100000Z
        SUMMARY:Linear Algebra
        LOCATION:Babbage Theatre
        END:VEVENT
        END:VCALENDAR
        """

        let secondBatch = ICSParser.parse(updatedICS, courses: [la, prob])
        let secondMerge = ICSParser.mergeImported(secondBatch, into: existing)

        // 2 lectures + 1 manual supo + 1 manual exam = 4 total (no duplicate la-1!).
        #expect(secondMerge.events.count == 4)
        #expect(secondMerge.summary.importedCount == 2)
        #expect(secondMerge.summary.addedCount == 1)
        #expect(secondMerge.summary.updatedCount == 1)

        let updatedLecture = try #require(secondMerge.events.first { $0.sourceICSUID == "la-1@cam" })
        #expect(updatedLecture.id == originalLectureID)
        #expect(updatedLecture.location == "Babbage Theatre")
        #expect(updatedLecture.notes == "Bring example sheet 1")

        #expect(secondMerge.events.contains { $0.id == manualSupo.id })
        #expect(secondMerge.events.contains { $0.id == manualExam.id })
    }

    // MARK: - StudyPlanner: Supervisions & Daily Sheet Targets

    @Test func studyPlannerComputesSupervisionDailyQuestionTargets() throws {
        let prob = makeCourse(name: "Probability", term: .lent)
        let cal = londonCalendar()
        // Now: Monday 12 Oct 2026, 09:00
        let now = londonDate(2026, 10, 12, 9, 0)
        // Supervision: Thursday 15 Oct 2026, 14:00 (3 days away)
        let supo = ScheduleEvent(
            kind: .supervision,
            title: "Probability Supo",
            courseID: prob.id,
            start: londonDate(2026, 10, 15, 14, 0),
            end: londonDate(2026, 10, 15, 15, 0),
            linkedSheetName: "Sheet 2"
        )
        // Far-off supervision (20 days away — outside 14-day horizon)
        let farSupo = ScheduleEvent(
            kind: .supervision,
            title: "Later Supo",
            courseID: prob.id,
            start: londonDate(2026, 11, 1, 14, 0),
            end: londonDate(2026, 11, 1, 15, 0)
        )

        let sheet1 = PlannerSheetSnapshot(
            id: UUID(), courseID: prob.id, title: "Sheet 1",
            totalQuestions: 10, doneQuestions: 10, stuckQuestions: 0
        )
        let sheet2 = PlannerSheetSnapshot(
            id: UUID(), courseID: prob.id, title: "Sheet 2",
            totalQuestions: 12, doneQuestions: 4, stuckQuestions: 1
        )

        let plan = StudyPlanner.build(
            events: [supo, farSupo],
            courses: [prob],
            sheets: [sheet1, sheet2],
            cards: [],
            cardStates: [:],
            now: now,
            calendar: cal
        )

        #expect(plan.upcomingSupervisions.count == 1)
        #expect(plan.hasTodayHighlight == true)

        let item = try #require(plan.upcomingSupervisions.first)
        #expect(item.daysUntil == 3)
        #expect(item.linkedSheet?.id == sheet2.id)
        #expect(item.remainingQuestions == 8)
        #expect(item.stuckQuestions == 1)
        // ceil(8 / 3) = 3 questions/day
        #expect(item.questionsPerDay == 3)
        #expect(item.targetSummary.contains("3 questions/day"))
        #expect(item.targetSummary.contains("Thursday"))
        #expect(item.targetSummary.contains("Probability"))
    }

    // MARK: - StudyPlanner: Exam Countdowns & Review Priority

    @Test func studyPlannerPrioritizesUrgentUnderMasteredExams() throws {
        let la = makeCourse(name: "Linear Algebra")
        let qm = makeCourse(name: "Quantum Mechanics")
        let cal = londonCalendar()
        let now = londonDate(2027, 5, 10, 9, 0)

        // QM exam in 12 days (weak mastery, due cards)
        let qmExam = ScheduleEvent(
            kind: .exam,
            title: "Quantum Mechanics Paper",
            courseID: qm.id,
            start: londonDate(2027, 5, 22, 9, 0),
            end: londonDate(2027, 5, 22, 12, 0)
        )
        // LA exam in 25 days (high mastery, no due cards)
        let laExam = ScheduleEvent(
            kind: .exam,
            title: "Linear Algebra Paper",
            courseID: la.id,
            start: londonDate(2027, 6, 4, 9, 0),
            end: londonDate(2027, 6, 4, 12, 0)
        )

        let qmCards = (0..<4).map { i in Card.new(courseID: qm.id, front: "QM \(i)", back: "B") }
        let laCards = (0..<4).map { i in Card.new(courseID: la.id, front: "LA \(i)", back: "B") }

        var states: [UUID: CardSchedule] = [:]
        // QM: 2 due review cards, 2 new cards -> 0% mature
        for card in qmCards.prefix(2) {
            states[card.id] = CardSchedule(
                phase: .review, stability: 3, difficulty: 6,
                due: now.addingTimeInterval(-3600),
                lastReview: now.addingTimeInterval(-4 * 86_400),
                intervalDays: 3, reps: 2
            )
        }
        // LA: all 4 mature, due in 30 days -> 100% mature, 0 due
        for card in laCards {
            states[card.id] = CardSchedule(
                phase: .review, stability: 45, difficulty: 3,
                due: now.addingTimeInterval(30 * 86_400),
                lastReview: now.addingTimeInterval(-5 * 86_400),
                intervalDays: 35, reps: 6
            )
        }

        let plan = StudyPlanner.build(
            events: [laExam, qmExam],
            courses: [la, qm],
            sheets: [],
            cards: qmCards + laCards,
            cardStates: states,
            now: now,
            calendar: cal
        )

        #expect(plan.examCountdowns.count == 2)
        #expect(plan.examCountdowns[0].event.id == qmExam.id)
        #expect(plan.examCountdowns[0].daysUntil == 12)
        #expect(plan.examCountdowns[1].event.id == laExam.id)
        #expect(plan.examCountdowns[1].daysUntil == 25)

        // QM must be #1 priority for Today's review focus!
        let topFocus = try #require(plan.prioritizedExamFocus.first)
        #expect(topFocus.event.id == qmExam.id)
        #expect(topFocus.dueCards == 2)
        #expect(topFocus.matureCards == 0)
        #expect(topFocus.masteryFraction == 0.0)
        #expect(topFocus.focusSuggestion.contains("2 cards due"))

        let secondFocus = plan.prioritizedExamFocus[1]
        #expect(secondFocus.event.id == laExam.id)
        #expect(secondFocus.dueCards == 0)
        #expect(secondFocus.matureCards == 4)
        #expect(secondFocus.masteryFraction == 1.0)
        #expect(topFocus.priorityScore > secondFocus.priorityScore)
        #expect(plan.hasTodayHighlight == true)
    }

    @Test func todayHighlightHiddenWhenOnlyFarExamsExist() {
        let la = makeCourse(name: "Linear Algebra")
        let cal = londonCalendar()
        let now = londonDate(2026, 10, 12, 9, 0)
        // Exam > 60 days away
        let exam = ScheduleEvent(
            kind: .exam,
            title: "Tripos Paper 1",
            courseID: la.id,
            start: londonDate(2027, 6, 1, 9, 0),
            end: londonDate(2027, 6, 1, 12, 0)
        )
        let plan = StudyPlanner.build(events: [exam], courses: [la], sheets: [], cards: [], cardStates: [:], now: now, calendar: cal)
        #expect(plan.examCountdowns.count == 1)
        #expect(plan.soonExams.isEmpty)
        #expect(plan.hasTodayHighlight == false)
    }

    // MARK: - JSON Round-Trip, Conflict Merge & Backup Rules

    @Test func scheduleStoreFileRoundTripsThroughJSONCoding() throws {
        let courseID = UUID()
        let events = [
            ScheduleEvent(
                kind: .lecture,
                title: "Linear Algebra",
                courseID: courseID,
                start: utcDate(2026, 10, 8, 9, 0),
                end: utcDate(2026, 10, 8, 10, 0),
                location: "MR2",
                notes: "Chapter 1",
                linkedSheetName: nil,
                sourceICSUID: "la-1@cam"
            ),
            ScheduleEvent(
                kind: .supervision,
                title: "Linear Algebra Supervision",
                courseID: courseID,
                start: utcDate(2026, 10, 15, 14, 0),
                end: utcDate(2026, 10, 15, 15, 0),
                location: "Trinity E4",
                notes: "Hand in by Wed 5pm",
                linkedSheetName: "Example Sheet 1",
                sourceICSUID: nil
            ),
        ]
        let file = ScheduleStoreFile(version: 1, events: events, updatedAt: utcDate(2026, 10, 7, 12, 0))
        let data = try JSONCoding.encode(file)
        let decoded = try JSONCoding.decode(ScheduleStoreFile.self, from: data)
        #expect(decoded == file)
    }

    @Test func scheduleMergeCombinesConflictCopiesWithoutLosingManualEvents() {
        let lectureA = ScheduleEvent(
            kind: .lecture, title: "Linear Algebra", start: utcDate(2026, 10, 8, 9, 0), end: utcDate(2026, 10, 8, 10, 0),
            location: "MR2", sourceICSUID: "la-1"
        )
        let lectureB = ScheduleEvent(
            kind: .lecture, title: "Linear Algebra", start: utcDate(2026, 10, 8, 9, 0), end: utcDate(2026, 10, 8, 10, 0),
            location: "MR3", sourceICSUID: "la-1"
        )
        let supo = ScheduleEvent(
            kind: .supervision, title: "Supo", start: utcDate(2026, 10, 15, 14, 0), end: utcDate(2026, 10, 15, 15, 0)
        )
        let exam = ScheduleEvent(
            kind: .exam, title: "Exam", start: utcDate(2027, 6, 1, 9, 0), end: utcDate(2027, 6, 1, 12, 0)
        )

        let older = ScheduleStoreFile(events: [lectureA, supo], updatedAt: utcDate(2026, 10, 8, 10, 0))
        let newer = ScheduleStoreFile(events: [lectureB, exam], updatedAt: utcDate(2026, 10, 8, 11, 0))

        let merged = ScheduleMerge.merge(older, newer)
        #expect(merged.events.count == 3)
        #expect(merged.events.first { $0.sourceICSUID == "la-1" }?.location == "MR3")
        #expect(merged.events.contains { $0.id == supo.id })
        #expect(merged.events.contains { $0.id == exam.id })

        #expect(BackupRules.shouldUpload(LibraryLayout.scheduleFile) == true)
        #expect(BackupRules.isConflictCopy("schedule (1).json") == true)
        #expect(BackupRules.shouldUpload("schedule (1).json") == false)
    }
}
