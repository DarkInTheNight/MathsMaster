import Foundation
import Observation
import UIKit
import CryptoKit

/// `@MainActor @Observable` session powering the side-by-side `QuestionAIPane` across Example Sheets
/// and untimed Past Paper / Tripos Bank questions:
/// - Streams per-question Antigravity supervisor replies (`POST /v1/sheets/question-chat/{thread_id}`).
/// - Deduplicates live handwritten working snapshots via SHA-256 fingerprints (`workingStatus: updated|unchanged|blank|omitted`).
/// - Persists per-question chat threads & `0 ms` Theory Mini-Decks inside `<document.packageURL>/{threads,attempts,theory}/`.
/// - Auto-saves inline `<!-- mm:theory_cards -->` with 1-tap Undo, promotes cards to the resolved Course Deck,
///   and handles `CardProposal` + selective `detectedWeaknesses`.
@MainActor
@Observable
final class QuestionThreadSession {
    enum Phase: Equatable {
        case idle
        case sending
        case streaming(ThreadReply)
        case failed(VPSError)
    }

    struct AutoSavedTheoryBanner: Equatable {
        var questionLabel: String
        var addedCardIDs: [UUID]
        var count: Int { addedCardIDs.count }
    }

    struct RemovedTheoryUndo: Equatable {
        var cardID: UUID
        var questionRawKey: String
        var preview: String
    }

    private(set) var activeQuestionNumber: Int = 1
    private(set) var activeKey: QuestionStorageKey
    private(set) var state = ThreadState()
    private(set) var phase: Phase = .idle
    private(set) var availability: AIAvailability = .checking
    private(set) var loaded = false

    // Composer state
    var draft = ""
    var includeWorking = true
    private(set) var transcribing = false
    private(set) var transcribeError: String?

    // Inline bridges & selective weaknesses
    private(set) var pendingWeaknesses: [VPSDetectedWeakness] = []
    private(set) var autoSavedTheoryBanner: AutoSavedTheoryBanner?

    // Persistent Theory Mini-Deck state
    private(set) var theoryDeck: QuestionTheoryDeck?
    private(set) var isLoadingTheory = false
    private(set) var theoryError: String?
    var theoryScopeCourseOnly = true
    private(set) var removedTheoryUndo: RemovedTheoryUndo?

    @ObservationIgnored private let model: EditorModel
    @ObservationIgnored private let cardStore: CardStore
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let coachingStore: CoachingStore?
    @ObservationIgnored private let clientProvider: @MainActor () throws -> VPSClient
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var undoClearTask: Task<Void, Never>?
    @ObservationIgnored private var recordedRun: String?

    // Per-question working fingerprint & turn-1 context tracking
    @ObservationIgnored private var lastSentWorkingFingerprint: [String: String] = [:]
    @ObservationIgnored private var lastSavedWorkingAttachment: [String: String] = [:]
    @ObservationIgnored private var sentContextRevision: [String: Int] = [:]
    @ObservationIgnored private var cachedThreads: [String: ThreadState] = [:]

    init(
        model: EditorModel,
        cardStore: CardStore,
        library: LibraryStore,
        coachingStore: CoachingStore? = nil,
        clientProvider: @escaping @MainActor () throws -> VPSClient = { try VPSConnection.shared.makeClient() }
    ) {
        self.model = model
        self.cardStore = cardStore
        self.library = library
        self.coachingStore = coachingStore
        self.clientProvider = clientProvider
        let initialQ = model.currentQuestion ?? model.questions.first?.number ?? 1
        self.activeQuestionNumber = initialQ
        self.activeKey = model.storageKey(forQuestion: initialQ)
    }

    var isBusy: Bool {
        switch phase {
        case .sending, .streaming: return true
        default: return false
        }
    }

    var failure: VPSError? {
        if case .failed(let e) = phase { return e }
        return nil
    }

    var resolvedCourse: Course? {
        model.effectiveCourse(forQuestion: activeQuestionNumber)
    }

