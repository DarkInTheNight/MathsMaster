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
            let body = VPSThreadMessage(
                courseId: card.courseID.uuidString, cardId: threadID,
                message: ThreadPrompts.wireText(question: message.text, quote: message.quote,
                                                 hasInk: !attachments.isEmpty && intent != .checkAttempt),
                intent: intent,
                card: .object(["id": .string(threadID), "front": .string(card.front), "back": .string(card.back)]),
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

    /// Forget the server's Claude session for this card (the saved thread stays); the next message starts fresh.
    func forgetClaudeSession() async {
        try? await clientProvider().deleteThread(id: threadID)
    }

    // MARK: Proposals

    func decision(for proposal: CardProposal) -> ProposalDecision? { state.decisions[proposal.id] }

    func assessment(of proposal: CardProposal) -> ProposalAssessment {
        ProposalPolicy.assess(proposal, against: proposal.isNewCard ? nil : card)
    }

    /// Applies an edit (never a destructive one unless `confirmed`). Returns false when it was refused.
    @discardableResult
    func apply(_ proposal: CardProposal, confirmed: Bool) async -> Bool {
        guard let card, var updated = ProposalPolicy.apply(proposal, to: card, confirmed: confirmed) else { return false }
        if !updated.revisions.isEmpty {
            updated.revisions[updated.revisions.count - 1].note = ProposalPolicy.revisionNote(for: proposal)
        }
        await cardStore.save(updated)
        await record(.applied, for: proposal)
        return true
    }

    func addAsNewCard(_ proposal: CardProposal) async {
        guard let card, let new = ProposalPolicy.newCard(from: proposal, courseID: card.courseID, threadID: threadID) else { return }
        await cardStore.save(new)
        await record(.addedAsNew, for: proposal, createdCardID: new.id)
    }

    func dismiss(_ proposal: CardProposal) async {
        await record(.dismissed, for: proposal)
    }

    /// Puts the card back to how it was before Claude's applied change (matching the exact proposal revision).
    func undoApplied(_ proposal: CardProposal) async {
        guard var card, let revision = ProposalPolicy.revision(for: proposal, in: card.revisions) else { return }
        card.edit(front: revision.front, back: revision.back, by: .you, note: "Undid proposal \(proposal.id)")
        await cardStore.save(card)
        await record(.dismissed, for: proposal)
    }

    /// Undoes an added new card (soft-deletes it from the deck and marks the proposal dismissed).
    func undoAddedCard(_ proposal: CardProposal) async {
        if let createdID = state.decisions[proposal.id]?.createdCardID,
           let created = cardStore.card(id: createdID) {
            await cardStore.delete(created)
        }
        await record(.dismissed, for: proposal)
    }

    private func record(_ outcome: ProposalDecision.Outcome, for proposal: CardProposal, createdCardID: UUID? = nil) async {
        let decision = ProposalDecision(proposalId: proposal.id, outcome: outcome, at: Date(), createdCardID: createdCardID)
        state.decisions[proposal.id] = decision
        await storage?.append(.decision(decision), cardID: threadID)
    }
}
