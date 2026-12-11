import Foundation

/// Cambridge Tripos self-assessment grade for a past-paper question.
enum TriposGrade: String, Codable, CaseIterable, Hashable, Sendable {
    /// Full or near-full solution (Cambridge α).
    case alpha
    /// Solid partial solution (Cambridge β).
    case beta
    /// Partial progress made, needs another pass.
    case partial
    /// Stuck — priority for Easter revision.
    case stuck

    var shortLabel: String {
        switch self {
        case .alpha: return "α"
        case .beta: return "β"
        case .partial: return "Partial"
        case .stuck: return "Stuck"
        }
    }

    var displayName: String {
        switch self {
        case .alpha: return "α Alpha"
        case .beta: return "β Beta"
        case .partial: return "Partial"
        case .stuck: return "Stuck"
        }
    }

    /// True when the question should surface in revision queues (anything short of an α).
    var needsRevision: Bool {
        self != .alpha
    }

    var symbol: String {
        switch self {
        case .alpha: return "checkmark.seal.fill"
        case .beta: return "circle.lefthalf.filled"
        case .partial: return "ellipsis.circle"
        case .stuck: return "flag.fill"
        }
    }
}

/// Optional metadata & revision tracking attached to `.pastPaper` documents.
/// Backward-compatible: all fields are optional or default-empty when decoding older manifests.
struct PastPaperMeta: Codable, Hashable, Sendable {
    /// Exam year (e.g. `2024`).
    var year: Int?
    /// Paper label (e.g. `"Paper 2"`).
    var paper: String?
    /// Section label (e.g. `"Section I"` / `"Section II"`).
    var section: String?
    /// Timed practice duration per question number, in whole seconds.
    var elapsedSecondsByQuestion: [Int: Int] = [:]
    /// Cambridge Tripos revision self-rating per question number.
    var gradeByQuestion: [Int: TriposGrade] = [:]

    init(
        year: Int? = nil,
        paper: String? = nil,
        section: String? = nil,
        elapsedSecondsByQuestion: [Int: Int] = [:],
        gradeByQuestion: [Int: TriposGrade] = [:]
    ) {
        self.year = year
        self.paper = Self.cleanedText(paper)
        self.section = Self.cleanedText(section)
        self.elapsedSecondsByQuestion = elapsedSecondsByQuestion.filter { $0.value > 0 }
        self.gradeByQuestion = gradeByQuestion
    }

    enum CodingKeys: String, CodingKey {
        case year, paper, section, elapsedSecondsByQuestion, gradeByQuestion
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        year = try c.decodeIfPresent(Int.self, forKey: .year)
        paper = Self.cleanedText(try c.decodeIfPresent(String.self, forKey: .paper))
        section = Self.cleanedText(try c.decodeIfPresent(String.self, forKey: .section))
        elapsedSecondsByQuestion = try c.decodeIfPresent([Int: Int].self, forKey: .elapsedSecondsByQuestion) ?? [:]
        gradeByQuestion = try c.decodeIfPresent([Int: TriposGrade].self, forKey: .gradeByQuestion) ?? [:]
    }

    // MARK: Accessors & mutations

    func elapsedSeconds(for question: Int) -> Int {
        max(0, elapsedSecondsByQuestion[question] ?? 0)
    }

    mutating func setElapsedSeconds(_ seconds: Int, for question: Int) {
        if seconds <= 0 {
            elapsedSecondsByQuestion.removeValue(forKey: question)
        } else {
            elapsedSecondsByQuestion[question] = seconds
        }
    }

    func grade(for question: Int) -> TriposGrade? {
        gradeByQuestion[question]
    }

    mutating func setGrade(_ grade: TriposGrade?, for question: Int) {
        if let grade {
            gradeByQuestion[question] = grade
        } else {
            gradeByQuestion.removeValue(forKey: question)
        }
    }

    var totalElapsedSeconds: Int {
        elapsedSecondsByQuestion.values.reduce(0) { $0 + max(0, $1) }
    }

    func count(of grade: TriposGrade) -> Int {
        gradeByQuestion.values.filter { $0 == grade }.count
    }

    var alphaCount: Int { count(of: .alpha) }
    var betaCount: Int { count(of: .beta) }
    var partialCount: Int { count(of: .partial) }
    var stuckGradeCount: Int { count(of: .stuck) }

