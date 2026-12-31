import Foundation
import Observation

/// The Inbox: submits card-generation jobs to the VPS, keeps polling them (also after the app was closed and reopened),
/// stores finished jobs as plain files, and applies accept / reject decisions. See `Core/Inbox/InboxModels.swift` for the file layout.
@MainActor
@Observable
final class InboxStore {
    private(set) var jobs: [InboxJobFile] = []
    private(set) var decisions: [TriageDecision] = []
    /// This install's unfinished (or failed) submissions.
    private(set) var pending: [PendingJob] = []
    private(set) var readiness: AIReadiness = .unknown
    private(set) var loaded = false
    /// Last problem to show in the Inbox (storage errors, a failed submit).
    var errorMessage: String?

    @ObservationIgnored private weak var library: LibraryStore?
    @ObservationIgnored private weak var cardStore: CardStore?
    @ObservationIgnored private var pollTasks: [String: Task<Void, Never>] = [:]
    private var connection: VPSConnection { .shared }

    // MARK: Paths

    private static let triageDir = "Inbox/triage"
    private static let pendingDir = "Inbox/pending"
    private var installID: String { InstallIdentity.id }

    // MARK: Derived

    /// Cards waiting for a decision, over all jobs (sidebar badge).
    var pendingCardCount: Int { InboxLogic.pendingCount(jobs: visibleJobs, decisions: decisions) }
    var activeJobCount: Int { pending.filter(\.isActive).count }

    /// Jobs with something left to triage, then the fully triaged ones, newest first.
    var sortedJobs: [InboxJobFile] { visibleJobs.sorted { $0.finishedAt > $1.finishedAt } }

    /// Jobs for courses that still exist (a deleted course takes its Inbox batches out of sight; restoring it brings them back).
    var visibleJobs: [InboxJobFile] {
        guard let library else { return jobs }
        return jobs.filter { library.manifest.course($0.courseID) != nil }
    }

    func resolved(_ job: InboxJobFile) -> InboxLogic.Resolved {
        InboxLogic.resolve(job: job, decisions: decisions, deckFronts: deckFronts(for: job.courseID))
    }

    private func deckFronts(for courseID: UUID) -> Set<String> {
        Set((cardStore?.cards(in: courseID) ?? []).map { InboxLogic.fingerprint(front: $0.front) })
    }

    func pendingJobs(for courseID: UUID) -> [PendingJob] { pending.filter { $0.courseID == courseID } }

    // MARK: Loading

    func load(library: LibraryStore, cardStore: CardStore) async {
        self.library = library
        self.cardStore = cardStore
        await reload()
        loaded = true
        resumePolling()
    }

    /// Re-reads the Inbox files (the other app copy may have added jobs or decisions through iCloud).
    func reload() async {
        guard let store = library?.fileStore else { return }
        var loadedJobs: [InboxJobFile] = []
        for file in (try? await store.listDirectory(store.url(LibraryLayout.jobsDir))) ?? [] where file.pathExtension == "json" {
            if let job = try? await store.readJSON(InboxJobFile.self, at: file) { loadedJobs.append(job) }
        }
        var seen = Set<String>()
        jobs = loadedJobs.filter { seen.insert($0.id).inserted }

        var all: [TriageDecision] = []
        for file in (try? await store.listDirectory(store.url(Self.triageDir))) ?? [] where file.pathExtension == "jsonl" {
            if let data = try? await store.readData(at: file) { all += JSONCoding.decodeLines(TriageDecision.self, from: data) }
        }
        decisions = all

        let pendingURL = store.url("\(Self.pendingDir)/\(installID).json")
        if await store.exists(pendingURL) {
            pending = (try? await store.readJSON([PendingJob].self, at: pendingURL)) ?? []
        } else {
            pending = []
        }
        await seedSmokeJobIfNeeded()
    }

    // MARK: Readiness

