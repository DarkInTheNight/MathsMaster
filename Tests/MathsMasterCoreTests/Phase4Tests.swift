import Foundation
import Testing
@testable import MathsMasterCore

private func makePhase4Course(
    id: UUID = UUID(),
    name: String,
    term: TermName = .michaelmas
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
        archived: false,
        part: .partIB
    )
}

private func phase4UTC(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: 0))!
}

// MARK: - 1. UnifiedSearch Non-Blocking Index, Top-40 Capping & Ranking

@Suite struct Phase4SearchTests {
    @Test func prebuiltIndexRanksMatchesCapsAtLimitAndReportsFilterCounts() {
        let courseLA = UUID()
        let courseProb = UUID()
        let courseNames = [courseLA: "Linear Algebra", courseProb: "Probability"]

        // Generate 65 matching cards + 2 documents to verify top-40 render cap & exact filter counts.
        var cards: [Card] = (0..<64).map { idx in
            Card.new(
                courseID: courseLA,
                front: "Theorem \(idx): Property of \\(\\text{eigenvalue}\\) decomposition",
                back: "Proof sketch involving \\(\\lambda\\) and eigenvectors."
            )
        }
        let exactCard = Card.new(
            courseID: courseLA,
            front: "eigenvalue",
            back: "Scalar \\(\\lambda\\) such that \\(Av = \\lambda v\\)."
        )
        cards.append(exactCard)

        let notes = SearchableDocument(
            id: UUID(),
            courseID: courseLA,
            kind: .lectureNotes,
            title: "Eigenvalue Lecture Notes",
            outline: [DocumentOutlineEntry(title: "Lecture 8: Eigenvalues", page: 22, level: 0)]
        )
        let paper = SearchableDocument(
            id: UUID(),
            courseID: courseProb,
            kind: .pastPaper,
            title: "2024 Paper 2 — Eigenvalue Question",
            pastPaperBadge: "2024 · Paper 2"
        )

        let index = UnifiedSearchIndex.build(cards: cards, documents: [notes, paper], courseNames: courseNames)
        let response = UnifiedSearch.search(
            query: "eigenvalue",
            filter: .all,
            index: index,
            limit: UnifiedSearch.defaultRenderLimit
        )

        #expect(response.results.count == 40)
        #expect(response.countsByFilter[.cards] == 65)
        #expect(response.countsByFilter[.notesAndSheets] == 2) // doc + outline heading
        #expect(response.countsByFilter[.pastPapers] == 1)
        #expect(response.countsByFilter[.all] == 68)

        // Exact-title card ranks #1 even though it was appended last.
        if case .card(let topID, _, _) = response.results.first?.kind {
            #expect(topID == exactCard.id)
        } else {
            Issue.record("Expected exact-match card to rank first")
        }

        // Switching filter to Past Papers returns only the past paper while keeping global counts accurate.
        let pastPaperOnly = UnifiedSearch.search(
            query: "eigenvalue",
            filter: .pastPapers,
            index: index,
            limit: UnifiedSearch.defaultRenderLimit
        )
        #expect(pastPaperOnly.results.count == 1)
        #expect(pastPaperOnly.countsByFilter[.cards] == 65)
        if case .document(let docID, let kind, _, _) = pastPaperOnly.results.first?.kind {
            #expect(docID == paper.id)
            #expect(kind == .pastPaper)
        } else {
            Issue.record("Expected past paper hit")
        }
    }

    @Test func debouncedDetachedSearchCancelsStaleTasksCleanly() async {
        let courseID = UUID()
        let cards = [
            Card.new(courseID: courseID, front: "Cauchy–Schwarz Inequality", back: "Inner product bound"),
            Card.new(courseID: courseID, front: "Sylow Theorems", back: "Finite group p-subgroups"),
        ]
        let index = UnifiedSearchIndex.build(cards: cards, documents: [], courseNames: [courseID: "Groups"])

        let staleTask = Task.detached(priority: .userInitiated) { () -> UnifiedSearchResponse? in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return nil }
            return UnifiedSearch.search(query: "Cauchy", index: index, limit: 40)
        }
        staleTask.cancel()
        let staleResult = await staleTask.value
        #expect(staleResult == nil)

