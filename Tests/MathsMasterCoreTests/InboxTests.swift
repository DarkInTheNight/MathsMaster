import Foundation
import Testing
@testable import MathsMasterCore

private let course = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!

private func card(_ front: String, id: UUID = UUID(), lint: [String] = []) -> InboxCard {
    InboxCard(id: id, front: front, back: "Back of \(front)", label: .theorem, lecture: 14,
              source: InboxSource(document: "Lecture notes/LA notes.pdf", page: 61), lint: lint)
}

private func job(_ id: String = "job_1", cards: [InboxCard], report: InboxReport = InboxReport()) -> InboxJobFile {
    InboxJobFile(id: id, courseID: course, courseName: "Linear Algebra", title: "Linear Algebra, lectures 13–16",
                 options: InboxJobOptions(lectures: "13-16"), createdAt: Date(timeIntervalSince1970: 1000),
                 finishedAt: Date(timeIntervalSince1970: 2000), cards: cards, report: report, checksPassed: true, installID: "ipad")
}

@Suite struct InboxTests {
    // MARK: Fingerprints

    @Test func fingerprintIgnoresTagsCaseAndSpacing() {
        let a = InboxLogic.fingerprint(front: "Definition of <b>Rank</b>  and Nullity")
        let b = InboxLogic.fingerprint(front: "definition of rank and nullity")
        #expect(a == b)
        #expect(InboxLogic.fingerprint(front: "Rank") != InboxLogic.fingerprint(front: "Nullity"))
    }

    // MARK: Triage

    @Test func decisionsFromEitherInstallHideCards() {
        let a = card("A"), b = card("B"), c = card("C")
        let j = job(cards: [a, b, c])
        let ds = [InboxLogic.decision(.accepted, card: a, job: j, installID: "ipad-1"),
                  InboxLogic.decision(.rejected, card: b, job: j, installID: "ipad-2")]
        let r = InboxLogic.resolve(job: j, decisions: ds, deckFronts: [])
        #expect(r.pending.map(\.card.id) == [c.id])
        #expect(r.acceptedCount == 1 && r.rejectedCount == 1)
        #expect(InboxLogic.pendingCount(jobs: [j], decisions: ds) == 1)
    }

    @Test func rejectedCardsDoNotComeBackInALaterJob() {
        let first = job("job_1", cards: [card("Cayley–Hamilton")])
        let rejected = InboxLogic.decision(.rejected, card: first.cards[0], job: first, installID: "ipad")
        // A later job proposes the same front again, with a new card id.
        let second = job("job_2", cards: [card("Cayley–Hamilton"), card("Minimal polynomial")])
        let r = InboxLogic.resolve(job: second, decisions: [rejected], deckFronts: [])
        #expect(r.hiddenCount == 1)
        #expect(r.pending.map(\.card.front) == ["Minimal polynomial"])
    }

    @Test func rejectionIsPerCourse() {
        let first = job("job_1", cards: [card("Same front")])
        let rejected = InboxLogic.decision(.rejected, card: first.cards[0], job: first, installID: "ipad")
        var other = job("job_2", cards: [card("Same front")])
        other.courseID = UUID()
        #expect(InboxLogic.resolve(job: other, decisions: [rejected], deckFronts: []).pending.count == 1)
    }

    @Test func deckDuplicatesAreFlaggedNotHidden() {
        let j = job(cards: [card("Rank–nullity theorem")])
        let deck: Set<String> = [InboxLogic.fingerprint(front: "<b>Rank–nullity</b> Theorem")]
        let r = InboxLogic.resolve(job: j, decisions: [], deckFronts: deck)
        #expect(r.pending.count == 1)
        #expect(r.pending[0].duplicate)
    }

    @Test func unclearReadingsAttachToTheirCard() {
        let j = job(cards: [card("A"), card("B")],
                    report: InboxReport(unclear: [InboxUnclear(document: "d.pdf", page: 3, reading: "[unclear in notes: read as λ]", cardIndex: 1)]))
        let r = InboxLogic.resolve(job: j, decisions: [], deckFronts: [])
        #expect(r.entries[0].unclearReadings.isEmpty)
        #expect(r.entries[1].unclearReadings == ["[unclear in notes: read as λ]"])
    }

    // MARK: Accepting

