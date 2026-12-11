import Foundation

/// Lifecycle status of a recurring mathematical weakness tracked by the AI Coaching engine (#8).
enum WeaknessStatus: String, Codable, CaseIterable, Hashable, Sendable {
    case active
    case improving
    case resolved

    var displayName: String {
        switch self {
        case .active: return "Active"
        case .improving: return "Improving"
        case .resolved: return "Resolved"
        }
    }

    var symbol: String {
        switch self {
        case .active: return "exclamationmark.triangle.fill"
        case .improving: return "chart.line.uptrend.xyaxis"
        case .resolved: return "checkmark.seal.fill"
        }
    }

    var sortOrder: Int {
        switch self {
        case .active: return 0
        case .improving: return 1
        case .resolved: return 2
        }
    }
}

/// Target difficulty for `POST /v1/coaching/blind-practice`.
enum PracticeDifficulty: String, Codable, CaseIterable, Hashable, Sendable {
    case standard = "standard"
    case triposRider = "tripos_rider"

    var displayName: String {
        switch self {
        case .standard: return "Standard"
        case .triposRider: return "Tripos Rider"
        }
    }

    var subtitle: String {
        switch self {
        case .standard: return "Part IB supervision / Section I–II level"
        case .triposRider: return "Subtle Section II rider with edge cases"
        }
    }
}

/// One blind practice attempt recorded against a tracked weakness.
struct PracticeAttemptRecord: Codable, Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var practiceId: String?
    var at: Date
    /// `"correct"`, `"minor_issues"`, or `"incorrect"`.
    var verdict: String
    var questionSnippet: String
    var resolved: Bool

    init(
        id: UUID = UUID(),
        practiceId: String? = nil,
        at: Date = Date(),
        verdict: String,
        questionSnippet: String,
        resolved: Bool
    ) {
        self.id = id
        self.practiceId = practiceId
        self.at = at
        self.verdict = verdict
        self.questionSnippet = questionSnippet
        self.resolved = resolved
    }

    enum CodingKeys: String, CodingKey {
        case id, practiceId, at, verdict, questionSnippet, resolved
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        practiceId = try? c.decodeIfPresent(String.self, forKey: .practiceId)
        at = (try? c.decodeIfPresent(Date.self, forKey: .at)) ?? Date(timeIntervalSince1970: 0)
        verdict = (try? c.decodeIfPresent(String.self, forKey: .verdict)) ?? "minor_issues"
        questionSnippet = (try? c.decodeIfPresent(String.self, forKey: .questionSnippet)) ?? ""
        resolved = (try? c.decodeIfPresent(Bool.self, forKey: .resolved)) ?? false
    }
}

/// One recurring mathematical weakness persisted in `<libraryRoot>/AI/coaching-profile.json`.
struct WeaknessItem: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var courseID: UUID
    var category: String
    var concept: String
    var summary: String
    var count: Int
    var status: WeaknessStatus
    var firstSeenAt: Date
    var lastSeenAt: Date
    var practiceHistory: [PracticeAttemptRecord]

    init(
        id: String = "w-\(UUID().uuidString.prefix(8).lowercased())",
        courseID: UUID,
        category: String,
        concept: String,
        summary: String,
        count: Int = 1,
        status: WeaknessStatus = .active,
        firstSeenAt: Date = Date(),
        lastSeenAt: Date? = nil,
        practiceHistory: [PracticeAttemptRecord] = []
    ) {
        self.id = id
        self.courseID = courseID
        self.category = category
        self.concept = concept
        self.summary = summary
        self.count = max(1, count)
        self.status = status
        self.firstSeenAt = firstSeenAt
        self.lastSeenAt = lastSeenAt ?? firstSeenAt
        self.practiceHistory = practiceHistory
    }

    enum CodingKeys: String, CodingKey {
        case id, courseID, category, concept, summary, count, status, firstSeenAt, lastSeenAt, practiceHistory
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? "w-\(UUID().uuidString.prefix(8).lowercased())"
        courseID = try c.decode(UUID.self, forKey: .courseID)
        category = (try? c.decodeIfPresent(String.self, forKey: .category)) ?? "general"
        concept = (try? c.decodeIfPresent(String.self, forKey: .concept)) ?? "Concept"
        summary = (try? c.decodeIfPresent(String.self, forKey: .summary)) ?? ""
        count = max(1, (try? c.decodeIfPresent(Int.self, forKey: .count)) ?? 1)
        status = (try? c.decodeIfPresent(WeaknessStatus.self, forKey: .status)) ?? .active
        let first = (try? c.decodeIfPresent(Date.self, forKey: .firstSeenAt)) ?? Date(timeIntervalSince1970: 0)
        firstSeenAt = first
        lastSeenAt = (try? c.decodeIfPresent(Date.self, forKey: .lastSeenAt)) ?? first
        practiceHistory = (try? c.decodeIfPresent([PracticeAttemptRecord].self, forKey: .practiceHistory)) ?? []
    }

    /// Readable label for snake_case server categories (e.g. `missing_hypothesis` → `Missing Hypothesis`).
    var formattedCategory: String {
        let cleaned = category
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "General" }
        return cleaned.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }.joined(separator: " ")
    }
}

