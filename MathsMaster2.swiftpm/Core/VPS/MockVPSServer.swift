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
    /// Claude is signed in on the mock server.
    var claudeAvailable = true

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
        case ("POST", _) where parts.count == 3 && parts[1] == "threads": return thread(parts[2], body)
        case ("POST", ["v1", "imports"]):
            counter += 1
            let id = "imp_mock_\(counter)"
            imports[id] = query.first { $0.name == "filename" }?.value ?? "deck.apkg"
            return Reply(status: 202, body: Data(importJSON(id).utf8))
        case ("GET", _) where parts.count == 3 && parts[1] == "imports":
            return imports[parts[2]] == nil ? error(404, "not_found", "No such import.") : json(importJSON(parts[2]))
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
         "jobs": {"queued": 0, "running": 0}}
        """)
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
        case 2: return json(jobJSON(id, status: "running", progress: "Reading course/Lecture notes/LA notes.pdf pp. 55-61"))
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
                         result: String? = nil, errorJSON: String? = nil) -> String {
        let kind = jobs[id]?.request.kind.rawValue ?? "generate_cards"
        let course = jobs[id]?.request.courseId ?? "c-la"
        let prog = progress.map { #"[{"t": "2026-11-22T09:14:04Z", "text": \#(quote($0))}]"# } ?? "[]"
        return """
        {"id": "\(id)", "kind": "\(kind)", "courseId": "\(course)", "courseName": "Linear Algebra", "params": {}, "attachments": [],
         "status": "\(status)", "queuePosition": \(queuePosition.map(String.init) ?? "null"), "createdAt": "2026-11-22T09:14:03.120Z",
         "startedAt": null, "finishedAt": null, "attempts": 1, "progress": \(prog), "result": \(result ?? "null"),
         "checks": \(result == nil ? "null" : #"{"passed": true, "problems": []}"#), "error": \(errorJSON ?? "null"), "usage": null, "device": "Mock iPad"}
        """
    }

    private func resultJSON(_ kind: VPSJobKind) -> String {
        switch kind {
        case .generateCards:
            return #"{"cards": [{"id": "11111111-1111-1111-1111-111111111111", "front": "State Cayley–Hamilton", "back": "<b>Statement:</b> \\(\\chi_A(A) = 0\\).", "label": "Theorem", "lecture": 14, "source": {"document": "Lecture notes/LA notes.pdf", "page": 61}, "tags": [], "status": "new", "origin": {"kind": "claude", "job": "job_mock_1"}, "lint": []}], "report": {"summary": "1 card", "possibleErrors": [{"document": "Lecture notes/LA notes.pdf", "page": 12, "text": "Rank–nullity has dim V where dim U is meant."}], "unclear": [{"document": "Lecture notes/LA notes.pdf", "page": 61, "reading": "[unclear in notes: read as λ]", "cardIndex": 0}], "notDone": []}}"#
        case .enhanceCards: return #"{"changes": [], "report": {}}"#
        case .explain: return #"{"html": "Because \\(x\\) converges."}"#
        case .checkAttempt: return #"{"verdict": "correct", "summary": "Fine.", "html": "<p>Fine.</p>", "issues": []}"#
        case .transcribe: return #"{"html": "\\(x^2\\)", "unclear": []}"#
        }
    }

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