    @Test func acceptedCardsStartNewWithClaudeOrigin() {
        let proposal = card("Cayley–Hamilton")
        let j = job(cards: [proposal])
        let anchor = Anchor(documentID: UUID(), pageID: UUID(), rect: nil)
        let deckCard = InboxLogic.makeDeckCard(proposal, job: j, anchor: anchor, now: Date(timeIntervalSince1970: 5000))
        #expect(deckCard.id == proposal.id)           // same id: two installs accepting the same card merge into one
        #expect(deckCard.courseID == course)
        #expect(deckCard.origin.kind == .claude && deckCard.origin.jobID == "job_1")
        #expect(deckCard.source == anchor)
        #expect(deckCard.lecture == 14 && deckCard.label == .theorem)
        #expect(!deckCard.suspended && !deckCard.flagged && deckCard.revisions.isEmpty && !deckCard.isDeleted)
        // No review entries yet, so the derived FSRS state is "new".
        let states = FSRS(FSRSParameters()).replay([], parameters: { _ in nil })
        #expect((states[deckCard.id] ?? .new).isNew)
        // And the card round-trips through cards.json.
        let deck = DeckFile(courseID: course, cards: [deckCard])
        let back = try? JSONCoding.decode(DeckFile.self, from: JSONCoding.encode(deck))
        #expect(back?.cards.first == deckCard)
    }

    @Test func decisionsRoundTripAsJSONLines() throws {
        let c = card("A")
        let j = job(cards: [c])
        var data = Data()
        data.append(try JSONCoding.encodeLine(InboxLogic.decision(.rejected, card: c, job: j, installID: "ipad")))
        data.append(Data("{half a line".utf8))
        let back = JSONCoding.decodeLines(TriageDecision.self, from: data)
        #expect(back.count == 1 && back[0].decision == .rejected && back[0].card == c.id)
    }

    // MARK: Source links

    @Test func sourceDocumentsAreMatchedByFileName() {
        let la = UUID(), sheet = UUID()
        let candidates = [(id: la, fileName: "LA notes.pdf"), (id: sheet, fileName: "Sheet 3.pdf")]
        #expect(InboxLogic.matchDocument(path: "Lecture notes/LA notes.pdf", candidates: candidates) == la)
        #expect(InboxLogic.matchDocument(path: "Example sheets/sheet 3.PDF", candidates: candidates) == sheet)
        #expect(InboxLogic.matchDocument(path: "Lecture notes/Other.pdf", candidates: candidates) == nil)
    }

    @Test func serverPagesAreOneBased() {
        #expect(InboxLogic.pageIndex(forServerPage: 1, pageCount: 10) == 0)
        #expect(InboxLogic.pageIndex(forServerPage: 10, pageCount: 10) == 9)
        #expect(InboxLogic.pageIndex(forServerPage: 11, pageCount: 10) == nil)
        #expect(InboxLogic.pageIndex(forServerPage: 0, pageCount: 10) == nil)
        #expect(InboxLogic.pageIndex(forServerPage: nil, pageCount: 10) == nil)
    }

    // MARK: Request

    @Test func lectureRangesAreValidated() {
        #expect(InboxLogic.normaliseLectures("13–16") == "13-16")
        #expect(InboxLogic.normaliseLectures(" 14 ") == "14")
        #expect(InboxLogic.normaliseLectures("1-4, 7") == "1-4,7")
        #expect(InboxLogic.normaliseLectures("16-13") == nil)
        #expect(InboxLogic.normaliseLectures("abc") == nil)
        #expect(InboxLogic.normaliseLectures("") == nil)
    }

    @Test func requestSendsTheCourseIDAndOptions() {
        let whole = InboxLogic.request(course: course, options: InboxJobOptions())
        #expect(whole.kind == .generateCards && whole.courseId == course.uuidString && whole.params.isEmpty)
        let some = InboxLogic.request(course: course, options: InboxJobOptions(lectures: "13-16", documents: ["Lecture notes/LA notes.pdf"], instructions: " proofs "))
        #expect(some.params["lectures"] == .string("13-16"))
        #expect(some.params["documents"] == .array([.string("Lecture notes/LA notes.pdf")]))
        #expect(some.params["instructions"] == .string("proofs"))
        #expect(InboxTitle.make(courseName: "LA", options: InboxJobOptions()) == "LA, whole course")
        #expect(InboxTitle.make(courseName: "LA", options: InboxJobOptions(lectures: "13-16")) == "LA, lectures 13–16")
    }

    // MARK: Server result → stored job (contract examples)

