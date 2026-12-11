import Foundation
import Observation

/// *Check my attempt* in the review screen: sends the handwritten attempt and the card to Claude (a `check_attempt` job)
/// and keeps the marking to show beside the answer. The attempt image and the marking are kept in `attempts/<cardID>/`.
@MainActor
@Observable
final class AttemptChecker {
    enum State: Equatable {
        case idle
        case sending
        case waiting(String)
        case done(AttemptMarking)
        case failed(VPSError)
    }

    private(set) var state: State = .idle
    /// The card the current state is about.
    private(set) var cardID: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var jobID: String?

    var isRunning: Bool {
        switch state {
        case .sending, .waiting: return true
        default: return false
        }
    }

    func state(for card: Card) -> State { cardID == card.id ? state : .idle }

    func reset() {
        task?.cancel()
        task = nil
        state = .idle
        cardID = nil
        jobID = nil
    }

    /// `png` is the rendered attempt (`AttemptImage.png`).
    func check(card: Card, png: Data, library: LibraryStore,
               coachingStore: CoachingStore? = nil,
               clientProvider: @MainActor () throws -> VPSClient = { try VPSConnection.shared.makeClient() }) {
        guard !isRunning, let course = library.manifest.course(card.courseID) else { return }
        cardID = card.id
        state = .sending
        let client: VPSClient
        do { client = try clientProvider() } catch { state = .failed(VPSError.from(error)); return }
        let store = library.fileStore
        let folder = library.courseFolderURL(course)
        task = Task { [weak self] in
            guard let self else { return }
            let stamp = Self.stamp()
            do {
                if let store, let folder {
                    let dir = folder.appendingPathComponent(ThreadLog.attachmentFolder(cardID: card.id.uuidString), isDirectory: true)
                    try? await store.writeData(png, to: dir.appendingPathComponent("attempt-\(stamp).png"))
                }
                let request = VPSJobRequest.checkAttempt(courseId: course.id.uuidString, card: card, attempt: .png(png))
                let job = try await client.submitJob(request)
                self.jobID = job.id
                self.state = .waiting(job.statusLine ?? "Waiting for Claude…")
                let done = try await client.waitForJob(job) { [weak self] update in
                    Task { @MainActor in
                        guard let self, case .waiting = self.state else { return }
                        let line = update.status == .queued ? "Waiting in the queue…" : (update.statusLine ?? "Claude is reading your attempt…")
                        self.state = .waiting(line)
                    }
                }
                switch done.status {
                case .succeeded:
                    let rawResult = try done.decodeResult(VPSCheckAttemptResult.self)
                    let marking = AttemptMarking(result: rawResult)
                    self.state = .done(marking)
                    if let detected = rawResult.detectedWeaknesses, !detected.isEmpty {
                        await coachingStore?.recordDetectedWeaknesses(detected, courseID: card.courseID)
                    }
                    if let store, let folder, let data = try? JSONCoding.encode(marking) {
                        let dir = folder.appendingPathComponent(ThreadLog.attachmentFolder(cardID: card.id.uuidString), isDirectory: true)
                        try? await store.writeData(data, to: dir.appendingPathComponent("attempt-\(stamp).json"))
                    }
                case .cancelled:
                    self.state = .idle
                default:
                    self.state = .failed(.server(status: 500, code: done.error?.code ?? "failed",
                                                 message: done.error?.message ?? "Claude couldn't mark this attempt."))
                }
            } catch {
                let e = VPSError.from(error)
                self.state = e == .cancelled ? .idle : .failed(e)
            }
        }
    }

    /// Stops waiting and asks the server to drop the job.
    func cancel(clientProvider: @MainActor () throws -> VPSClient = { try VPSConnection.shared.makeClient() }) {
        let id = jobID
        let client = try? clientProvider()
        task?.cancel()
        state = .idle
        if let id, let client { Task { _ = try? await client.cancelJob(id: id) } }
    }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }
}
