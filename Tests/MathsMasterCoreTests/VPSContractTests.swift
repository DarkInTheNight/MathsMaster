import Foundation
import Testing
@testable import MathsMasterCore

/// Checks the client against server/API.md and server/openapi.json (the real server is the other side of this contract).
@Suite struct VPSContractTests {
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Every (method, path template) the client calls.
    static let clientEndpoints: [(String, String)] = [
        ("get", "/v1/health"), ("get", "/v1/status"), ("get", "/v1/manifest"),
        ("put", "/v1/files/{path}"), ("get", "/v1/files/{path}"), ("delete", "/v1/files/{path}"),
        ("post", "/v1/jobs"), ("get", "/v1/jobs"), ("get", "/v1/jobs/{job_id}"), ("post", "/v1/jobs/{job_id}/cancel"),
        ("post", "/v1/jobs/{job_id}/retry"),
        ("post", "/v1/threads/{thread_id}"), ("get", "/v1/threads/{thread_id}"), ("delete", "/v1/threads/{thread_id}"),
        ("get", "/v1/threads/{thread_id}/runs/{run_id}/events"),
        ("post", "/v1/imports"), ("get", "/v1/imports/{import_id}"), ("get", "/v1/imports/{import_id}/result"),
        ("get", "/v1/imports/{import_id}/media/{name}"), ("delete", "/v1/imports/{import_id}"),
    ]