    @Test func apiExampleDecodesIntoAnInboxJob() throws {
        // The generate_cards example in server/API.md.
        let json = """
        {"cards": [{"id": "57a4c06b-625f-5089-bea8-408fd4116648", "front": "F", "back": "B", "label": "Theorem", "lecture": 14,
                    "source": {"document": "Lecture notes/LA notes.pdf", "page": 61}, "tags": [], "status": "new",
                    "origin": {"kind": "claude", "job": "job_x"}, "lint": [{"message": "unbalanced"}, "plain"]}],
         "report": {"summary": "s", "possibleErrors": [{"document": "d", "page": 12, "text": "t"}],
                    "unclear": [{"document": "d", "page": 3, "reading": "r", "cardIndex": 0}], "notDone": ["n"]}}
        """
        let result = try JSONCoding.decode(VPSGenerateCardsResult.self, from: Data(json.utf8))
        let card = try result.cards[0].decode(InboxCard.self)
        #expect(card.id.uuidString.lowercased() == "57a4c06b-625f-5089-bea8-408fd4116648")
        #expect(card.source == InboxSource(document: "Lecture notes/LA notes.pdf", page: 61))
        #expect(card.label == .theorem && card.lint == ["unbalanced", "plain"])
        let report = try #require(result.report).decode(InboxReport.self)
        #expect(report.possibleErrors.count == 1 && report.unclear[0].cardIndex == 0 && report.notDone == ["n"])
    }

    @Test func mockJobBecomesAStoredInboxJobAndSurvivesRoundTrip() async throws {
        let server = MockVPSServer()
        server.seed(path: "library.json", data: Data("{}".utf8))
        server.seed(path: "AI/card-guidelines.md", data: Data("x".utf8))
        let client = VPSClient(configuration: VPSConfiguration(baseURL: URL(string: "https://mm.test")!, token: "mm_test_token"),
                               transport: MockVPSTransport(server: server))
        let options = InboxJobOptions(lectures: "13-16")
        let submitted = try await client.submitJob(InboxLogic.request(course: course, options: options))
        let done = try await client.waitForJob(submitted, sleep: { _ in })
        let pending = PendingJob(id: done.id, courseID: course, courseName: "Linear Algebra", title: "T", options: options, submittedAt: Date(timeIntervalSince1970: 1))
        let file = try InboxLogic.makeJobFile(from: done, pending: pending, installID: "ipad", now: Date(timeIntervalSince1970: 3000))
        #expect(file.cards.count == 1 && file.cards[0].source?.page == 61)
        #expect(file.report.possibleErrors.count == 1 && file.checksPassed == true)
        // The stored file reads back identically (ids stay stable).
        let back = try JSONCoding.decode(InboxJobFile.self, from: JSONCoding.encode(file))
        #expect(back == file)
    }

    @Test func pendingJobsSurviveARelaunch() throws {
        let item = PendingJob(id: "job_1", courseID: course, courseName: "LA", title: "LA, whole course", options: InboxJobOptions(),
                              submittedAt: Date(timeIntervalSince1970: 100), state: .waiting, statusLine: "Reading")
        let back = try JSONCoding.decode([PendingJob].self, from: JSONCoding.encode([item]))
        #expect(back == [item] && back[0].isActive)
    }

    @Test func cardsWithoutAUsableIDGetOneThatIsThenStored() throws {
        let c = try JSONCoding.decode(InboxCard.self, from: Data(#"{"id": "not-a-uuid", "front": "F", "back": "B"}"#.utf8))
        let back = try JSONCoding.decode(InboxCard.self, from: JSONCoding.encode(c))
        #expect(back.id == c.id)
    }

    // MARK: Readiness

    @Test func readinessExplainsWhyClaudeCantRun() throws {
        func status(_ json: String) throws -> VPSStatus { try JSONCoding.decode(VPSStatus.self, from: Data(json.utf8)) }
        let ok = try status(#"{"version": "1", "library": true, "guidelines": true, "claude": {"available": true, "model": "claude-opus-5-5"}}"#)
        #expect(AIReadiness.from(status: ok) == .ready(model: "claude-opus-5-5"))
        let signedOut = try status(#"{"version": "1", "library": true, "guidelines": true, "claude": {"available": false}}"#)
        #expect(AIReadiness.from(status: signedOut) == .claudeSignedOut)
        let noGuidelines = try status(#"{"version": "1", "library": true, "guidelines": false, "claude": {"available": true}}"#)
        if case .needsBackup(let m) = AIReadiness.from(status: noGuidelines) { #expect(m.contains("card-guidelines.md")) } else { Issue.record("expected needsBackup") }
        let noLibrary = try status(#"{"version": "1", "library": false, "guidelines": false, "claude": {"available": true}}"#)
        if case .needsBackup = AIReadiness.from(status: noLibrary) {} else { Issue.record("expected needsBackup") }
        #expect(AIReadiness.from(error: VPSError.notConfigured) == .notConfigured)
        #expect(AIReadiness.from(error: VPSError.unauthorized("")) == .unauthorized)
        if case .offline = AIReadiness.from(error: VPSError.offline) {} else { Issue.record("expected offline") }
        #expect(AIReadiness.from(error: VPSError.server(status: 500, code: "claude_auth", message: "")) == .claudeSignedOut)
        #expect(AIReadiness.claudeSignedOut.message?.contains("isn't signed in") == true)
    }
}