        let liveTask = Task.detached(priority: .userInitiated) {
            UnifiedSearch.search(query: "Sylow", index: index, limit: 40)
        }
        let liveResult = await liveTask.value
        #expect(liveResult.results.count == 1)
        #expect(liveResult.results[0].title.contains("Sylow"))
    }
}

// MARK: - 2. ScheduleStoreFile icalURLs Round-Trip, Normalization & Conflict Merge

@Suite struct Phase4ScheduleStoreTests {
    @Test func scheduleStoreFileRoundTripsICalURLsAndDecodesLegacyJSON() throws {
        let urls = [
            "https://example.edu/timetable/2026-27.ical",
            "https://example.edu/timetable/2025-26.ical",
            "https://example.edu/timetable/2026-27.ical", // duplicate should be deduplicated
        ]
        let file = ScheduleStoreFile(
            version: 1,
            events: [],
            icalURLs: urls,
            updatedAt: phase4UTC(2026, 12, 11, 12, 0)
        )
        #expect(file.icalURLs.count == 2)

        let data = try JSONCoding.encode(file)
        let decoded = try JSONCoding.decode(ScheduleStoreFile.self, from: data)
        #expect(decoded.icalURLs == [
            "https://example.edu/timetable/2026-27.ical",
            "https://example.edu/timetable/2025-26.ical",
        ])

        // Legacy schedule.json without `icalURLs` or `isEstimated` still decodes cleanly.
        let legacyJSON = Data("""
        {
          "version": 1,
          "events": [
            {
              "id": "11111111-1111-4111-8111-111111111111",
              "kind": "exam",
              "title": "Part IB Paper 1",
              "start": "2027-06-01T08:00:00Z",
              "end": "2027-06-01T11:00:00Z"
            }
          ],
          "updatedAt": "2026-10-01T09:00:00Z"
        }
        """.utf8)
        let legacy = try JSONCoding.decode(ScheduleStoreFile.self, from: legacyJSON)
        #expect(legacy.icalURLs.isEmpty)
        #expect(legacy.events.count == 1)
        #expect(legacy.events[0].isEstimated == false)
    }

    @Test func normalizesWebcalURLsAndUnionsURLsOnConflictMerge() {
        #expect(
            ScheduleStoreFile.normalizedICalURL("  webcal://timetable.example.edu/feed.ical  ")
            == "https://timetable.example.edu/feed.ical"
        )
        #expect(ScheduleStoreFile.normalizedICalURL("not a url") == nil)
        #expect(ScheduleStoreFile.normalizedICalURL("ftp://example.edu/a.ical") == nil)

        let a = ScheduleStoreFile(
            events: [],
            icalURLs: ["https://example.edu/a.ical", "https://example.edu/shared.ical"],
            updatedAt: phase4UTC(2026, 12, 11, 10, 0)
        )
        let b = ScheduleStoreFile(
            events: [],
            icalURLs: ["https://example.edu/b.ical", "https://example.edu/shared.ical"],
            updatedAt: phase4UTC(2026, 12, 11, 11, 0)
        )
        let merged = ScheduleMerge.merge(a, b)
        #expect(merged.icalURLs == [
            "https://example.edu/b.ical",
            "https://example.edu/shared.ical",
            "https://example.edu/a.ical",
        ])
    }
}

// MARK: - 3. Estimated Cambridge Tripos Exam Generator

