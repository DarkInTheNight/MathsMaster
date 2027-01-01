import Foundation

/// Input snapshot of one Example Sheet or Past Paper for the Mastery Grid (Foundation-only for Core unit tests).
struct MasteryDocumentInput: Hashable, Sendable {
    var documentID: UUID
    var courseID: UUID
    var courseName: String
    var kind: DocumentKind
    var title: String
    var updatedAt: Date
    var sheet: ExampleSheetInfo?
    var pastPaperMeta: PastPaperMeta?
}

/// One attempted (or graded/stuck) question row in the Mastery Grid.
struct MasteryQuestionItem: Identifiable, Hashable, Sendable {
    var documentID: UUID
    var courseID: UUID
    var courseName: String
    var documentKind: DocumentKind
    var documentTitle: String
    var badgeText: String?
    var questionNumber: Int
    var questionLabel: String
    var status: QuestionStatus
    var grade: TriposGrade?
    var elapsedSeconds: Int
    var attempts: Int
    var updatedAt: Date

    var id: String { "\(documentID.uuidString)-q\(questionNumber)" }

    /// 0.0 (stuck) to 1.0 (α / done), used for mastery score & trend line.
    var masteryWeight: Double {
        if let grade {
            switch grade {
            case .alpha: return 1.0
            case .beta: return 0.72
            case .partial: return 0.42
            case .stuck: return 0.12
            }
        }
        switch status {
        case .done: return 0.92
        case .attempted: return 0.50
        case .stuck: return 0.12
        case .notStarted: return 0.0
        }
    }

    var isMastered: Bool {
        if let grade { return grade == .alpha }
        return status == .done
    }

    var isStuck: Bool {
        grade == .stuck || status == .stuck
    }
}

/// Per-course rollup shown as one section/card in the Mastery Grid.
struct MasteryCourseGroup: Identifiable, Hashable, Sendable {
    var courseID: UUID
    var courseName: String
    var items: [MasteryQuestionItem]

    var id: UUID { courseID }
    var totalAttempted: Int { items.count }
    var alphaCount: Int { items.filter { $0.grade == .alpha }.count }
    var betaCount: Int { items.filter { $0.grade == .beta }.count }
    var doneCount: Int { items.filter { $0.status == .done || $0.grade == .alpha }.count }
    var stuckCount: Int { items.filter(\.isStuck).count }

    var averageMastery: Double {
        guard !items.isEmpty else { return 0 }
        return items.reduce(0.0) { $0 + $1.masteryWeight } / Double(items.count)
    }
}

/// One time bucket for the Mastery Grid's trend-over-time sparkline.
struct MasteryTrendPoint: Identifiable, Hashable, Sendable {
    var id: String
    var label: String
    var date: Date
    var averageMastery: Double
    var questionCount: Int
    var masteredCount: Int
}

/// Complete computed state for the Mastery Grid tab.
struct MasteryGridSnapshot: Hashable, Sendable {
    var groups: [MasteryCourseGroup]
    var allItems: [MasteryQuestionItem]
    var trend: [MasteryTrendPoint]

    var totalQuestions: Int { allItems.count }
    var alphaCount: Int { allItems.filter { $0.grade == .alpha }.count }
    var betaCount: Int { allItems.filter { $0.grade == .beta }.count }
    var doneCount: Int { allItems.filter { $0.status == .done || $0.grade == .alpha }.count }
    var stuckCount: Int { allItems.filter(\.isStuck).count }
    var totalElapsedSeconds: Int { allItems.reduce(0) { $0 + $1.elapsedSeconds } }

    var overallMastery: Double {
        guard !allItems.isEmpty else { return 0 }
        return allItems.reduce(0.0) { $0 + $1.masteryWeight } / Double(allItems.count)
    }
}