    func refreshReadiness() async {
        readiness = .checking
        do {
            let status = try await connection.makeClient().status()
            readiness = AIReadiness.from(status: status)
        } catch {
            readiness = AIReadiness.from(error: error)
        }
    }

    // MARK: Submitting

    /// Backs the library up, checks Claude is ready, submits the job and starts following it. Returns the pending job, or nil with
    /// `errorMessage` set (also reflected in `readiness`).
    @discardableResult
    func submit(course: Course, options: InboxJobOptions, existingCardFronts: [String] = []) async -> PendingJob? {
        errorMessage = nil
        guard let library else { return nil }
        let client: VPSClient
        do { client = try connection.makeClient() } catch {
            readiness = AIReadiness.from(error: error)
            errorMessage = readiness.message
            return nil
        }
        // The server reads the mirror, so the latest notes and cards must be there first.
        await backUpFirst(library: library)
        if let failure = BackupController.shared.lastError, isRecentFailure() {
            errorMessage = "Backing up to the server failed, so Antigravity can't see your latest notes: \(failure)"
            return nil
        }
        do {
            let status = try await client.status()
            readiness = AIReadiness.from(status: status)
            guard readiness.isReady else { errorMessage = readiness.message; return nil }
            let job = try await client.submitJob(InboxLogic.request(course: course.id, options: options, existingCardFronts: existingCardFronts))
            let item = PendingJob(id: job.id, courseID: course.id, courseName: course.name,
                                  title: InboxTitle.make(courseName: course.name, options: options),
                                  options: options, submittedAt: Date(), state: .waiting, statusLine: job.statusLine)
            pending.removeAll { $0.id == item.id }
            pending.insert(item, at: 0)
            await persistPending()
            startPolling(item.id)
            return item
        } catch {
            readiness = AIReadiness.from(error: error)
            errorMessage = VPSError.from(error).userMessage
            return nil
        }
    }

    private func isRecentFailure() -> Bool {
        guard let attempt = BackupController.shared.lastAttempt else { return false }
        return Date().timeIntervalSince(attempt) < 120
    }

    private func backUpFirst(library: LibraryStore) async {
        let backup = BackupController.shared
        backup.backUpNow(library: library)
        // backUpNow returns at once; wait for the run (it may already have been running).
        var waited = 0
        while backup.isRunning && waited < 3600 {
            try? await Task.sleep(for: .milliseconds(500))
            waited += 1
        }
    }

    // MARK: Following jobs

    /// Starts polling every job this install is waiting for (launch, and when the Inbox opens). Safe to call repeatedly.
    func resumePolling() {
        guard connection.isConfigured else { return }
        for item in pending where item.isActive { startPolling(item.id) }
    }

    private func startPolling(_ jobID: String) {
        guard pollTasks[jobID] == nil else { return }
        pollTasks[jobID] = Task { [weak self] in
            await self?.follow(jobID)
            self?.pollTasks[jobID] = nil
        }
    }

    private func follow(_ jobID: String) async {
        while !Task.isCancelled {
            guard let item = pending.first(where: { $0.id == jobID }), item.isActive else { return }
            do {
                let client = try connection.makeClient()
                let current = try await client.job(id: jobID)
                note(jobID, status: current.statusLine ?? (current.status == .queued ? "Waiting in the queue" : nil), scan: current.scan)
                if current.status.isFinished {
                    await finish(item, with: current)
                    return
                }
                try await Task.sleep(for: .seconds(3))
            } catch {
                let e = VPSError.from(error)
                if case .cancelled = e { return }
                if e.isTransient {
                    note(jobID, status: "Not connected. Will keep trying…")
                    try? await Task.sleep(for: .seconds(20))
                } else if case .notConfigured = e {
                    note(jobID, status: "Add the server in Settings › Server to see this job's result.")
                    return
                } else if e.code == "not_found" {
                    await fail(jobID, code: "not_found", message: "The server no longer has this job. Try again.")
                    return
                } else {
                    note(jobID, status: e.userMessage)
                    try? await Task.sleep(for: .seconds(30))
                }
            }
        }
    }