    var questionLabel: String {
        if let q = model.questions.first(where: { $0.number == activeQuestionNumber }) {
            return q.displayTitle
        }
        return "Q\(activeQuestionNumber)"
    }

    var attachmentsFolder: URL? {
        model.questionWorkspaceStorage?.attachmentsFolder(for: activeKey)
    }

    var mediaFolder: URL? {
        resolvedCourse.flatMap { cardStore.mediaFolder(for: $0.id) }
    }

    var activeTheoryCards: [QuestionTheoryCard] {
        theoryDeck?.activeCards ?? []
    }

    // MARK: Lifecycle & Question Switching (0 ms Theory Deck Reload)

    func open(questionNumber: Int) async {
        await selectQuestion(questionNumber)
        await checkAvailability()
        resumeIfNeeded()
    }

    func selectQuestion(_ questionNumber: Int) async {
        let newKey = model.storageKey(forQuestion: questionNumber)
        if loaded && newKey == activeKey && activeQuestionNumber == questionNumber {
            // Still sync theoryDeck from model cache in case another action updated it.
            if let cached = model.cachedTheoryDeck(forKey: newKey.rawKey) {
                theoryDeck = cached
            }
            return
        }

        // Stop listening to previous question's stream (server run continues cleanly).
        stopListening()
        activeQuestionNumber = questionNumber
        activeKey = newKey
        pendingWeaknesses = []
        autoSavedTheoryBanner = nil
        theoryError = nil

        // 0 ms Theory Mini-Deck switch from EditorModel's preloaded cache.
        if let cachedDeck = model.cachedTheoryDeck(forKey: newKey.rawKey) {
            theoryDeck = cachedDeck
            theoryScopeCourseOnly = cachedDeck.scopeCourseOnly
        } else {
            theoryDeck = nil
            if let course = resolvedCourse {
                theoryScopeCourseOnly = !cardStore.cards(in: course.id).isEmpty
            } else {
                theoryScopeCourseOnly = false
            }
            // Background check in case a file synced after open.
            if let storage = model.questionWorkspaceStorage {
                let rawKey = newKey.rawKey
                Task { [weak self] in
                    guard let self, let diskDeck = await storage.loadTheoryDeck(rawKey: rawKey) else { return }
                    self.model.updateCachedTheoryDeck(diskDeck)
                    if self.activeKey.rawKey == rawKey {
                        self.theoryDeck = diskDeck
                        self.theoryScopeCourseOnly = diskDeck.scopeCourseOnly
                    }
                }
            }
        }

        // Load chat thread (instant from in-memory cache, refreshed from disk).
        if let cachedThread = cachedThreads[newKey.rawKey] {
            state = cachedThread
        } else {
            state = ThreadState()
        }
        if let storage = model.questionWorkspaceStorage {
            let loadedState = await storage.loadThread(key: newKey)
            cachedThreads[newKey.rawKey] = loadedState
            if activeKey == newKey {
                state = loadedState
            }
        }
        loaded = true
        resumeIfNeeded()
    }

    func checkAvailability() async {
        availability = .checking
        do {
            let status = try await clientProvider().status()
            // Question Chat works even without AI/card-guidelines.md on standalone Tripos papers;
            // only require a reachable server with an available AI runner.
            if status.claude?.available == true {
                availability = .ready
            } else {
                availability = .evaluate(status: status)
            }
        } catch {
            availability = .from(error: error)
        }
    }

    func stopListening() {
        streamTask?.cancel()
        streamTask = nil
        if isBusy { phase = .idle }
    }

    // MARK: Sending & Working Fingerprint Deduplication

