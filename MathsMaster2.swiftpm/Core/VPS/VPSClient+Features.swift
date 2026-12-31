import Foundation

// Feature endpoints (v0.1x: sheets, AI study, coaching, outlines, schedule, calendar, audio, search), split from VPSClient.swift.

extension VPSClient {
    // MARK: Example sheets

    /// `POST /v1/sheets/detect-questions`: fast vision-based question bounding-box detection (45 s timeout, matching server `sheets_timeout_s`).
    func detectSheetQuestions(
        filename: String,
        pages: [VPSSheetPageImage],
        mode: String? = nil,
        expectedQuestions: [VPSExpectedQuestion]? = nil,
        timeout: TimeInterval = 45
    ) async throws -> VPSSheetDetectResponse {
        let payload = VPSSheetDetectRequest(
            filename: filename,
            pages: pages,
            mode: mode,
            expectedQuestions: expectedQuestions
        )
        return try await json(
            VPSSheetDetectResponse.self, "POST", "/v1/sheets/detect-questions",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    // MARK: AI study helpers

    /// `POST /v1/cards/gather-topic`: selects flashcards matching a topic in study order and lists missing concepts (45 s timeout).
    func gatherTopicCards(
        topic: String,
        courseName: String? = nil,
        cards: [VPSStudyCardSummary],
        timeout: TimeInterval = 45
    ) async throws -> VPSStudyCardsResponse {
        let trimmedTopic = String(topic.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        let trimmedCourse = courseName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = VPSTopicGatherRequest(
            topic: trimmedTopic,
            courseName: trimmedCourse?.isEmpty == false ? String(trimmedCourse!.prefix(200)) : nil,
            cards: Array(cards.prefix(1000))
        )
        return try await json(
            VPSStudyCardsResponse.self, "POST", "/v1/cards/gather-topic",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    /// `POST /v1/sheets/theory-cards`: identifies theory flashcards needed for an example-sheet question or whole sheet (45 s timeout).
    func sheetTheoryCards(
        filename: String,
        questionNumber: Int? = nil,
        questionText: String? = nil,
        pages: [VPSSheetTheoryPage],
        cards: [VPSStudyCardSummary],
        sheetHash: String? = nil,
        courseId: String? = nil,
        generateMissingCards: Bool = false,
        timeout: TimeInterval = 45
    ) async throws -> VPSStudyCardsResponse {
        let cleanFilename = String(filename.trimmingCharacters(in: .whitespacesAndNewlines).prefix(255))
        let cleanText = questionText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = VPSSheetTheoryRequest(
            filename: cleanFilename.isEmpty ? "sheet.pdf" : cleanFilename,
            questionNumber: questionNumber.flatMap { $0 >= 1 ? $0 : nil },
            questionText: cleanText?.isEmpty == false ? String(cleanText!.prefix(20_000)) : nil,
            pages: Array(pages.prefix(8)),
            cards: Array(cards.prefix(1000)),
            sheetHash: Self.cleanOptional(sheetHash, maxLength: 64),
            courseId: Self.cleanOptional(courseId, maxLength: 128),
            generateMissingCards: generateMissingCards ? true : nil
        )
        return try await json(
            VPSStudyCardsResponse.self, "POST", "/v1/sheets/theory-cards",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    // MARK: Question AI Chat (`/v1/sheets/question-chat/*`)

    /// `POST /v1/sheets/question-chat/{thread_id}`: streams an Antigravity supervisor reply as SSE.
    func sendQuestionChatMessage(threadId: String, _ payload: VPSQuestionChatRequest) -> AsyncThrowingStream<VPSQuestionChatEvent, Error> {
        do {
            let body = try JSONCoding.encode(payload, pretty: false)
            let req = try request(
                "POST",
                "/v1/sheets/question-chat/" + Self.encodedSegment(threadId),
                body: body,
                headers: ["Content-Type": "application/json", "Accept": "text/event-stream"]
            )
            return questionChatEventStream(req)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: VPSError.from(error)) }
        }
    }

    /// `GET /v1/sheets/question-chat/{thread_id}/runs/{run_id}/events?after=`: re-attach after sleep/disconnect.
    func questionChatEvents(threadId: String, runId: String, after: Int = -1) -> AsyncThrowingStream<VPSQuestionChatEvent, Error> {
        do {
            let path = "/v1/sheets/question-chat/\(Self.encodedSegment(threadId))/runs/\(Self.encodedSegment(runId))/events?after=\(after)"
            let req = try request("GET", path, headers: ["Accept": "text/event-stream"])
            return questionChatEventStream(req)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: VPSError.from(error)) }
        }
    }

    /// `GET /v1/sheets/question-chat/{thread_id}`: fetches the server's persisted copy of a question chat thread.
    func questionChatThread(id: String) async throws -> VPSQuestionChatThread {
        try await json(VPSQuestionChatThread.self, "GET", "/v1/sheets/question-chat/" + Self.encodedSegment(id))
    }

    /// `DELETE /v1/sheets/question-chat/{thread_id}`: resets the server-side AI session for this question.
    func deleteQuestionChatThread(id: String) async throws {
        _ = try await raw("DELETE", "/v1/sheets/question-chat/" + Self.encodedSegment(id))
    }

    private func questionChatEventStream(_ urlRequest: URLRequest) -> AsyncThrowingStream<VPSQuestionChatEvent, Error> {
        let transport = self.transport
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (status, _, lines) = try await transport.stream(urlRequest)
                    guard (200..<300).contains(status) else {
                        var body = ""
                        for try await line in lines { body += line }
                        throw VPSError.from(status: status, body: Data(body.utf8))
                    }
                    var parser = SSEParser()
                    for try await line in lines {
                        if let (name, data) = parser.feed(line), let event = SSEParser.questionChatEvent(name: name, data: data) {
                            continuation.yield(event)
                            if case .done = event { break }
                            if case .error = event { break }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: VPSError.from(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `POST /v1/sheets/hint`: deeply Socratic multi-method hint (levels 1/2/3) that inspects student working first (45 s timeout).
    func requestSocraticHint(
        filename: String,
        questionNumber: Int,
        hintLevel: Int,
        questionPages: [VPSSheetTheoryPage] = [],
        attemptImage: Data? = nil,
        attemptMediaType: String? = nil,
        questionText: String? = nil,
        studentMessage: String? = nil,
        sheetHash: String? = nil,
        courseId: String? = nil,
        timeout: TimeInterval = 45
    ) async throws -> VPSSocraticHintResponse {
        let cleanFilename = String(filename.trimmingCharacters(in: .whitespacesAndNewlines).prefix(255))
        let payload = VPSSocraticHintRequest(
            filename: cleanFilename.isEmpty ? "sheet.pdf" : cleanFilename,
            questionNumber: max(1, questionNumber),
            hintLevel: min(3, max(1, hintLevel)),
            questionPages: Array(questionPages.prefix(8)),
            attemptImage: attemptImage.flatMap { $0.isEmpty ? nil : $0.base64EncodedString() },
            attemptMediaType: attemptImage != nil ? (Self.cleanOptional(attemptMediaType, maxLength: 64) ?? "image/png") : nil,
            questionText: Self.cleanOptional(questionText, maxLength: 20_000),
            studentMessage: Self.cleanOptional(studentMessage, maxLength: 4_000),
            sheetHash: Self.cleanOptional(sheetHash, maxLength: 64),
            courseId: Self.cleanOptional(courseId, maxLength: 128)
        )
        return try await json(
            VPSSocraticHintResponse.self, "POST", "/v1/sheets/hint",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    /// `POST /v1/sheets/prepare-solutions`: queues a background job to solve a sheet/paper once and cache hidden `solutions.json`.
    func prepareSheetSolutions(
        filename: String,
        pages: [VPSSheetTheoryPage] = [],
        sheetHash: String? = nil,
        courseId: String? = nil,
        documentPath: String? = nil,
        questionText: String? = nil,
        questionNumbers: [Int]? = nil,
        force: Bool = false,
        timeout: TimeInterval = 45
    ) async throws -> VPSPrepareSolutionsResponse {
        let cleanFilename = String(filename.trimmingCharacters(in: .whitespacesAndNewlines).prefix(255))
        let payload = VPSPrepareSolutionsRequest(
            filename: cleanFilename.isEmpty ? "sheet.pdf" : cleanFilename,
            sheetHash: Self.cleanOptional(sheetHash, maxLength: 64),
            courseId: Self.cleanOptional(courseId, maxLength: 128),
            documentPath: Self.cleanOptional(documentPath, maxLength: 512),
            questionText: Self.cleanOptional(questionText, maxLength: 40_000),
            questionNumbers: questionNumbers?.filter { $0 >= 1 },
            pages: Array(pages.prefix(12)),
            force: force
        )
        return try await json(
            VPSPrepareSolutionsResponse.self, "POST", "/v1/sheets/prepare-solutions",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    /// `GET /v1/sheets/solutions-status`: checks whether cached `solutions.json` exists or is being prepared for a sheet.
    func sheetSolutionsStatus(
        filename: String? = nil,
        sheetHash: String? = nil,
        courseId: String? = nil,
        questionNumber: Int? = nil,
        timeout: TimeInterval = 20
    ) async throws -> VPSSolutionsStatusResponse {
        var query: [String] = []
        if let hash = Self.cleanOptional(sheetHash, maxLength: 64) {
            query.append("sheetHash=" + Self.encodedQuery(hash))
        }
        if let name = Self.cleanOptional(filename, maxLength: 255) {
            query.append("filename=" + Self.encodedQuery(name))
        }
        if let cid = Self.cleanOptional(courseId, maxLength: 128) {
            query.append("courseId=" + Self.encodedQuery(cid))
        }
        if let q = questionNumber, q >= 1 {
            query.append("questionNumber=\(q)")
        }
        let path = query.isEmpty ? "/v1/sheets/solutions-status" : "/v1/sheets/solutions-status?" + query.joined(separator: "&")
        return try await json(VPSSolutionsStatusResponse.self, "GET", path, timeout: timeout)
    }

    // MARK: AI Coaching & Blind Practice (#8)

    /// `POST /v1/coaching/blind-practice`: generates a Cambridge Tripos-style blind practice question
    /// targeting 1–2 active weaknesses without spoiling them (45 s timeout).
    func generateBlindPractice(
        courseName: String,
        weaknesses: [VPSWeaknessIn],
        recentQuestionSnippets: [String] = [],
        difficulty: PracticeDifficulty = .standard,
        timeout: TimeInterval = 45
    ) async throws -> VPSBlindPracticeResponse {
        let cleanCourse = String(courseName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        let cleanSnippets = recentQuestionSnippets
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(30)
            .map { String($0.prefix(400)) }
        let payload = VPSBlindPracticeRequest(
            courseName: cleanCourse,
            weaknesses: Array(weaknesses.prefix(100)),
            recentQuestionSnippets: cleanSnippets,
            difficulty: difficulty.rawValue
        )
        return try await json(
            VPSBlindPracticeResponse.self, "POST", "/v1/coaching/blind-practice",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    /// `POST /v1/coaching/evaluate-practice`: evaluates a handwritten and/or typed blind practice attempt
    /// using Socratic multi-method pedagogy (45 s timeout).
    func evaluateBlindPractice(
        courseName: String,
        questionMarkdown: String,
        targetWeaknessIds: [String],
        hiddenTrapNote: String = "",
        attemptImage: Data? = nil,
        attemptMediaType: String? = "image/png",
        attemptText: String? = nil,
        timeout: TimeInterval = 45
    ) async throws -> VPSEvaluatePracticeResponse {
        let cleanCourse = String(courseName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        let cleanQuestion = String(questionMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).prefix(20_000))
        let cleanTrap = String(hiddenTrapNote.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4_000))
        let cleanText = attemptText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = VPSEvaluatePracticeRequest(
            courseName: cleanCourse,
            questionMarkdown: cleanQuestion,
            targetWeaknessIds: Array(targetWeaknessIds.prefix(10)),
            hiddenTrapNote: cleanTrap,
            attemptImage: attemptImage.map { $0.base64EncodedString() },
            attemptMediaType: attemptImage != nil ? (attemptMediaType ?? "image/png") : nil,
            attemptText: cleanText?.isEmpty == false ? String(cleanText!.prefix(40_000)) : nil
        )
        return try await json(
            VPSEvaluatePracticeResponse.self, "POST", "/v1/coaching/evaluate-practice",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    // MARK: Documents & PDF Outlines (#7)

    /// `POST /v1/docs/extract-outline`: fast (<1 s) zero-AI lecture/chapter/section outline extraction (30 s timeout).
    func extractDocumentOutline(
        courseId: String? = nil,
        relativePath: String? = nil,
        pages: [String]? = nil,
        outlineText: String? = nil,
        timeout: TimeInterval = 30
    ) async throws -> VPSExtractOutlineResponse {
        let cleanCourse = courseId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPath = relativePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanText = outlineText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = VPSExtractOutlineRequest(
            courseId: cleanCourse?.isEmpty == false ? String(cleanCourse!.prefix(128)) : nil,
            relativePath: cleanPath?.isEmpty == false ? String(cleanPath!.prefix(512)) : nil,
            pages: pages.map { Array($0.prefix(2000)) },
            outlineText: cleanText?.isEmpty == false ? String(cleanText!.prefix(500_000)) : nil
        )
        return try await json(
            VPSExtractOutlineResponse.self, "POST", "/v1/docs/extract-outline",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    // MARK: v0.16 — Schedule .ical Fetch, AI Supervision Manager, Supervisions Feed & Voice Transcription

    /// `POST /v1/schedule/fetch-ical`: server-side proxy for fetching an `https://` `.ical` timetable feed.
    func fetchICal(url: String, timeout: TimeInterval = 25) async throws -> VPSFetchICalResponse {
        let payload = VPSFetchICalRequest(url: url.trimmingCharacters(in: .whitespacesAndNewlines))
        return try await json(
            VPSFetchICalResponse.self, "POST", "/v1/schedule/fetch-ical",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    /// `POST /v1/schedule/apply-natural`: turns a natural-language supervision request into structured operations.
    func applyNaturalSchedule(
        instruction: String,
        now: Date = Date(),
        timezone: String = TimeZone.current.identifier,
        courses: [VPSScheduleCourseRef],
        existingSupervisions: [VPSSupervisionWireEvent],
        timeout: TimeInterval = 45
    ) async throws -> VPSScheduleApplyNaturalResponse {
        let cleanInstruction = String(instruction.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4_000))
        let wireTimezone: String = timezone.isEmpty ? "Europe/London" : timezone
        let payload = VPSScheduleApplyNaturalRequest(
            instruction: cleanInstruction,
            nowISO: VPSWireDate.string(from: now),
            timezone: wireTimezone,
            courses: courses,
            existingSupervisions: Array(existingSupervisions.prefix(500))
        )
        return try await json(
            VPSScheduleApplyNaturalResponse.self, "POST", "/v1/schedule/apply-natural",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    /// `PUT /v1/calendar/supervisions`: syncs the student's supervisions to the live Google Calendar `.ics` feed.
    @discardableResult
    func syncSupervisions(
        _ events: [VPSSupervisionWireEvent],
        timeout: TimeInterval = 20
    ) async throws -> VPSSupervisionsSyncResponse {
        let payload = VPSSupervisionsSyncRequest(events: Array(events.prefix(2_000)))
        return try await json(
            VPSSupervisionsSyncResponse.self, "PUT", "/v1/calendar/supervisions",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    /// `GET /v1/calendar/supervisions-feed-info`: retrieves the private `.ics` subscription path and sync metadata.
    func supervisionsFeedInfo(timeout: TimeInterval = 20) async throws -> VPSSupervisionsFeedInfo {
        try await json(VPSSupervisionsFeedInfo.self, "GET", "/v1/calendar/supervisions-feed-info", timeout: timeout)
    }

    /// `GET /v1/calendar/gcal-status`: checks whether instant (~1 s) Google Calendar push sync is configured on the VPS.
    func googleCalendarStatus(timeout: TimeInterval = 15) async throws -> VPSGoogleCalendarStatus {
        try await json(VPSGoogleCalendarStatus.self, "GET", "/v1/calendar/gcal-status", timeout: timeout)
    }

    /// `POST /v1/calendar/gcal-sync`: reconciles supervisions immediately into Google Calendar (~1 s push).
    @discardableResult
    func syncGoogleCalendarSupervisions(
        _ supervisions: [VPSSupervisionWireEvent],
        timeout: TimeInterval = 25
    ) async throws -> VPSGoogleCalendarSyncResponse {
        let payload = VPSGoogleCalendarSyncRequest(supervisions: Array(supervisions.prefix(2_000)))
        return try await json(
            VPSGoogleCalendarSyncResponse.self, "POST", "/v1/calendar/gcal-sync",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    /// `POST /v1/audio/transcribe`: transcribes recorded audio (`.m4a`/`.wav`/`.webm`) into clean text.
    func transcribeAudio(
        data: Data,
        mediaType: String = "audio/m4a",
        contextHint: String? = nil,
        timeout: TimeInterval = VoiceRecordingPolicy.transcribeTimeout
    ) async throws -> VPSAudioTranscribeResponse {
        let payload = VPSAudioTranscribeRequest(
            mediaType: mediaType,
            data: data.base64EncodedString(),
            contextHint: Self.cleanOptional(contextHint, maxLength: 1_000)
        )
        return try await json(
            VPSAudioTranscribeResponse.self, "POST", "/v1/audio/transcribe",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    /// `POST /v1/search/semantic`: "Ask AI to find it" over cards, PDF pages and the Tripos bank.
    /// `includeLockedMocks` is `false` unless the caller explicitly opts in.
    func semanticSearch(
        query: String,
        courseId: String? = nil,
        filter: String = "all",
        includeLockedMocks: Bool = false,
        limit: Int = 12,
        timeout: TimeInterval = 60
    ) async throws -> VPSSemanticSearchResponse {
        let payload = VPSSemanticSearchRequest(
            query: String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_000)),
            courseId: courseId,
            filter: filter,
            includeLockedMocks: includeLockedMocks,
            limit: min(max(1, limit), 50)
        )
        return try await json(
            VPSSemanticSearchResponse.self, "POST", "/v1/search/semantic",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    /// `POST /v1/search/reindex`: incrementally refreshes the VPS FTS5 index over the mirrored library.
    func reindexSearch(timeout: TimeInterval = 120) async throws -> VPSSearchReindexResponse {
        try await json(
            VPSSearchReindexResponse.self, "POST", "/v1/search/reindex",
            body: .data(Data("{}".utf8)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
    }

    static func cleanOptional(_ value: String?, maxLength: Int) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return String(trimmed.prefix(maxLength))
    }
}
