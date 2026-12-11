import Foundation
import Testing
@testable import MathsMasterCore

/// Routes URLSession traffic into a `MockVPSServer` (so `URLSessionTransport` itself is exercised).
final class MockURLProtocol: URLProtocol {
    static var server: MockVPSServer?
    static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        guard let server = Self.server else { client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return }
        do {
            let reply = try server.handle(request, body: Self.body(of: request))
            let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func body(of request: URLRequest) -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

private func makeClient(_ server: MockVPSServer, token: String? = "mm_test_token") -> VPSClient {
    VPSClient(configuration: VPSConfiguration(baseURL: URL(string: "https://vps.example.test/")!, token: token),
              transport: MockVPSTransport(server: server))
}

private func urlSessionClient(_ server: MockVPSServer?, token: String? = "mm_test_token") -> VPSClient {
    MockURLProtocol.server = server
    return VPSClient(configuration: VPSConfiguration(baseURL: URL(string: "https://vps.example.test")!, token: token),
                     transport: URLSessionTransport(protocolClasses: [MockURLProtocol.self]))
}

@Suite(.serialized) struct VPSClientTests {
    @Test func parsesServerAddresses() {
        #expect(VPSConfiguration.parseBaseURL("https://mm.example.com/")?.absoluteString == "https://mm.example.com")
        #expect(VPSConfiguration.parseBaseURL("  mm.example.ts.net ")?.absoluteString == "https://mm.example.ts.net")
        #expect(VPSConfiguration.parseBaseURL("http://100.64.0.1:8787")?.port == 8787)
        #expect(VPSConfiguration.parseBaseURL("") == nil)
        #expect(VPSConfiguration.parseBaseURL("ftp://x.example") == nil)
    }

    @Test func tokenIsNeverPrinted() {
        let config = VPSConfiguration(baseURL: URL(string: "https://x.example")!, token: "mm_secret_value")
        #expect(!"\(config)".contains("mm_secret_value"))
        #expect(!String(reflecting: config).contains("mm_secret_value"))
    }

    @Test func healthNeedsNoToken() async throws {
        let server = MockVPSServer()
        let health = try await makeClient(server, token: nil).health()
        #expect(health.ok)
    }

    @Test func missingOrWrongTokenIsUnauthorised() async throws {
        let server = MockVPSServer()
        await #expect(throws: VPSError.self) { _ = try await makeClient(server, token: nil).status() }
        do { _ = try await makeClient(server, token: "wrong").status(); Issue.record("expected 401") }
        catch let error as VPSError {
            guard case .unauthorized = error else { Issue.record("got \(error)"); return }
            #expect(error.userMessage.contains("token"))
        }
    }

    @Test func statusDecodesAndReportsClaude() async throws {
        let server = MockVPSServer()
        server.seed(path: "library.json", data: Data("{}".utf8))
        let status = try await makeClient(server).status()
        #expect(status.version == "0.1.0")
        #expect(status.claude?.available == true)
        #expect(status.library == true)
        #expect(status.guidelines == false)
        #expect(!status.claudeReady)
    }

    @Test func uploadsEncodePathsAndVerifyHash() async throws {
        let server = MockVPSServer()
        let client = makeClient(server)
        let body = Data("hello".utf8)
        let entry = try await client.putFile(path: "Courses/Linear Algebra/notes + proofs.json", data: body, sha256: MockVPSServer.sha(body), modified: Date())
        #expect(entry.size == 5)
        #expect(server.fileData("Courses/Linear Algebra/notes + proofs.json") == body)
        #expect(server.requests.last == "PUT /v1/files/Courses/Linear Algebra/notes + proofs.json")
        #expect(VPSClient.encodedPath("a b/c+d") == "a%20b/c%2Bd")
        // NFD input (as the Mac file system may report it) is sent as NFC
        #expect(VPSClient.encodedPath("e\u{301}") == VPSClient.encodedPath("\u{e9}"))

        do { _ = try await client.putFile(path: "x.txt", data: body, sha256: "00"); Issue.record("expected mismatch") }
        catch let error as VPSError { #expect(error.code == "hash_mismatch") }
        do { _ = try await client.putFile(path: "../escape", data: body); Issue.record("expected bad_path") }
        catch let error as VPSError { #expect(error.code == "bad_path") }
    }

    @Test func manifestListsUploadedFiles() async throws {
        let server = MockVPSServer()
        let client = makeClient(server)
        try await client.putFile(path: "a/b.txt", data: Data("x".utf8))
        let manifest = try await client.manifest()
        #expect(manifest.files.map(\.path) == ["a/b.txt"])
        #expect(manifest.files.first?.sha256 == MockVPSServer.sha(Data("x".utf8)))
        #expect(manifest.lastUpload != nil)
        #expect(try await client.getFile(path: "a/b.txt") == Data("x".utf8))
        try await client.deleteFile(path: "a/b.txt")
        #expect(try await client.manifest().files.isEmpty)
    }

    @Test func jobsNeedTheMirrorFirst() async throws {
        let server = MockVPSServer()
        let client = makeClient(server)
        do { _ = try await client.submitJob(.generateCards(courseId: "c-la")); Issue.record("expected 409") }
        catch let error as VPSError {
            #expect(error.code == "library_not_mirrored")
            #expect(error.userMessage.contains("Back up"))
        }
        server.seed(path: "library.json", data: Data("{}".utf8))
        do { _ = try await client.submitJob(.generateCards(courseId: "c-la")); Issue.record("expected 409") }
        catch let error as VPSError { #expect(error.code == "guidelines_missing") }
    }

    @Test func jobIsPolledToItsResult() async throws {
        let server = MockVPSServer()
        server.seed(path: "library.json", data: Data("{}".utf8))
        server.seed(path: "AI/card-guidelines.md", data: Data("# rules".utf8))
        let client = makeClient(server)
        let job = try await client.submitJob(.generateCards(courseId: "c-la", lectures: "13-16", instructions: "proofs"))
        #expect(job.status == .queued)
        let done = try await client.waitForJob(job, sleep: { _ in })
        #expect(done.status == .succeeded)
        let result = try done.decodeResult(VPSGenerateCardsResult.self)
        #expect(result.cards.count == 1)
        #expect(done.checks?.passed == true)
    }

    @Test func failedJobsCarryTheirError() async throws {
        let server = MockVPSServer()
        server.seed(path: "library.json", data: Data("{}".utf8))
        server.seed(path: "AI/card-guidelines.md", data: Data("x".utf8))
        server.jobFailure = VPSRemoteFailure(code: "claude_auth", message: "Claude Code isn't signed in.")
        let client = makeClient(server)
        let job = try await client.submitJob(.generateCards(courseId: "c-la"))
        let done = try await client.waitForJob(job, sleep: { _ in })
        #expect(done.status == .failed)
        #expect(done.error?.code == "claude_auth")
    }

    @Test func attemptChecksNeedAnImage() async throws {
        let server = MockVPSServer()
        server.seed(path: "library.json", data: Data("{}".utf8))
        server.seed(path: "AI/card-guidelines.md", data: Data("x".utf8))
        let client = makeClient(server)
        let request = VPSJobRequest(kind: .checkAttempt, courseId: "c-la", params: ["cardId": .string("c1")])
        do { _ = try await client.submitJob(request); Issue.record("expected 400") }
        catch let error as VPSError { #expect(error.code == "attachment_required") }
        let ok = try await client.submitJob(.checkAttempt(courseId: "c-la", cardId: "c1", attempt: .png(Data([1, 2, 3]))))
        #expect(ok.kind == "check_attempt")
    }

    @Test func threadRepliesStream() async throws {
        let server = MockVPSServer()
        let client = makeClient(server)
        let message = VPSThreadMessage(courseId: "c-la", cardId: "card-1", message: "why?", intent: .chat,
                                       card: try JSONValue.from(["id": "card-1", "front": "f", "back": "b"]))
        var events: [VPSThreadEvent] = []
        for try await event in client.sendThreadMessage(threadId: "card-1", message) { events.append(event) }
        #expect(events.first == .run(runId: "run_mock", threadId: "card-1"))
        #expect(events.contains(.status("Reading the card")))
        let text = events.compactMap { if case .delta(let t) = $0 { return t } else { return nil } }.joined()
        #expect(text == "Because the series converges.")
        guard case .done(let entry)? = events.last else { Issue.record("no done event"); return }
        #expect(entry.role == "assistant")
        #expect(entry.text == "Because the series converges.")
    }

    @Test func emptyThreadMessageIsRejected() async throws {
        let client = makeClient(MockVPSServer())
        do {
            for try await _ in client.sendThreadMessage(threadId: "t", VPSThreadMessage(courseId: "c", message: "")) {}
            Issue.record("expected an error")
        } catch let error as VPSError { #expect(error.code == "empty_message") }
    }

    @Test func ankiImportStartsAndReports() async throws {
        let server = MockVPSServer()
        let client = makeClient(server)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Methods-\(UUID().uuidString).apkg")
        try Data("PK".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let started = try await client.startImport(package: file, filename: "Methods & more.apkg")
        #expect(started.status == .succeeded)
        let status = try await client.importStatus(id: started.id)
        #expect(status.summary?.cards == 214)
        #expect(status.decks?.first?.suggestedCourseId == "c-methods")
    }

    // MARK: Through URLSession (URLProtocol mock)

    @Test func urlSessionTransportSendsAuthAndStreamsFiles() async throws {
        let server = MockVPSServer()
        let client = urlSessionClient(server)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("big-\(UUID().uuidString).pdf")
        let payload = Data((0..<200_000).map { UInt8($0 % 251) })
        try payload.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let entry = try await client.putFile(path: "Courses/LA/Lecture notes/LA notes.pdf", from: file, sha256: MockVPSServer.sha(payload), modified: Date())
        #expect(entry.size == payload.count)
        #expect(server.fileData("Courses/LA/Lecture notes/LA notes.pdf") == payload)
        #expect(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer mm_test_token")
        #expect(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Content-SHA256") == MockVPSServer.sha(payload))
        #expect(try await client.status().version == "0.1.0")
    }

    @Test func urlSessionTransportStreamsThreadEvents() async throws {
        let client = urlSessionClient(MockVPSServer())
        var sawDone = false
        for try await event in client.sendThreadMessage(threadId: "t1", VPSThreadMessage(courseId: "c", message: "hi")) {
            if case .done = event { sawDone = true }
        }
        #expect(sawDone)
    }

    @Test func networkFailuresBecomeFriendlyErrors() async throws {
        let server = MockVPSServer()
        let client = urlSessionClient(server)
        server.failure = .notConnectedToInternet
        do { _ = try await client.status(); Issue.record("expected offline") }
        catch let error as VPSError { #expect(error == .offline); #expect(error.userMessage.hasPrefix("Not connected")) }
        server.failure = .timedOut
        do { _ = try await client.status(); Issue.record("expected timeout") }
        catch let error as VPSError { #expect(error == .timeout) }
        server.failure = .serverCertificateUntrusted
        do { _ = try await client.status(); Issue.record("expected tls error") }
        catch let error as VPSError { #expect(error == .insecureConnection) }
        MockURLProtocol.server = nil
        do { _ = try await client.status(); Issue.record("expected offline") }
        catch let error as VPSError { #expect(error == .offline) }
    }

    @Test func errorBodiesAreInterpreted() {
        let err = VPSError.from(status: 409, body: Data(#"{"error": {"code": "guidelines_missing", "message": "No guidelines."}}"#.utf8))
        #expect(err == .server(status: 409, code: "guidelines_missing", message: "No guidelines."))
        let validation = VPSError.from(status: 422, body: Data(#"{"detail": [{"loc": ["body"], "msg": "field required", "type": "missing"}]}"#.utf8))
        #expect(validation.code == "invalid_request")
        if case .server(_, _, let message) = validation { #expect(message == "field required") }
        #expect(VPSError.from(status: 502, body: Data("<html>".utf8)).isTransient)
        if case .unauthorized = VPSError.from(status: 401, body: Data()) {} else { Issue.record("401 must be unauthorised") }
    }

    @Test func sseParserSkipsHeartbeatsAndJoinsData() {
        var parser = SSEParser()
        #expect(parser.feed(": ping") == nil)
        #expect(parser.feed("event: delta") == nil)
        #expect(parser.feed(#"data: {"text": "a"}"#) == nil)
        let event = parser.feed("")
        #expect(event?.event == "delta")
        #expect(SSEParser.threadEvent(name: "delta", data: event?.data ?? "") == .delta("a"))
        #expect(parser.feed("") == nil)
    }

    @Test func sheetQuestionDetectionDecodesAndHandles404Gracefully() async throws {
        let server = MockVPSServer()
        let client = makeClient(server)
        let pageImg = VPSSheetPageImage(pageIndex: 0, widthPt: 595, heightPt: 842, jpegData: Data([0xFF, 0xD8, 0xFF]))
        let response = try await client.detectSheetQuestions(filename: "V+M ES1.pdf", pages: [pageImg])
        #expect(server.requests.last == "POST /v1/sheets/detect-questions")
        #expect(response.questions.count == 2)

        let pageBand = SheetPageBand(width: 595, height: 842, left: 58, right: 537, top: 60, bottom: 760)
        let layout = response.toSheetLayout(pageBands: [pageBand])
        #expect(layout.source == .ai)
        #expect(layout.questionNumbers == [1, 2])
        #expect(layout.band(of: 1)?.label == nil)   // trivial "1." normalised away
        #expect(layout.band(of: 2)?.label == "2*")  // starred label preserved

        // Older server without the endpoint returns 404 so the app can fall back to local detection.
        server.sheetDetectAvailable = false
        do {
            _ = try await client.detectSheetQuestions(filename: "V+M ES1.pdf", pages: [pageImg])
            Issue.record("expected 404")
        } catch let error as VPSError {
            if case .server(let status, _, _) = error { #expect(status == 404) }
            else { Issue.record("expected .server(404), got \(error)") }
        }
    }

    @Test func gatherTopicAndSheetTheoryDecodeAndRespectServerSchema() async throws {
        let server = MockVPSServer()
        let client = makeClient(server)

        let status = try await client.status()
        #expect(status.aiStudy == true)

        let c1 = VPSStudyCardSummary(id: "card-1", courseId: "c-mc", front: "Definition of hitting time", tags: ["hitting-times"])
        let c2 = VPSStudyCardSummary(id: "card-2", courseId: "c-mc", front: "Minimal non-negative solution theorem", tags: ["hitting-times"])

        server.topicGatherResponse = VPSStudyCardsResponse(
            provider: "agy",
            model: "gemini-4-hydrogen-low",
            durationMs: 420,
            cardIds: ["card-1", "card-2"],
            summary: "Covers hitting time definition and minimal non-negative solution theorem.",
            missingConcepts: ["Expected hitting times recurrence"]
        )
        let topicResp = try await client.gatherTopicCards(topic: "Markov chains hitting times", courseName: "Markov Chains", cards: [c1, c2])
        #expect(server.requests.last == "POST /v1/cards/gather-topic")
        #expect(topicResp.provider == "agy")
        #expect(topicResp.cardIds == ["card-1", "card-2"])
        #expect(topicResp.missingConcepts == ["Expected hitting times recurrence"])

        server.sheetTheoryResponse = VPSStudyCardsResponse(
            provider: "agy",
            model: "gemini-4-hydrogen-low",
            durationMs: 650,
            cardIds: ["card-2"],
            summary: "Use the minimal non-negative solution theorem for hitting probabilities.",
            missingConcepts: ["Strong Markov property"]
        )
        let page = VPSSheetTheoryPage(pageIndex: 0, jpegData: Data([0xFF, 0xD8, 0xFF]))
        let theoryResp = try await client.sheetTheoryCards(
            filename: "MC ES2.pdf",
            questionNumber: 3,
            questionText: "Find the hitting probability h_i.",
            pages: [page],
            cards: [c1, c2]
        )
        #expect(server.requests.last == "POST /v1/sheets/theory-cards")
        #expect(theoryResp.cardIds == ["card-2"])
        #expect(theoryResp.summary.contains("minimal non-negative"))
        #expect(theoryResp.missingConcepts == ["Strong Markov property"])

        // Server rejects empty topic with 422 and empty sheet input with 400.
        do {
            _ = try await client.gatherTopicCards(topic: "   ", courseName: nil, cards: [c1])
            Issue.record("expected 422")
        } catch let error as VPSError {
            #expect(error.code == "invalid_request")
        }
        do {
            _ = try await client.sheetTheoryCards(filename: "MC ES2.pdf", questionNumber: 1, questionText: nil, pages: [], cards: [c1])
            Issue.record("expected 400")
        } catch let error as VPSError {
            #expect(error.code == "empty_input")
        }
    }
}