    func send(noteInk: Data? = nil, promptOverride: String? = nil) {
        guard !isBusy, model.isQuestionAIAllowed else { return }
        let rawText = (promptOverride ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = model.workingInkSummary(forQuestion: activeQuestionNumber)
        guard !rawText.isEmpty || noteInk != nil || (includeWorking && summary.strokeCount > 0) else { return }
        if promptOverride == nil { draft = "" }
        submit(text: rawText, noteInk: noteInk)
    }

    private func submit(text: String, noteInk: Data?) {
        let key = activeKey
        let qNum = activeQuestionNumber
        streamTask?.cancel()
        streamTask = Task { [weak self] in
            guard let self else { return }
            let storage = self.model.questionWorkspaceStorage
            let id = "u-" + UUID().uuidString.lowercased()
            let shortID = String(id.dropFirst(2).prefix(8))

            var attachmentNames: [String] = []
            var workingStatus = "blank"
            var workingWire: VPSQuestionWorkingImage? = nil

            if !self.includeWorking {
                workingStatus = "omitted"
            } else if let snapshot = self.model.captureWorkingSnapshot(forQuestion: qNum) {
                let prevFP = self.lastSentWorkingFingerprint[key.rawKey]
                if prevFP == snapshot.fingerprint {
                    workingStatus = "unchanged"
                } else {
                    let filename = "w-\(shortID).jpg"
                    if let storage, let saved = await storage.saveAttachment(snapshot.jpegData, key: key, name: filename) {
                        attachmentNames.append(saved)
                        self.lastSavedWorkingAttachment[key.rawKey] = saved
                    }
                    workingStatus = "updated"
                    workingWire = VPSQuestionWorkingImage(
                        name: filename,
                        mediaType: "image/jpeg",
                        data: snapshot.jpegData,
                        strokeCount: snapshot.strokeCount,
                        pageCount: snapshot.pageCount
                    )
                    self.lastSentWorkingFingerprint[key.rawKey] = snapshot.fingerprint
                }
            } else {
                workingStatus = "blank"
            }

            var noteAttachments: [VPSAttachment] = []
            if let noteInk {
                let noteName = "n-\(shortID).png"
                if let storage, let saved = await storage.saveAttachment(noteInk, key: key, name: noteName) {
                    attachmentNames.append(saved)
                }
                noteAttachments.append(.png(noteInk, name: noteName))
            }

            let message = ThreadMessage(
                id: id,
                role: .user,
                text: text,
                at: Date(),
                intent: "chat",
                attachments: attachmentNames
            )
            self.state.messages.append(message)
            self.cachedThreads[key.rawKey] = self.state
            self.model.markQuestionHasChat(rawKey: key.rawKey, hasChat: true)
            await storage?.appendRecord(.message(message), key: key)

            await self.deliver(
                message: message,
                key: key,
                questionNumber: qNum,
                workingStatus: workingStatus,
                workingImage: workingWire,
                noteAttachments: noteAttachments
            )
        }
    }

    func retry() {
        guard !isBusy, let message = state.unanswered else { return }
        let key = activeKey
        let qNum = activeQuestionNumber
        streamTask?.cancel()
        streamTask = Task { [weak self] in
            guard let self else { return }
            await self.checkAvailability()
            if let run = message.runId, self.availability.canSend, await self.attach(runId: run, to: message, key: key) {
                return
            }
            // Re-attach latest working if available.
            var workingStatus = self.includeWorking ? "blank" : "omitted"
            var workingWire: VPSQuestionWorkingImage? = nil
            if self.includeWorking, let snap = self.model.captureWorkingSnapshot(forQuestion: qNum) {
                workingStatus = "updated"
                workingWire = VPSQuestionWorkingImage(
                    name: "w-retry.jpg",
                    mediaType: "image/jpeg",
                    data: snap.jpegData,
                    strokeCount: snap.strokeCount,
                    pageCount: snap.pageCount
                )
            }
            await self.deliver(
                message: message,
                key: key,
                questionNumber: qNum,
                workingStatus: workingStatus,
                workingImage: workingWire,
                noteAttachments: []
            )
        }
    }

    private func resumeIfNeeded() {
        guard !isBusy, availability.canSend, let message = state.unanswered, let run = message.runId else { return }
        let key = activeKey
        streamTask?.cancel()
        streamTask = Task { [weak self] in
            _ = await self?.attach(runId: run, to: message, key: key)
        }
    }

    private func deliver(
        message: ThreadMessage,
        key: QuestionStorageKey,
        questionNumber: Int,
        workingStatus: String,
        workingImage: VPSQuestionWorkingImage?,
        noteAttachments: [VPSAttachment]
    ) async {
        phase = .sending
        do {
            let client = try clientProvider()
            let course = model.effectiveCourse(forQuestion: questionNumber)
            let tq = model.triposQuestion(for: questionNumber)
            let needsQuestionCrop = sentContextRevision[key.rawKey] != model.layoutRevision || state.messages.count <= 1
            var questionPages: [VPSSheetTheoryPage] = []
            var questionText: String? = nil
            if needsQuestionCrop {
                let payload = await model.theoryRequestPayload(forQuestion: questionNumber)
                questionPages = payload.pages
                questionText = payload.extractedText
                sentContextRevision[key.rawKey] = model.layoutRevision
            }

            let citation: String? = {
                if let tq, let paper = model.resolvedTriposPaper {
                    return "\(paper.displayTitle) · \(questionLabel) (\(tq.section.displayName) · \(tq.courseName))"
                }
                return model.isPastPaper ? "\(model.manifest.title) · \(questionLabel)" : nil
            }()

            let wire = VPSQuestionChatRequest(
                courseId: course?.id.uuidString,
                courseName: course?.name ?? tq?.courseName,
                documentKind: model.isPastPaper ? "pastPaper" : "exampleSheet",
                documentTitle: model.manifest.title,
                filename: model.document.fileURL.lastPathComponent,
                sheetHash: model.sheetHash,
                questionNumber: questionNumber,
                questionLabel: questionLabel,
                triposQuestionId: key.triposQuestionID,
                examCitation: citation,
                selfGrade: model.isPastPaper ? model.triposGrade(of: questionNumber)?.rawValue : nil,
                isPostMockReview: model.isFullMockMode && model.mockCompleted,
                answerFormat: model.sheetFormat?.rawValue,
                message: message.text,
                questionText: questionText,
                questionPages: questionPages,
                workingStatus: workingStatus,
                workingImage: workingImage,
                noteAttachments: noteAttachments
            )

            try await listen(to: client.sendQuestionChatMessage(threadId: key.serverThreadID, wire), message: message, key: key)
        } catch is CancellationError {
            if case .sending = phase { phase = .idle }
        } catch {
            await handleError(error, for: message, key: key)
        }
    }

    private func attach(runId: String, to message: ThreadMessage, key: QuestionStorageKey) async -> Bool {
        phase = .sending
        do {
            let client = try clientProvider()
            do {
                try await listen(to: client.questionChatEvents(threadId: key.serverThreadID, runId: runId, after: -1), message: message, key: key)
                return true
            } catch let error as VPSError where error.code == "not_found" {
                let thread = try await client.questionChatThread(id: key.serverThreadID)
                if let entry = thread.messages.last(where: { $0.role == "assistant" && $0.runId == runId }) {
                    await storeReply(entry, key: key)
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
            await handleError(error, for: message, key: key)
            return true
        }
    }

    private func listen(to stream: AsyncThrowingStream<VPSQuestionChatEvent, Error>, message: ThreadMessage, key: QuestionStorageKey) async throws {
        recordedRun = message.runId
        var reply = ThreadReply()
        var finishedEntry: VPSQuestionChatEntry?
        var errorPair: (String, String)?

        for try await event in stream {
            switch event {
            case .run(let runId, _):
                reply.runId = runId
                if recordedRun == nil {
                    recordedRun = runId
                    noteRun(runId, for: message, key: key)
                }
                phase = .streaming(reply)
            case .status(let text):
                reply.status = text
                phase = .streaming(reply)
            case .delta(let delta):
                reply.text += delta
                phase = .streaming(reply)
            case .done(let entry):
                finishedEntry = entry
            case .error(let code, let msg):
                errorPair = (code, msg)
            }
        }

        if let entry = finishedEntry {
            await storeReply(entry, key: key)
            phase = .idle
            availability = .ready
        } else if let (code, msg) = errorPair {
            await handleError(VPSError.server(status: 500, code: code, message: msg), for: message, key: key)
        } else {
            phase = .idle
        }
    }

    private func noteRun(_ run: String, for message: ThreadMessage, key: QuestionStorageKey) {
        if let i = state.messages.firstIndex(where: { $0.id == message.id }) {
            state.messages[i].runId = run
            cachedThreads[key.rawKey] = state
        }
        let id = message.id
        let storage = model.questionWorkspaceStorage
        Task { await storage?.appendRecord(.run(messageId: id, runId: run), key: key) }
    }

    private func storeReply(_ entry: VPSQuestionChatEntry, key: QuestionStorageKey) async {
        let message = entry.toThreadMessage(fallbackDate: Date())
        guard !state.messages.contains(where: { $0.id == message.id }) else { return }
        state.messages.append(message)
        cachedThreads[key.rawKey] = state
        await model.questionWorkspaceStorage?.appendRecord(.message(message), key: key)

        if let inlineCards = entry.theoryCards, !inlineCards.isEmpty {
            await autoSaveInlineTheoryCards(inlineCards, key: key)
        }
        if let detected = entry.detectedWeaknesses, !detected.isEmpty {
            pendingWeaknesses += FlashcardWeaknessPolicy.proposals(
                from: detected,
                majorOnly: false,
                excluding: pendingWeaknesses
            )
        }
    }

    private func handleError(_ error: Error, for message: ThreadMessage, key: QuestionStorageKey) async {
        let e = VPSError.from(error)
        if e == .cancelled { phase = .idle; return }
        if e.code == "thread_busy" {
            if let client = try? clientProvider(),
               let thread = try? await client.questionChatThread(id: key.serverThreadID),
               let run = thread.activeRunId,
               await attach(runId: run, to: message, key: key) {
                return
            }
        }
        phase = .failed(e)
        let a = AIAvailability.from(error: e)
        if a.isProblem, a != .offline { availability = a }
        AppLog.shared.error("Question chat \(key.serverThreadID) failed: \(e.userMessage)")
    }

    // MARK: Inline Theory Cards Auto-Save + Undo

    private func autoSaveInlineTheoryCards(_ cards: [VPSGeneratedTheoryCard], key: QuestionStorageKey) async {
        let now = Date()
        var deck = theoryDeck ?? QuestionTheoryDeck(
            documentID: model.document.id,
            questionNumber: key.questionNumber,
            storageKey: key.rawKey,
            triposQuestionID: key.triposQuestionID,
            generation: 1,
            summary: "",
            cards: [],
            scopeCourseOnly: theoryScopeCourseOnly,
            usedOfflineFallback: false,
            updatedAt: now
        )
        var addedIDs: [UUID] = []
        let existingFronts = Set(deck.activeCards.map { $0.front.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        for raw in cards {
            let trimmed = raw.front.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty, !raw.back.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !existingFronts.contains(trimmed) else {
                continue
            }
            let item = raw.toQuestionTheoryCard(now: now)
            deck.cards.append(item)
            addedIDs.append(item.id)
        }
        guard !addedIDs.isEmpty else { return }
        deck.updatedAt = now
        theoryDeck = deck
        model.updateCachedTheoryDeck(deck)
        await model.questionWorkspaceStorage?.saveTheoryDeck(deck)
        autoSavedTheoryBanner = AutoSavedTheoryBanner(questionLabel: questionLabel, addedCardIDs: addedIDs)
    }

    func undoAutoSavedTheoryCards() async {
        guard let banner = autoSavedTheoryBanner, var deck = theoryDeck else { return }
        let removeSet = Set(banner.addedCardIDs)
        let now = Date()
        for i in deck.cards.indices where removeSet.contains(deck.cards[i].id) {
            deck.cards[i].deletedAt = now
            deck.cards[i].updatedAt = now
        }
        deck.updatedAt = now
        theoryDeck = deck
        model.updateCachedTheoryDeck(deck)
        await model.questionWorkspaceStorage?.saveTheoryDeck(deck)
        autoSavedTheoryBanner = nil
    }

    func dismissAutoSavedTheoryBanner() {
        autoSavedTheoryBanner = nil
    }

    // MARK: Chat Session Maintenance

    func clearChatHistory() async {
        stopListening()
        let key = activeKey
        await model.questionWorkspaceStorage?.clearThread(key: key)
        state = ThreadState()
        cachedThreads[key.rawKey] = state
        lastSentWorkingFingerprint[key.rawKey] = nil
        lastSavedWorkingAttachment[key.rawKey] = nil
        sentContextRevision[key.rawKey] = nil
        pendingWeaknesses = []
        autoSavedTheoryBanner = nil
        model.markQuestionHasChat(rawKey: key.rawKey, hasChat: false)
        try? await clientProvider().deleteQuestionChatThread(id: key.serverThreadID)
    }

    func forgetServerSession() async {
        let key = activeKey
        sentContextRevision[key.rawKey] = nil
        lastSentWorkingFingerprint[key.rawKey] = nil
        try? await clientProvider().deleteQuestionChatThread(id: key.serverThreadID)
    }

    // MARK: Composer Handwriting Transcription

    func transcribe(ink: Data) async -> String? {
        guard let course = resolvedCourse ?? library.manifest.courses.first(where: { !$0.archived }) else {
            transcribeError = "Add a course first to transcribe handwritten notes."
            return nil
        }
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

    // MARK: Proposals & Weaknesses

    func proposal(id: String) -> CardProposal? {
        for msg in state.messages {
            if let found = msg.proposals.first(where: { $0.id == id }) {
                return found
            }
        }
        return nil
    }

    func addProposalToCourseDeck(_ proposal: CardProposal, targetCourse: Course? = nil) async -> Bool {
        guard let course = targetCourse ?? resolvedCourse ?? library.manifest.courses.first(where: { !$0.archived }),
              let newCard = ProposalPolicy.newCard(from: proposal, courseID: course.id, threadID: activeKey.serverThreadID) else {
            return false
        }
        await cardStore.save(newCard)
        await recordDecision(.addedAsNew, for: proposal, createdCardID: newCard.id)
        return true
    }

    func undoAddedProposal(_ proposal: CardProposal) async {
        if let createdID = state.decisions[proposal.id]?.createdCardID,
           let created = cardStore.card(id: createdID) {
            await cardStore.delete(created)
        }
        await recordDecision(.dismissed, for: proposal)
    }

    func dismissProposal(_ proposal: CardProposal) async {
        await recordDecision(.dismissed, for: proposal)
    }

    private func recordDecision(_ outcome: ProposalDecision.Outcome, for proposal: CardProposal, createdCardID: UUID? = nil) async {
        let decision = ProposalDecision(proposalId: proposal.id, outcome: outcome, at: Date(), createdCardID: createdCardID)
        state.decisions[proposal.id] = decision
        cachedThreads[activeKey.rawKey] = state
        await model.questionWorkspaceStorage?.appendRecord(.decision(decision), key: activeKey)
    }

    func logWeakness(_ weakness: VPSDetectedWeakness) async {
        pendingWeaknesses.removeAll { FlashcardWeaknessPolicy.key($0) == FlashcardWeaknessPolicy.key(weakness) }
        let targetCourseID = resolvedCourse?.id ?? model.document.courseID
        await coachingStore?.recordDetectedWeaknesses([weakness], courseID: targetCourseID)
    }

    func ignoreWeakness(_ weakness: VPSDetectedWeakness) {
        pendingWeaknesses.removeAll { FlashcardWeaknessPolicy.key($0) == FlashcardWeaknessPolicy.key(weakness) }
    }

    // MARK: Persistent Theory Mini-Deck Generation, Promotion & Deletion

    func generateTheoryDeck(regenerate: Bool = false) async {
        guard !isLoadingTheory, model.isQuestionAIAllowed else { return }
        let key = activeKey
        let qNum = activeQuestionNumber
        let course = resolvedCourse
        let scopeCourseOnly = theoryScopeCourseOnly && course != nil

        isLoadingTheory = true
        theoryError = nil
        defer { isLoadingTheory = false }

        let candidateCards = cardStore.cards(in: scopeCourseOnly ? course?.id : nil)
        let byID = Dictionary(candidateCards.map { ($0.id.uuidString.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        let payload = await model.theoryRequestPayload(forQuestion: qNum)
        let nextGeneration = (theoryDeck?.generation ?? 0) + (regenerate ? 1 : (theoryDeck == nil ? 1 : 0))
        let now = Date()

        if VPSConnection.shared.isConfigured, let client = try? clientProvider() {
            do {
                let summaries = candidateCards.prefix(1000).map { VPSStudyCardSummary(card: $0) }
                let response = try await client.sheetTheoryCards(
                    filename: model.document.fileURL.lastPathComponent,
                    questionNumber: qNum,
                    questionText: payload.extractedText,
                    pages: payload.pages,
                    cards: summaries,
                    sheetHash: model.sheetHash,
                    courseId: course?.id.uuidString,
                    generateMissingCards: true,
                    timeout: 60
                )
                var items: [QuestionTheoryCard] = []
                var seenCardIDs = Set<UUID>()
                for cid in response.cardIds {
                    if let matched = byID[cid.lowercased()], seenCardIDs.insert(matched.id).inserted {
                        items.append(QuestionTheoryCard(courseCard: matched, now: now))
                    }
                }
                for generated in response.generatedCards ?? [] {
                    guard !generated.front.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          !generated.back.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    items.append(generated.toQuestionTheoryCard(now: now))
                }
                let deck = QuestionTheoryDeck(
                    documentID: model.document.id,
                    questionNumber: qNum,
                    storageKey: key.rawKey,
                    triposQuestionID: key.triposQuestionID,
                    generation: max(1, nextGeneration),
                    summary: response.summary,
                    cards: items,
                    scopeCourseOnly: scopeCourseOnly,
                    usedOfflineFallback: false,
                    updatedAt: now,
                    clearedAt: nil
                )
                if activeKey == key {
                    theoryDeck = deck
                }
                model.updateCachedTheoryDeck(deck)
                await model.questionWorkspaceStorage?.saveTheoryDeck(deck)
                return
            } catch {
                theoryError = "Offline fallback used: \(VPSError.from(error).userMessage)"
            }
        }

        // Offline keyword fallback
        let queryText = payload.extractedText ?? "\(model.manifest.title) \(questionLabel)"
        let local = LocalCardGatherer.search(query: queryText, in: candidateCards)
        let items = local.cards.prefix(10).map { QuestionTheoryCard(courseCard: $0, now: now) }
        let deck = QuestionTheoryDeck(
            documentID: model.document.id,
            questionNumber: qNum,
            storageKey: key.rawKey,
            triposQuestionID: key.triposQuestionID,
            generation: max(1, nextGeneration),
            summary: items.isEmpty
                ? "No local cards matched offline. Connect to Antigravity to synthesize gap theory cards."
                : local.summary,
            cards: items,
            scopeCourseOnly: scopeCourseOnly,
            usedOfflineFallback: true,
            updatedAt: now,
            clearedAt: nil
        )
        if activeKey == key {
            theoryDeck = deck
        }
        model.updateCachedTheoryDeck(deck)
        await model.questionWorkspaceStorage?.saveTheoryDeck(deck)
    }

    /// 1-tap promote a standalone Theory Mini-Deck card into `targetCourse`'s main Course Deck.
    @discardableResult
    func promoteCardToCourseDeck(_ card: QuestionTheoryCard, targetCourse: Course) async -> Bool {
        guard var deck = theoryDeck,
              let idx = deck.cards.firstIndex(where: { $0.id == card.id }),
              !deck.cards[idx].isLinkedToCourseDeck else { return false }

        let now = Date()
        let origin = CardOrigin(kind: .claude, threadID: activeKey.serverThreadID)
        let newCourseCard = Card(
            id: UUID(),
            courseID: targetCourse.id,
            front: card.front,
            back: card.back,
            label: card.label,
            tags: card.tags,
            origin: origin,
            createdAt: now,
            updatedAt: now
        )
        await cardStore.save(newCourseCard)

        deck.cards[idx].linkedCourseCardID = newCourseCard.id
        deck.cards[idx].linkedCourseID = targetCourse.id
        deck.cards[idx].updatedAt = now
        deck.updatedAt = now
        theoryDeck = deck
        model.updateCachedTheoryDeck(deck)
        await model.questionWorkspaceStorage?.saveTheoryDeck(deck)
        return true
    }

    /// Promotes every unlinked AI-synthesized card in the current mini-deck into `targetCourse`.
    @discardableResult
    func promoteAllNewCardsToCourseDeck(targetCourse: Course) async -> Int {
        guard let deck = theoryDeck else { return 0 }
        let unlinked = deck.activeCards.filter { !$0.isLinkedToCourseDeck }
        var promoted = 0
        for card in unlinked {
            if await promoteCardToCourseDeck(card, targetCourse: targetCourse) {
                promoted += 1
            }
        }
        return promoted
    }

    /// Soft-deletes one card from this question's mini-deck ONLY (never touches the Course Deck), with 5-second Undo.
    func removeTheoryCard(_ card: QuestionTheoryCard) async {
        guard var deck = theoryDeck,
              let idx = deck.cards.firstIndex(where: { $0.id == card.id }) else { return }
        let now = Date()
        deck.cards[idx].deletedAt = now
        deck.cards[idx].updatedAt = now
        deck.updatedAt = now
        theoryDeck = deck
        model.updateCachedTheoryDeck(deck)
        await model.questionWorkspaceStorage?.saveTheoryDeck(deck)

        let preview = String(CardText.plainPreview(card.front).prefix(50))
        removedTheoryUndo = RemovedTheoryUndo(cardID: card.id, questionRawKey: deck.storageKey, preview: preview)
        undoClearTask?.cancel()
        undoClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.removedTheoryUndo = nil
        }
    }

    func undoRemoveTheoryCard() async {
        guard let undo = removedTheoryUndo,
              var deck = theoryDeck,
              deck.storageKey == undo.questionRawKey,
              let idx = deck.cards.firstIndex(where: { $0.id == undo.cardID }) else { return }
        let now = Date()
        deck.cards[idx].deletedAt = nil
        deck.cards[idx].updatedAt = now
        deck.updatedAt = now
        theoryDeck = deck
        model.updateCachedTheoryDeck(deck)
        await model.questionWorkspaceStorage?.saveTheoryDeck(deck)
        undoClearTask?.cancel()
        removedTheoryUndo = nil
    }

    /// Deletes the entire Theory Mini-Deck for this question (never touches Course Deck cards).
    func deleteTheoryDeck() async {
        let now = Date()
        let nextGen = (theoryDeck?.generation ?? 0) + 1
        let cleared = QuestionTheoryDeck(
            documentID: model.document.id,
            questionNumber: activeQuestionNumber,
            storageKey: activeKey.rawKey,
            triposQuestionID: activeKey.triposQuestionID,
            generation: nextGen,
            summary: "",
            cards: [],
            scopeCourseOnly: theoryScopeCourseOnly,
            usedOfflineFallback: false,
            updatedAt: now,
            clearedAt: now
        )
        theoryDeck = nil
        removedTheoryUndo = nil
        model.updateCachedTheoryDeck(cleared)
        await model.questionWorkspaceStorage?.saveTheoryDeck(cleared)
    }
}
