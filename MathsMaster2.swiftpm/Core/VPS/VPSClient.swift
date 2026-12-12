import Foundation

/// Where the server is and how to authenticate. The token is never printed (see `description`).
struct VPSConfiguration: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var baseURL: URL
    var token: String?

    var description: String { "VPSConfiguration(\(baseURL.absoluteString), token: \(token == nil ? "none" : "<redacted>"))" }
    var debugDescription: String { description }

    /// Parses what the user typed. Adds `https://` when no scheme is given; only http(s) with a host is accepted.
    static func parseBaseURL(_ text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") { trimmed = "https://" + trimmed }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}

/// Typed async client for the VPS API (server/API.md). Value type, `Sendable`, never touches the main actor.
/// The transport is injected: `URLSessionTransport` in the app, a `URLProtocol` mock in tests.
struct VPSClient: Sendable {
    let configuration: VPSConfiguration
    let transport: VPSTransport

    init(configuration: VPSConfiguration, transport: VPSTransport = URLSessionTransport.shared) {
        self.configuration = configuration
        self.transport = transport
    }

    // MARK: Meta

    /// `GET /v1/health` (no auth): is anything there?
    func health() async throws -> VPSHealth {
        try await json(VPSHealth.self, "GET", "/v1/health", authorised: false)
    }

    /// `GET /v1/status`: authenticated, so a success also proves the token works.
    func status() async throws -> VPSStatus {
        try await json(VPSStatus.self, "GET", "/v1/status")
    }

    // MARK: Backup mirror

    func manifest() async throws -> MirrorManifest {
        try await json(MirrorManifest.self, "GET", "/v1/manifest")
    }

    /// `PUT /v1/files/{path}`: streams the file from disk. `sha256` makes the server verify the upload.
    @discardableResult
    func putFile(path: String, from file: URL, sha256: String?, modified: Date?,
                 onProgress: (@Sendable (_ sent: Int64, _ total: Int64) -> Void)? = nil) async throws -> MirrorEntry {
        try await json(MirrorEntry.self, "PUT", "/v1/files/" + Self.encodedPath(path), body: .file(file),
                       headers: Self.uploadHeaders(sha256: sha256, modified: modified), onUploadProgress: onProgress)
    }

    @discardableResult
    func putFile(path: String, data: Data, sha256: String? = nil, modified: Date? = nil) async throws -> MirrorEntry {
        try await json(MirrorEntry.self, "PUT", "/v1/files/" + Self.encodedPath(path), body: .data(data),
                       headers: Self.uploadHeaders(sha256: sha256, modified: modified))
    }

    /// `GET /v1/files/{path}`: raw bytes (restore).
    func getFile(path: String) async throws -> Data {
        try await raw("GET", "/v1/files/" + Self.encodedPath(path)).body
    }

    func deleteFile(path: String) async throws {
        _ = try await raw("DELETE", "/v1/files/" + Self.encodedPath(path))
    }

    // MARK: Claude jobs

    func submitJob(_ request: VPSJobRequest) async throws -> VPSJob {
        try await json(VPSJob.self, "POST", "/v1/jobs", body: .data(try JSONCoding.encode(request, pretty: false)),
                       headers: ["Content-Type": "application/json"])
    }

    func job(id: String) async throws -> VPSJob {
        try await json(VPSJob.self, "GET", "/v1/jobs/" + Self.encodedSegment(id))
    }

    func jobs(status: VPSJobStatus? = nil, courseId: String? = nil, limit: Int = 50) async throws -> [VPSJob] {
        var query = ["limit=\(limit)"]
        if let status { query.append("status=\(status.rawValue)") }
        if let courseId { query.append("courseId=" + Self.encodedQuery(courseId)) }
        return try await json([VPSJob].self, "GET", "/v1/jobs?" + query.joined(separator: "&"))
    }

    /// Queues a failed or cancelled job again. A scanned-PDF job keeps the parts it already finished.
    func retryJob(id: String) async throws -> VPSJob {
        try await json(VPSJob.self, "POST", "/v1/jobs/" + Self.encodedSegment(id) + "/retry")
    }

    func cancelJob(id: String) async throws -> VPSJob {
        try await json(VPSJob.self, "POST", "/v1/jobs/" + Self.encodedSegment(id) + "/cancel")
    }

    /// Polls until the job finishes (succeeded, failed or cancelled). Stops with `.cancelled` if the calling task is cancelled.
    /// Transient failures (offline, timeout) keep polling up to `maxTransientFailures` in a row.
    func waitForJob(_ job: VPSJob, interval: Duration = .seconds(3), maxTransientFailures: Int = 5,
                    sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                    onUpdate: @Sendable (VPSJob) -> Void = { _ in }) async throws -> VPSJob {
        var current = job
        var failures = 0
        while !current.status.isFinished {
            do { try await sleep(interval) } catch { throw VPSError.cancelled }
            if Task.isCancelled { throw VPSError.cancelled }
            do {
                current = try await self.job(id: current.id)
                failures = 0
                onUpdate(current)
            } catch let error as VPSError where error.isTransient && failures < maxTransientFailures {
                failures += 1
            }
        }
        return current
    }

    // MARK: Claude threads

    /// `POST /v1/threads/{id}`: streams the reply. Cancelling the consuming task stops the stream (the server run continues;
    /// re-attach with `threadEvents` or read `thread(id:)`).
    func sendThreadMessage(threadId: String, _ message: VPSThreadMessage) -> AsyncThrowingStream<VPSThreadEvent, Error> {
        do {
            let body = try JSONCoding.encode(message, pretty: false)
            return eventStream(try request("POST", "/v1/threads/" + Self.encodedSegment(threadId), body: body,
                                           headers: ["Content-Type": "application/json", "Accept": "text/event-stream"]))
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: VPSError.from(error)) }
        }
    }

    /// `GET /v1/threads/{id}/runs/{run}/events?after=`: re-attach after a dropped connection.
    func threadEvents(threadId: String, runId: String, after: Int = -1) -> AsyncThrowingStream<VPSThreadEvent, Error> {
        do {
            let path = "/v1/threads/\(Self.encodedSegment(threadId))/runs/\(Self.encodedSegment(runId))/events?after=\(after)"
            return eventStream(try request("GET", path, headers: ["Accept": "text/event-stream"]))
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: VPSError.from(error)) }
        }
    }

    func thread(id: String) async throws -> VPSThread {
        try await json(VPSThread.self, "GET", "/v1/threads/" + Self.encodedSegment(id))
    }

    /// Forgets the server-side Claude session of a thread (the app's `threads/*.jsonl` stays).
    func deleteThread(id: String) async throws {
        _ = try await raw("DELETE", "/v1/threads/" + Self.encodedSegment(id))
    }

    // MARK: Anki import

    /// `POST /v1/imports?filename=`: uploads an `.apkg`/`.colpkg` from disk; conversion runs on the server.
    func startImport(package file: URL, filename: String? = nil, timeout: TimeInterval = 300,
                     onUploadProgress: (@Sendable (_ sent: Int64, _ total: Int64) -> Void)? = nil) async throws -> VPSImportStatus {
        try await json(VPSImportStatus.self, "POST", "/v1/imports?filename=" + Self.encodedQuery(filename ?? file.lastPathComponent),
                       body: .file(file), headers: ["Content-Type": "application/octet-stream"],
                       timeout: timeout, onUploadProgress: onUploadProgress)
    }

    func importStatus(id: String) async throws -> VPSImportStatus {
        try await json(VPSImportStatus.self, "GET", "/v1/imports/" + Self.encodedSegment(id))
    }

    /// The full conversion as raw JSON (can be large; decode it in the import code, not on the main actor).
    func importResult(id: String) async throws -> Data {
        try await raw("GET", "/v1/imports/" + Self.encodedSegment(id) + "/result").body
    }

    func importMedia(id: String, name: String) async throws -> Data {
        try await raw("GET", "/v1/imports/\(Self.encodedSegment(id))/media/\(Self.encodedSegment(name))").body
    }

    func deleteImport(id: String) async throws {
        _ = try await raw("DELETE", "/v1/imports/" + Self.encodedSegment(id))
    }

    // MARK: Example sheets

    /// `POST /v1/sheets/detect-questions`: fast vision-based question bounding-box detection (45 s timeout, matching server `sheets_timeout_s`).
    func detectSheetQuestions(filename: String, pages: [VPSSheetPageImage], timeout: TimeInterval = 45) async throws -> VPSSheetDetectResponse {
        let payload = VPSSheetDetectRequest(filename: filename, pages: pages)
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
            courseId: Self.cleanOptional(courseId, maxLength: 128)
        )
        return try await json(
            VPSStudyCardsResponse.self, "POST", "/v1/sheets/theory-cards",
            body: .data(try JSONCoding.encode(payload, pretty: false)),
            headers: ["Content-Type": "application/json"],
            timeout: timeout
        )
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
        timeout: TimeInterval = 45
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

    private static func cleanOptional(_ value: String?, maxLength: Int) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return String(trimmed.prefix(maxLength))
    }
    // MARK: Plumbing

    private func request(_ method: String, _ pathAndQuery: String, authorised: Bool = true,
                         body: Data? = nil, headers: [String: String] = [:], timeout: TimeInterval? = nil) throws -> URLRequest {
        var base = configuration.baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + pathAndQuery) else { throw VPSError.invalidURL(base + pathAndQuery) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if let timeout { request.timeoutInterval = timeout }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if authorised {
            guard let token = configuration.token, !token.isEmpty else { throw VPSError.unauthorized("No token set.") }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return request
    }

    private func raw(_ method: String, _ pathAndQuery: String, authorised: Bool = true,
                     body: VPSRequestBody = .none, headers: [String: String] = [:], timeout: TimeInterval? = nil,
                     onUploadProgress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> VPSResponse {
        let urlRequest = try request(method, pathAndQuery, authorised: authorised, headers: headers, timeout: timeout)
        let response: VPSResponse
        do {
            if case .file(let file) = body, let onUploadProgress {
                response = try await transport.upload(urlRequest, file: file, progress: onUploadProgress)
            } else {
                response = try await transport.send(urlRequest, body: body)
            }
        } catch {
            throw VPSError.from(error)
        }
        guard (200..<300).contains(response.status) else { throw VPSError.from(status: response.status, body: response.body) }
        return response
    }

    private func json<T: Decodable>(_ type: T.Type, _ method: String, _ pathAndQuery: String, authorised: Bool = true,
                                    body: VPSRequestBody = .none, headers: [String: String] = [:], timeout: TimeInterval? = nil,
                                    onUploadProgress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> T {
        let response = try await raw(method, pathAndQuery, authorised: authorised, body: body, headers: headers,
                                     timeout: timeout, onUploadProgress: onUploadProgress)
        do {
            return try JSONCoding.decode(type, from: response.body)
        } catch {
            throw VPSError.badResponse("\(T.self)")
        }
    }

    /// Wraps `transport.stream` into typed events; HTTP errors are thrown before the first event.
    private func eventStream(_ urlRequest: URLRequest) -> AsyncThrowingStream<VPSThreadEvent, Error> {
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
                        if let (name, data) = parser.feed(line), let event = SSEParser.threadEvent(name: name, data: data) {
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

    // MARK: Encoding helpers

    private static func uploadHeaders(sha256: String?, modified: Date?) -> [String: String] {
        var headers = ["Content-Type": "application/octet-stream"]
        if let sha256 { headers["X-Content-SHA256"] = sha256 }
        if let modified { headers["X-Modified"] = modified.ISO8601Format() }
        return headers
    }

    private static let segmentAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~!$'()*,;:@=")   // "+" and "&" are encoded
        return set
    }()
    private static let queryAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    static func encodedSegment(_ segment: String) -> String {
        segment.precomposedStringWithCanonicalMapping.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? segment
    }

    /// A library-relative path ("Courses/Linear Algebra/cards.json") as URL path text; each segment encoded, NFC-normalised.
    static func encodedPath(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: true).map { encodedSegment(String($0)) }.joined(separator: "/")
    }

    static func encodedQuery(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? value
    }
}
