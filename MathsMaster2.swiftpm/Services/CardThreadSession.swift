import Foundation
import Observation
import UIKit

/// One card's conversation with Claude: loads and saves the thread files, sends messages, receives the streamed reply
/// (re-attaching after a dropped connection) and applies or dismisses Claude's proposed edits.
@MainActor
@Observable
final class CardThreadSession {
    enum Phase: Equatable {
        case idle
        /// Message saved, request on its way (no reply event yet).
        case sending
        case streaming(ThreadReply)
        case failed(VPSError)
    }

    let cardID: UUID
    private(set) var state = ThreadState()
    private(set) var phase: Phase = .idle
    private(set) var availability: AIAvailability = .checking
    private(set) var transcribing = false
    /// Why the last transcription failed.
    private(set) var transcribeError: String?
    private(set) var loaded = false
    var draft = ""
    /// The line of the card the next message is about.
    var quote: String?
    /// Mistakes Claude spotted in a reply, waiting for the student to *Log it* or *Ignore* (never auto-saved on flashcards).
    private(set) var pendingWeaknesses: [VPSDetectedWeakness] = []

    @ObservationIgnored private let cardStore: CardStore
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let coachingStore: CoachingStore?
    @ObservationIgnored private let clientProvider: @MainActor () throws -> VPSClient
    @ObservationIgnored private var storage: CardThreadStorage?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var recordedRun: String?

    init(cardID: UUID, cardStore: CardStore, library: LibraryStore,
         coachingStore: CoachingStore? = nil,
         clientProvider: @escaping @MainActor () throws -> VPSClient = { try VPSConnection.shared.makeClient() }) {
        self.cardID = cardID
        self.cardStore = cardStore
        self.library = library
        self.coachingStore = coachingStore
        self.clientProvider = clientProvider
    }

    var threadID: String { cardID.uuidString }
    var card: Card? { cardStore.cards.first { $0.id == cardID && !$0.isDeleted } }
    private var course: Course? { card.flatMap { library.manifest.course($0.courseID) } }

    /// Folder holding handwritten Pencil note PNGs for this card's thread (`Courses/<course>/attempts/<cardID>/`).
    var attachmentsFolder: URL? {
        guard let course, let folder = library.courseFolderURL(course) else { return nil }
        return folder.appendingPathComponent(ThreadLog.attachmentFolder(cardID: threadID))
    }

    func proposal(id: String) -> CardProposal? {
        for message in state.messages {
            if let found = message.proposals.first(where: { $0.id == id }) {
                return found
            }
        }
        return nil
    }

    var isBusy: Bool {
        switch phase {
        case .sending, .streaming: return true
        default: return false
        }
    }

    var streamingReply: ThreadReply? {
        if case .streaming(let r) = phase { return r }
        return nil
    }

    var failure: VPSError? {
        if case .failed(let e) = phase { return e }
        return nil
    }

    // MARK: Opening

    func open(prefill: String? = nil) async {
        if let course, let store = library.fileStore, let folder = library.courseFolderURL(course) {
            storage = CardThreadStorage(store: store, courseFolder: folder, installID: InstallIdentity.id)
        }
        state = await storage?.load(cardID: threadID) ?? ThreadState()
        loaded = true
        if let prefill, draft.isEmpty { draft = prefill }
        await checkAvailability()
        resumeIfNeeded()
    }

    func checkAvailability() async {
        availability = .checking
        do {
            let status = try await clientProvider().status()
            availability = .evaluate(status: status)
        } catch {
            availability = .from(error: error)
        }
    }

    /// Stops listening (the run carries on on the server; opening the thread again picks the reply up).
    func stopListening() {
        task?.cancel()
        task = nil
        if isBusy { phase = .idle }
    }

    func backUpNow() {
        BackupController.shared.backUpNow(library: library)
    }

    // MARK: Sending

    /// Sends the draft (and the Pencil note, if any) to Claude.
    func send(ink: Data? = nil) {
        guard !isBusy else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || ink != nil else { return }
        let intent: VPSThreadIntent = text == ThreadPrompts.explain ? .explain : .chat
        let line = quote
        draft = ""
        quote = nil
        submit(text: text, ink: ink, intent: intent, quote: line)
    }

    /// *Check my work*: sends the cropped scratchpad PNG into this same conversation (intent `check_attempt`), so the
    /// marking and every follow-up question live in one continuous thread (one server-side session).
    func checkMyWork(png: Data) {
        guard !isBusy else { return }
        submit(text: ThreadPrompts.checkMyWork, ink: png, intent: .checkAttempt, quote: nil)
    }

