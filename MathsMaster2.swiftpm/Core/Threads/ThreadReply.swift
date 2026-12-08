import Foundation

/// A reply being received: folds the server-sent events of one run into what the UI shows.
struct ThreadReply: Equatable, Sendable {
    var runId: String?
    /// "Reading course/Lecture notes/LA notes.pdf pp. 55-61"
    var status: String?
    /// Streamed so far (replaced by the final text on `done`).
    var text = ""
    var finished: VPSThreadEntry?
    var failure: VPSRemoteFailure?

    var isFinished: Bool { finished != nil || failure != nil }

    mutating func apply(_ event: VPSThreadEvent) {
        switch event {
        case .run(let id, _): runId = id
        case .status(let s): status = s
        case .delta(let t): text += t
        case .done(let entry): finished = entry; text = entry.text
        case .error(let code, let message): failure = VPSRemoteFailure(code: code, message: message)
        }
    }

    /// The error to show, as the same type every other call throws.
    var asError: VPSError? {
        guard let failure else { return nil }
        return .server(status: failure.code == "claude_auth" ? 503 : 500, code: failure.code, message: failure.message)
    }
}

enum ThreadReplyRunner {
    /// Reads a reply stream to its end, reporting each change. Throws what the stream throws (offline, busy, …);
    /// a stream that ends without `done` or `error` throws `.offline` (the connection dropped; the run continues on the server).
    static func collect(_ stream: AsyncThrowingStream<VPSThreadEvent, Error>, starting: ThreadReply = ThreadReply(),
                        onUpdate: @MainActor @Sendable (ThreadReply) -> Void) async throws -> ThreadReply {
        var reply = starting
        do {
            for try await event in stream {
                reply.apply(event)
                await onUpdate(reply)
                if reply.isFinished { break }
            }
        } catch {
            throw VPSError.from(error)
        }
        if !reply.isFinished { throw VPSError.offline }
        return reply
    }
}

extension VPSJobRequest {
    /// `check_attempt` with the card as the app has it now (so it works before the next backup) and the attempt as an image.
    static func checkAttempt(courseId: String, card: Card, attempt: VPSAttachment, instructions: String? = nil) -> VPSJobRequest {
        var params: [String: JSONValue] = [
            "cardId": .string(card.id.uuidString),
            "card": .object(["id": .string(card.id.uuidString), "front": .string(card.front), "back": .string(card.back)]),
        ]
        if let instructions { params["instructions"] = .string(instructions) }
        return VPSJobRequest(kind: .checkAttempt, courseId: courseId, params: params, attachments: [attempt])
    }
}
