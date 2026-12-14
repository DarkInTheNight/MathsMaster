import Foundation

/// Pure Inbox rules: what is still to triage, how a proposal becomes a deck card, and whether Claude can be asked right now.
enum InboxLogic {
    // MARK: Fingerprints and triage

    /// A card's identity for "don't propose this again": its front with tags, whitespace and case removed.
    /// Stored as plain text (not a hash) so the files stay readable.
    static func fingerprint(front: String) -> String {
        var out = ""
        var inTag = false
        for ch in front {
            if ch == "<" { inTag = true; out.append(" "); continue }
            if ch == ">" && inTag { inTag = false; continue }
            if !inTag { out.append(ch) }
        }
        let words = out.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "\u{00A0}" })
        return String(words.joined(separator: " ").prefix(400))
    }

    enum Status: Hashable, Sendable {
        case pending
        case accepted
        case rejected
        /// Not decided, but identical to a card the owner rejected before (in this or another job): kept out of sight.
        case previouslyRejected
    }

    struct Entry: Hashable, Identifiable, Sendable {
        var card: InboxCard
        var index: Int
        var status: Status
        /// A card with the same front is already in the deck.
        var duplicate: Bool
        /// What Claude wasn't sure it read correctly on this card.
        var unclearReadings: [String]
        var id: UUID { card.id }
    }

    struct Resolved: Sendable {
        var entries: [Entry]
        var pending: [Entry] { entries.filter { $0.status == .pending } }
        var acceptedCount: Int { entries.filter { $0.status == .accepted }.count }
        var rejectedCount: Int { entries.filter { $0.status == .rejected }.count }
        var hiddenCount: Int { entries.filter { $0.status == .previouslyRejected }.count }
        var isFullyTriaged: Bool { pending.isEmpty }
    }

    /// Combines a job with every install's decisions and the course deck.
    /// - Parameter deckFronts: fingerprints of the cards already in the course deck.
    static func resolve(job: InboxJobFile, decisions: [TriageDecision], deckFronts: Set<String>) -> Resolved {
        var byCard: [UUID: TriageDecision.Kind] = [:]
        var rejectedPrints = Set<String>()
        for d in decisions.sorted(by: { $0.t < $1.t }) {
            if d.job == job.id { byCard[d.card] = d.decision }
            if d.course == job.courseID {
                if d.decision == .rejected { rejectedPrints.insert(d.fingerprint) } else { rejectedPrints.remove(d.fingerprint) }
            }
        }
        var unclear: [Int: [String]] = [:]
        for u in job.report.unclear { if let i = u.cardIndex { unclear[i, default: []].append(u.reading) } }
        let entries = job.cards.enumerated().map { index, card -> Entry in
            let print = fingerprint(front: card.front)
            let status: Status
            if let decided = byCard[card.id] {
                status = decided == .accepted ? .accepted : .rejected
            } else if rejectedPrints.contains(print) {
                status = .previouslyRejected
            } else {
                status = .pending
            }
            return Entry(card: card, index: index, status: status, duplicate: deckFronts.contains(print),
                         unclearReadings: unclear[index] ?? [])
        }
        return Resolved(entries: entries)
    }

    /// Number of cards still waiting for a decision over all jobs (the sidebar badge).
    static func pendingCount(jobs: [InboxJobFile], decisions: [TriageDecision]) -> Int {
        jobs.reduce(0) { $0 + resolve(job: $1, decisions: decisions, deckFronts: []).pending.count }
    }

    // MARK: Accepting

    /// The deck card for an accepted proposal. Same id as the proposal (so two installs accepting the same card merge into one),
    /// no review entries yet (so the derived FSRS state is "new"), and `origin` records Claude and the job.
    static func makeDeckCard(_ proposal: InboxCard, job: InboxJobFile, anchor: Anchor?, now: Date = Date()) -> Card {
        var card = Card(id: proposal.id, courseID: job.courseID, front: proposal.front, back: proposal.back,
                        label: proposal.label, origin: CardOrigin(kind: .claude, jobID: job.id), createdAt: now, updatedAt: now)
        card.lecture = proposal.lecture
        card.sourcePage = proposal.source?.page
        card.tags = proposal.tags
        card.source = anchor
        return card
    }

    static func decision(_ kind: TriageDecision.Kind, card: InboxCard, job: InboxJobFile, installID: String, now: Date = Date()) -> TriageDecision {
        TriageDecision(job: job.id, card: card.id, course: job.courseID, fingerprint: fingerprint(front: card.front),
                       decision: kind, t: now, install: installID)
    }

    // MARK: Source links

    /// Finds the document a card's source path points at. `source` is relative to the course folder
    /// ("Lecture notes/LA notes.pdf"); `candidates` are (id, file name) pairs of the course's documents.
    /// Matches the full file name first, then ignoring case and the extension.
    static func matchDocument(path: String, candidates: [(id: UUID, fileName: String)]) -> UUID? {
        let name = (path as NSString).lastPathComponent
        if let exact = candidates.first(where: { $0.fileName == name }) { return exact.id }
        func stem(_ s: String) -> String { ((s as NSString).deletingPathExtension).lowercased() }
        let wanted = stem(name)
        return candidates.first(where: { stem($0.fileName) == wanted })?.id
    }

    /// The server's page numbers are 1-based; nil when out of range.
    static func pageIndex(forServerPage page: Int?, pageCount: Int) -> Int? {
        guard let page, page >= 1, page <= pageCount else { return nil }
        return page - 1
    }

    // MARK: Building a stored job from the server's job

    /// Turns a finished `generate_cards` job into the file stored under `Inbox/jobs/`.
    static func makeJobFile(from job: VPSJob, pending: PendingJob, installID: String, now: Date = Date()) throws -> InboxJobFile {
        let result = try job.decodeResult(VPSGenerateCardsResult.self)
        let cards = try result.cards.map { try $0.decode(InboxCard.self) }
        let report = (try? result.report?.decode(InboxReport.self)) ?? InboxReport()
        return InboxJobFile(id: job.id, courseID: pending.courseID, courseName: pending.courseName, title: pending.title,
                            options: pending.options, createdAt: pending.submittedAt, finishedAt: job.finishedAt ?? now,
                            cards: cards, report: report, checksPassed: job.checks?.passed, installID: installID)
    }

    /// The request for a generation: whole course by default, or the chosen lectures and documents.
    static func request(course: UUID, options: InboxJobOptions, existingCardFronts: [String] = []) -> VPSJobRequest {
        let instructions = options.instructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        let lectures = options.lectures?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .generateCards(courseId: course.uuidString,
                              lectures: (lectures ?? "").isEmpty ? nil : lectures,
                              documents: (options.documents ?? []).isEmpty ? nil : options.documents,
                              instructions: (instructions ?? "").isEmpty ? nil : instructions,
                              lectureNumber: options.lectureNumber, lectureTitle: options.lectureTitle,
                              pageStart: options.pageStart, pageEnd: options.pageEnd,
                              existingCardFronts: existingCardFronts)
    }

    /// "13-16", "13–16", "13", "1,3,5-7" → the form the server takes; nil if it isn't a lecture range.
    static func normaliseLectures(_ text: String) -> String? {
        let cleaned = text.replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: " ", with: "")
        guard !cleaned.isEmpty else { return nil }
        for part in cleaned.split(separator: ",", omittingEmptySubsequences: false) {
            let bounds = part.split(separator: "-", omittingEmptySubsequences: false)
            guard bounds.count == 1 || bounds.count == 2, bounds.allSatisfy({ Int($0) != nil }) else { return nil }
            if bounds.count == 2, let a = Int(bounds[0]), let b = Int(bounds[1]), a > b { return nil }
        }
        return cleaned
    }
}