@Suite struct Phase4ExamEstimatorTests {
    @Test func generatesFourEarlyJuneWeekdayExamsMarkedEstimatedAndIdempotent() {
        let london = TimeZone(identifier: "Europe/London")!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = london

        let exams = CambridgeExamEstimator.estimatedExams(part: .partIB, examYear: 2027, timeZone: london)
        #expect(exams.count == 4)

        for (idx, exam) in exams.enumerated() {
            #expect(exam.kind == .exam)
            #expect(exam.isEstimated == true)
            #expect(exam.isImported == false)
            #expect(exam.title == "Part IB 2027 · Paper \(idx + 1)")
            #expect(exam.duration == 3 * 60 * 60)
            let comps = cal.dateComponents([.year, .month, .day, .hour, .weekday], from: exam.start)
            #expect(comps.year == 2027)
            #expect(comps.month == 6)
            #expect(comps.hour == 9)
            #expect(comps.weekday != 1 && comps.weekday != 7) // never Saturday or Sunday
        }

        // Idempotent merge: adding twice does not duplicate papers.
        let first = CambridgeExamEstimator.mergeEstimated(exams, into: [])
        #expect(first.addedCount == 4)
        #expect(first.events.count == 4)

        let second = CambridgeExamEstimator.mergeEstimated(exams, into: first.events)
        #expect(second.addedCount == 0)
        #expect(second.events.count == 4)

        // Part IA & Part II also generate 4 weekday June papers.
        let partIA = CambridgeExamEstimator.estimatedExams(part: .partIA, examYear: 2026, timeZone: london)
        let partII = CambridgeExamEstimator.estimatedExams(part: .partII, examYear: 2028, timeZone: london)
        #expect(partIA.count == 4)
        #expect(partII.count == 4)
        for exam in partIA + partII {
            let wd = cal.component(.weekday, from: exam.start)
            #expect(wd != 1 && wd != 7)
        }
    }
}

// MARK: - 4. Natural-Language Supervision Operation Applier

@Suite struct Phase4ScheduleAIApplierTests {
    @Test func appliesAddRescheduleDeleteAndPreservesLectures() throws {
        let prob = makePhase4Course(name: "Probability", term: .lent)
        let fluid = makePhase4Course(name: "Fluid Dynamics", term: .lent)

        let existingSupo = ScheduleEvent(
            kind: .supervision,
            title: "Probability Supervision",
            courseID: prob.id,
            start: phase4UTC(2026, 12, 15, 14, 0),
            end: phase4UTC(2026, 12, 15, 15, 0),
            location: "CMS MR4",
            notes: "Sheet 3"
        )
        let cancelledSupo = ScheduleEvent(
            kind: .supervision,
            title: "Old Supo",
            courseID: prob.id,
            start: phase4UTC(2026, 12, 16, 10, 0),
            end: phase4UTC(2026, 12, 16, 11, 0)
        )
        let lecture = ScheduleEvent(
            kind: .lecture,
            title: "Probability Lecture",
            courseID: prob.id,
            start: phase4UTC(2026, 12, 14, 9, 0),
            end: phase4UTC(2026, 12, 14, 10, 0),
            sourceICSUID: "cam-prob-1"
        )

        let ops: [VPSScheduleOperation] = [
            VPSScheduleOperation(
                op: .update,
                eventId: existingSupo.id.uuidString,
                title: "Probability Supervision",
                courseId: prob.id.uuidString,
                start: phase4UTC(2026, 12, 17, 16, 0),
                end: phase4UTC(2026, 12, 17, 17, 0),
                location: "CMS MR4",
                notes: nil
            ),
            VPSScheduleOperation(
                op: .add,
                eventId: nil,
                title: "Fluid Dynamics Supervision",
                courseId: fluid.id.uuidString,
                start: phase4UTC(2026, 12, 14, 11, 0),
                end: nil, // defaults to +1h
                location: "Trinity B3",
                notes: "Sheet 1"
            ),
            VPSScheduleOperation(
                op: .delete,
                eventId: cancelledSupo.id.uuidString
            ),
            // Safety check: deleting a lecture must be ignored by AI supervision applier.
            VPSScheduleOperation(
                op: .delete,
                eventId: lecture.id.uuidString
            ),
        ]

        let previews = ScheduleAIApplier.preview(operations: ops, existing: [existingSupo, cancelledSupo, lecture])
        #expect(previews.count == 4)
        #expect(previews[0].kind == .reschedule)
        #expect(previews[1].kind == .add)
        #expect(previews[2].kind == .delete)

        let applied = ScheduleAIApplier.apply(
            operations: ops,
            to: [existingSupo, cancelledSupo, lecture],
            courses: [prob, fluid]
        )
        #expect(applied.added == 1)
        #expect(applied.updated == 1)
        #expect(applied.deleted == 1)
        #expect(applied.events.count == 3) // moved supo + new fluid supo + preserved lecture

        let moved = try #require(applied.events.first { $0.id == existingSupo.id })
        #expect(moved.start == phase4UTC(2026, 12, 17, 16, 0))
        #expect(moved.notes == "Sheet 3") // preserved when op.notes is nil

        let addedFluid = try #require(applied.events.first { $0.title == "Fluid Dynamics Supervision" })
        #expect(addedFluid.courseID == fluid.id)
        #expect(addedFluid.duration == 3600)
        #expect(applied.events.contains { $0.id == lecture.id })
        #expect(!applied.events.contains { $0.id == cancelledSupo.id })
    }
}