    private func note(_ jobID: String, status: String?, scan: VPSScanProgress? = nil) {
        guard let i = pending.firstIndex(where: { $0.id == jobID }) else { return }
        pending[i].statusLine = status
        if let scan { pending[i].scan = scan }
    }

    private func finish(_ item: PendingJob, with job: VPSJob) async {
        switch job.status {
        case .succeeded:
            do {
                let file = try InboxLogic.makeJobFile(from: job, pending: item, installID: installID)
                try await writeJob(file)
                pending.removeAll { $0.id == item.id }
                await persistPending()
                await reload()
                if let number = item.options.lectureNumber {
                    await library?.markLecturesGenerated(courseID: item.courseID, numbers: [number])
                }
            } catch {
                await fail(item.id, code: "bad_result", message: "The result couldn't be read or saved: \(error.localizedDescription)")
            }
        case .cancelled:
            await mark(item.id) { $0.state = .cancelled; $0.statusLine = nil }
        default:
            let failure = job.error
            let message = VPSError.server(status: 0, code: failure?.code ?? "failed", message: failure?.message ?? "").userMessage
            await fail(item.id, code: failure?.code, message: message.isEmpty ? "The job failed." : message)
        }
    }

    private func fail(_ jobID: String, code: String?, message: String) async {
        await mark(jobID) { $0.state = .failed; $0.errorCode = code; $0.errorMessage = message; $0.statusLine = nil }
    }

    private func mark(_ jobID: String, _ change: (inout PendingJob) -> Void) async {
        guard let i = pending.firstIndex(where: { $0.id == jobID }) else { return }
        change(&pending[i])
        await persistPending()
    }

    /// "Try again" on a failed or stopped submission: the server carries on from the first part it hasn't finished
    /// (a scanned PDF keeps the pages already read).
    func retry(_ item: PendingJob) async {
        errorMessage = nil
        do {
            let job = try await connection.makeClient().retryJob(id: item.id)
            await mark(item.id) {
                $0.state = .waiting; $0.errorCode = nil; $0.errorMessage = nil
                $0.statusLine = job.statusLine ?? "Waiting in the queue"; $0.scan = job.scan ?? $0.scan
            }
            startPolling(item.id)
        } catch {
            let e = VPSError.from(error)
            errorMessage = e.code == "not_found" ? "The server no longer has this job. Dismiss it and send it again." : e.userMessage
        }
    }

    /// Stops a running job on the server.
    func cancel(_ item: PendingJob) async {
        pollTasks[item.id]?.cancel()
        pollTasks[item.id] = nil
        if let client = try? connection.makeClient() { _ = try? await client.cancelJob(id: item.id) }
        await mark(item.id) { $0.state = .cancelled; $0.statusLine = nil }
    }

    /// Removes a failed or cancelled submission from the list.
    func dismiss(_ item: PendingJob) async {
        pollTasks[item.id]?.cancel()
        pollTasks[item.id] = nil
        pending.removeAll { $0.id == item.id }
        await persistPending()
    }

    /// Delete a whole batch: its file goes to Recently Deleted. Cards already accepted stay in their deck.
    func deleteJob(_ job: InboxJobFile) async {
        guard let library else { return }
        let n = job.cards.count
        let detail = "\(n) proposed card\(n == 1 ? "" : "s") for \(job.courseName)"
        if let failure = await library.trashFile("\(LibraryLayout.jobsDir)/\(job.id).json", kind: .inboxJob,
                                                 title: job.title, detail: detail, courseID: job.courseID) {
            errorMessage = failure
            return
        }
        jobs.removeAll { $0.id == job.id }
    }

    /// Delete a submission that is still waiting, failed or was cancelled: stops it on the server first if needed.
    func deletePending(_ item: PendingJob) async {
        if item.state == .waiting { await cancel(item) }
        await dismiss(item)
    }

    // MARK: Triage