/// Whether "Make cards with Claude" can run right now, in terms the UI can show.
enum AIReadiness: Equatable, Sendable {
    case unknown
    case checking
    case ready(model: String?)
    case notConfigured
    case offline(String)
    case unauthorized
    case claudeSignedOut
    /// Library or card guidelines aren't on the server yet.
    case needsBackup(String)
    case failed(String)

    var isReady: Bool { if case .ready = self { return true } else { return false } }

    /// Short headline and advice for banners.
    var message: String? {
        switch self {
        case .unknown, .checking, .ready: return nil
        case .notConfigured: return VPSError.notConfigured.userMessage
        case .offline(let m), .failed(let m): return m
        case .unauthorized: return VPSError.unauthorized("").userMessage
        case .claudeSignedOut: return VPSError.server(status: 0, code: "claude_auth", message: "").userMessage
        case .needsBackup(let m): return m
        }
    }

    static func from(status: VPSStatus) -> AIReadiness {
        if !(status.claude?.available ?? false) { return .claudeSignedOut }
        if !(status.library ?? false) {
            return .needsBackup("Your library hasn't reached the server yet. Run “Back up to server now” in Settings › Server, then try again.")
        }
        if !(status.guidelines ?? false) {
            return .needsBackup("Your card guidelines (AI/card-guidelines.md in the library folder) aren't on the server yet. Add the file, then run “Back up to server now”.")
        }
        return .ready(model: status.claude?.model)
    }

    static func from(error: Error) -> AIReadiness {
        let e = VPSError.from(error)
        switch e {
        case .notConfigured, .invalidURL: return .notConfigured
        case .offline, .timeout, .insecureConnection: return .offline(e.userMessage)
        case .unauthorized: return .unauthorized
        case .server(_, let code, _) where code == "claude_auth": return .claudeSignedOut
        case .server(_, let code, let message) where ["library_not_mirrored", "course_not_mirrored", "guidelines_missing"].contains(code):
            return .needsBackup(VPSError.server(status: 409, code: code, message: message).userMessage)
        default: return .failed(e.userMessage)
        }
    }
}