// MARK: - 5. Today Mini-Calendar Grid & Dot Markers

@Suite struct Phase4MiniCalendarTests {
    @Test func weekStripMonthGridAndDotMarkersWorkCorrectly() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let friday = CalendarDate(year: 2026, month: 12, day: 11)

        let week = MiniCalendarLogic.weekDays(containing: friday, calendar: cal)
        #expect(week.count == 7)
        #expect(week.first == CalendarDate(year: 2026, month: 12, day: 7)) // Monday
        #expect(week.last == CalendarDate(year: 2026, month: 12, day: 13)) // Sunday

        let monthGrid = MiniCalendarLogic.monthGridDays(containing: friday, calendar: cal)
        #expect(monthGrid.count % 7 == 0)
        #expect(monthGrid.contains(CalendarDate(year: 2026, month: 12, day: 1)))
        #expect(monthGrid.contains(CalendarDate(year: 2026, month: 12, day: 31)))

        let lecture = ScheduleEvent(kind: .lecture, title: "LA", start: phase4UTC(2026, 12, 11, 9, 0), end: phase4UTC(2026, 12, 11, 10, 0))
        let supo = ScheduleEvent(kind: .supervision, title: "Supo", start: phase4UTC(2026, 12, 11, 14, 0), end: phase4UTC(2026, 12, 11, 15, 0))
        let markers = MiniCalendarLogic.markers(
            for: week,
            events: [lecture, supo],
            sheetDeadlines: [CalendarDate(year: 2026, month: 12, day: 12)],
            calendar: cal
        )
        #expect(markers[friday]?.hasLecture == true)
        #expect(markers[friday]?.hasSupervision == true)
        #expect(markers[friday]?.hasExam == false)
        #expect(markers[CalendarDate(year: 2026, month: 12, day: 12)]?.hasStudyBlockOrSheet == true)
    }
}

// MARK: - 6. VPSClient v0.16 Endpoints & Wire Decoding

@Suite struct Phase4VPSClientTests {
    private func makeClient(_ server: MockVPSServer) -> VPSClient {
        VPSClient(
            configuration: VPSConfiguration(baseURL: URL(string: "https://vps.example.test")!, token: server.token),
            transport: MockVPSTransport(server: server)
        )
    }