    @Test func everyClientEndpointExistsInTheOpenAPISpec() throws {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("server/openapi.json"))
        let spec = try JSONCoding.decode(JSONValue.self, from: data)
        guard case .object(let paths)? = spec["paths"] else { Issue.record("no paths in openapi.json"); return }
        for (method, path) in Self.clientEndpoints {
            #expect(paths[path]?[method] != nil, "\(method.uppercased()) \(path) is not in server/openapi.json")
        }
    }

    @Test func jobAndThreadRequestsMatchTheSchemaFields() throws {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("server/openapi.json"))
        let spec = try JSONCoding.decode(JSONValue.self, from: data)
        let job = try JSONValue.from(VPSJobRequest.generateCards(courseId: "c-la", lectures: "13-16"))
        guard case .object(let jobProps)? = spec["components"]?["schemas"]?["JobIn"]?["properties"],
              case .object(let jobFields) = job else { Issue.record("JobIn schema missing"); return }
        for key in jobFields.keys { #expect(jobProps[key] != nil, "JobIn has no field \(key)") }
        #expect(jobFields["kind"] == .string("generate_cards"))

        let msg = try JSONValue.from(VPSThreadMessage(courseId: "c", cardId: "k", message: "m", intent: .checkAttempt,
                                                      card: .object(["id": .string("k")]), attachments: [.png(Data([1]))]))
        guard case .object(let msgProps)? = spec["components"]?["schemas"]?["ThreadMessageIn"]?["properties"],
              case .object(let msgFields) = msg else { Issue.record("ThreadMessageIn schema missing"); return }
        for key in msgFields.keys { #expect(msgProps[key] != nil, "ThreadMessageIn has no field \(key)") }
        #expect(msgFields["intent"] == .string("check_attempt"))
    }

    // Examples copied from server/API.md.

    @Test func statusExample() throws {
        let json = #"""
        {"version": "0.1.0", "device": {"id": "dev_x", "name": "iPad · Playgrounds"},
         "mirror": {"files": 1840, "bytes": 612000000, "lastUpload": "2026-11-22T09:14:03.120Z"},
         "library": true, "guidelines": true,
         "claude": {"runner": "cli", "available": true, "model": "claude-opus-5-5"},
         "jobs": {"queued": 1, "running": 1}}
        """#
        let status = try JSONCoding.decode(VPSStatus.self, from: Data(json.utf8))
        #expect(status.claudeReady)
        #expect(status.mirror?.files == 1840)
        #expect(status.mirror?.lastUpload != nil)
    }

    @Test func manifestExample() throws {
        let json = #"""
        {"files": [{"path": "Courses/Linear Algebra/cards.json", "size": 40213,
          "sha256": "9f2c", "modified": "2026-11-22T09:00:00Z", "uploaded": "2026-11-22T09:14:03.120Z"},
          {"path": "restored.txt", "size": 1, "sha256": "ab", "modified": null, "uploaded": null}],
         "fileCount": 2, "bytes": 40214, "lastUpload": "2026-11-22T09:14:03.120Z"}
        """#
        let manifest = try JSONCoding.decode(MirrorManifest.self, from: Data(json.utf8))
        #expect(manifest.files.count == 2)
        #expect(manifest.files[1].modified == nil)
    }

    @Test func jobExamples() throws {
        let running = #"""
        {"id": "job_20261122T091403_ab12cd34", "kind": "generate_cards", "courseId": "c-la", "courseName": "Linear Algebra",
         "params": {"lectures": "13-16"}, "attachments": [], "status": "running", "queuePosition": null,
         "createdAt": "2026-11-22T09:14:03Z", "startedAt": "2026-11-22T09:14:04Z", "finishedAt": null, "attempts": 1,
         "sessionId": "s", "progress": [{"t": "2026-11-22T09:14:05Z", "text": "Reading course/Lecture notes/LA notes.pdf pp. 55-61"}],
         "result": null, "checks": null, "error": null, "usage": null, "device": "iPad · Playgrounds"}
        """#
        let job = try JSONCoding.decode(VPSJob.self, from: Data(running.utf8))
        #expect(job.status == .running)
        #expect(job.statusLine?.hasPrefix("Reading") == true)

        let failed = #"{"id": "j", "kind": "explain", "status": "failed", "error": {"code": "claude_limit", "message": "limit"}}"#
        #expect(try JSONCoding.decode(VPSJob.self, from: Data(failed.utf8)).error?.code == "claude_limit")
        let future = #"{"id": "j", "kind": "x", "status": "paused_for_review"}"#
        #expect(try JSONCoding.decode(VPSJob.self, from: Data(future.utf8)).status == .unknown)
    }

    @Test func resultExamples() throws {
        let check = #"{"verdict": "minor_issues", "summary": "ok", "html": "<p>x</p>", "issues": [{"quote": "q", "problem": "p", "suggestion": "s"}]}"#
        let result = try JSONCoding.decode(VPSCheckAttemptResult.self, from: Data(check.utf8))
        #expect(result.issues?.count == 1)
        let transcribe = #"{"html": "\\(x\\)", "unclear": []}"#
        #expect(try JSONCoding.decode(VPSExplainResult.self, from: Data(transcribe.utf8)).html == "\\(x\\)")
    }

    @Test func threadExample() throws {
        let json = #"""
        {"id": "k", "courseId": "c-la", "cardId": "k", "createdAt": "2026-11-22T09:14:03Z", "updatedAt": "2026-11-22T09:14:03Z",
         "activeRunId": null, "messages": [
           {"id": "run_1-u", "role": "user", "text": "why?", "intent": "chat", "attachments": ["01-lasso.png"], "at": "2026-11-22T09:14:03Z", "runId": "run_1"},
           {"id": "run_1-a", "role": "assistant", "runId": "run_1", "at": "2026-11-22T09:14:09Z", "text": "Because", "lint": [],
            "proposals": [{"id": "run_1-p1", "cardId": "k", "front": null, "back": "<b>x</b>", "summary": "adds", "additionsOnly": true}]},
           {"id": "run_2-a", "role": "assistant", "text": "", "error": {"code": "timeout", "message": "too slow"}}]}
        """#
        let thread = try JSONCoding.decode(VPSThread.self, from: Data(json.utf8))
        #expect(thread.messages.count == 3)
        #expect(thread.messages[1].proposals?.count == 1)
        #expect(thread.messages[2].error?.code == "timeout")
    }

    @Test func importStatusExample() throws {
        let json = #"""
        {"id": "imp_20261122T091403_ab12cd34", "status": "succeeded", "filename": "Methods.apkg", "size": 1203344,
         "createdAt": "2026-11-22T09:14:03Z", "finishedAt": "2026-11-22T09:14:04Z",
         "summary": {"decks": 1, "cards": 214, "notes": 214, "reviews": 1930, "media": 3, "suspended": 2, "cardsWithWarnings": 0},
         "decks": [{"id": "1795318240149", "name": "IB::Methods", "cardCount": 214, "reviewCount": 1930, "suggestedCourseId": "c-methods"}],
         "warnings": [], "error": null}
        """#
        let status = try JSONCoding.decode(VPSImportStatus.self, from: Data(json.utf8))
        #expect(status.summary?.reviews == 1930)
        #expect(status.decks?.first?.name == "IB::Methods")
    }

    @Test func serverErrorExample() {
        let error = VPSError.from(status: 409, body: Data(#"{"error": {"code": "guidelines_missing", "message": "…"}}"#.utf8))
        #expect(error.code == "guidelines_missing")
    }
}

/// End-to-end check of the real `server/` (run with fake Claude). Skipped unless `MM_CONTRACT_URL` and `MM_CONTRACT_TOKEN`
/// are set, e.g. `cd server && MM_CLAUDE_BIN=/bin/false mathsmaster-server serve` with a token from `mathsmaster-server token add test`.
@Suite struct LiveServerContractTests {
    private static var env: (URL, String)? {
        let e = ProcessInfo.processInfo.environment
        guard let urlText = e["MM_CONTRACT_URL"], let token = e["MM_CONTRACT_TOKEN"], let url = VPSConfiguration.parseBaseURL(urlText) else { return nil }
        return (url, token)
    }

    @Test(.enabled(if: LiveServerContractTests.env != nil))
    func realServerMirrorRoundTrip() async throws {
        let (url, token) = try #require(Self.env)
        let client = VPSClient(configuration: VPSConfiguration(baseURL: url, token: token))
        #expect(try await client.health().ok)
        let status = try await client.status()
        #expect(!status.version.isEmpty)

        let path = "contract-test/Résumé \(UUID().uuidString).txt"
        let body = Data("contract".utf8)
        let entry = try await client.putFile(path: path, data: body, sha256: MockVPSServer.sha(body), modified: Date())
        #expect(entry.size == body.count)
        #expect(try await client.manifest().files.contains { $0.path == path.precomposedStringWithCanonicalMapping })
        #expect(try await client.getFile(path: path) == body)
        try await client.deleteFile(path: path)
    }
}
