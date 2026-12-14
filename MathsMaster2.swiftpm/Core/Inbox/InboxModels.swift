import Foundation

// The Inbox: cards Claude proposed (design plan §4.5), kept as plain files in the library folder.
//
//   Inbox/jobs/<jobID>.json          the finished job: proposed cards + Claude's report. Written once, never edited,
//                                    so two app copies can't conflict (both write identical content).
//   Inbox/triage/<installID>.jsonl   accept / reject decisions, append-only, one file per app install.
//   Inbox/pending/<installID>.json   jobs this install submitted that haven't finished (so polling resumes after a relaunch).
//
// Foundation only (it is also built by the CI test package).

/// Where in the notes a card came from, as the server reports it: a path relative to the course folder and a 1-based page.
struct InboxSource: Codable, Hashable, Sendable {
    var document: String
    var page: Int?

    /// "LA notes.pdf · p. 61"
    var label: String {
        let name = (document as NSString).lastPathComponent
        if let page { return "\(name) · p. \(page)" }
        return name
    }
}

/// v0.25 server cards also carry `lectureNumber`.
private struct AltLectureKey: Decodable { var lectureNumber: Int? }

/// One card Claude proposed.
struct InboxCard: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var front: String
    var back: String
    var label: CardLabel = .other
    var lecture: Int?
    var tags: [String] = []
    var source: InboxSource?
    /// Problems the server's delivery checks found in this card (shown as warnings).
    var lint: [String] = []

    init(id: UUID = UUID(), front: String, back: String, label: CardLabel = .other, lecture: Int? = nil,
         tags: [String] = [], source: InboxSource? = nil, lint: [String] = []) {
        self.id = id; self.front = front; self.back = back; self.label = label
        self.lecture = lecture; self.tags = tags; self.source = source; self.lint = lint
    }

    enum CodingKeys: String, CodingKey { case id, front, back, label, lecture, tags, source, lint }

    /// Tolerant: the server may add fields, and a card without a usable UUID gets one (it is then stored, so it stays stable).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let uuid = try? c.decode(UUID.self, forKey: .id) { id = uuid } else { id = UUID() }
        front = (try? c.decodeIfPresent(String.self, forKey: .front)) ?? ""
        back = (try? c.decodeIfPresent(String.self, forKey: .back)) ?? ""
        label = (try? c.decodeIfPresent(CardLabel.self, forKey: .label)) ?? CardLabel.infer(fromFront: front)
        lecture = (try? c.decodeIfPresent(Int.self, forKey: .lecture)) ?? (try? AltLectureKey(from: decoder))?.lectureNumber
        tags = (try? c.decodeIfPresent([String].self, forKey: .tags)) ?? []
        source = try? c.decodeIfPresent(InboxSource.self, forKey: .source)
        let rawLint = (try? c.decodeIfPresent([JSONValue].self, forKey: .lint)) ?? []
        lint = rawLint.map { InboxCard.describe($0) }
    }

    /// A lint entry may be a plain string or an object with a message.
    static func describe(_ value: JSONValue) -> String {
        if let s = value.stringValue { return s }
        for key in ["message", "text", "problem"] { if let s = value[key]?.stringValue { return s } }
        return "Problem found by the server's checks"
    }
}

struct InboxPossibleError: Codable, Hashable, Sendable {
    var document: String?
    var page: Int?
    var text: String
}

struct InboxUnclear: Codable, Hashable, Sendable {
    var document: String?
    var page: Int?
    var reading: String
    /// Index into the job's `cards` that holds this reading.
    var cardIndex: Int?
}

/// Claude's report on a job (guidelines §8.3): what it did, errors it believes are in the notes, handwriting it couldn't read for sure.
struct InboxReport: Codable, Hashable, Sendable {
    var summary: String = ""
    var possibleErrors: [InboxPossibleError] = []
    var unclear: [InboxUnclear] = []
    var notDone: [String] = []

    init(summary: String = "", possibleErrors: [InboxPossibleError] = [], unclear: [InboxUnclear] = [], notDone: [String] = []) {
        self.summary = summary; self.possibleErrors = possibleErrors; self.unclear = unclear; self.notDone = notDone
    }