    @Test func v016EndpointsRoundTripAgainstMockVPSServer() async throws {
        let server = MockVPSServer()
        let client = makeClient(server)

        // 1. Status flags
        let status = try await client.status()
        #expect(status.voiceTranscribe == true)
        #expect(status.scheduleAI == true)
        #expect(status.supervisionsFeed == true)

        // 2. POST /v1/schedule/fetch-ical
        let ical = try await client.fetchICal(url: "https://timetable.example.edu/cal.ical")
        #expect(ical.ical.contains("BEGIN:VCALENDAR"))
        #expect((ical.bytes ?? 0) > 0)
        let parsed = ICSParser.parse(ical.ical)
        #expect(parsed.count == 1)

        // 3. POST /v1/schedule/apply-natural
        let natural = try await client.applyNaturalSchedule(
            instruction: "Add Probability supo Thursday 4pm",
            now: phase4UTC(2026, 12, 11, 10, 0),
            timezone: "Europe/London",
            courses: [VPSScheduleCourseRef(id: "c-prob", name: "Probability")],
            existingSupervisions: []
        )
        #expect(!natural.summary.isEmpty)
        #expect(natural.operations.count == 1)
        #expect(natural.operations[0].op == .add)
        #expect(natural.operations[0].title == "Probability Supervision")

        // 4. PUT /v1/calendar/supervisions & GET /v1/calendar/supervisions-feed-info
        let wire = VPSSupervisionWireEvent(
            id: "supo-1",
            title: "Probability Supervision",
            courseId: "c-prob",
            start: "2026-12-17T16:00:00Z",
            end: "2026-12-17T17:00:00Z",
            location: "CMS MR4",
            notes: "Sheet 3"
        )
        let syncResp = try await client.syncSupervisions([wire])
        #expect(syncResp.saved == 1)
        #expect(syncResp.eventCount == 1)
        #expect(syncResp.feedPath.hasPrefix("/v1/calendar/supervisions.ics?token="))

        let feedInfo = try await client.supervisionsFeedInfo()
        #expect(feedInfo.eventCount == 1)
        #expect(feedInfo.fullFeedURL(baseURL: client.configuration.baseURL)?.absoluteString
                == "https://vps.example.test/v1/calendar/supervisions.ics?token=cal_mock_secret")

        // 5. POST /v1/audio/transcribe
        let audioBytes = Data([0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70])
        let transcript = try await client.transcribeAudio(
            data: audioBytes,
            mediaType: "audio/m4a",
            contextHint: "supervision schedule"
        )
        #expect(transcript.text.contains("Probability"))
        #expect(server.lastTranscribeRequest?.mediaType == "audio/m4a")
        #expect(server.lastTranscribeRequest?.contextHint == "supervision schedule")