    /// Adds the proposal to the course deck and remembers the decision.
    func accept(_ card: InboxCard, in job: InboxJobFile) async {
        await accept([card], in: job)
    }

    func accept(_ cards: [InboxCard], in job: InboxJobFile) async {
        guard let cardStore, !cards.isEmpty else { return }
        var deckCards: [Card] = []
        for card in cards { deckCards.append(await deckCard(for: card, in: job)) }
        await cardStore.saveMany(deckCards)
        await record(cards.map { InboxLogic.decision(.accepted, card: $0, job: job, installID: installID) })
    }

    func acceptAll(in job: InboxJobFile) async {
        await accept(resolved(job).pending.map(\.card), in: job)
    }

    func reject(_ card: InboxCard, in job: InboxJobFile) async {
        await record([InboxLogic.decision(.rejected, card: card, job: job, installID: installID)])
    }

    /// The card editor saved an edited proposal into the deck: remember the proposal as accepted.
    func editedAndAccepted(_ card: InboxCard, in job: InboxJobFile) async {
        await record([InboxLogic.decision(.accepted, card: card, job: job, installID: installID)])
    }

    /// The deck card an accepted proposal becomes (also what the editor starts from).
    /// v0.34: Batch lecture cards accepted from Inbox start as `.uninitialised` so Phase 2 courses
    /// surface a compact "Initialise N new cards" strip without disturbing earlier pass progress.
    func deckCard(for card: InboxCard, in job: InboxJobFile) async -> Card {
        var deckCard = InboxLogic.makeDeckCard(card, job: job, anchor: await anchor(for: card, in: job))
        deckCard.poolTier = .uninitialised
        return deckCard
    }

    private func record(_ new: [TriageDecision]) async {
        guard let store = library?.fileStore, !new.isEmpty else { return }
        decisions += new
        do {
            try await store.ensureDirectory(store.url(Self.triageDir))
            let url = store.url("\(Self.triageDir)/\(installID).jsonl")
            var data = Data()
            for d in new { data.append(try JSONCoding.encodeLine(d)) }
            try await store.append(data, to: url)
        } catch {
            AppLog.shared.error("Saving Inbox decisions failed: \(error)")
            errorMessage = "Couldn't save your decision: \(error.localizedDescription)"
        }
    }

    // MARK: Source links

    /// The document and page a card's source points at, in this library's terms.
    func sourceTarget(path: String, page: Int?, courseID: UUID) async -> (document: DocumentSummary, pageID: UUID?)? {
        guard let library else { return nil }
        let documents = library.documentsByCourse[courseID] ?? []
        let candidates = documents.map { (id: $0.id, fileName: $0.fileURL.lastPathComponent) }
        guard let id = InboxLogic.matchDocument(path: path, candidates: candidates),
              let document = documents.first(where: { $0.id == id }) else { return nil }
        var pageID: UUID?
        if let manifest = try? await library.loadManifest(for: document),
           let index = InboxLogic.pageIndex(forServerPage: page, pageCount: manifest.pages.count) {
            pageID = manifest.pages[index].id
        }
        return (document, pageID)
    }

    func anchor(for card: InboxCard, in job: InboxJobFile) async -> Anchor? {
        guard let source = card.source, let target = await sourceTarget(path: source.document, page: source.page, courseID: job.courseID),
              let pageID = target.pageID else { return nil }
        return Anchor(documentID: target.document.id, pageID: pageID, rect: nil)
    }

    /// Opens the editor at the source page: sets the document's remembered position, then the caller pushes the route.
    func prepareOpen(path: String, page: Int?, courseID: UUID) async -> DocumentSummary? {
        guard let library, let target = await sourceTarget(path: path, page: page, courseID: courseID) else { return nil }
        if let pageID = target.pageID, var manifest = try? await library.loadManifest(for: target.document) {
            let zoom = manifest.lastPosition?.zoom ?? 1
            manifest.lastPosition = PagePosition(pageID: pageID, zoom: zoom)
            try? await library.saveManifest(manifest, for: target.document)
        }
        return target.document
    }