    enum CodingKeys: String, CodingKey { case summary, possibleErrors, unclear, notDone }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = (try? c.decodeIfPresent(String.self, forKey: .summary)) ?? ""
        possibleErrors = (try? c.decodeIfPresent([InboxPossibleError].self, forKey: .possibleErrors)) ?? []
        unclear = (try? c.decodeIfPresent([InboxUnclear].self, forKey: .unclear)) ?? []
        notDone = (try? c.decodeIfPresent([String].self, forKey: .notDone)) ?? []
    }

    var isEmpty: Bool { summary.isEmpty && possibleErrors.isEmpty && unclear.isEmpty && notDone.isEmpty }
}

/// What the user chose when asking for cards.
struct InboxJobOptions: Codable, Hashable, Sendable {
    /// "13-16"; nil = the whole course.
    var lectures: String?
    /// Paths relative to the course folder, e.g. "Lecture notes/LA notes.pdf"; nil/empty = everything.
    var documents: [String]?
    var instructions: String?
    /// v0.25 incremental generation: one lecture of the unified PDF (`page_start`/`page_end` are 1-indexed, inclusive).
    var lectureNumber: Int?
    var lectureTitle: String?
    var pageStart: Int?
    var pageEnd: Int?

    init(lectures: String? = nil, documents: [String]? = nil, instructions: String? = nil,
         lectureNumber: Int? = nil, lectureTitle: String? = nil, pageStart: Int? = nil, pageEnd: Int? = nil) {
        self.lectures = lectures; self.documents = documents; self.instructions = instructions
        self.lectureNumber = lectureNumber; self.lectureTitle = lectureTitle; self.pageStart = pageStart; self.pageEnd = pageEnd
    }

    var isWholeCourse: Bool { (lectures ?? "").isEmpty && (documents ?? []).isEmpty && pageStart == nil }

    /// "Lectures 13–16", "2 documents", "whole course"
    var summary: String {
        var parts: [String] = []
        if pageStart != nil {
            parts.append(lectureTitle ?? lectureNumber.map { "lecture \($0)" } ?? "selected pages")
        }
        if let lectures, !lectures.isEmpty { parts.append("lectures \(lectures.replacingOccurrences(of: "-", with: "–"))") }
        if let documents, !documents.isEmpty, pageStart == nil {
            parts.append(documents.count == 1 ? (documents[0] as NSString).lastPathComponent : "\(documents.count) documents")
        }
        return parts.isEmpty ? "whole course" : parts.joined(separator: ", ")
    }
}

/// `Inbox/jobs/<jobID>.json`
struct InboxJobFile: Codable, Hashable, Identifiable, Sendable {
    static let currentSchema = 1
    var schemaVersion: Int = InboxJobFile.currentSchema
    /// The server's job id.
    var id: String
    var courseID: UUID
    var courseName: String
    var title: String
    var options: InboxJobOptions
    var createdAt: Date
    var finishedAt: Date
    var cards: [InboxCard]
    var report: InboxReport
    /// False when the server's delivery checks still found problems after its fix rounds.
    var checksPassed: Bool?
    /// The install that submitted the job.
    var installID: String?
}

/// A job this install has submitted and is waiting for (or that failed).
struct PendingJob: Codable, Hashable, Identifiable, Sendable {
    enum State: String, Codable, Hashable, Sendable {
        /// Queued or running on the server: keep polling.
        case waiting
        case failed
        case cancelled
    }

    var id: String
    var courseID: UUID
    var courseName: String
    var title: String
    var options: InboxJobOptions
    var submittedAt: Date
    var state: State = .waiting
    /// Last progress line from the server ("Reading … pp. 55-61"), or a note such as "Not connected".
    var statusLine: String?
    var errorCode: String?
    var errorMessage: String?
    /// Page-reading progress of a scanned PDF ("24 of 66 pages read"), from the server.
    var scan: VPSScanProgress?

    var isActive: Bool { state == .waiting }
}

/// Title for a job: "Linear Algebra, lectures 13–16".
enum InboxTitle {
    static func make(courseName: String, options: InboxJobOptions) -> String {
        options.isWholeCourse ? "\(courseName), whole course" : "\(courseName), \(options.summary)"
    }
}

/// One decision in `Inbox/triage/<installID>.jsonl`.
struct TriageDecision: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable { case accepted, rejected }
    var job: String
    var card: UUID
    var course: UUID
    /// `InboxLogic.fingerprint(front:)`: lets a rejected card stay rejected when a later job proposes it again.
    var fingerprint: String
    var decision: Kind
    var t: Date
    var install: String
}
