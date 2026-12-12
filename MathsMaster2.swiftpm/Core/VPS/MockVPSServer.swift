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
    private let lock = NSLock()
    private var files: [String: (data: Data, modified: String?, uploaded: String)] = [:]
    private var jobs: [String: (request: VPSJobRequest, polls: Int)] = [:]
    private var imports: [String: String] = [:]
    private(set) var requestLog: [String] = []          // "METHOD /path", never the token
    private var counter = 0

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
    private var preparedSolutions: [String: (filename: String, questionCount: Int)] = [:]
    /// Last decoded Socratic hint request (for assertions in tests).
    private(set) var lastHintRequest: VPSSocraticHintRequest?
    /// Last decoded prepare-solutions request (for assertions in tests).
    private(set) var lastPrepareSolutionsRequest: VPSPrepareSolutionsRequest?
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
    private(set) var syncedSupervisions: [VPSSupervisionWireEvent] = []
    private(set) var lastTranscribeRequest: VPSAudioTranscribeRequest?
    private(set) var lastApplyNaturalRequest: VPSScheduleApplyNaturalRequest?
    /// Instant Google Calendar push sync mock state (`GET /v1/calendar/gcal-status`, `POST /v1/calendar/gcal-sync`).
    var gcalConfigured = true
    var gcalMode = "apps_script"
    var gcalCalendarName: String? = "MathsMaster Supervisions"
    var gcalSyncResponse: VPSGoogleCalendarSyncResponse?
    private(set) var lastGCalSyncSupervisions: [VPSSupervisionWireEvent] = []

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

        switch (method, parts) {
        case ("GET", ["v1", "status"]): return status()
        case ("GET", ["v1", "manifest"]): return manifest()
        case (_, _) where parts.count >= 3 && parts[0] == "v1" && parts[1] == "files":
            return fileRequest(method, rel: parts.dropFirst(2).joined(separator: "/"), request: request, body: body)
        case ("POST", ["v1", "jobs"]): return submitJob(body)
        case ("GET", ["v1", "jobs"]): return json("[]")
        case ("GET", _) where parts.count == 3 && parts[1] == "jobs": return pollJob(parts[2])
        case ("POST", _) where parts.count == 4 && parts[1] == "jobs" && parts[3] == "cancel": return error(409, "not_cancellable", "Already finished.")
        case ("POST", _) where parts.count == 4 && parts[1] == "jobs" && parts[3] == "retry":
            guard var state = jobs[parts[2]] else { return error(404, "not_found", "No such job.") }
            state.polls = 0
            jobs[parts[2]] = state
            return json(jobJSON(parts[2], status: "queued", queuePosition: 1))
        case ("POST", _) where parts.count == 3 && parts[1] == "threads": return thread(parts[2], body)
        case ("POST", ["v1", "imports"]):
            counter += 1
            let id = "imp_mock_\(counter)"
            imports[id] = query.first { $0.name == "filename" }?.value ?? "deck.apkg"
            return Reply(status: 202, body: Data(importJSON(id).utf8))
        case ("GET", _) where parts.count == 3 && parts[1] == "imports":
            guard imports[parts[2]] != nil else { return error(404, "not_found", "No such import.") }
            if importRunningPolls > 0 {
                importRunningPolls -= 1
                return json(#"{"id": "\#(parts[2])", "status": "running", "filename": \#(quote(imports[parts[2]] ?? "")), "error": null}"#)
            }
            if let failure = importFailure {
                return json(#"{"id": "\#(parts[2])", "status": "failed", "filename": \#(quote(imports[parts[2]] ?? "")), "error": {"code": "\#(failure.code)", "message": \#(quote(failure.message))}}"#)
            }
            return json(importJSON(parts[2]))
        case ("GET", _) where parts.count == 4 && parts[1] == "imports" && parts[3] == "result":
            return imports[parts[2]] == nil ? error(404, "not_found", "No such import.") : Reply(status: 200, body: importResultData)
        case ("GET", _) where parts.count == 5 && parts[1] == "imports" && parts[3] == "media":
            guard imports[parts[2]] != nil, let data = importMedia[parts[4]] else { return error(404, "not_found", "No such media file.") }
            return Reply(status: 200, headers: ["Content-Type": "application/octet-stream"], body: data)
        case ("DELETE", _) where parts.count == 3 && parts[1] == "imports":
            return imports.removeValue(forKey: parts[2]) == nil ? error(404, "not_found", "No such import.") : Reply(status: 204)
        case ("POST", ["v1", "sheets", "detect-questions"]):
            return detectSheetQuestions(body)
        case ("POST", ["v1", "sheets", "theory-cards"]):
            return sheetTheoryCards(body)
        case ("POST", ["v1", "sheets", "hint"]):
            return socraticHint(body)
        case ("POST", ["v1", "sheets", "prepare-solutions"]):
            return prepareSolutions(body)
        case ("GET", ["v1", "sheets", "solutions-status"]):
            return solutionsStatus(query)
        case ("POST", ["v1", "cards", "gather-topic"]):
            return gatherTopicCards(body)
        case ("POST", ["v1", "coaching", "blind-practice"]):
            return coachingBlindPractice(body)
        case ("POST", ["v1", "coaching", "evaluate-practice"]):
            return coachingEvaluatePractice(body)
        case ("POST", ["v1", "docs", "extract-outline"]):
            return docsExtractOutline(body)
        case ("POST", ["v1", "schedule", "fetch-ical"]):
            return scheduleFetchICal(body)
        case ("POST", ["v1", "schedule", "apply-natural"]):
            return scheduleApplyNatural(body)
        case ("PUT", ["v1", "calendar", "supervisions"]):
            return calendarPutSupervisions(body)
        case ("GET", ["v1", "calendar", "supervisions-feed-info"]):
            return calendarSupervisionsFeedInfo()
        case ("GET", ["v1", "calendar", "gcal-status"]):
            return calendarGCalStatus()
        case ("POST", ["v1", "calendar", "gcal-sync"]):
            return calendarGCalSync(body)
        case ("POST", ["v1", "search", "semantic"]):
            return searchSemantic(body)
        case ("POST", ["v1", "search", "reindex"]):
            let data = (try? JSONCoding.encode(VPSSearchReindexResponse(ok: true, cards: 412, pdfPages: 1280, pastPaperQuestions: 1820), pretty: false)) ?? Data("{}".utf8)
            return Reply(status: 200, body: data)
        case ("POST", ["v1", "audio", "transcribe"]):
            return audioTranscribe(body)
        default: return error(404, "not_found", "No such endpoint.")
        }
    }

    // MARK: Endpoints

    private func status() -> Reply {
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

    private func detectSheetQuestions(_ body: Data?) -> Reply {
        guard sheetDetectAvailable else {
            return error(404, "not_found", "Sheet detection is not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSSheetDetectRequest.self, from: body), !req.pages.isEmpty else {
            return error(422, "invalid_request", "pages must be non-empty")
        }
        let response = sheetDetectResponse ?? VPSSheetDetectResponse(
            provider: "mock",
            model: "mock-vision",
            durationMs: 120,
            questions: [
                VPSSheetDetectedQuestion(number: 1, label: "1.", regions: [VPSSheetDetectedRegion(page: 0, x: 58, y: 160, width: 480, height: 80)]),
                VPSSheetDetectedQuestion(number: 2, label: "2*", regions: [VPSSheetDetectedRegion(page: 0, x: 58, y: 250, width: 480, height: 110)]),
            ]
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func gatherTopicCards(_ body: Data?) -> Reply {
        guard aiStudyAvailable else {
            return error(503, "ai_unavailable", "AI study helpers are not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSTopicGatherRequest.self, from: body),
              !req.topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return error(422, "invalid_request", "topic must be non-empty")
        }
        let response = topicGatherResponse ?? VPSStudyCardsResponse(
            provider: "mock",
            model: "mock-fast",
            durationMs: 95,
            cardIds: req.cards.prefix(2).map(\.id),
            summary: "Matched \(min(2, req.cards.count)) cards for \(req.topic).",
            missingConcepts: ["Worked examples"]
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func sheetTheoryCards(_ body: Data?) -> Reply {
        guard aiStudyAvailable else {
            return error(503, "ai_unavailable", "AI study helpers are not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSSheetTheoryRequest.self, from: body),
              (!req.pages.isEmpty || !(req.questionText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)) else {
            return error(400, "empty_input", "Provide at least one page image or questionText.")
        }
        let response = sheetTheoryResponse ?? VPSStudyCardsResponse(
            provider: "mock",
            model: "mock-fast",
            durationMs: 110,
            cardIds: req.cards.prefix(2).map(\.id),
            summary: "Key definitions and theorems needed for \(req.filename).",
            missingConcepts: ["Boundary case lemma"]
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func socraticHint(_ body: Data?) -> Reply {
        guard socraticHintsAvailable else {
            return error(503, "ai_unavailable", "Socratic hints are not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSSocraticHintRequest.self, from: body) else {
            return error(422, "invalid_request", "Invalid Socratic hint request.")
        }
        lastHintRequest = req
        let key = req.sheetHash ?? req.filename
        let hasCached = preparedSolutions[key] != nil || preparedSolutions[req.filename] != nil
        let defaultHint: String
        switch req.hintLevel {
        case 1:
            defaultHint = "Look at your setup for Q\(req.questionNumber): what invariant or theorem connects the hypotheses to the goal?"
        case 2:
            defaultHint = "Check the boundary step in your working for Q\(req.questionNumber) — does the key linear map preserve dimension?"
        default:
            defaultHint = "Next milestone for Q\(req.questionNumber): express the subspace using a basis extended from the kernel, then count dimensions."
        }
        let response = socraticHintResponse ?? VPSSocraticHintResponse(
            provider: "mock",
            model: "mock-socratic",
            durationMs: 140,
            hint: defaultHint,
            hintLevel: req.hintLevel,
            referencedCachedSolution: hasCached
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func prepareSolutions(_ body: Data?) -> Reply {
        guard solutionsCacheAvailable else {
            return error(503, "ai_unavailable", "Solutions cache is not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSPrepareSolutionsRequest.self, from: body) else {
            return error(422, "invalid_request", "Invalid prepare-solutions request.")
        }
        lastPrepareSolutionsRequest = req
        let hash = req.sheetHash ?? String(Self.sha(Data(req.filename.utf8)).prefix(16))
        if !req.force, let existing = preparedSolutions[hash] ?? preparedSolutions[req.filename] {
            let response = VPSPrepareSolutionsResponse(
                status: "ready",
                cached: true,
                sheetHash: hash,
                filename: existing.filename,
                provider: "mock",
                model: "mock-reasoning",
                questionCount: existing.questionCount,
                jobId: nil
            )
            let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
            return Reply(status: 200, body: data)
        }
        counter += 1
        let jobId = "job_prep_\(counter)"
        let qCount = max(1, req.questionNumbers?.count ?? 4)
        preparedSolutions[hash] = (req.filename, qCount)
        preparedSolutions[req.filename] = (req.filename, qCount)
        let response = VPSPrepareSolutionsResponse(
            status: "queued",
            cached: false,
            sheetHash: hash,
            filename: req.filename,
            questionCount: nil,
            jobId: jobId
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 202, body: data)
    }

    private func solutionsStatus(_ query: [URLQueryItem]) -> Reply {
        let hash = query.first(where: { $0.name == "sheetHash" })?.value
        let filename = query.first(where: { $0.name == "filename" })?.value
        guard hash != nil || filename != nil else {
            return error(400, "bad_request", "provide sheetHash or filename")
        }
        let found = hash.flatMap { preparedSolutions[$0] } ?? filename.flatMap { preparedSolutions[$0] }
        let response: VPSSolutionsStatusResponse
        if let found {
            response = VPSSolutionsStatusResponse(
                ready: true,
                status: "ready",
                sheetHash: hash,
                filename: found.filename,
                provider: "mock",
                model: "mock-reasoning",
                questionCount: found.questionCount,
                questions: (1...found.questionCount).map {
                    VPSSolutionsQuestionSummary(questionNumber: $0, keyTheorems: ["Key theorem \($0)"], hintCount: 3)
                }
            )
        } else {
            response = VPSSolutionsStatusResponse(
                ready: false,
                status: "missing",
                sheetHash: hash,
                filename: filename,
                questionCount: 0,
                questions: []
            )
        }
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func coachingBlindPractice(_ body: Data?) -> Reply {
        guard coachingAvailable else {
            return error(503, "ai_unavailable", "AI coaching is not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSBlindPracticeRequest.self, from: body),
              !req.courseName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !req.weaknesses.isEmpty else {
            return error(400, "empty_weaknesses", "provide courseName and at least one weakness")
        }
        let targetIDs = req.weaknesses.prefix(2).map(\.id)
        let response = blindPracticeResponse ?? VPSBlindPracticeResponse(
            provider: "mock",
            model: "mock-coach",
            durationMs: 240,
            practiceId: "prac_mock_\(counter + 1)",
            questionMarkdown: "Let \\(T: V \\to W\\) be an injective linear map with \\(\\dim V = \\dim W\\). Must \\(T\\) be surjective? Prove or give a counterexample.",
            targetWeaknessIds: Array(targetIDs),
            hiddenTrapNote: "Checks whether the student remembers the finite-dimensionality hypothesis.",
            hints: [
                "Level 1: Check every hypothesis in the statement carefully.",
                "Level 2: Does rank-nullity apply if \\(V\\) is infinite-dimensional?",
                "Level 3: Try the right-shift operator on \\(\\mathbb{R}[x]\\)."
            ]
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func coachingEvaluatePractice(_ body: Data?) -> Reply {
        guard coachingAvailable else {
            return error(503, "ai_unavailable", "AI coaching is not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSEvaluatePracticeRequest.self, from: body),
              !req.questionMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ((req.attemptImage?.isEmpty == false) || (req.attemptText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)) else {
            return error(400, "empty_attempt", "provide attemptImage or attemptText")
        }
        let response = evaluatePracticeResponse ?? VPSEvaluatePracticeResponse(
            provider: "mock",
            model: "mock-coach",
            durationMs: 210,
            verdict: "correct",
            feedbackMarkdown: "Clean counterexample! You spotted the infinite-dimensional case immediately.",
            resolvedWeaknessIds: req.targetWeaknessIds,
            newWeaknesses: []
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func docsExtractOutline(_ body: Data?) -> Reply {
        guard docOutlineAvailable else {
            return error(503, "pypdf_missing", "Outline extraction is not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSExtractOutlineRequest.self, from: body),
              (req.relativePath?.isEmpty == false || (req.pages?.isEmpty == false) || req.outlineText?.isEmpty == false) else {
            return error(400, "bad_request", "provide relativePath, pages, or outlineText")
        }
        let response = extractOutlineResponse ?? VPSExtractOutlineResponse(
            entries: [
                DocumentOutlineEntry(title: "Lecture 1: Vector Spaces", page: 0, level: 0),
                DocumentOutlineEntry(title: "Section 1.1: Subspaces", page: 2, level: 1),
                DocumentOutlineEntry(title: "Lecture 2: Linear Maps", page: 6, level: 0),
            ],
            source: "bookmarks",
            pageCount: 24
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func scheduleFetchICal(_ body: Data?) -> Reply {
        guard let body, let req = try? JSONCoding.decode(VPSFetchICalRequest.self, from: body),
              req.url.lowercased().hasPrefix("https://") else {
            return error(400, "bad_url", "URL must use https://")
        }
        let defaultICS = """
        BEGIN:VCALENDAR\r
        VERSION:2.0\r
        BEGIN:VEVENT\r
        UID:mock-ical-1@cam.ac.uk\r
        DTSTART:20261012T090000Z\r
        DTEND:20261012T100000Z\r
        SUMMARY:Linear Algebra\r
        LOCATION:MR2\r
        END:VEVENT\r
        END:VCALENDAR\r
        """
        let response = fetchICalResponse ?? VPSFetchICalResponse(ical: defaultICS, bytes: defaultICS.utf8.count)
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func scheduleApplyNatural(_ body: Data?) -> Reply {
        guard scheduleAIAvailable else {
            return error(503, "ai_unavailable", "Schedule AI is not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSScheduleApplyNaturalRequest.self, from: body),
              !req.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return error(400, "bad_request", "instruction must be non-empty")
        }
        lastApplyNaturalRequest = req
        let response = applyNaturalScheduleResponse ?? VPSScheduleApplyNaturalResponse(
            provider: "mock",
            model: "mock-fast",
            durationMs: 180,
            summary: "Added Probability Supervision on Thursday 16:00.",
            operations: [
                VPSScheduleOperation(
                    op: .add,
                    eventId: nil,
                    title: "Probability Supervision",
                    courseId: req.courses.first?.id,
                    start: JSONCoding.parseISODate("2026-12-17T16:00:00Z"),
                    end: JSONCoding.parseISODate("2026-12-17T17:00:00Z"),
                    location: "CMS MR4",
                    notes: "Sheet 3"
                )
            ]
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func calendarPutSupervisions(_ body: Data?) -> Reply {
        guard supervisionsFeedAvailable else {
            return error(503, "unavailable", "Supervisions feed is not enabled.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSSupervisionsSyncRequest.self, from: body) else {
            return error(400, "bad_request", "Invalid supervisions payload.")
        }
        syncedSupervisions = req.events
        let response = VPSSupervisionsSyncResponse(
            saved: req.events.count,
            eventCount: req.events.count,
            feedPath: "/v1/calendar/supervisions.ics?token=cal_mock_secret",
            updatedAt: JSONCoding.parseISODate("2026-12-11T22:50:00.000Z")
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func calendarSupervisionsFeedInfo() -> Reply {
        guard supervisionsFeedAvailable else {
            return error(503, "unavailable", "Supervisions feed is not enabled.")
        }
        let response = VPSSupervisionsFeedInfo(
            feedPath: "/v1/calendar/supervisions.ics?token=cal_mock_secret",
            eventCount: syncedSupervisions.count,
            updatedAt: syncedSupervisions.isEmpty ? nil : JSONCoding.parseISODate("2026-12-11T22:50:00.000Z")
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func calendarGCalStatus() -> Reply {
        let response = VPSGoogleCalendarStatus(
            configured: gcalConfigured,
            mode: gcalConfigured ? gcalMode : "none",
            calendarName: gcalConfigured ? gcalCalendarName : nil
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func calendarGCalSync(_ body: Data?) -> Reply {
        if let body, let req = try? JSONCoding.decode(VPSGoogleCalendarSyncRequest.self, from: body) {
            lastGCalSyncSupervisions = req.supervisions
        }
        if let custom = gcalSyncResponse {
            let data = (try? JSONCoding.encode(custom, pretty: false)) ?? Data("{}".utf8)
            return Reply(status: 200, body: data)
        }
        let response: VPSGoogleCalendarSyncResponse
        if gcalConfigured {
            response = VPSGoogleCalendarSyncResponse(
                ok: true,
                configured: true,
                mode: gcalMode,
                created: lastGCalSyncSupervisions.count,
                updated: 0,
                deleted: 0,
                unchanged: 0,
                syncedAt: JSONCoding.parseISODate("2026-12-11T23:10:00Z"),
                error: nil
            )
        } else {
            response = VPSGoogleCalendarSyncResponse(
                ok: false,
                configured: false,
                mode: "none",
                error: "Google Calendar push sync is not configured yet."
            )
        }
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func searchSemantic(_ body: Data?) -> Reply {
        guard let body, let req = try? JSONCoding.decode(VPSSemanticSearchRequest.self, from: body),
              !req.query.trimmingCharacters(in: .whitespaces).isEmpty else {
            return error(400, "bad_query", "Missing search query.")
        }
        lastSemanticSearchRequest = req
        let response = semanticSearchResponse ?? VPSSemanticSearchResponse(
            query: req.query,
            expandedTerms: ["keyhole contour", "branch cut", "residue theorem"],
            summary: "",
            hits: [
                VPSSemanticSearchHit(
                    id: "mock-hit-1", kind: "documentPage", courseId: req.courseId, courseName: "Complex Analysis",
                    documentId: nil, documentKind: "exampleSheet", cardId: nil, questionId: nil, pageIndex: 1,
                    title: "Example Sheet 3 — Q7", subtitle: "Example Sheet · Complex Analysis · p. 2",
                    snippet: "Evaluate the integral using a keyhole contour…",
                    whyItMatches: "Uses a keyhole contour around the branch cut.", confidence: 0.92
                ),
            ],
            indexedStats: VPSSearchIndexedStats(cards: 412, pdfPages: 1280, pastPaperQuestions: 1820)
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func audioTranscribe(_ body: Data?) -> Reply {
        guard voiceTranscribeAvailable else {
            return error(503, "ai_unavailable", "Voice transcription is not enabled.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSAudioTranscribeRequest.self, from: body),
              !req.data.isEmpty else {
            return error(400, "bad_audio", "Missing audio data.")
        }
        lastTranscribeRequest = req
        let response = transcribeAudioResponse ?? VPSAudioTranscribeResponse(
            provider: "mock",
            model: "mock-voice",
            durationMs: 220,
            text: "Move my Probability supo from Tuesday 2pm to Thursday 4pm"
        )
        let data = (try? JSONCoding.encode(response, pretty: false)) ?? Data("{}".utf8)
        return Reply(status: 200, body: data)
    }

    private func entry(_ path: String) -> String {
        let f = files[path]!
        let modified = f.modified.map { "\"\($0)\"" } ?? "null"
        return #"{"path": \#(quote(path)), "size": \#(f.data.count), "sha256": "\#(Self.sha(f.data))", "modified": \#(modified), "uploaded": "\#(f.uploaded)"}"#
    }

    private func manifest() -> Reply {
        let list = files.keys.sorted().map { entry($0) }.joined(separator: ",")
        let bytes = files.values.reduce(0) { $0 + $1.data.count }
        return json(#"{"files": [\#(list)], "fileCount": \#(files.count), "bytes": \#(bytes), "lastUpload": "2026-11-22T09:14:03.120Z"}"#)
    }

    private func fileRequest(_ method: String, rel: String, request: URLRequest, body: Data?) -> Reply {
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

    private func submitJob(_ body: Data?) -> Reply {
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

    private func pollJob(_ id: String) -> Reply {
        guard var state = jobs[id] else { return error(404, "not_found", "No such job.") }
        state.polls += 1
        jobs[id] = state
        switch state.polls {
        case 1: return json(jobJSON(id, status: "queued", queuePosition: 1))
        case 2:
            if scannedPDF {
                return json(jobJSON(id, status: "running", progress: "Pages 25–32 of 66 (part 4 of 9): Asking Claude", scanJSON: Self.scanRunningJSON))
            }
            return json(jobJSON(id, status: "running", progress: "Reading course/Lecture notes/LA notes.pdf pp. 55-61"))
        default:
            if let jobFailure {
                return json(jobJSON(id, status: "failed", errorJSON: #"{"code": "\#(jobFailure.code)", "message": \#(quote(jobFailure.message))}"#))
            }
            return json(jobJSON(id, status: "succeeded", result: resultJSON(state.request.kind)))
        }
    }

    private func thread(_ id: String, _ body: Data?) -> Reply {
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

    // MARK: JSON helpers

    private func jobJSON(_ id: String, status: String, queuePosition: Int? = nil, progress: String? = nil,
                         result: String? = nil, errorJSON: String? = nil, scanJSON: String? = nil) -> String {
        let kind = jobs[id]?.request.kind.rawValue ?? "generate_cards"
        let course = jobs[id]?.request.courseId ?? "c-la"
        let prog = progress.map { #"[{"t": "2026-11-22T09:14:04Z", "text": \#(quote($0))}]"# } ?? "[]"
        return """
        {"id": "\(id)", "kind": "\(kind)", "courseId": "\(course)", "courseName": "Linear Algebra", "params": {}, "attachments": [],
         "status": "\(status)", "queuePosition": \(queuePosition.map(String.init) ?? "null"), "createdAt": "2026-11-22T09:14:03.120Z",
         "startedAt": null, "finishedAt": null, "attempts": 1, "progress": \(prog), "result": \(result ?? "null"),
         "checks": \(result == nil ? "null" : #"{"passed": true, "problems": []}"#), "error": \(errorJSON ?? "null"), "usage": null, "scan": \(scanJSON ?? "null"), "device": "Mock iPad"}
        """
    }

    static let scanRunningJSON = #"{"mode": "pages", "note": "Probability.pdf has no text layer (64 MB, 66 pages of photos), so the server is reading its page images instead.", "pagesTotal": 66, "pagesDone": 24, "partsTotal": 9, "partsDone": 3, "etaSeconds": 1800, "current": {"unit": 3, "label": "Pages 25–32 of 66 (part 4 of 9)", "first": 25, "last": 32}}"#

    private func resultJSON(_ kind: VPSJobKind) -> String {
        switch kind {
        case .generateCards:
            return #"{"cards": [{"id": "11111111-1111-1111-1111-111111111111", "front": "State Cayley–Hamilton", "back": "<b>Statement:</b> \\(\\chi_A(A) = 0\\).", "label": "Theorem", "lecture": 14, "source": {"document": "Lecture notes/LA notes.pdf", "page": 61}, "tags": [], "status": "new", "origin": {"kind": "claude", "job": "job_mock_1"}, "lint": []}], "report": {"summary": "1 card", "possibleErrors": [{"document": "Lecture notes/LA notes.pdf", "page": 12, "text": "Rank–nullity has dim V where dim U is meant."}], "unclear": [{"document": "Lecture notes/LA notes.pdf", "page": 61, "reading": "[unclear in notes: read as λ]", "cardIndex": 0}], "notDone": []}}"#
        case .enhanceCards: return #"{"changes": [], "report": {}}"#
        case .explain: return #"{"html": "Because \\(x\\) converges."}"#
        case .checkAttempt:
            if checkAttemptWeaknesses.isEmpty {
                return #"{"verdict": "correct", "summary": "Fine.", "html": "<p>Fine.</p>", "issues": []}"#
            }
            let encodedW = (try? String(data: JSONCoding.encode(checkAttemptWeaknesses, pretty: false), encoding: .utf8)) ?? "[]"
            return #"{"verdict": "minor_issues", "summary": "Almost there.", "html": "<p>Check hypotheses.</p>", "issues": [], "detectedWeaknesses": \#(encodedW)}"#
        case .transcribe: return #"{"html": "\\(x^2\\)", "unclear": []}"#
        case .prepareSolutions: return #"{"sheetHash": "mockhash", "filename": "Sheet 1.pdf", "questionCount": 4}"#
        }
    }

    /// A small synthetic conversion in the shape of server/API.md: one deck, three cards, an image, a few reviews.
    static let sampleImportResult = #"""
    {"schemaVersion": 1, "kind": "anki-import", "id": "imp_mock_1",
     "source": {"format": "anki21b", "schema": 18, "filename": "Methods.apkg"},
     "summary": {"decks": 1, "cards": 3, "notes": 3, "reviews": 6, "media": 1, "suspended": 0, "cardsWithWarnings": 0},
     "decks": [{"id": "1795318240149", "name": "IB::Methods", "cardCount": 3, "reviewCount": 6, "suggestedCourseId": "c-methods",
                "scheduler": {"fsrsEnabled": true, "fsrsParams": [0.212, 1.2931, 2.3065, 8.2956, 6.4133, 0.8334, 3.0194, 0.001, 1.8722, 0.1666, 0.796, 1.4835, 0.0614, 0.2629, 1.6483, 0.6014, 1.8729, 0.5425, 0.0912, 0.0658, 0.1542], "fsrsVersion": 6, "desiredRetention": 0.92}}],
     "cards": [
      {"id": "57a4c06b-625f-5089-bea8-408fd4116648", "deck": "1795318240149",
       "front": "Statement and Proof of the Cayley\\(-\\)Hamilton Theorem",
       "back": "<b>Statement:</b> if \\(\\chi_A(t) = \\det(tI - A)\\) then \\[\\chi_A(A) = 0.\\] <img src=\"diagram.png\">",
       "tags": ["cayley-hamilton"], "label": "Theorem", "lecture": 14, "flagged": true, "suspended": false,
       "origin": {"kind": "anki", "noteId": 1795318240212, "noteGuid": "G};A01]J3_", "cardId": 1795318240212, "ord": 0},
       "anki": {"type": "review", "queue": "review", "intervalDays": 40, "reps": 4, "lapses": 0},
       "warnings": [], "createdAt": "2026-09-01T04:00:00Z", "updatedAt": "2026-10-20T10:00:00Z"},
      {"id": "22222222-2222-5222-8222-222222222222", "deck": "1795318240149", "front": "Definition of the rank of a matrix",
       "back": "The dimension of the column space.", "tags": [], "label": "Definition", "lecture": null, "flagged": false, "suspended": true,
       "origin": {"kind": "anki", "noteId": 1795318240213, "noteGuid": "H{B02", "cardId": 1795318240213, "ord": 0},
       "anki": {"type": "review", "queue": "suspended", "intervalDays": 12}, "warnings": [],
       "createdAt": "2026-09-01T04:00:00Z", "updatedAt": "2026-09-01T04:00:00Z"},
      {"id": "33333333-3333-5333-8333-333333333333", "deck": "1795318240149", "front": "Practice: diagonalise a 2x2 matrix",
       "back": "Find eigenvalues, then eigenvectors.", "tags": [], "label": "Practice", "flagged": false, "suspended": false,
       "origin": {"kind": "anki", "noteId": 1795318240214, "noteGuid": "I|C03"},
       "anki": {"type": "new"}, "warnings": [], "createdAt": "2026-09-01T04:00:00Z", "updatedAt": "2026-09-01T04:00:00Z"}
     ],
     "reviews": [
      {"id": "00000000-0000-5000-8000-000000000001", "card": "57a4c06b-625f-5089-bea8-408fd4116648", "t": "2026-09-23T03:30:40.395Z", "rating": 3, "ms": 41000, "session": null, "kind": "learn", "source": "anki",
       "anki": {"revlogId": 1790134240395, "intervalDays": null, "intervalSeconds": 600, "type": 0}},
      {"id": "00000000-0000-5000-8000-000000000002", "card": "57a4c06b-625f-5089-bea8-408fd4116648", "t": "2026-09-23T03:45:00.000Z", "rating": 3, "ms": 9000, "kind": "learn", "source": "anki", "anki": {"revlogId": 1790134240396, "intervalDays": 1}},
      {"id": "00000000-0000-5000-8000-000000000003", "card": "57a4c06b-625f-5089-bea8-408fd4116648", "t": "2026-09-24T08:00:00.000Z", "rating": 3, "ms": 7000, "kind": "review", "source": "anki", "anki": {"revlogId": 1790134240397, "intervalDays": 3}},
      {"id": "00000000-0000-5000-8000-000000000004", "card": "57a4c06b-625f-5089-bea8-408fd4116648", "t": "2026-10-20T08:00:00.000Z", "rating": 4, "ms": 5000, "kind": "review", "source": "anki", "anki": {"revlogId": 1790134240398, "intervalDays": 40}},
      {"id": "00000000-0000-5000-8000-000000000005", "card": "22222222-2222-5222-8222-222222222222", "t": "2026-09-25T08:00:00.000Z", "rating": 1, "ms": 12000, "kind": "learn", "source": "anki", "anki": {"revlogId": 1790134240399}},
      {"id": "00000000-0000-5000-8000-000000000006", "card": "99999999-9999-5999-8999-999999999999", "t": "2026-09-25T08:00:00.000Z", "rating": 3, "ms": 1000, "kind": "review", "source": "anki"}
     ],
     "media": [{"name": "diagram.png", "size": 8, "sha256": "x", "referencedBy": ["57a4c06b-625f-5089-bea8-408fd4116648"]}],
     "warnings": []}
    """#

    private func importJSON(_ id: String) -> String {
        """
        {"id": "\(id)", "status": "succeeded", "filename": \(quote(imports[id] ?? "deck.apkg")), "size": 1203344,
         "summary": {"decks": 1, "cards": 214, "notes": 214, "reviews": 1930, "media": 3, "suspended": 2, "cardsWithWarnings": 0},
         "decks": [{"id": "1795318240149", "name": "IB::Methods", "cardCount": 214, "reviewCount": 1930, "suggestedCourseId": "c-methods"}],
         "warnings": [], "error": null}
        """
    }

    private func json(_ text: String) -> Reply { Reply(status: 200, body: Data(text.utf8)) }

    private func error(_ status: Int, _ code: String, _ message: String) -> Reply {
        Reply(status: status, body: Data(#"{"error": {"code": "\#(code)", "message": \#(quote(message))}}"#.utf8))
    }

    private func quote(_ s: String) -> String {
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