        #expect(server.requests.contains("POST /v1/schedule/fetch-ical"))
        #expect(server.requests.contains("POST /v1/schedule/apply-natural"))
        #expect(server.requests.contains("PUT /v1/calendar/supervisions"))
        #expect(server.requests.contains("GET /v1/calendar/supervisions-feed-info"))
        #expect(server.requests.contains("POST /v1/audio/transcribe"))
    }

    @Test func decodesServerApplyNaturalAndTranscribePayloadsDirectly() throws {
        let naturalJSON = Data("""
        {
          "provider": "agy",
          "model": "gemini-4-hydrogen-low",
          "durationMs": 8200,
          "summary": "Moved Probability Supervision to Thu 17 Dec 16:00.",
          "operations": [
            {
              "op": "update",
              "eventId": "supo-1",
              "title": "Probability Supervision",
              "courseId": "c-prob",
              "start": "2026-12-17T16:00:00Z",
              "end": "2026-12-17T17:00:00Z",
              "location": "CMS MR4",
              "notes": null
            },
            {
              "op": "add",
              "eventId": null,
              "title": "Fluid Dynamics Supervision",
              "courseId": "c-fd",
              "start": "2026-12-14T11:00:00Z",
              "end": "2026-12-14T12:00:00Z",
              "location": null,
              "notes": null
            }
          ]
        }
        """.utf8)
        let decoded = try JSONCoding.decode(VPSScheduleApplyNaturalResponse.self, from: naturalJSON)
        #expect(decoded.provider == "agy")
        #expect(decoded.operations.count == 2)
        #expect(decoded.operations[0].op == .update)
        #expect(decoded.operations[0].eventId == "supo-1")
        #expect(decoded.operations[0].start == phase4UTC(2026, 12, 17, 16, 0))
        #expect(decoded.operations[1].op == .add)
        #expect(decoded.operations[1].eventId == nil)

        let transcribeJSON = Data("""
        {
          "provider": "agy",
          "model": "gemini-4-hydrogen-low",
          "durationMs": 3200,
          "text": "Move my Probability supo from Tuesday 2pm to Thursday 4pm"
        }
        """.utf8)
        let t = try JSONCoding.decode(VPSAudioTranscribeResponse.self, from: transcribeJSON)
        #expect(t.provider == "agy")
        #expect(t.durationMs == 3200)
        #expect(t.text == "Move my Probability supo from Tuesday 2pm to Thursday 4pm")
    }

    @Test func googleCalendarPushStatusAndSyncRoundTripConfiguredAndUnconfigured() async throws {
        let server = MockVPSServer()
        let client = makeClient(server)

        // 1. Configured instant push
        let status = try await client.googleCalendarStatus()
        #expect(status.configured == true)
        #expect(status.mode == "apps_script")
        #expect(status.calendarName == "MathsMaster Supervisions")

        let wire = VPSSupervisionWireEvent(
            id: "supo-1",
            title: "Probability Supervision",
            courseId: "c-prob",
            start: "2026-12-17T16:00:00Z",
            end: "2026-12-17T17:00:00Z",
            location: "CMS MR4",
            notes: "Sheet 3"
        )
        let sync = try await client.syncGoogleCalendarSupervisions([wire])
        #expect(sync.ok == true)
        #expect(sync.configured == true)
        #expect(sync.mode == "apps_script")
        #expect(sync.created == 1)
        #expect(sync.updated == 0)
        #expect(sync.deleted == 0)
        #expect(sync.deltaSummary == "Synced: +1 / ~0 / -0")
        #expect(sync.syncedAt != nil)
        #expect(server.lastGCalSyncSupervisions.count == 1)
        #expect(server.requests.contains("GET /v1/calendar/gcal-status"))
        #expect(server.requests.contains("POST /v1/calendar/gcal-sync"))

        // 2. Unconfigured server returns HTTP 200 with ok=false, configured=false
        server.gcalConfigured = false
        let unconfStatus = try await client.googleCalendarStatus()
        #expect(unconfStatus.configured == false)
        #expect(unconfStatus.mode == "none")
        #expect(unconfStatus.calendarName == nil)

        let unconfSync = try await client.syncGoogleCalendarSupervisions([wire])
        #expect(unconfSync.ok == false)
        #expect(unconfSync.configured == false)
        #expect(unconfSync.mode == "none")
        #expect(unconfSync.error != nil)

        // 3. Exact server contract JSON decoding
        let rawStatus = Data(#"{"configured": true, "mode": "service_account", "calendarName": "MathsMaster Supervisions"}"#.utf8)
        let decodedStatus = try JSONCoding.decode(VPSGoogleCalendarStatus.self, from: rawStatus)
        #expect(decodedStatus.configured == true)
        #expect(decodedStatus.mode == "service_account")
        #expect(decodedStatus.calendarName == "MathsMaster Supervisions")

        let rawSync = Data(#"{"ok": true, "configured": true, "mode": "apps_script", "created": 1, "updated": 2, "deleted": 1, "unchanged": 4, "syncedAt": "2026-12-11T23:10:00Z"}"#.utf8)
        let decodedSync = try JSONCoding.decode(VPSGoogleCalendarSyncResponse.self, from: rawSync)
        #expect(decodedSync.ok == true)
        #expect(decodedSync.deltaSummary == "Synced: +1 / ~2 / -1")
        #expect(decodedSync.unchanged == 4)
        #expect(decodedSync.syncedAt == phase4UTC(2026, 12, 11, 23, 10))
    }
}