/// Plain-file store payload saved at `<libraryRoot>/AI/coaching-profile.json`.
/// Pure value type so all deduplication, resolution, and conflict-merge logic is unit-tested in `MathsMasterCore`.
struct CoachingProfile: Codable, Hashable, Sendable {
    static let currentSchema = 1
    static let maxRecentSnippetsPerCourse = 30

    var schemaVersion: Int = CoachingProfile.currentSchema
    var weaknesses: [WeaknessItem] = []
    /// Keyed by `courseID.uuidString` so JSON keys stay clean and deterministic.
    var recentQuestionSnippetsByCourse: [String: [String]] = [:]
    var updatedAt: Date = Date()

    init(
        schemaVersion: Int = CoachingProfile.currentSchema,
        weaknesses: [WeaknessItem] = [],
        recentQuestionSnippetsByCourse: [String: [String]] = [:],
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.weaknesses = weaknesses
        self.recentQuestionSnippetsByCourse = recentQuestionSnippetsByCourse
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, weaknesses, recentQuestionSnippetsByCourse, updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? CoachingProfile.currentSchema
        weaknesses = (try? c.decodeIfPresent([WeaknessItem].self, forKey: .weaknesses)) ?? []
        recentQuestionSnippetsByCourse = (try? c.decodeIfPresent([String: [String]].self, forKey: .recentQuestionSnippetsByCourse)) ?? [:]
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date(timeIntervalSince1970: 0)
    }

    // MARK: Normalization & Deduplication

    /// Canonical deduplication key for a weakness within a course: folds case, underscores, hyphens, and whitespace.
    static func deduplicationKey(courseID: UUID, category: String, concept: String) -> String {
        "\(courseID.uuidString.lowercased())|\(normalizeToken(category))|\(normalizeToken(concept))"
    }