    // MARK: Files

    private func writeJob(_ job: InboxJobFile) async throws {
        guard let store = library?.fileStore else { return }
        try await store.ensureDirectory(store.url(LibraryLayout.jobsDir))
        try await store.writeJSON(job, to: store.url("\(LibraryLayout.jobsDir)/\(job.id).json"))
    }

    private func persistPending() async {
        guard let store = library?.fileStore else { return }
        do {
            try await store.ensureDirectory(store.url(Self.pendingDir))
            try await store.writeJSON(pending, to: store.url("\(Self.pendingDir)/\(installID).json"))
        } catch {
            AppLog.shared.error("Saving pending Inbox jobs failed: \(error)")
        }
    }

    // MARK: CI screenshots

    /// CI only (`MM_SMOKE_SCREEN=inbox`): writes one sample job into the fixture library so the Inbox screenshot has content.
    private func seedSmokeJobIfNeeded() async {
        guard ProcessInfo.processInfo.environment["MM_SMOKE_SCREEN"] == "inbox", jobs.isEmpty,
              let library, let course = library.manifest.courses.first else { return }
        let job = InboxSample.job(course: course)
        try? await writeJob(job)
        jobs = [job]
        pending = [PendingJob(id: "job_sample_running", courseID: course.id, courseName: course.name,
                              title: "\(course.name), lectures 17–20", options: InboxJobOptions(lectures: "17-20"),
                              submittedAt: Date(), state: .waiting, statusLine: "Reading Lecture notes/LA notes.pdf pp. 55-61")]
    }
}

/// A sample job for CI screenshots and previews.
enum InboxSample {
    static func job(course: Course) -> InboxJobFile {
        let cards = [
            InboxCard(id: UUID(), front: "Statement and Proof of the Cayley\\(-\\)Hamilton Theorem",
                      back: "<b>Statement:</b> if \\(\\chi_A(t) = \\det(tI - A)\\) then \\[\\chi_A(A) = 0.\\]<br><br><b>Proof:</b> …",
                      label: .theorem, lecture: 14, source: InboxSource(document: "Lecture notes/LA notes.pdf", page: 61)),
            InboxCard(id: UUID(), front: "Definition of a Minimal Polynomial",
                      back: "The minimal polynomial of \\(\\alpha\\) is the monic polynomial \\(m_\\alpha\\) of least degree with \\(m_\\alpha(\\alpha)=0\\).",
                      label: .definition, lecture: 14, source: InboxSource(document: "Lecture notes/LA notes.pdf", page: 58)),
            InboxCard(id: UUID(), front: "Practice: diagonalise a 2×2 matrix with repeated eigenvalue",
                      back: "Let \\(A = \\begin{pmatrix}1&1\\\\0&1\\end{pmatrix}\\). …", label: .practice, lecture: 15,
                      source: InboxSource(document: "Lecture notes/LA notes.pdf", page: 64), lint: ["Back: unbalanced \\( \\)"]),
        ]
        let report = InboxReport(
            summary: "Added 3 cards from lectures 14–15.",
            possibleErrors: [InboxPossibleError(document: "Lecture notes/LA notes.pdf", page: 12, text: "The statement of the rank–nullity theorem has dim V where dim U is meant.")],
            unclear: [InboxUnclear(document: "Lecture notes/LA notes.pdf", page: 64, reading: "[unclear in notes: read as λ² − 2λ + 1]", cardIndex: 2)],
            notDone: ["Lecture 16 contains only a diagram that couldn't be turned into a card."])
        return InboxJobFile(id: "job_sample_done", courseID: course.id, courseName: course.name,
                            title: "\(course.name), lectures 14–15", options: InboxJobOptions(lectures: "14-15"),
                            createdAt: Date().addingTimeInterval(-900), finishedAt: Date().addingTimeInterval(-60),
                            cards: cards, report: report, checksPassed: true, installID: nil)
    }
}