    /// Concise metadata badge (e.g. `"2024 · Paper 2"` or `"2024 · Paper 2 · Section II"`).
    var badgeText: String? {
        let parts = [
            year.map(String.init),
            Self.cleanedText(paper),
            Self.cleanedText(section)
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Compact Tripos grade tally (e.g. `"2α 1β"`, or `"1α 1β · 1 stuck"`).
    var gradeSummary: String? {
        var greek: [String] = []
        if alphaCount > 0 { greek.append("\(alphaCount)α") }
        if betaCount > 0 { greek.append("\(betaCount)β") }
        var extra: [String] = []
        if !greek.isEmpty { extra.append(greek.joined(separator: " ")) }
        if partialCount > 0 { extra.append("\(partialCount) partial") }
        if stuckGradeCount > 0 { extra.append("\(stuckGradeCount) stuck") }
        return extra.isEmpty ? nil : extra.joined(separator: " · ")
    }

    /// Remaps question keys simultaneously (for question reordering / insertion).
    mutating func remapQuestions(_ map: (Int) -> Int) {
        var newElapsed: [Int: Int] = [:]
        for (q, secs) in elapsedSecondsByQuestion where secs > 0 {
            let target = map(q)
            newElapsed[target, default: 0] += secs
        }
        elapsedSecondsByQuestion = newElapsed

        var newGrades: [Int: TriposGrade] = [:]
        for (q, grade) in gradeByQuestion {
            let target = map(q)
            if newGrades[target] == nil {
                newGrades[target] = grade
            }
        }
        gradeByQuestion = newGrades
    }

    /// Merges a deleted question's timer into `target` (or drops it if `target == nil`).
    mutating func removeQuestion(_ number: Int, mergingInto target: Int? = nil) {
        if let secs = elapsedSecondsByQuestion.removeValue(forKey: number), secs > 0, let target {
            elapsedSecondsByQuestion[target, default: 0] += secs
        }
        if let grade = gradeByQuestion.removeValue(forKey: number), let target, gradeByQuestion[target] == nil {
            gradeByQuestion[target] = grade
        }
    }

    // MARK: Formatting

    /// Timer pill string: `"05:42"` (or `"1:05:42"` once ≥ 1 hour).
    static func formatTimer(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let seconds = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    /// Compact practice duration for lists/badges (e.g. `"45s"`, `"12m"`, `"1h 25m"`). Nil when 0.
    static func formatCompactDuration(_ totalSeconds: Int) -> String? {
        let clamped = max(0, totalSeconds)
        guard clamped > 0 else { return nil }
        if clamped < 60 { return "\(clamped)s" }
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }

    // MARK: Smart Cambridge Tripos filename parser

    /// Extracts year, paper, and section from common Cambridge Tripos past-paper PDF filenames
    /// (e.g. `2024_Paper2.pdf`, `IB_2023_P1.pdf`, `2022 Paper 3 Q14.pdf`, `Part_IB_2024_Paper_4_Section_II.pdf`).
    static func parse(fromFilename filename: String) -> PastPaperMeta {
        let stem = LibraryLayout.stripExtension((filename as NSString).lastPathComponent)
        return PastPaperMeta(
            year: parseYear(in: stem),
            paper: parsePaper(in: stem),
            section: parseSection(in: stem)
        )
    }

    private static func parseYear(in text: String) -> Int? {
        let pattern = #"(?:^|[^0-9])((?:19|20)\d{2})(?:[^0-9]|$)"#
        guard let match = firstCapture(pattern: pattern, in: text),
              let y = Int(match), (1950...2099).contains(y) else { return nil }
        return y
    }

    private static func parsePaper(in text: String) -> String? {
        // Explicit "Paper 2", "paper_3", "Paper-IV"
        let explicitPattern = #"(?i)(?:^|[^A-Za-z])paper[\s_\-]*(IV|III|II|I|[1-9]\d?)(?:$|[^A-Za-z0-9])"#
        if let raw = firstCapture(pattern: explicitPattern, in: text),
           let num = parseSmallNumberOrRoman(raw) {
            return "Paper \(num)"
        }
        // Shorthand "P1", "P2", "P_3", "P-4", "2024P2" (avoids matching "Part", "PDF", "Page", "Top1")
        let shortPattern = #"(?i)(?:^|[^A-Za-z])p[\s_\-]?([1-9])(?:$|[^A-Za-z0-9])"#
        if let raw = firstCapture(pattern: shortPattern, in: text),
           let num = Int(raw) {
            return "Paper \(num)"
        }
        return nil
    }

    private static func parseSection(in text: String) -> String? {
        let pattern = #"(?i)(?:^|[^A-Za-z])(?:section|sec)[\s_\-\.]*(II|I|2|1)(?:$|[^A-Za-z0-9])"#
        guard let raw = firstCapture(pattern: pattern, in: text)?.uppercased() else { return nil }
        switch raw {
        case "1", "I": return "Section I"
        case "2", "II": return "Section II"
        default: return nil
        }
    }

    private static func parseSmallNumberOrRoman(_ raw: String) -> Int? {
        if let n = Int(raw), (1...12).contains(n) { return n }
        switch raw.uppercased() {
        case "I": return 1
        case "II": return 2
        case "III": return 3
        case "IV": return 4
        default: return nil
        }
    }

    private static func firstCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func cleanedText(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Pure sorting and revision-queue logic for past papers (kept in Core so it is unit-tested).
enum PastPaperRevision {
    /// Filter options for the Past Papers revision view.
    enum Filter: String, CaseIterable, Hashable, Sendable {
        case needsWork = "Needs work"
        case stuck = "Stuck"
        case beta = "β Beta"
        case all = "All graded"
    }

    /// One question on a past paper that can be surfaced in an Easter revision summary.
    struct QuestionEntry: Identifiable, Hashable, Sendable {
        var documentID: UUID
        var courseID: UUID
        var questionNumber: Int
        var questionLabel: String
        var grade: TriposGrade?
        var status: QuestionStatus
        var elapsedSeconds: Int

        var id: String { "\(documentID.uuidString)-q\(questionNumber)" }

        /// Effective revision priority: stuck first (0), partial (1), beta (2), alpha (3).
        var priority: Int {
            if grade == .stuck || status == .stuck { return 0 }
            if grade == .partial { return 1 }
            if grade == .beta { return 2 }
            return 3
        }

        var isStuck: Bool { grade == .stuck || status == .stuck }
        var isBeta: Bool { grade == .beta }
        var needsWork: Bool { isStuck || grade == .partial || grade == .beta }

        func matches(_ filter: Filter) -> Bool {
            switch filter {
            case .needsWork: return needsWork
            case .stuck: return isStuck
            case .beta: return isBeta
            case .all: return grade != nil || status == .stuck
            }
        }
    }

    /// Sorts two past papers newest year first, then paper/title naturally ascending.
    static func isOrderedBefore(
        lhsYear: Int?, lhsTitle: String,
        rhsYear: Int?, rhsTitle: String
    ) -> Bool {
        switch (lhsYear, rhsYear) {
        case let (l?, r?) where l != r:
            return l > r
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        default:
            return lhsTitle.localizedStandardCompare(rhsTitle) == .orderedAscending
        }
    }

    /// Extracts revision entries from one past paper's `sheet` and `pastPaperMeta`.
    static func entries(
        documentID: UUID,
        courseID: UUID,
        sheet: ExampleSheetInfo?,
        meta: PastPaperMeta?
    ) -> [QuestionEntry] {
        var numbers = Set((sheet?.questions ?? []).map(\.number))
        if let meta {
            numbers.formUnion(meta.gradeByQuestion.keys)
        }
        let byNum = Dictionary((sheet?.questions ?? []).map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
        return numbers.sorted().compactMap { num -> QuestionEntry? in
            let q = byNum[num]
            let grade = meta?.grade(for: num)
            let status = q?.status ?? .notStarted
            guard grade != nil || status == .stuck else { return nil }
            let label = q?.displayTitle ?? "Q\(num)"
            return QuestionEntry(
                documentID: documentID,
                courseID: courseID,
                questionNumber: num,
                questionLabel: label,
                grade: grade,
                status: status,
                elapsedSeconds: meta?.elapsedSeconds(for: num) ?? 0
            )
        }
    }

    /// Compact summary line for a past paper row/tile: e.g. `"3/5 done · 2α 1β · 42m"`.
    static func progressSummary(sheet: ExampleSheetInfo?, meta: PastPaperMeta?) -> String? {
        var parts: [String] = []
        if let sheet, !sheet.questions.isEmpty {
            parts.append("\(sheet.doneCount)/\(sheet.questions.count) done")
        }
        if let gradeSummary = meta?.gradeSummary {
            parts.append(gradeSummary)
        } else if let sheet, sheet.stuckCount > 0 {
            parts.append("\(sheet.stuckCount) stuck")
        }
        if let total = meta?.totalElapsedSeconds, let duration = PastPaperMeta.formatCompactDuration(total) {
            parts.append(duration)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