    private static func normalizeToken(_ raw: String) -> String {
        let folded = raw
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "–", with: " ")
            .replacingOccurrences(of: "—", with: " ")
        let words = folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return words.joined(separator: " ")
    }

    /// Records weaknesses returned by `check_attempt` or `evaluate-practice`, deduplicating against existing
    /// entries for the same course (incrementing `count` and reopening `.resolved` weaknesses if they recur).
    @discardableResult
    mutating func recordDetectedWeaknesses(
        _ detected: [VPSDetectedWeakness],
        courseID: UUID,
        at now: Date = Date()
    ) -> [WeaknessItem] {
        var affected: [WeaknessItem] = []
        var changed = false

        for item in detected {
            let category = item.category.trimmingCharacters(in: .whitespacesAndNewlines)
            let concept = item.concept.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !category.isEmpty, !concept.isEmpty, !summary.isEmpty else { continue }

            let key = Self.deduplicationKey(courseID: courseID, category: category, concept: concept)
            if let idx = weaknesses.firstIndex(where: {
                Self.deduplicationKey(courseID: $0.courseID, category: $0.category, concept: $0.concept) == key
            }) {
                weaknesses[idx].count += 1
                weaknesses[idx].lastSeenAt = max(weaknesses[idx].lastSeenAt, now)
                if summary.count >= weaknesses[idx].summary.count || weaknesses[idx].summary.isEmpty {
                    weaknesses[idx].summary = summary
                }
                // Recurring mistake reopens a resolved or improving weakness.
                weaknesses[idx].status = .active
                affected.append(weaknesses[idx])
                changed = true
            } else {
                let created = WeaknessItem(
                    id: "w-\(UUID().uuidString.prefix(8).lowercased())",
                    courseID: courseID,
                    category: String(category.prefix(100)),
                    concept: String(concept.prefix(200)),
                    summary: String(summary.prefix(1000)),
                    count: 1,
                    status: .active,
                    firstSeenAt: now,
                    lastSeenAt: now,
                    practiceHistory: []
                )
                weaknesses.append(created)
                affected.append(created)
                changed = true
            }
        }

        if changed {
            updatedAt = now
        }
        return affected
    }

    /// Applies the result of `POST /v1/coaching/evaluate-practice`:
    /// - Records a compact snippet so future blind practice questions avoid repeating this question.
    /// - Appends `PracticeAttemptRecord` to each targeted weakness and marks conquered IDs as `.resolved`
    ///   (or `.improving` on `minor_issues`).
    /// - Automatically records any `newWeaknesses` observed in the attempt.
    mutating func recordBlindPracticeEvaluation(
        courseID: UUID,
        practiceId: String?,
        questionMarkdown: String,
        targetWeaknessIds: [String],
        evaluation: VPSEvaluatePracticeResponse,
        at now: Date = Date()
    ) {
        let snippet = CardText.plainPreview(questionMarkdown, limit: 220)
        appendRecentSnippet(snippet, for: courseID)

        let verdict = evaluation.verdict.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolvedSet: Set<String> = verdict == "incorrect" ? [] : Set(evaluation.resolvedWeaknessIds)

        for targetID in targetWeaknessIds {
            guard let idx = weaknesses.firstIndex(where: { $0.id == targetID }) else { continue }
            let isResolved = resolvedSet.contains(targetID)
            let record = PracticeAttemptRecord(
                id: UUID(),
                practiceId: practiceId,
                at: now,
                verdict: verdict,
                questionSnippet: snippet,
                resolved: isResolved
            )
            weaknesses[idx].practiceHistory.append(record)
            weaknesses[idx].lastSeenAt = max(weaknesses[idx].lastSeenAt, now)

            if isResolved {
                weaknesses[idx].status = .resolved
            } else if verdict == "minor_issues" {
                if weaknesses[idx].status == .active {
                    weaknesses[idx].status = .improving
                }
            } else if verdict == "incorrect" {
                weaknesses[idx].status = .active
            }
        }

        if !evaluation.newWeaknesses.isEmpty {
            _ = recordDetectedWeaknesses(evaluation.newWeaknesses, courseID: courseID, at: now)
        }
        updatedAt = now
    }

    mutating func appendRecentSnippet(_ snippet: String, for courseID: UUID) {
        let clean = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let key = courseID.uuidString
        var list = recentQuestionSnippetsByCourse[key] ?? []
        list.removeAll { $0 == clean }
        list.insert(String(clean.prefix(280)), at: 0)
        if list.count > Self.maxRecentSnippetsPerCourse {
            list = Array(list.prefix(Self.maxRecentSnippetsPerCourse))
        }
        recentQuestionSnippetsByCourse[key] = list
    }

    mutating func setStatus(_ status: WeaknessStatus, for id: String, at now: Date = Date()) {
        guard let idx = weaknesses.firstIndex(where: { $0.id == id }) else { return }
        weaknesses[idx].status = status
        weaknesses[idx].lastSeenAt = max(weaknesses[idx].lastSeenAt, now)
        updatedAt = now
    }

    mutating func removeWeakness(id: String, at now: Date = Date()) {
        let before = weaknesses.count
        weaknesses.removeAll { $0.id == id }
        if weaknesses.count != before {
            updatedAt = now
        }
    }

    // MARK: Queries

    func recentSnippets(for courseID: UUID) -> [String] {
        recentQuestionSnippetsByCourse[courseID.uuidString] ?? []
    }

    func weaknesses(for courseID: UUID? = nil, status: WeaknessStatus? = nil) -> [WeaknessItem] {
        weaknesses.filter { item in
            if let courseID, item.courseID != courseID { return false }
            if let status, item.status != status { return false }
            return true
        }
        .sorted { lhs, rhs in
            if lhs.status.sortOrder != rhs.status.sortOrder {
                return lhs.status.sortOrder < rhs.status.sortOrder
            }
            if lhs.count != rhs.count {
                return lhs.count > rhs.count
            }
            return lhs.lastSeenAt > rhs.lastSeenAt
        }
    }

    /// Weaknesses eligible for blind practice targeting (`.active` and `.improving`), highest priority first.
    func targetableWeaknesses(for courseID: UUID) -> [WeaknessItem] {
        weaknesses.filter { $0.courseID == courseID && $0.status != .resolved }
            .sorted { lhs, rhs in
                if lhs.status.sortOrder != rhs.status.sortOrder {
                    return lhs.status.sortOrder < rhs.status.sortOrder
                }
                if lhs.count != rhs.count {
                    return lhs.count > rhs.count
                }
                return lhs.lastSeenAt > rhs.lastSeenAt
            }
    }

    var activeCount: Int {
        weaknesses.filter { $0.status == .active }.count
    }

    var improvingCount: Int {
        weaknesses.filter { $0.status == .improving }.count
    }

    var resolvedCount: Int {
        weaknesses.filter { $0.status == .resolved }.count
    }

    // MARK: Conflict-safe merge (iCloud Drive)

    static func merge(_ a: CoachingProfile, _ b: CoachingProfile) -> CoachingProfile {
        let aIsNewer = a.updatedAt >= b.updatedAt
        let newer = aIsNewer ? a : b
        let older = aIsNewer ? b : a

        var byKey: [String: WeaknessItem] = [:]
        var keyOrder: [String] = []

        func ingest(_ items: [WeaknessItem]) {
            for item in items {
                let key = deduplicationKey(courseID: item.courseID, category: item.category, concept: item.concept)
                if var existing = byKey[key] {
                    existing.count = max(existing.count, item.count)
                    existing.firstSeenAt = min(existing.firstSeenAt, item.firstSeenAt)
                    if item.lastSeenAt > existing.lastSeenAt {
                        existing.lastSeenAt = item.lastSeenAt
                        existing.status = item.status
                        if !item.summary.isEmpty { existing.summary = item.summary }
                    }
                    var historyByID = Dictionary(existing.practiceHistory.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
                    for rec in item.practiceHistory where historyByID[rec.id] == nil {
                        historyByID[rec.id] = rec
                    }
                    existing.practiceHistory = historyByID.values.sorted { $0.at < $1.at }
                    byKey[key] = existing
                } else {
                    byKey[key] = item
                    keyOrder.append(key)
                }
            }
        }

        ingest(newer.weaknesses)
        ingest(older.weaknesses)

        var mergedSnippets = older.recentQuestionSnippetsByCourse
        for (courseKey, snippets) in newer.recentQuestionSnippetsByCourse {
            var seen = Set<String>()
            let combined = (snippets + (mergedSnippets[courseKey] ?? [])).filter { seen.insert($0).inserted }
            mergedSnippets[courseKey] = Array(combined.prefix(maxRecentSnippetsPerCourse))
        }

        return CoachingProfile(
            schemaVersion: max(a.schemaVersion, b.schemaVersion),
            weaknesses: keyOrder.compactMap { byKey[$0] },
            recentQuestionSnippetsByCourse: mergedSnippets,
            updatedAt: max(a.updatedAt, b.updatedAt)
        )
    }
}