    private func submit(text: String, ink: Data?, intent: VPSThreadIntent, quote line: String?) {
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            var names: [String] = []
            let id = "u-" + UUID().uuidString.lowercased()
            if let ink, let storage = self.storage,
               let saved = await storage.saveAttachment(ink, cardID: self.threadID, name: "q-\(id.dropFirst(2).prefix(8)).png") {
                names.append(saved)
            }
            let message = ThreadMessage(id: id, role: .user, text: text, at: Date(), intent: intent.rawValue, quote: line, attachments: names)
            self.state.messages.append(message)
            await self.storage?.append(.message(message), cardID: self.threadID)
            await self.deliver(message)
        }
    }

    /// Sends the last unanswered message again (after a failure or a restart).
    func retry() {
        guard !isBusy, let message = state.unanswered else { return }
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            await self.checkAvailability()
            if let run = message.runId, self.availability.canSend, await self.attach(runId: run, to: message) { return }
            await self.deliver(message)
        }
    }

    private func resumeIfNeeded() {
        guard !isBusy, availability.canSend, let message = state.unanswered, let run = message.runId else { return }
        task?.cancel()
        task = Task { [weak self] in _ = await self?.attach(runId: run, to: message) }
    }

    private func deliver(_ message: ThreadMessage) async {
        guard let card else { phase = .failed(.badResponse("The card no longer exists.")); return }
        phase = .sending
        do {
            let client = try clientProvider()
            let intent = VPSThreadIntent(rawValue: message.intent ?? "chat") ?? .chat
            var attachments: [VPSAttachment] = []
            for name in message.attachments {
                if let data = await storage?.attachmentData(cardID: threadID, name: name) { attachments.append(.png(data, name: name)) }
            }
            let now = Date()
            let enrichedCard = buildEnrichedCardJSON(card, now: now)
            let deckContext = buildDeckContextJSON(for: card, now: now)
            let body = VPSThreadMessage(
                courseId: card.courseID.uuidString, cardId: threadID,
                message: ThreadPrompts.wireText(question: message.text, quote: message.quote,
                                                 hasInk: !attachments.isEmpty && intent != .checkAttempt),
                intent: intent,
                card: enrichedCard,
                deckContext: deckContext,
                attachments: attachments)
            try await listen(to: client.sendThreadMessage(threadId: threadID, body), message: message)
        } catch is CancellationError {
            if case .sending = phase { phase = .idle }
        } catch {
            await handle(error, for: message)
        }
    }

    /// Re-attaches to a run that was started earlier. Returns false when the run can't be found any more.
    private func attach(runId: String, to message: ThreadMessage) async -> Bool {
        phase = .sending
        do {
            let client = try clientProvider()
            do {
                try await listen(to: client.threadEvents(threadId: threadID, runId: runId, after: -1), message: message)
                return true
            } catch let error as VPSError where error.code == "not_found" {
                // Runs are kept for an hour; after that the finished message is in the thread itself.
                let thread = try await client.thread(id: threadID)
                if let entry = thread.messages.last(where: { $0.role == "assistant" && $0.runId == runId }) {
                    await store(reply: entry)
                    phase = .idle
                    return true
                }
                phase = .idle
                return false
            }
        } catch is CancellationError {
            if case .sending = phase { phase = .idle }
            return true
        } catch {
            await handle(error, for: message)
            return true
        }
    }

    private func listen(to stream: AsyncThrowingStream<VPSThreadEvent, Error>, message: ThreadMessage) async throws {
        recordedRun = message.runId
        let reply = try await ThreadReplyRunner.collect(stream) { [weak self] reply in
            guard let self else { return }
            self.phase = .streaming(reply)
            if self.recordedRun == nil, let run = reply.runId {
                self.recordedRun = run
                self.noteRun(run, for: message)
            }
        }
        if let entry = reply.finished {
            await store(reply: entry)
            phase = .idle
            availability = .ready
        } else if let error = reply.asError {
            await handle(error, for: message)
        }
    }

    private func noteRun(_ run: String, for message: ThreadMessage) {
        if let i = state.messages.firstIndex(where: { $0.id == message.id }) { state.messages[i].runId = run }
        let id = message.id, thread = threadID
        Task { await storage?.append(.run(messageId: id, runId: run), cardID: thread) }
    }

    private func store(reply entry: VPSThreadEntry) async {
        let message = ThreadMessage(reply: entry, fallbackDate: Date())
        guard !state.messages.contains(where: { $0.id == message.id }) else { return }
        state.messages.append(message)
        await storage?.append(.message(message), cardID: threadID)
        if let detected = entry.detectedWeaknesses, !detected.isEmpty {
            // Flashcards: propose, never auto-save (80 cards must not become 300 noise entries).
            pendingWeaknesses += FlashcardWeaknessPolicy.proposals(
                from: detected, majorOnly: FlashcardWeaknessPolicy.majorOnly(), excluding: pendingWeaknesses)
        }
    }

    /// *Log it*: saves the proposed mistake to the Weaknesses tracker.
    func logWeakness(_ weakness: VPSDetectedWeakness) async {
        pendingWeaknesses.removeAll { FlashcardWeaknessPolicy.key($0) == FlashcardWeaknessPolicy.key(weakness) }
        guard let courseID = card?.courseID else { return }
        await coachingStore?.recordDetectedWeaknesses([weakness], courseID: courseID)
    }

    /// *Not a big deal (Ignore)*: drops the chip without logging anything.
    func ignoreWeakness(_ weakness: VPSDetectedWeakness) {
        pendingWeaknesses.removeAll { FlashcardWeaknessPolicy.key($0) == FlashcardWeaknessPolicy.key(weakness) }
    }

    func ignoreAllWeaknesses() { pendingWeaknesses = [] }

    private func handle(_ error: Error, for message: ThreadMessage) async {
        let e = VPSError.from(error)
        if e == .cancelled { phase = .idle; return }
        if e.code == "thread_busy" {
            // Claude is still writing the previous reply: wait for it instead of failing.
            if let client = try? clientProvider(), let thread = try? await client.thread(id: threadID),
               let run = thread.activeRunId, await attach(runId: run, to: message) { return }
        }
        phase = .failed(e)
        let a = AIAvailability.from(error: e)
        if a.isProblem, a != .offline { availability = a }
        AppLog.shared.error("Thread \(threadID) failed: \(e.userMessage)")
    }

    // MARK: Pencil writing → text

    /// Reads handwriting with Claude (a `transcribe` job) and returns it as text for the composer.
    func transcribe(ink: Data) async -> String? {
        guard let course else { return nil }
        transcribing = true
        transcribeError = nil
        defer { transcribing = false }
        do {
            let client = try clientProvider()
            let job = try await client.submitJob(.transcribe(courseId: course.id.uuidString, image: .png(ink, name: "question.png"), mode: "text"))
            let done = try await client.waitForJob(job)
            if done.status != .succeeded {
                throw VPSError.server(status: 500, code: done.error?.code ?? "failed", message: done.error?.message ?? "Antigravity couldn't read the handwriting.")
            }
            return ThreadPrompts.plainText(fromHTML: try done.decodeResult(VPSExplainResult.self).html)
        } catch {
            let e = VPSError.from(error)
            transcribeError = e.userMessage
            return nil
        }
    }

    func attachmentImage(_ name: String) async -> UIImage? {
        guard let data = await storage?.attachmentData(cardID: threadID, name: name) else { return nil }
        return UIImage(data: data)
    }

    /// Forget the server's Antigravity session for this card (the saved thread stays); the next message starts fresh.
    func forgetClaudeSession() async {
        try? await clientProvider().deleteThread(id: threadID)
    }

    /// Clears the saved local chat history and resets the server session for this card.
    func clearHistory() async {
        stopListening()
        await storage?.clearThread(cardID: threadID)
        state = ThreadState()
        pendingWeaknesses = []
        phase = .idle
        await forgetClaudeSession()
    }

    // MARK: Live Card & Deck Context (§2.1)

    private func buildEnrichedCardJSON(_ card: Card, now: Date) -> JSONValue {
        let cfg = cardStore.masteryConfig(for: card.courseID)
        let ms = cardStore.masteryState(of: card)
        let fsrsState = cardStore.state(of: card)
        let spotDue = ms.effectiveSpotDue(for: card, lastReview: fsrsState.lastReview)
        let courseName = course?.name ?? ""
        let sourceDocPath: String? = card.source.flatMap { anchor in
            guard let course else { return nil }
            let docs = library.documentsByCourse[course.id] ?? []
            guard let doc = docs.first(where: { $0.id == anchor.documentID }) else { return nil }
            if let folder = library.courseFolderURL(course), doc.fileURL.path.hasPrefix(folder.path + "/") {
                return String(doc.fileURL.path.dropFirst(folder.path.count + 1))
            }
            return doc.title
        }

        var obj: [String: JSONValue] = [
            "id": .string(card.id.uuidString),
            "courseId": .string(card.courseID.uuidString),
            "courseName": .string(courseName),
            "front": .string(card.front),
            "back": .string(card.back),
            "label": .string(card.label.rawValue),
            "isBookwork": .bool(card.isBookwork),
            "isRider": .bool(card.isRiderOrPractice),
            "tags": .array(card.tags.map { .string($0) }),
            "starred": .bool(card.starred),
            "flagged": .bool(card.flagged),
            "poolTier": .string(card.effectivePoolTier(courseIsInitialised: cfg.isInitialised).rawValue),
            "clearedCurrentPass": .bool(ms.clearedThroughPass >= max(1, cfg.currentPass)),
            "spotRepeatDue": spotDue.map { .string($0.description) } ?? .null
        ]
        if let order = card.courseOrder { obj["courseOrder"] = .number(Double(order)) }
        if let lec = card.lecture { obj["lecture"] = .number(Double(lec)) }
        if let page = card.sourcePage { obj["sourcePage"] = .number(Double(page)) }
        if let sec = card.section { obj["section"] = .string(sec) }
        if let docPath = sourceDocPath { obj["sourceDocument"] = .string(docPath) }
        return .object(obj)
    }

    private func buildDeckContextJSON(for card: Card, now: Date) -> JSONValue {
        let today = StudyDay.day(of: now)
        let summary = cardStore.courseMasterySummary(for: card.courseID, now: now)
        let courseName = course?.name ?? ""
        let courseObj: JSONValue = .object([
            "id": .string(card.courseID.uuidString),
            "name": .string(courseName),
            "phase": .string(summary.isInitialised ? "active" : "initialising"),
            "currentPass": .number(Double(summary.currentPass)),
            "targetPasses": .number(Double(summary.targetPasses)),
            "targetDate": .string(summary.targetDate.description),
            "mainPoolCount": .number(Double(summary.mainPoolCount)),
            "clearedInPassCount": .number(Double(summary.clearedInPassCount)),
            "fullCourseOnlyCount": .number(Double(summary.fullCourseOnlyCount)),
            "uninitialisedCount": .number(Double(summary.uninitialisedCount)),
            "dailyPace": .number(Double(summary.dailyPassTarget))
        ])

        let otherCourses: [JSONValue] = library.manifest.courses
            .filter { $0.id != card.courseID && !$0.archived }
            .map { .object(["id": .string($0.id.uuidString), "name": .string($0.name)]) }

        var docPaths: [JSONValue] = []
        if let course {
            let folder = library.courseFolderURL(course)
            for doc in (library.documentsByCourse[course.id] ?? []).prefix(40) {
                let rel: String
                if let folder, doc.fileURL.path.hasPrefix(folder.path + "/") {
                    rel = String(doc.fileURL.path.dropFirst(folder.path.count + 1))
                } else {
                    rel = doc.title
                }
                docPaths.append(.string(rel))
            }
        }

        let isInit = summary.isInitialised
        let outline: [JSONValue] = CourseOrder.sorted(cardStore.cards(in: card.courseID))
            .prefix(1200)
            .map { c in
                let flatFront = c.front.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                var item: [String: JSONValue] = [
                    "id": .string(c.id.uuidString),
                    "label": .string(c.label.rawValue),
                    "pool": .string(c.effectivePoolTier(courseIsInitialised: isInit).rawValue),
                    "starred": .bool(c.starred),
                    "front": .string(String(flatFront.prefix(110)))
                ]
                if let order = c.courseOrder { item["order"] = .number(Double(order)) }
                if let lec = c.lecture { item["lecture"] = .number(Double(lec)) }
                return .object(item)
            }

        return .object([
            "today": .string(today.description),
            "course": courseObj,
            "otherCourses": .array(otherCourses),
            "documents": .array(docPaths),
            "deckOutline": .array(outline)
        ])
    }

    // MARK: Proposals

    func decision(for proposal: CardProposal) -> ProposalDecision? { state.decisions[proposal.id] }

    func message(id: String) -> ThreadMessage? {
        state.messages.first(where: { $0.id == id })
    }

    func mutationContext(now: Date = Date()) -> AIMutationContext {
        cardStore.makeAIMutationContext(library: library, defaultCourseID: card?.courseID, now: now)
    }

    func report(for proposal: CardProposal) -> AIMutationItemReport {
        let m = AIMutationEngine.normalize(proposal: proposal, defaultCardID: cardID, defaultCourseID: card?.courseID)
        return AIMutationEngine.describe(m, context: mutationContext())
    }

    func assessment(of proposal: CardProposal) -> ProposalAssessment {
        let target: Card?
        if proposal.isNewCard || proposal.effectiveAction == .deck {
            target = nil
        } else if let cidStr = proposal.cardId, let cid = UUID(uuidString: cidStr) {
            target = cardStore.card(id: cid) ?? card
        } else {
            target = card
        }
        return ProposalPolicy.assess(proposal, against: target)
    }

    /// Applies any proposal (`edit`, `create`, `delete`, `deck`) via `AIMutationEngine`.
    /// Only refuses when `confirmed == false` AND `CardText.lint` detects format errors.
    @discardableResult
    func apply(_ proposal: CardProposal, confirmed: Bool) async -> Bool {
        let m = AIMutationEngine.normalize(proposal: proposal, defaultCardID: cardID, defaultCourseID: card?.courseID)
        let rep = AIMutationEngine.describe(m, context: mutationContext())
        guard rep.hasEffectiveChanges else { return false }
        if rep.needsLintConfirmation && !confirmed { return false }
        let batch = AIMutationBatch(mutations: [m], summary: proposal.effectiveReason, sourceThreadID: threadID)
        let res = await cardStore.applyAIMutations(batch, library: library, defaultCourseID: card?.courseID)
        guard res.appliedCount > 0 else { return false }
        let outcome: ProposalDecision.Outcome = proposal.effectiveAction == .create ? .addedAsNew : .applied
        await record(outcome, for: proposal, createdCardID: res.createdCardIDs.first, undoSnapshot: res.undoSnapshot)
        return true
    }

    func addAsNewCard(_ proposal: CardProposal) async {
        _ = await apply(proposal, confirmed: true)
    }

    /// Applies all undecided proposals in a single assistant message atomically (1-tap "Apply all N changes").
    @discardableResult
    func applyAll(inMessageID messageID: String, confirmed: Bool) async -> Bool {
        guard let msg = message(id: messageID) else { return false }
        let undecided = msg.proposals.filter { state.decisions[$0.id] == nil }
        guard !undecided.isEmpty else { return false }
        let batch = AIMutationEngine.normalize(proposals: undecided, defaultCardID: cardID, defaultCourseID: card?.courseID, threadID: threadID)
        let rep = AIMutationEngine.describe(batch, context: mutationContext())
        guard rep.applicableCount > 0 else { return false }
        if rep.hasLintProblems && !confirmed { return false }
        let res = await cardStore.applyAIMutations(batch, library: library, defaultCourseID: card?.courseID)
        guard res.appliedCount > 0 else { return false }
        // Attach the full batch undo snapshot to the first proposal and record decisions for all of them.
        for (i, p) in undecided.enumerated() {
            let outcome: ProposalDecision.Outcome = p.effectiveAction == .create ? .addedAsNew : .applied
            await record(
                outcome,
                for: p,
                createdCardID: p.effectiveAction == .create ? res.createdCardIDs.first : nil,
                undoSnapshot: i == 0 ? res.undoSnapshot : nil
            )
        }
        return true
    }

    func dismiss(_ proposal: CardProposal) async {
        await record(.dismissed, for: proposal)
    }

    /// Atomically reverses an applied proposal (restoring exact wording, metadata, order, pool, trash, deck config, and review log).
    func undoApplied(_ proposal: CardProposal) async {
        if let snapshot = state.decisions[proposal.id]?.undoSnapshot, !snapshot.isEmpty {
            await cardStore.undoAIMutations(snapshot)
            await record(.dismissed, for: proposal)
            return
        }
        // Fallback for older v0.33 thread logs without a snapshot.
        guard var card, let revision = ProposalPolicy.revision(for: proposal, in: card.revisions) else { return }
        card.edit(front: revision.front, back: revision.back, by: .you, note: "Undid proposal \(proposal.id)")
        await cardStore.save(card)
        await record(.dismissed, for: proposal)
    }

    /// Undoes an added new card (atomically via snapshot or soft-delete fallback).
    func undoAddedCard(_ proposal: CardProposal) async {
        if let snapshot = state.decisions[proposal.id]?.undoSnapshot, !snapshot.isEmpty {
            await cardStore.undoAIMutations(snapshot)
            await record(.dismissed, for: proposal)
            return
        }
        if let createdID = state.decisions[proposal.id]?.createdCardID,
           let created = cardStore.card(id: createdID) {
            await cardStore.delete(created)
        }
        await record(.dismissed, for: proposal)
    }

    private func record(
        _ outcome: ProposalDecision.Outcome,
        for proposal: CardProposal,
        createdCardID: UUID? = nil,
        undoSnapshot: AIMutationUndoSnapshot? = nil
    ) async {
        let decision = ProposalDecision(
            proposalId: proposal.id,
            outcome: outcome,
            at: Date(),
            createdCardID: createdCardID,
            undoSnapshot: undoSnapshot
        )
        state.decisions[proposal.id] = decision
        await storage?.append(.decision(decision), cardID: threadID)
    }
}
