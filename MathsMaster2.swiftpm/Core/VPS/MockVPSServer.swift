import Foundation
import CryptoKit

/// A small in-memory stand-in for the VPS service that follows server/API.md (same JSON shapes and error codes).
/// For unit tests (via `MockVPSTransport`, or wrapped in a `URLProtocol` to exercise `URLSessionTransport`),
/// SwiftUI previews and offline demos. Not a replacement for the contract test against the real `server/`.
final class MockVPSServer: @unchecked Sendable {
    struct Reply: Sendable {
        var status: Int
        var headers: [String: String] = ["Content-Type": "application/json"]
        var body: Data = Data()
    }

    let token: String
    let lock = NSLock()
    var files: [String: (data: Data, modified: String?, uploaded: String)] = [:]
    var jobs: [String: (request: VPSJobRequest, polls: Int)] = [:]
    var imports: [String: String] = [:]
    var requestLog: [String] = []          // "METHOD /path", never the token
    var counter = 0

    /// Make every request fail with this error (to test offline/timeout handling).
    var failure: URLError.Code?
    /// Jobs that finish with this failure instead of a result.
    var jobFailure: VPSRemoteFailure?
    /// Jobs report scanned-PDF progress (`job.scan`) while running.
    var scannedPDF = false
    /// The server has poppler, so it can read scanned PDFs (`status.pdf.renderer`).
    var pdfRenderer = true
    /// Claude is signed in on the mock server.
    var claudeAvailable = true
    /// The conversion returned by `GET /v1/imports/{id}/result` (default: `MockVPSServer.sampleImportResult`).
    var importResultData = Data(MockVPSServer.sampleImportResult.utf8)
    /// Media files served for imports, by name.
    var importMedia: [String: Data] = ["diagram.png": Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])]
    /// Imports report `running` this many times before `succeeded`.
    var importRunningPolls = 0
    /// Imports end `failed` with this error.
    var importFailure: VPSRemoteFailure?
    /// Whether `POST /v1/sheets/detect-questions` is available on the mock server (false returns 404).
    var sheetDetectAvailable = true
    /// Custom response for `POST /v1/sheets/detect-questions` (nil returns a sample 2-question response).
    var sheetDetectResponse: VPSSheetDetectResponse?
    /// Whether `POST /v1/cards/gather-topic` and `POST /v1/sheets/theory-cards` are available.
    var aiStudyAvailable = true
    /// Custom response for `POST /v1/cards/gather-topic`.
    var topicGatherResponse: VPSStudyCardsResponse?
    /// Custom response for `POST /v1/sheets/theory-cards`.
    var sheetTheoryResponse: VPSStudyCardsResponse?
    /// Whether `POST /v1/sheets/hint` is available.
    var socraticHintsAvailable = true
    /// Custom response for `POST /v1/sheets/hint`.
    var socraticHintResponse: VPSSocraticHintResponse?
    /// Whether `POST /v1/sheets/prepare-solutions` and `GET /v1/sheets/solutions-status` are available.
    var solutionsCacheAvailable = true
    /// Cached solutions tracked by `sheetHash` or `filename` in the mock server.
    var preparedSolutions: [String: (filename: String, questionCount: Int)] = [:]
    /// Last decoded Socratic hint request (for assertions in tests).
    var lastHintRequest: VPSSocraticHintRequest?
    /// Last decoded Question AI Chat request (for assertions in tests).
    var lastQuestionChatRequest: VPSQuestionChatRequest?
    /// Canned reply text for `POST /v1/sheets/question-chat/{thread_id}`.
    var questionChatReplyText: String = "Check the boundary hypothesis at your current step — what does compactness give you next?"
    /// Optional inline theory cards returned on Question AI Chat `done` events.
    var questionChatTheoryCards: [VPSGeneratedTheoryCard] = []
    /// Persisted mock question-chat threads keyed by `thread_id`.
    var questionChatThreads: [String: [VPSQuestionChatEntry]] = [:]
    /// Last decoded prepare-solutions request (for assertions in tests).
    var lastPrepareSolutionsRequest: VPSPrepareSolutionsRequest?
    /// Whether coaching endpoints are available on the mock server.
    var coachingAvailable = true
    /// Custom response for `POST /v1/coaching/blind-practice`.
    var blindPracticeResponse: VPSBlindPracticeResponse?
    /// Custom response for `POST /v1/coaching/evaluate-practice`.
    var evaluatePracticeResponse: VPSEvaluatePracticeResponse?
    /// Whether `POST /v1/docs/extract-outline` is available on the mock server.
    var docOutlineAvailable = true
    /// Custom response for `POST /v1/docs/extract-outline`.
    var extractOutlineResponse: VPSExtractOutlineResponse?
    /// Optional weaknesses returned by mock `check_attempt` jobs.
    var checkAttemptWeaknesses: [VPSDetectedWeakness] = []
    /// v0.16 mock feature flags & custom responses.
    var voiceTranscribeAvailable = true
    /// v0.17 semantic search: last request received and an optional canned response.
    var lastSemanticSearchRequest: VPSSemanticSearchRequest?
    var semanticSearchResponse: VPSSemanticSearchResponse?
    var scheduleAIAvailable = true
    var supervisionsFeedAvailable = true
    var fetchICalResponse: VPSFetchICalResponse?
    var applyNaturalScheduleResponse: VPSScheduleApplyNaturalResponse?
    var transcribeAudioResponse: VPSAudioTranscribeResponse?
    var syncedSupervisions: [VPSSupervisionWireEvent] = []
    var lastTranscribeRequest: VPSAudioTranscribeRequest?
    var lastApplyNaturalRequest: VPSScheduleApplyNaturalRequest?
    /// Instant Google Calendar push sync mock state (`GET /v1/calendar/gcal-status`, `POST /v1/calendar/gcal-sync`).
    var gcalConfigured = true
    var gcalMode = "apps_script"
    var gcalCalendarName: String? = "MathsMaster Supervisions"
    var gcalSyncResponse: VPSGoogleCalendarSyncResponse?
    var lastGCalSyncSupervisions: [VPSSupervisionWireEvent] = []

    init(token: String = "mm_test_token") { self.token = token }

    var requests: [String] { lock.lock(); defer { lock.unlock() }; return requestLog }
    var storedPaths: [String] { lock.lock(); defer { lock.unlock() }; return files.keys.sorted() }
    func fileData(_ path: String) -> Data? { lock.lock(); defer { lock.unlock() }; return files[path]?.data }
    func seed(path: String, data: Data) {
        lock.lock(); defer { lock.unlock() }
        files[path] = (data, nil, "2026-11-22T09:14:03.120Z")
    }

    /// Handles one request. `body` is the full request body.
    func handle(_ request: URLRequest, body: Data?) throws -> Reply {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw URLError(failure) }
        let method = request.httpMethod ?? "GET"
        let url = request.url!
        let path = url.path   // percent-decoded
        requestLog.append("\(method) \(path)")

        if method == "GET" && path == "/v1/health" { return json(#"{"ok": true}"#) }
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)" else {
            return error(401, "unauthorized", "Missing or invalid token.")
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        // Exact routes: one plain `String` switch (no tuples, no array-literal patterns).
        let route = method + " /" + parts.joined(separator: "/")
        if let reply = exactRoute(route, query: query, body: body) { return reply }
        return parameterizedRoute(method, parts, request: request, body: body)
    }

    /// Routes without path parameters, keyed by `"METHOD /path"`. Returns nil when no exact route matches.
    func exactRoute(_ route: String, query: [URLQueryItem], body: Data?) -> Reply? {
        switch route {
        case "GET /v1/status": return status()
        case "GET /v1/manifest": return manifest()
        case "POST /v1/jobs": return submitJob(body)
        case "GET /v1/jobs": return json("[]")
        case "POST /v1/imports": return createImport(query)
        case "POST /v1/sheets/detect-questions": return detectSheetQuestions(body)
        case "POST /v1/sheets/theory-cards": return sheetTheoryCards(body)
        case "POST /v1/sheets/hint": return socraticHint(body)
        case "POST /v1/sheets/prepare-solutions": return prepareSolutions(body)
        case "GET /v1/sheets/solutions-status": return solutionsStatus(query)
        case "POST /v1/cards/gather-topic": return gatherTopicCards(body)
        case "POST /v1/coaching/blind-practice": return coachingBlindPractice(body)
        case "POST /v1/coaching/evaluate-practice": return coachingEvaluatePractice(body)
        case "POST /v1/docs/extract-outline": return docsExtractOutline(body)
        case "POST /v1/schedule/fetch-ical": return scheduleFetchICal(body)
        case "POST /v1/schedule/apply-natural": return scheduleApplyNatural(body)
        case "PUT /v1/calendar/supervisions": return calendarPutSupervisions(body)
        case "GET /v1/calendar/supervisions-feed-info": return calendarSupervisionsFeedInfo()
        case "GET /v1/calendar/gcal-status": return calendarGCalStatus()
        case "POST /v1/calendar/gcal-sync": return calendarGCalSync(body)
        case "POST /v1/search/semantic": return searchSemantic(body)
        case "POST /v1/search/reindex": return searchReindex()
        case "POST /v1/audio/transcribe": return audioTranscribe(body)
        default: return nil
        }
    }

    /// Routes with path parameters (`/v1/files/...`, `/v1/jobs/{id}`, `/v1/threads/{id}`, `/v1/imports/{id}`...), as flat count checks.
    func parameterizedRoute(_ method: String, _ parts: [String], request: URLRequest, body: Data?) -> Reply {
        let n = parts.count
        guard n >= 3, parts[0] == "v1" else { return error(404, "not_found", "No such endpoint.") }
        let resource = parts[1]
        let id = parts[2]

        if resource == "files" {
            return fileRequest(method, rel: parts.dropFirst(2).joined(separator: "/"), request: request, body: body)
        }
        if resource == "jobs" {
            if n == 3 && method == "GET" { return pollJob(id) }
            if n == 4 && method == "POST" && parts[3] == "cancel" { return error(409, "not_cancellable", "Already finished.") }
            if n == 4 && method == "POST" && parts[3] == "retry" { return retryJob(id) }
        }
        if resource == "threads" && n == 3 && method == "POST" { return thread(id, body) }
        if resource == "sheets" && n >= 4 && parts[2] == "question-chat" {
            let threadID = parts[3]
            if n == 4 && method == "POST" { return postQuestionChat(threadID, body) }
            if n == 4 && method == "GET" { return getQuestionChat(threadID) }
            if n == 4 && method == "DELETE" { return deleteQuestionChat(threadID) }
            if n == 7 && method == "GET" && parts[4] == "runs" && parts[6] == "events" {
                return questionChatRunEvents(threadID, runID: parts[5])
            }
        }
        if resource == "imports" {
            if n == 3 && method == "GET" { return importStatus(id) }
            if n == 3 && method == "DELETE" { return deleteImport(id) }
            if n == 4 && method == "GET" && parts[3] == "result" { return importResult(id) }
            if n == 5 && method == "GET" && parts[3] == "media" { return importMediaFile(id, name: parts[4]) }
        }
        return error(404, "not_found", "No such endpoint.")
    }

    // MARK: Parameterized endpoints

    func retryJob(_ id: String) -> Reply {
        guard var state = jobs[id] else { return error(404, "not_found", "No such job.") }
        state.polls = 0
        jobs[id] = state
        return json(jobJSON(id, status: "queued", queuePosition: 1))
    }

    func createImport(_ query: [URLQueryItem]) -> Reply {
        counter += 1
        let id = "imp_mock_\(counter)"
        imports[id] = query.first { $0.name == "filename" }?.value ?? "deck.apkg"
        return Reply(status: 202, body: Data(importJSON(id).utf8))
    }

    func importStatus(_ id: String) -> Reply {
        guard let filename = imports[id] else { return error(404, "not_found", "No such import.") }
        if importRunningPolls > 0 {
            importRunningPolls -= 1
            return json(#"{"id": "\#(id)", "status": "running", "filename": \#(quote(filename)), "error": null}"#)
        }
        if let failure = importFailure {
            return json(#"{"id": "\#(id)", "status": "failed", "filename": \#(quote(filename)), "error": {"code": "\#(failure.code)", "message": \#(quote(failure.message))}}"#)
        }
        return json(importJSON(id))
    }

    func importResult(_ id: String) -> Reply {
        if imports[id] == nil { return error(404, "not_found", "No such import.") }
        return Reply(status: 200, body: importResultData)
    }

    func importMediaFile(_ id: String, name: String) -> Reply {
        guard imports[id] != nil, let data = importMedia[name] else { return error(404, "not_found", "No such media file.") }
        return Reply(status: 200, headers: ["Content-Type": "application/octet-stream"], body: data)
    }

    func deleteImport(_ id: String) -> Reply {
        if imports.removeValue(forKey: id) == nil { return error(404, "not_found", "No such import.") }
        return Reply(status: 204)
    }

    func searchReindex() -> Reply {
        let response = VPSSearchReindexResponse(ok: true, cards: 412, pdfPages: 1280, pastPaperQuestions: 1820)
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    // MARK: Endpoints

    func status() -> Reply {
        let bytes = files.values.reduce(0) { $0 + $1.data.count }
        return json("""
        {"version": "0.1.0", "device": {"id": "dev_mock", "name": "Mock iPad"},
         "mirror": {"files": \(files.count), "bytes": \(bytes), "lastUpload": "2026-11-22T09:14:03.120Z"},
         "library": \(files["library.json"] != nil), "guidelines": \(files["AI/card-guidelines.md"] != nil),
         "claude": {"runner": "cli", "available": \(claudeAvailable), "model": "claude-opus-5-5"},
         "jobs": {"queued": 0, "running": 0}, "pdf": {"renderer": \(pdfRenderer)},
         "sheets": {"aiDetect": \(sheetDetectAvailable), "provider": "mock"},
         "aiStudy": \(aiStudyAvailable),
         "solutionsCache": \(solutionsCacheAvailable),
         "socraticHints": \(socraticHintsAvailable),
         "coaching": \(coachingAvailable),
         "docOutline": \(docOutlineAvailable),
         "voiceTranscribe": \(voiceTranscribeAvailable),
         "scheduleAI": \(scheduleAIAvailable),
         "supervisionsFeed": \(supervisionsFeedAvailable)}
        """)
    }

    func entry(_ path: String) -> String {
        let f = files[path]!
        let modified = f.modified.map { "\"\($0)\"" } ?? "null"
        return #"{"path": \#(quote(path)), "size": \#(f.data.count), "sha256": "\#(Self.sha(f.data))", "modified": \#(modified), "uploaded": "\#(f.uploaded)"}"#
    }

    func manifest() -> Reply {
        let list = files.keys.sorted().map { entry($0) }.joined(separator: ",")
        let bytes = files.values.reduce(0) { $0 + $1.data.count }
        return json(#"{"files": [\#(list)], "fileCount": \#(files.count), "bytes": \#(bytes), "lastUpload": "2026-11-22T09:14:03.120Z"}"#)
    }

    func fileRequest(_ method: String, rel: String, request: URLRequest, body: Data?) -> Reply {
        let segments = rel.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\\") || $0 == ".DS_Store" }) {
            return error(400, "bad_path", "Path rejected.")
        }
        let path = rel.precomposedStringWithCanonicalMapping
        switch method {
        case "PUT":
            let data = body ?? Data()
            if let claimed = request.value(forHTTPHeaderField: "X-Content-SHA256"), claimed != Self.sha(data) {
                return error(400, "hash_mismatch", "Body doesn't match X-Content-SHA256.")
            }
            files[path] = (data, request.value(forHTTPHeaderField: "X-Modified"), "2026-11-22T09:14:03.120Z")
            return json(entry(path))
        case "GET":
            guard let f = files[path] else { return error(404, "not_found", "No such file.") }
            return Reply(status: 200, headers: ["Content-Type": "application/octet-stream", "X-Content-SHA256": Self.sha(f.data)], body: f.data)
        case "DELETE":
            return files.removeValue(forKey: path) == nil ? error(404, "not_found", "No such file.") : Reply(status: 204)
        default: return error(405, "bad_method", "Method not allowed.")
        }
    }

    func submitJob(_ body: Data?) -> Reply {
        guard let body, let job = try? JSONCoding.decode(VPSJobRequest.self, from: body) else {
            return error(422, "invalid_request", "JSON body doesn't match the schema.")
        }
        if files["library.json"] == nil { return error(409, "library_not_mirrored", "library.json isn't in the mirror yet.") }
        if files["AI/card-guidelines.md"] == nil { return error(409, "guidelines_missing", "AI/card-guidelines.md isn't in the mirror yet.") }
        if (job.kind == .checkAttempt || job.kind == .transcribe) && job.attachments.isEmpty {
            return error(400, "attachment_required", "This job needs an attachment.")
        }
        counter += 1
        let id = "job_mock_\(counter)"
        jobs[id] = (job, 0)
        return Reply(status: 202, body: Data(jobJSON(id, status: "queued").utf8))
    }

    func pollJob(_ id: String) -> Reply {
        guard var state = jobs[id] else { return error(404, "not_found", "No such job.") }
        state.polls += 1
        jobs[id] = state
        switch state.polls {
        case 1: return json(jobJSON(id, status: "queued", queuePosition: 1))
        case 2:
            if scannedPDF {
                return json(jobJSON(id, status: "running", progress: "Pages 25–32 of 66 (part 4 of 9): Asking Antigravity", scanJSON: Self.scanRunningJSON))
            }
            return json(jobJSON(id, status: "running", progress: "Reading course/Lecture notes/LA notes.pdf pp. 55-61"))
        default:
            if let jobFailure {
                return json(jobJSON(id, status: "failed", errorJSON: #"{"code": "\#(jobFailure.code)", "message": \#(quote(jobFailure.message))}"#))
            }
            return json(jobJSON(id, status: "succeeded", result: resultJSON(state.request.kind)))
        }
    }

    func thread(_ id: String, _ body: Data?) -> Reply {
        guard let body, let message = try? JSONCoding.decode(VPSThreadMessage.self, from: body), !message.message.isEmpty else {
            return error(400, "empty_message", "The message is empty.")
        }
        let sse = """
        event: run
        data: {"runId": "run_mock", "threadId": "\(id)", "sessionId": "s1"}

        : ping

        event: status
        data: {"text": "Reading the card"}

        event: delta
        data: {"text": "Because the series "}

        event: delta
        data: {"text": "converges."}

        event: done
        data: {"runId": "run_mock", "message": {"id": "run_mock-a", "role": "assistant", "runId": "run_mock", "at": "2026-11-22T09:14:03Z", "text": "Because the series converges.", "lint": [], "proposals": []}, "usage": {"costUsd": 0.1, "durationMs": 2000, "numTurns": 2}}


        """
        return Reply(status: 200, headers: ["Content-Type": "text/event-stream", "X-Run-Id": "run_mock"], body: Data(sse.utf8))
    }

    func json(_ text: String) -> Reply { Reply(status: 200, body: Data(text.utf8)) }

    func error(_ status: Int, _ code: String, _ message: String) -> Reply {
        Reply(status: status, body: Data(#"{"error": {"code": "\#(code)", "message": \#(quote(message))}}"#.utf8))
    }

    /// Encodes a response body, falling back to an empty JSON object.
    func jsonData<T: Encodable>(_ value: T) -> Data {
        do {
            return try JSONCoding.encode(value, pretty: false)
        } catch {
            return Data("{}".utf8)
        }
    }

    func quote(_ s: String) -> String {
        (try? String(data: JSONEncoder().encode(s), encoding: .utf8)) ?? "\"\""
    }

    static func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// `VPSTransport` that talks to a `MockVPSServer` directly (no URLSession).
struct MockVPSTransport: VPSTransport {
    let server: MockVPSServer

    func send(_ request: URLRequest, body: VPSRequestBody) async throws -> VPSResponse {
        let data: Data?
        switch body {
        case .none: data = request.httpBody
        case .data(let d): data = d
        case .file(let url): data = try Data(contentsOf: url)
        }
        let reply = try server.handle(request, body: data)
        return VPSResponse(status: reply.status, headers: reply.headers, body: reply.body)
    }

    func upload(_ request: URLRequest, file: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> VPSResponse {
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
        progress(size / 2, size)
        progress(size, size)
        return try await send(request, body: .file(file))
    }

    func stream(_ request: URLRequest) async throws -> (status: Int, headers: [String: String], lines: AsyncThrowingStream<String, Error>) {
        let reply = try server.handle(request, body: request.httpBody)
        let text = String(decoding: reply.body, as: UTF8.self)
        let lines = AsyncThrowingStream<String, Error> { continuation in
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) { continuation.yield(String(line)) }
            continuation.finish()
        }
        return (reply.status, reply.headers, lines)
    }
}
