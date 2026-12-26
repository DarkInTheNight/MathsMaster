import Foundation
import Testing
@testable import MathsMasterCore

/// Per-card chat: additions-only check, proposals, the thread files, streaming and availability states.
@Suite struct ThreadTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func card(front: String = "State the theorem", back: String = "It holds.<br>Proof: easy.") -> Card {
        Card.new(courseID: UUID(), front: front, back: back, now: Self.t0)
    }

    // MARK: Additions-only

    @Test func pureInsertionIsAdditionsOnly() {
        let r = TextDiff.evaluate(original: "A <b>b</b> c", proposed: "A <b>b</b> c<br><b>Intuition:</b> d")
        #expect(r.additionsOnly)
        #expect(r.removedCount == 0)
        #expect(r.insertions.count == 1)
        #expect(r.insertions[0].text == "<br><b>Intuition:</b> d")
        #expect(r.segments.map(\.kind) == [.same, .added])
        // Deleting each inserted span gives the original back, exactly (the server's rule).
        #expect(r.segments.filter { $0.kind != .added }.map(\.text).joined() == "A <b>b</b> c")
    }

    @Test func insertionInTheMiddleAndExtendingAWord() {
        let r = TextDiff.evaluate(original: "the cat sat", proposed: "the cats and dogs sat")
        #expect(r.additionsOnly)
        #expect(r.segments.filter { $0.kind != .added }.map(\.text).joined() == "the cat sat")
    }

    @Test func rewriteOrDeletionIsDestructive() {
        let r = TextDiff.evaluate(original: "x = 1 so y = 2", proposed: "x = 1 hence y = 2")
        #expect(!r.additionsOnly)
        #expect(r.removedCount >= 2)
        #expect(r.segments.contains { $0.kind == .removed && $0.text == "so" })
        #expect(r.segments.contains { $0.kind == .added && $0.text == "hence" })
        #expect(TextDiff.evaluate(original: "abc", proposed: "ab").additionsOnly == false)
    }

    @Test func unchangedAndEmptyCases() {
        #expect(TextDiff.evaluate(original: "same", proposed: "same").isUnchanged)
        #expect(TextDiff.evaluate(original: "", proposed: "new").additionsOnly)
        #expect(TextDiff.evaluate(original: "", proposed: "").segments.isEmpty)
    }

    @Test func hugeTextsStillDiff() {
        let a = String(repeating: "alpha beta ", count: 3000)
        let b = String(repeating: "gamma delta ", count: 3000)
        let r = TextDiff.evaluate(original: a, proposed: b)
        #expect(!r.additionsOnly)
        #expect(r.addedCount > 0)
    }

    // MARK: Proposals

    @Test func decodesTheContractProposal() throws {
        let json = """
        {"id": "run_1-p1", "cardId": "57a4c06b-625f-5089-bea8-408fd4116648", "front": null, "back": "<full proposed back>",
         "label": null, "summary": "adds the dominated-convergence step",
         "original": {"front": "f", "back": "b"},
         "checks": {"back": {"additionsOnly": true, "insertions": [{"offset": 812, "text": "x"}]}}, "additionsOnly": true, "lint": []}
        """
        let value = try JSONCoding.decode(JSONValue.self, from: Data(json.utf8))
        let p = try #require(CardProposal.from(json: value))
        #expect(p.id == "run_1-p1")
        #expect(p.front == nil)
        #expect(p.back == "<full proposed back>")
        #expect(p.original?.back == "b")
        #expect(p.serverAdditionsOnly == true)
        #expect(!p.isNewCard)
        let newCard = CardProposal.from(json: .object(["id": .string("p2"), "cardId": .null, "front": .string("F"), "back": .string("B")]))
        #expect(newCard?.isNewCard == true)
    }

    @Test func additionsOnlyProposalAppliesAndKeepsHistory() throws {
        let c = card()
        let p = CardProposal(id: "p", cardId: c.id.uuidString, back: c.back + "<br><b>Intuition:</b> because.", summary: "adds intuition")
        let a = ProposalPolicy.assess(p, against: c)
        #expect(a.isAdditionsOnly)
        #expect(!a.needsConfirmation)
        let updated = try #require(ProposalPolicy.apply(p, to: c, confirmed: false))
        #expect(updated.id == c.id)
        #expect(updated.back.hasSuffix("because."))
        #expect(updated.revisions.count == 1)
        #expect(updated.revisions[0].back == c.back)
        #expect(updated.revisions[0].by == .claude)
        #expect(updated.revisions[0].note == "adds intuition")
        #expect(updated.origin.threadID == c.id.uuidString)
    }

    @Test func destructiveProposalIsRefusedUntilConfirmed() throws {
        let c = card()
        // The server may claim additionsOnly, the app doesn't take its word for it.
        var p = CardProposal(id: "p", cardId: c.id.uuidString, back: "Completely new back.")
        p.serverAdditionsOnly = true
        let a = ProposalPolicy.assess(p, against: c)
        #expect(a.isDestructive)
        #expect(a.needsConfirmation)
        #expect(a.removedCount > 0)
        #expect(ProposalPolicy.apply(p, to: c, confirmed: false) == nil)
        let forced = try #require(ProposalPolicy.apply(p, to: c, confirmed: true))
        #expect(forced.back == "Completely new back.")
        #expect(forced.revisions.last?.back == c.back)   // reversible
    }

    @Test func proposalIsCheckedAgainstTheCardAsItIsNow() {
        let old = card(back: "One.")
        let p = CardProposal(id: "p", cardId: old.id.uuidString, back: "One.<br>Two.", original: .init(front: old.front, back: "One."))
        // Meanwhile the owner rewrote the card: the proposal's text no longer contains it.
        var edited = old
        edited.back = "Uno."
        let a = ProposalPolicy.assess(p, against: edited)
        #expect(a.cardChangedSinceProposal)
        #expect(a.isDestructive)
        #expect(ProposalPolicy.apply(p, to: edited, confirmed: false) == nil)
    }

    @Test func lintProblemsNeedConfirmation() {
        let c = card()
        let p = CardProposal(id: "p", cardId: c.id.uuidString, back: c.back + " where $x$ is real")
        let a = ProposalPolicy.assess(p, against: c)
        #expect(a.isAdditionsOnly)
        #expect(!a.lintProblems.isEmpty)
        #expect(a.needsConfirmation)
        #expect(ProposalPolicy.apply(p, to: c, confirmed: false) == nil)
    }

    @Test func newCardProposalBecomesAClaudeCard() throws {
        let p = CardProposal(id: "p", cardId: nil, front: "Definition of a group", back: "A set with \\(\\cdot\\)", label: "Definition")
        let a = ProposalPolicy.assess(p, against: nil)
        #expect(a.isNewCard)
        #expect(!a.isDestructive)
        let course = UUID()
        let c = try #require(ProposalPolicy.newCard(from: p, courseID: course, threadID: "t1"))
        #expect(c.courseID == course)
        #expect(c.origin.kind == .claude)
        #expect(c.origin.threadID == "t1")
        #expect(c.label == .definition)
        #expect(ProposalPolicy.newCard(from: CardProposal(id: "q", cardId: nil, front: "  "), courseID: course, threadID: "t") == nil)
    }

    // MARK: Thread files (two app copies)

    @Test func threadFilesMergeAcrossInstalls() throws {
        let cardID = "57A4C06B-625F-5089-BEA8-408FD4116648"
        let user = ThreadMessage(id: "m1", role: .user, text: "why?", at: Self.t0, intent: "chat")
        let reply = ThreadMessage(id: "run_1-a", role: .assistant, text: "Because.", at: Self.t0.addingTimeInterval(5), runId: "run_1",
                                  proposals: [CardProposal(id: "run_1-p1", cardId: cardID, back: "x")])
        let ipad = try JSONCoding.encodeLine(ThreadRecord.message(user)) + JSONCoding.encodeLine(ThreadRecord.run(messageId: "m1", runId: "run_1"))
            + JSONCoding.encodeLine(ThreadRecord.message(reply))
        // The other install saw the same reply and then decided on the proposal.
        let other = try JSONCoding.encodeLine(ThreadRecord.message(reply))
            + JSONCoding.encodeLine(ThreadRecord.decision(ProposalDecision(proposalId: "run_1-p1", outcome: .dismissed, at: Self.t0.addingTimeInterval(20))))
            + JSONCoding.encodeLine(ThreadRecord.decision(ProposalDecision(proposalId: "run_1-p1", outcome: .applied, at: Self.t0.addingTimeInterval(30))))
        var damaged = ipad
        damaged.append(Data("{\"kind\": \"message\", \"mess".utf8))      // half-synced last line
        let state = ThreadLog.merge([damaged, other])
        #expect(state.messages.map(\.id) == ["m1", "run_1-a"])
        #expect(state.messages[0].runId == "run_1")
        #expect(state.decisions["run_1-p1"]?.outcome == .applied)
        #expect(state.unanswered == nil)
        #expect(ThreadLog.merge([try JSONCoding.encodeLine(ThreadRecord.message(user))]).unanswered?.id == "m1")
        #expect(ThreadLog.merge([]).messages.isEmpty)
    }

    @Test func fileNamesKeepInstallsApart() {
        let id = "57A4C06B-625F-5089-BEA8-408FD4116648"
        let a = ThreadLog.fileName(cardID: id, installID: "aaaaaaaa-1111")
        let b = ThreadLog.fileName(cardID: id, installID: "bbbbbbbb-2222")
        #expect(a != b)
        #expect(a == "\(id).aaaaaaaa.jsonl")
        #expect(ThreadLog.isThreadFile(a, cardID: id))
        #expect(ThreadLog.isThreadFile("\(id).jsonl", cardID: id))
        #expect(ThreadLog.isThreadFile("\(id) 2.jsonl", cardID: id))        // iCloud conflict copy
        #expect(!ThreadLog.isThreadFile("OTHER.jsonl", cardID: id))
        #expect(ThreadLog.attachmentFolder(cardID: id) == "attempts/\(id)")
    }

    @Test func storedMessageSurvivesOldAndNewFiles() throws {
        let line = #"{"kind": "message", "message": {"id": "x", "role": "assistant", "text": "hi", "at": "2026-11-22T09:14:03Z", "future": 1}}"#
        let state = ThreadLog.merge([Data((line + "\n" + #"{"kind": "from-the-future"}"# + "\n").utf8)])
        #expect(state.messages.count == 1)
        #expect(state.messages[0].proposals.isEmpty)
    }

    // MARK: Streaming against the mock

    private func client(_ server: MockVPSServer) -> VPSClient {
        VPSClient(configuration: VPSConfiguration(baseURL: URL(string: "https://vps.example.test")!, token: "mm_test_token"),
                  transport: MockVPSTransport(server: server))
    }

    @Test func streamedReplyIsCollected() async throws {
        let server = MockVPSServer()
        let c = card()
        let message = VPSThreadMessage(courseId: "c-la", cardId: c.id.uuidString, message: "why?", card: try JSONValue.from(c))
        let seen = Seen()
        let reply = try await ThreadReplyRunner.collect(client(server).sendThreadMessage(threadId: c.id.uuidString, message)) { seen.add($0) }
        #expect(reply.runId == "run_mock")
        #expect(reply.status == "Reading the card")
        #expect(reply.finished?.text == "Because the series converges.")
        #expect(reply.text == "Because the series converges.")
        #expect(seen.texts.contains("Because the series "))      // it streamed before it finished
        #expect(server.requests.contains("POST /v1/threads/\(c.id.uuidString)"))
        let stored = ThreadMessage(reply: try #require(reply.finished))
        #expect(stored.role == .assistant)
        #expect(stored.runId == "run_mock")
    }

    @Test func droppedStreamIsOffline() async {
        let events = AsyncThrowingStream<VPSThreadEvent, Error> { c in
            c.yield(.run(runId: "r", threadId: nil)); c.yield(.delta("par")); c.finish()
        }
        do { _ = try await ThreadReplyRunner.collect(events) { _ in }; Issue.record("expected an error") }
        catch { #expect(error as? VPSError == .offline) }
    }

    @Test func serverErrorEventIsSurfaced() async throws {
        let events = AsyncThrowingStream<VPSThreadEvent, Error> { c in
            c.yield(.run(runId: "r", threadId: nil)); c.yield(.error(code: "claude_auth", message: "not signed in")); c.finish()
        }
        let reply = try await ThreadReplyRunner.collect(events) { _ in }
        #expect(reply.failure?.code == "claude_auth")
        #expect(AIAvailability.from(error: try #require(reply.asError)) == .claudeSignedOut)
    }

    @Test func offlineServerFailsFast() async {
        let server = MockVPSServer()
        server.failure = .notConnectedToInternet
        let c = card()
        do {
            _ = try await ThreadReplyRunner.collect(client(server).sendThreadMessage(threadId: "t", VPSThreadMessage(courseId: "c", message: "hi", card: try JSONValue.from(c))), onUpdate: { _ in })
            Issue.record("expected offline")
        } catch { #expect(AIAvailability.from(error: error) == .offline) }
    }

    @Test func busyThreadMessageIsExplained() {
        let busy = VPSError.server(status: 409, code: "thread_busy", message: "busy")
        #expect(busy.userMessage.contains("still answering"))
        #expect(busy.isTransient)
    }

    // MARK: Check my attempt (job) against the mock

    @Test func checkAttemptSendsTheCardAndTheImage() async throws {
        let server = MockVPSServer()
        server.seed(path: "library.json", data: Data("{}".utf8))
        server.seed(path: "AI/card-guidelines.md", data: Data("g".utf8))
        let c = card()
        let request = VPSJobRequest.checkAttempt(courseId: "c-la", card: c, attempt: .png(Data([1, 2, 3])))
        #expect(request.kind == .checkAttempt)
        #expect(request.params["card"]?["front"]?.stringValue == c.front)
        #expect(request.params["cardId"]?.stringValue == c.id.uuidString)
        #expect(request.attachments.count == 1)
        #expect(request.attachments[0].mediaType == "image/png")
        let api = client(server)
        let job = try await api.submitJob(request)
        let done = try await api.waitForJob(job, interval: .milliseconds(1))
        #expect(done.status == .succeeded)
        let marking = AttemptMarking(result: try done.decodeResult(VPSCheckAttemptResult.self))
        #expect(marking.verdict == .correct)
        #expect(marking.displayHTML == "<p>Fine.</p>")
    }

    @Test func markingFallsBackToSummaryAndIssues() {
        let result = VPSCheckAttemptResult(verdict: "minor_issues", summary: "Nearly.", html: "",
                                           issues: [.init(quote: "x=1", problem: "sign", suggestion: "x=-1")])
        let m = AttemptMarking(result: result)
        #expect(m.verdict == .minorIssues)
        #expect(m.displayHTML.contains("Nearly."))
        #expect(m.displayHTML.contains("<i>x=1</i>"))
        #expect(m.displayHTML.contains("x=-1"))
        #expect(AttemptMarking.Verdict(raw: "???") == .unclear)
    }

    // MARK: Availability and wording

    @Test func availabilityStates() throws {
        func status(claude: Bool, library: Bool, guidelines: Bool) throws -> VPSStatus {
            let json = #"{"version": "0.1.0", "library": \#(library), "guidelines": \#(guidelines), "claude": {"available": \#(claude)}}"#
            return try JSONCoding.decode(VPSStatus.self, from: Data(json.utf8))
        }
        #expect(AIAvailability.evaluate(status: try status(claude: true, library: true, guidelines: true)) == .ready)
        #expect(AIAvailability.evaluate(status: try status(claude: false, library: true, guidelines: true)) == .claudeSignedOut)
        if case .needsBackup = AIAvailability.evaluate(status: try status(claude: true, library: false, guidelines: true)) {} else { Issue.record("library") }
        if case .needsBackup(let text) = AIAvailability.evaluate(status: try status(claude: true, library: true, guidelines: false)) { #expect(text.contains("guidelines")) } else { Issue.record("guidelines") }
        #expect(AIAvailability.from(error: VPSError.notConfigured) == .notConfigured)
        #expect(AIAvailability.from(error: VPSError.unauthorized("")) == .unauthorized)
        #expect(AIAvailability.from(error: VPSError.timeout) == .offline)
        #expect(AIAvailability.from(error: VPSError.server(status: 429, code: "claude_limit", message: "")) == .claudeLimit)
        #expect(AIAvailability.offline.canSend == false)
        #expect(AIAvailability.ready.canSend)
        #expect(AIAvailability.notConfigured.needsSettings)
        #expect(!AIAvailability.claudeSignedOut.message.isEmpty)
        #expect(!AIAvailability.claudeSignedOut.message.localizedCaseInsensitiveContains("claude"))
        #expect(AIAvailability.claudeSignedOut.message == VPSError.server(status: 503, code: "claude_auth", message: "").userMessage)
    }

    @Test func promptsQuoteTheLine() {
        #expect(ThreadPrompts.compose(question: " why? ", quote: nil) == "why?")
        let m = ThreadPrompts.compose(question: "why can we swap them?", quote: "\\(\\sum \\int f_n\\)")
        #expect(m.contains("> \\(\\sum \\int f_n\\)"))
        #expect(m.hasSuffix("why can we swap them?"))
        #expect(ThreadPrompts.compose(question: "", quote: "line").contains("Can you explain this?"))
        #expect(ThreadPrompts.wireText(question: "", quote: nil, hasInk: true) == ThreadPrompts.inkQuestion)
        #expect(ThreadPrompts.wireText(question: "why", quote: nil, hasInk: true) == "why\n\n" + ThreadPrompts.inkQuestion)
        #expect(ThreadPrompts.wireText(question: "why", quote: nil, hasInk: false) == "why")
        #expect(ThreadPrompts.plainText(fromHTML: "Let \\(x\\) be<br>real &lt; 1<b>!</b>") == "Let \\(x\\) be\nreal < 1!")
    }

    @Test func proposalRevisionLookupMatchesExactProposalID() throws {
        var c = card(back: "Original.")
        let p1 = CardProposal(id: "prop-1", cardId: c.id.uuidString, back: "Original.<br>Added 1.", summary: "first edit")
        let p2 = CardProposal(id: "prop-2", cardId: c.id.uuidString, back: "Original.<br>Added 1.<br>Added 2.", summary: "second edit")

        var after1 = try #require(ProposalPolicy.apply(p1, to: c, confirmed: false))
        after1.revisions[after1.revisions.count - 1].note = ProposalPolicy.revisionNote(for: p1)
        var after2 = try #require(ProposalPolicy.apply(p2, to: after1, confirmed: false))
        after2.revisions[after2.revisions.count - 1].note = ProposalPolicy.revisionNote(for: p2)

        // Undoing p1 finds p1's pre-edit revision ("Original."), not p2's ("Original.<br>Added 1.").
        let rev1 = try #require(ProposalPolicy.revision(for: p1, in: after2.revisions))
        #expect(rev1.back == "Original.")
        let rev2 = try #require(ProposalPolicy.revision(for: p2, in: after2.revisions))
        #expect(rev2.back == "Original.<br>Added 1.")

        // Legacy fallback when revisions lack [proposal:...] tags.
        c.edit(front: c.front, back: "Legacy edit", by: .claude, note: "legacy note")
        let fallback = try #require(ProposalPolicy.revision(for: p1, in: c.revisions))
        #expect(fallback.back == "Original.")
    }

    @Test func decodesCreateAndEditActionProposalsAndBuildsNewCardWithTags() throws {
        let createJSON = """
        {
          "id": "run_2-p1",
          "action": "create",
          "cardId": null,
          "front": "<b>Minimal Polynomial:</b> Define \\\\(m_A\\\\).",
          "back": "The unique monic polynomial of least degree with \\\\(m_A(A)=0\\\\).",
          "kind": "Definition",
          "tags": ["linear-algebra", "polynomials", "Linear-Algebra"],
          "reason": "Pairs directly with Cayley-Hamilton."
        }
        """
        let createVal = try JSONCoding.decode(JSONValue.self, from: Data(createJSON.utf8))
        let createProp = try #require(CardProposal.from(json: createVal))
        #expect(createProp.action == .create)
        #expect(createProp.isNewCard)
        #expect(createProp.effectiveAction == .create)
        #expect(createProp.effectiveLabel == "Definition")
        #expect(createProp.effectiveReason == "Pairs directly with Cayley-Hamilton.")
        #expect(createProp.tags == ["linear-algebra", "polynomials", "Linear-Algebra"])

        // Round-trip through Codable (thread JSONL storage)
        let encoded = try JSONCoding.encode(createProp)
        let decoded = try JSONCoding.decode(CardProposal.self, from: encoded)
        #expect(decoded == createProp)

        let course = UUID()
        let newCard = try #require(ProposalPolicy.newCard(from: createProp, courseID: course, threadID: "thread-1"))
        #expect(newCard.label == .definition)
        #expect(newCard.tags == ["linear-algebra", "polynomials"]) // case-insensitive deduped
        #expect(newCard.origin.kind == .claude)
        #expect(newCard.origin.threadID == "thread-1")

        // Decision stores createdCardID for Undo support.
        let decision = ProposalDecision(proposalId: createProp.id, outcome: .addedAsNew, at: Self.t0, createdCardID: newCard.id)
        let decRoundTrip = try JSONCoding.decode(ProposalDecision.self, from: try JSONCoding.encode(decision))
        #expect(decRoundTrip.createdCardID == newCard.id)

        // Explicit edit action
        let editJSON = """
        {"id": "run_2-p2", "action": "edit", "cardId": "card-1", "back": "Updated back", "reason": "Clarifies hypothesis"}
        """
        let editProp = try #require(CardProposal.from(json: try JSONCoding.decode(JSONValue.self, from: Data(editJSON.utf8))))
        #expect(editProp.action == .edit)
        #expect(!editProp.isNewCard)
        #expect(editProp.effectiveReason == "Clarifies hypothesis")
    }

    @Test func singleWebViewTranscriptBuildsMessagesStreamingAndProposals() {
        let c = card(front: "Cayley–Hamilton", back: "Let \\(A\\) be a matrix.")
        let editProp = CardProposal(id: "p-edit", action: .edit, cardId: c.id.uuidString,
                                    back: c.back + "<br><b>Intuition:</b> holds over \\(\\mathbb{C}\\).",
                                    reason: "Adds intuition")
        let createProp = CardProposal(id: "p-new", action: .create,
                                      front: "Minimal polynomial", back: "\\(m_A(A)=0\\)",
                                      kind: "Definition", tags: ["algebra"], reason: "Companion definition")
        let m1 = ThreadMessage(id: "u-1", role: .user, text: "Explain \\(\\chi_A\\)", at: Self.t0, quote: "Let \\(A\\) be a matrix.")
        let m2 = ThreadMessage(id: "a-1", role: .assistant, text: "Consider \\(\\det(tI - A)\\).", at: Self.t0.addingTimeInterval(5),
                               proposals: [editProp, createProp])

        let payload = ThreadTranscriptHTML.buildPayload(
            messages: [m1, m2],
            decisions: [:],
            currentCard: c,
            live: .init(kind: .streaming, text: "Streaming \\(x^2\\)...", status: "Claude is writing…")
        )
        #expect(payload.messages.count == 2)
        #expect(payload.messages[0].html.contains("quote-chip"))
        #expect(payload.messages[1].html.contains("data-action=\"apply\""))
        #expect(payload.messages[1].html.contains("data-action=\"addCard\""))
        #expect(payload.messages[1].html.contains("#algebra"))
        #expect(payload.liveKind == "streaming")
        #expect(payload.liveHTML.contains("\\(x^2\\)"))

        // Applying a decision changes the assistant message signature and swaps to Undo button.
        let decidedPayload = ThreadTranscriptHTML.buildPayload(
            messages: [m1, m2],
            decisions: ["p-new": ProposalDecision(proposalId: "p-new", outcome: .addedAsNew, at: Self.t0, createdCardID: UUID())],
            currentCard: c,
            live: .init(kind: .idle)
        )
        #expect(decidedPayload.messages[0].sig == payload.messages[0].sig)
        #expect(decidedPayload.messages[1].sig != payload.messages[1].sig)
        #expect(decidedPayload.messages[1].html.contains("data-action=\"undoAdded\""))

        // Shell HTML uses offline MathJax with local font cache & startup.ready hook.
        let shell = ThreadTranscriptHTML.documentHTML()
        #expect(shell.contains("mm://app/mathjax.js"))
        #expect(shell.contains("fontCache: 'local'"))
        #expect(shell.contains("MathJax.startup.defaultReady()"))
    }
}

/// Collects streamed texts from the `@Sendable` update callback.
private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ reply: ThreadReply) { lock.lock(); values.append(reply.text); lock.unlock() }
    var texts: [String] { lock.lock(); defer { lock.unlock() }; return values }
}