enum MasteryGridBuilder {
    /// Aggregates attempted Example Sheet & Past Paper questions across courses into a `MasteryGridSnapshot`.
    static func build(
        documents: [MasteryDocumentInput],
        courseFilter: UUID? = nil,
        courseRank: [UUID: Int] = [:],
        calendar: Calendar = .current
    ) -> MasteryGridSnapshot {
        var items: [MasteryQuestionItem] = []

        for doc in documents where doc.kind.isQuestionDocument {
            if let courseFilter, doc.courseID != courseFilter { continue }
            let sheetQuestions = doc.sheet?.questions ?? []
            let byNum = Dictionary(sheetQuestions.map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
            var numbers = Set(sheetQuestions.map(\.number))
            if let meta = doc.pastPaperMeta {
                numbers.formUnion(meta.gradeByQuestion.keys)
                numbers.formUnion(meta.elapsedSecondsByQuestion.keys)
            }

            for num in numbers.sorted() {
                let q = byNum[num]
                let status = q?.status ?? .notStarted
                let grade = doc.pastPaperMeta?.grade(for: num)
                let elapsed = doc.pastPaperMeta?.elapsedSeconds(for: num) ?? 0
                let isAttempted = status != .notStarted || grade != nil || elapsed > 0
                guard isAttempted else { continue }

                // Estimate attempt count: 1 baseline attempt + extra signal if both timed & graded or retried.
                let attempts = max(1, (elapsed >= 1800 ? 2 : 1))
                let label = q?.displayTitle ?? "Q\(num)"
                items.append(MasteryQuestionItem(
                    documentID: doc.documentID,
                    courseID: doc.courseID,
                    courseName: doc.courseName,
                    documentKind: doc.kind,
                    documentTitle: doc.title,
                    badgeText: doc.pastPaperMeta?.badgeText,
                    questionNumber: num,
                    questionLabel: label,
                    status: status,
                    grade: grade,
                    elapsedSeconds: elapsed,
                    attempts: attempts,
                    updatedAt: doc.updatedAt
                ))
            }
        }

        items.sort { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            if lhs.documentTitle != rhs.documentTitle {
                return lhs.documentTitle.localizedStandardCompare(rhs.documentTitle) == .orderedAscending
            }
            return lhs.questionNumber < rhs.questionNumber
        }

        let groupedDict = Dictionary(grouping: items, by: \.courseID)
        let groups: [MasteryCourseGroup] = groupedDict.values.compactMap { list -> MasteryCourseGroup? in
            guard let first = list.first else { return nil }
            let sortedList = list.sorted { a, b in
                if a.documentKind != b.documentKind {
                    return a.documentKind == .pastPaper
                }
                if a.documentTitle != b.documentTitle {
                    return a.documentTitle.localizedStandardCompare(b.documentTitle) == .orderedAscending
                }
                return a.questionNumber < b.questionNumber
            }
            return MasteryCourseGroup(courseID: first.courseID, courseName: first.courseName, items: sortedList)
        }
        .sorted { lhs, rhs in
            let lr = courseRank[lhs.courseID] ?? Int.max
            let rr = courseRank[rhs.courseID] ?? Int.max
            if lr != rr { return lr < rr }
            return lhs.courseName.localizedStandardCompare(rhs.courseName) == .orderedAscending
        }

        let trend = computeTrend(from: items, calendar: calendar)
        return MasteryGridSnapshot(groups: groups, allItems: items, trend: trend)
    }

    private static func computeTrend(from items: [MasteryQuestionItem], calendar: Calendar) -> [MasteryTrendPoint] {
        guard !items.isEmpty else { return [] }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.dateFormat = "d MMM"

        // Bucket by ISO week start so the trend shows mastery progression cleanly over term/revision weeks.
        var buckets: [Date: [MasteryQuestionItem]] = [:]
        for item in items {
            let comps = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: item.updatedAt)
            let weekStart = calendar.date(from: comps) ?? calendar.startOfDay(for: item.updatedAt)
            buckets[weekStart, default: []].append(item)
        }

        return buckets.keys.sorted().suffix(8).map { weekStart in
            let list = buckets[weekStart] ?? []
            let avg = list.isEmpty ? 0 : list.reduce(0.0) { $0 + $1.masteryWeight } / Double(list.count)
            let mastered = list.filter(\.isMastered).count
            let key = "\(Int(weekStart.timeIntervalSince1970))"
            return MasteryTrendPoint(
                id: key,
                label: formatter.string(from: weekStart),
                date: weekStart,
                averageMastery: avg,
                questionCount: list.count,
                masteredCount: mastered
            )
        }
    }
}
