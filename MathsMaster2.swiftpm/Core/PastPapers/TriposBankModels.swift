import Foundation

/// Cambridge Tripos exam section: Section I (Short questions) or Section II (Long questions).
enum TriposSection: String, Codable, CaseIterable, Hashable, Sendable {
    case sectionI = "Section I"
    case sectionII = "Section II"

    var shortLabel: String {
        switch self {
        case .sectionI: return "Short"
        case .sectionII: return "Long"
        }
    }

    var sectionTitle: String {
        rawValue
    }

    var displayName: String {
        switch self {
        case .sectionI: return "Section I (Short)"
        case .sectionII: return "Section II (Long)"
        }
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TriposSection.parse(raw) ?? .sectionI
    }

    static func parse(_ raw: String?) -> TriposSection? {
        guard let cleaned = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !cleaned.isEmpty else { return nil }
        switch cleaned {
        case "section i", "sectioni", "section 1", "sec i", "sec 1", "i", "1", "short":
            return .sectionI
        case "section ii", "sectionii", "section 2", "sec ii", "sec 2", "ii", "2", "long":
            return .sectionII
        default:
            if cleaned.contains("ii") || cleaned.contains("long") || cleaned.hasSuffix("2") {
                return .sectionII
            }
            if cleaned.contains("i") || cleaned.contains("short") || cleaned.hasSuffix("1") {
                return .sectionI
            }
            return nil
        }
    }
}

/// One indexed question from the Cambridge Tripos Past Paper Bank (`Past papers/tripos-bank.json`).
struct TriposQuestion: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var paperID: String
    var year: Int
    var part: String
    var paper: String
    var paperNumber: Int
    /// Display number/label on the exam paper (e.g. `"1C"`, `"11E"`, `"1"`).
    var number: String
    /// Numeric 1-based question number (used for sorting, editor selection, and VPS hint API).
    var questionNumber: Int
    var section: TriposSection
    /// Primary normalized course name (e.g. `"Linear Algebra"`).
    var courseName: String
    /// All courses associated with this question (usually `[courseName]`).
    var courses: [String]
    /// 1-based starting page index in the paper PDF.
    var pageStart: Int
    /// 1-based ending page index in the paper PDF.
    var pageEnd: Int
    var snippet: String?
    /// PDF path relative to `Past papers/` (e.g. `"Part IA/Part_IA_2018_Paper_1.pdf"`).
    var relativePath: String

    init(
        id: String,
        paperID: String = "",
        year: Int = 0,
        part: String = "IB",
        paper: String = "Paper 1",
        paperNumber: Int = 1,
        number: String,
        questionNumber: Int? = nil,
        section: TriposSection,
        courseName: String,
        courses: [String]? = nil,
        pageStart: Int,
        pageEnd: Int? = nil,
        snippet: String? = nil,
        relativePath: String = ""
    ) {
        self.id = id
        self.year = year
        self.part = part.uppercased()
        self.paper = paper
        let resolvedPaperNum = paperNumber > 0 ? paperNumber : (Self.parseLeadingInt(paper) ?? 1)
        self.paperNumber = resolvedPaperNum
        self.paperID = paperID.isEmpty ? Self.makePaperID(part: self.part, year: year, paperNumber: resolvedPaperNum) : paperID
        let cleanNumber = number.trimmingCharacters(in: .whitespacesAndNewlines)
        self.number = cleanNumber.isEmpty ? "\(questionNumber ?? 1)" : cleanNumber
        self.questionNumber = max(1, questionNumber ?? Self.parseLeadingInt(self.number) ?? 1)
        self.section = section
        let cleanCourse = courseName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.courseName = cleanCourse.isEmpty ? "General" : cleanCourse
        let cleanCourses = (courses ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        self.courses = cleanCourses.isEmpty ? [self.courseName] : cleanCourses
        self.pageStart = max(1, pageStart)
        self.pageEnd = max(self.pageStart, pageEnd ?? self.pageStart)
        let cleanSnippet = snippet?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.snippet = (cleanSnippet?.isEmpty ?? true) ? nil : cleanSnippet
        self.relativePath = relativePath
    }

    enum CodingKeys: String, CodingKey {
        case id, paperID, paperId, year, part, paper, paperNumber
        case number, questionLabel, questionNumber
        case section, questionType
        case courseName, course, rawCourseTitle, courses
        case pageStart, pageEnd, snippet
        case relativePath, pdfPath
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedYear = (try? c.decode(Int.self, forKey: .year)) ?? 0
        let decodedPart = ((try? c.decode(String.self, forKey: .part)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let decodedPaper = (try? c.decode(String.self, forKey: .paper)) ?? ""
        let decodedPaperNum = (try? c.decode(Int.self, forKey: .paperNumber)) ?? Self.parseLeadingInt(decodedPaper) ?? 1
        let decodedPaperID = (try? c.decode(String.self, forKey: .paperID))
            ?? (try? c.decode(String.self, forKey: .paperId))
            ?? Self.makePaperID(part: decodedPart, year: decodedYear, paperNumber: decodedPaperNum)

        let decodedQNumInt = try? c.decode(Int.self, forKey: .questionNumber)
        let decodedLabel = (try? c.decode(String.self, forKey: .questionLabel))
            ?? (try? c.decode(String.self, forKey: .number))
            ?? decodedQNumInt.map(String.init)
            ?? "1"
        let cleanNumber = decodedLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedQNum = max(1, decodedQNumInt ?? Self.parseLeadingInt(cleanNumber) ?? 1)

        let decodedID = (try? c.decode(String.self, forKey: .id))
            ?? "\(decodedPaperID)-Q\(cleanNumber)"

        let sectionStr = (try? c.decode(String.self, forKey: .section))
            ?? (try? c.decode(String.self, forKey: .questionType))
        let resolvedSection = TriposSection.parse(sectionStr) ?? (resolvedQNum <= 4 ? .sectionI : .sectionII)

        let decodedCourse = (try? c.decode(String.self, forKey: .courseName))
            ?? (try? c.decode(String.self, forKey: .course))
            ?? (try? c.decode(String.self, forKey: .rawCourseTitle))
            ?? "General"
        let decodedCourses = (try? c.decode([String].self, forKey: .courses))

        let decodedPageStart = max(1, (try? c.decode(Int.self, forKey: .pageStart)) ?? 1)
        let decodedPageEnd = max(decodedPageStart, (try? c.decode(Int.self, forKey: .pageEnd)) ?? decodedPageStart)
        let decodedSnippet = try? c.decode(String.self, forKey: .snippet)
        let decodedPath = (try? c.decode(String.self, forKey: .relativePath))
            ?? (try? c.decode(String.self, forKey: .pdfPath))
            ?? ""

        self.init(
            id: decodedID,
            paperID: decodedPaperID,
            year: decodedYear,
            part: decodedPart.isEmpty ? "IB" : decodedPart,
            paper: decodedPaper.isEmpty ? "Paper \(decodedPaperNum)" : decodedPaper,
            paperNumber: decodedPaperNum,
            number: cleanNumber,
            questionNumber: resolvedQNum,
            section: resolvedSection,
            courseName: decodedCourse,
            courses: decodedCourses,
            pageStart: decodedPageStart,
            pageEnd: decodedPageEnd,
            snippet: decodedSnippet,
            relativePath: decodedPath
        )
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(paperID, forKey: .paperID)
        try c.encode(year, forKey: .year)
        try c.encode(part, forKey: .part)
        try c.encode(paper, forKey: .paper)
        try c.encode(paperNumber, forKey: .paperNumber)
        try c.encode(number, forKey: .number)
        try c.encode(questionNumber, forKey: .questionNumber)
        try c.encode(section, forKey: .section)
        try c.encode(courseName, forKey: .courseName)
        try c.encode(courses, forKey: .courses)
        try c.encode(pageStart, forKey: .pageStart)
        try c.encode(pageEnd, forKey: .pageEnd)
        try c.encodeIfPresent(snippet, forKey: .snippet)
        try c.encode(relativePath, forKey: .relativePath)
    }

    // MARK: Convenience helpers

    /// 0-based page index for PDFKit (`pageStart` is 1-based).
    var pageStartZeroBased: Int { max(0, pageStart - 1) }
    var pageEndZeroBased: Int { max(pageStartZeroBased, pageEnd - 1) }

    /// Display label such as `"Q1C"` or `"Q11E"`.
    var displayLabel: String {
        number.lowercased().hasPrefix("q") ? number : "Q\(number)"
    }

    /// Short citation such as `"2024 · Paper 2 · Q11E"`.
    var shortCitation: String {
        "\(year) · \(paper) · \(displayLabel)"
    }

    /// Full citation such as `"Part IB 2024 · Paper 2 · Q11E"`.
    var fullCitation: String {
        "Part \(part) \(year) · \(paper) · \(displayLabel)"
    }

    var triposPart: TriposPart? {
        TriposPaper.parseTriposPart(part)
    }

    /// True if this question matches a course in the student's library, handling catalogue aliases
    /// (e.g. `"Analysis II"` ↔ `"Analysis and Topology"`) and Part IB vs Part II Numerical Analysis.
    func matchesCourse(name: String, part coursePart: TriposPart? = nil) -> Bool {
        let target = Self.normalizeCourseName(name)
        guard !target.isEmpty else { return false }

        // If both sides know their Tripos part and this is the shared "Numerical Analysis" title,
        // keep Part IB and Part II separate.
        if let coursePart, let qPart = triposPart, coursePart != qPart {
            let isNumerical = target == "numerical analysis" || target == "numerical analysis (part ii)"
            if isNumerical { return false }
        }

        var accepted: Set<String> = [target]
        if let template = CourseTemplate.template(named: name) {
            accepted.insert(Self.normalizeCourseName(template.name))
            for alias in template.renamedFrom {
                accepted.insert(Self.normalizeCourseName(alias))
            }
        }
        // Special-case common Cambridge Tripos title variants
        if target == "numerical analysis (part ii)" {
            if triposPart == .partII { accepted.insert("numerical analysis") }
        } else if target == "fluid dynamics ii" {
            if triposPart == .partII { accepted.insert("fluid dynamics") }
        }

        let candidates = ([courseName] + courses).map(Self.normalizeCourseName)
        return candidates.contains { accepted.contains($0) }
    }

    static func normalizeCourseName(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "&", with: "and")
            .replacingOccurrences(of: "  ", with: " ")
    }

    static func makePaperID(part: String, year: Int, paperNumber: Int) -> String {
        "\(part.uppercased())-\(year)-P\(paperNumber)"
    }

    static func parseLeadingInt(_ text: String) -> Int? {
        let digits = text.drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber })
        return digits.isEmpty ? nil : Int(digits)
    }
}

/// One Cambridge Tripos past exam paper (e.g. `Part IB 2024 · Paper 2`).
struct TriposPaper: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var year: Int
    var part: String
    var paper: String
    var paperNumber: Int
    /// Path relative to `Past papers/` (e.g. `"Part IB/Part_IB_2024_Paper_2.pdf"`).
    var relativePath: String
    var pageCount: Int?
    /// Default mock-lock state from `tripos-bank.json` (defaults ON for locked years such as 2025/latest).
    /// User overrides are persisted separately in `tripos-bank-state.json` via `TriposBankState`.
    var mockLocked: Bool
    var questions: [TriposQuestion]

    init(
        id: String,
        year: Int,
        part: String,
        paper: String,
        paperNumber: Int? = nil,
        relativePath: String,
        pageCount: Int? = nil,
        mockLocked: Bool = false,
        questions: [TriposQuestion] = []
    ) {
        self.id = id
        self.year = year
        self.part = part.uppercased()
        self.paper = paper
        self.paperNumber = paperNumber ?? TriposQuestion.parseLeadingInt(paper) ?? 1
        self.relativePath = relativePath
        self.pageCount = pageCount
        self.mockLocked = mockLocked
        self.questions = questions
    }

    enum CodingKeys: String, CodingKey {
        case id, year, part, paper, paperNumber
        case relativePath, pdfPath, pageCount, mockLocked, questions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedYear = try c.decode(Int.self, forKey: .year)
        let decodedPart = (try c.decode(String.self, forKey: .part)).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let decodedPaper = try c.decode(String.self, forKey: .paper)
        let decodedPaperNum = (try? c.decode(Int.self, forKey: .paperNumber)) ?? TriposQuestion.parseLeadingInt(decodedPaper) ?? 1
        let decodedID = (try? c.decode(String.self, forKey: .id))
            ?? TriposQuestion.makePaperID(part: decodedPart, year: decodedYear, paperNumber: decodedPaperNum)
        let decodedPath = (try? c.decode(String.self, forKey: .relativePath))
            ?? (try? c.decode(String.self, forKey: .pdfPath))
            ?? ""
        let decodedPageCount = try? c.decode(Int.self, forKey: .pageCount)
        let decodedLocked = (try? c.decode(Bool.self, forKey: .mockLocked)) ?? (decodedYear == 2025)
        let rawQuestions = (try? c.decode([TriposQuestion].self, forKey: .questions)) ?? []
        let boundQuestions = rawQuestions.map { q -> TriposQuestion in
            var copy = q
            if copy.paperID.isEmpty || copy.year == 0 {
                copy.paperID = decodedID
                copy.year = decodedYear
                copy.part = decodedPart
                copy.paper = decodedPaper
                copy.paperNumber = decodedPaperNum
            }
            if copy.relativePath.isEmpty { copy.relativePath = decodedPath }
            return copy
        }

        self.init(
            id: decodedID,
            year: decodedYear,
            part: decodedPart,
            paper: decodedPaper,
            paperNumber: decodedPaperNum,
            relativePath: decodedPath,
            pageCount: decodedPageCount,
            mockLocked: decodedLocked,
            questions: boundQuestions
        )
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(year, forKey: .year)
        try c.encode(part, forKey: .part)
        try c.encode(paper, forKey: .paper)
        try c.encode(paperNumber, forKey: .paperNumber)
        try c.encode(relativePath, forKey: .relativePath)
        try c.encodeIfPresent(pageCount, forKey: .pageCount)
        try c.encode(mockLocked, forKey: .mockLocked)
        try c.encode(questions, forKey: .questions)
    }

    // MARK: Computed helpers

    var displayTitle: String {
        "Part \(part) \(year) · \(paper)"
    }

    var shortTitle: String {
        "\(year) · \(paper)"
    }

    var triposPart: TriposPart? {
        Self.parseTriposPart(part)
    }

    /// Relative path from the library root (e.g. `"Past papers/Part IB/Part_IB_2024_Paper_2.pdf"`).
    var libraryRelativePath: String {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let prefix = LibraryLayout.triposPastPapersDir + "/"
        if trimmed.hasPrefix(prefix) { return trimmed }
        return prefix + trimmed
    }

    static func parseTriposPart(_ raw: String) -> TriposPart? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "IA", "PART IA": return .partIA
        case "IB", "PART IB": return .partIB
        case "II", "PART II": return .partII
        default: return nil
        }
    }

    static func partSortOrder(_ part: String) -> Int {
        switch part.uppercased() {
        case "IA": return 0
        case "IB": return 1
        case "II": return 2
        default: return 3
        }
    }
}

/// Top-level `Past papers/tripos-bank.json` index written by `tools/fetch-tripos-papers.py`.
/// Supports BOTH the Phase 2A flat schema (`papers[]` + top-level `questions[]`) and nested `papers[].questions[]`.
struct TriposBankFile: Codable, Hashable, Sendable {
    var schemaVersion: Int = 1
    var generatedAt: String?
    var source: String?
    var years: [Int] = []
    var latestYear: Int?
    var mockLockedYears: [Int] = []
    var papers: [TriposPaper] = []

    init(
        schemaVersion: Int = 1,
        generatedAt: String? = nil,
        source: String? = nil,
        years: [Int] = [],
        latestYear: Int? = nil,
        mockLockedYears: [Int] = [],
        papers: [TriposPaper] = []
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.source = source
        self.years = years.isEmpty ? Array(Set(papers.map(\.year))).sorted() : years
        self.latestYear = latestYear ?? self.years.max()
        self.mockLockedYears = mockLockedYears
        self.papers = Self.sortPapers(papers)
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, generatedAt, source, years, latestYear, mockLockedYears, papers, questions
    }

    private struct RawPaperLockProbe: Decodable {
        var id: String?
        var year: Int?
        var mockLocked: Bool?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? 1
        generatedAt = try? c.decode(String.self, forKey: .generatedAt)
        source = try? c.decode(String.self, forKey: .source)
        let decodedYears = (try? c.decode([Int].self, forKey: .years)) ?? []
        let decodedLatest = try? c.decode(Int.self, forKey: .latestYear)
        let decodedLockedYears = (try? c.decode([Int].self, forKey: .mockLockedYears)) ?? []
        let lockedYearSet = Set(decodedLockedYears)

        var decodedPapers = (try? c.decode([TriposPaper].self, forKey: .papers)) ?? []
        let rawProbes = (try? c.decode([RawPaperLockProbe].self, forKey: .papers)) ?? []
        let topQuestions = (try? c.decode([TriposQuestion].self, forKey: .questions)) ?? []

        // Apply mockLockedYears if the paper JSON omitted an explicit `mockLocked` boolean, or if lockedYearSet includes it.
        for i in decodedPapers.indices {
            let explicitLock: Bool? = rawProbes.indices.contains(i) ? rawProbes[i].mockLocked : nil
            if let explicitLock {
                decodedPapers[i].mockLocked = explicitLock
            } else if !lockedYearSet.isEmpty {
                decodedPapers[i].mockLocked = lockedYearSet.contains(decodedPapers[i].year)
            } else {
                decodedPapers[i].mockLocked = (decodedPapers[i].year == 2025)
            }
        }

        // Join top-level `questions` array onto their parent papers (Phase 2A flat schema).
        if !topQuestions.isEmpty {
            var indexByID: [String: Int] = [:]
            var indexByPath: [String: Int] = [:]
            for (idx, p) in decodedPapers.enumerated() {
                indexByID[p.id] = idx
                if !p.relativePath.isEmpty {
                    indexByPath[p.relativePath] = idx
                }
            }
            var seenQuestionIDs: [Int: Set<String>] = [:]
            for (idx, p) in decodedPapers.enumerated() {
                seenQuestionIDs[idx] = Set(p.questions.map(\.id))
            }
            for q in topQuestions {
                let targetIdx = indexByID[q.paperID]
                    ?? indexByID[TriposQuestion.makePaperID(part: q.part, year: q.year, paperNumber: q.paperNumber)]
                    ?? (!q.relativePath.isEmpty ? indexByPath[q.relativePath] : nil)
                guard let idx = targetIdx else { continue }
                if seenQuestionIDs[idx, default: []].insert(q.id).inserted {
                    var bound = q
                    bound.paperID = decodedPapers[idx].id
                    if bound.relativePath.isEmpty { bound.relativePath = decodedPapers[idx].relativePath }
                    decodedPapers[idx].questions.append(bound)
                }
            }
        }

        // Sort questions within each paper consistently.
        for i in decodedPapers.indices {
            decodedPapers[i].questions.sort { lhs, rhs in
                if lhs.questionNumber != rhs.questionNumber { return lhs.questionNumber < rhs.questionNumber }
                return lhs.number.localizedStandardCompare(rhs.number) == .orderedAscending
            }
        }

        self.papers = Self.sortPapers(decodedPapers)
        self.years = decodedYears.isEmpty ? Array(Set(self.papers.map(\.year))).sorted() : decodedYears.sorted()
        self.latestYear = decodedLatest ?? self.years.max()
        self.mockLockedYears = decodedLockedYears.sorted()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encodeIfPresent(generatedAt, forKey: .generatedAt)
        try c.encodeIfPresent(source, forKey: .source)
        try c.encode(years, forKey: .years)
        try c.encodeIfPresent(latestYear, forKey: .latestYear)
        try c.encode(mockLockedYears, forKey: .mockLockedYears)
        try c.encode(papers, forKey: .papers)
    }

    var allQuestions: [TriposQuestion] {
        papers.flatMap(\.questions)
    }

    static func sortPapers(_ papers: [TriposPaper]) -> [TriposPaper] {
        papers.sorted { lhs, rhs in
            if lhs.year != rhs.year { return lhs.year > rhs.year }
            let lp = TriposPaper.partSortOrder(lhs.part)
            let rp = TriposPaper.partSortOrder(rhs.part)
            if lp != rp { return lp < rp }
            if lhs.paperNumber != rhs.paperNumber { return lhs.paperNumber < rhs.paperNumber }
            return lhs.paper.localizedStandardCompare(rhs.paper) == .orderedAscending
        }
    }
}

// MARK: - User State (`Past papers/tripos-bank-state.json`)

/// Per-question attempt, grade, and timing record persisted in `tripos-bank-state.json`.
struct TriposQuestionProgress: Codable, Hashable, Sendable {
    var attemptStatus: QuestionStatus = .notStarted
    var grade: TriposGrade?
    var elapsedSeconds: Int = 0
    var attemptCount: Int = 0
    var lastAttemptedAt: Date?

    init(
        attemptStatus: QuestionStatus = .notStarted,
        grade: TriposGrade? = nil,
        elapsedSeconds: Int = 0,
        attemptCount: Int = 0,
        lastAttemptedAt: Date? = nil
    ) {
        self.attemptStatus = attemptStatus
        self.grade = grade
        self.elapsedSeconds = max(0, elapsedSeconds)
        self.attemptCount = max(0, attemptCount)
        self.lastAttemptedAt = lastAttemptedAt
    }

    var isUnattempted: Bool {
        attemptStatus == .notStarted && grade == nil && attemptCount == 0
    }

    static func merge(_ a: TriposQuestionProgress, _ b: TriposQuestionProgress) -> TriposQuestionProgress {
        let aTime = a.lastAttemptedAt ?? .distantPast
        let bTime = b.lastAttemptedAt ?? .distantPast
        let newer = aTime >= bTime ? a : b
        let older = aTime >= bTime ? b : a
        return TriposQuestionProgress(
            attemptStatus: newer.attemptStatus != .notStarted ? newer.attemptStatus : older.attemptStatus,
            grade: newer.grade ?? older.grade,
            elapsedSeconds: max(a.elapsedSeconds, b.elapsedSeconds),
            attemptCount: max(a.attemptCount, b.attemptCount),
            lastAttemptedAt: max(aTime, bTime) == .distantPast ? nil : max(aTime, bTime)
        )
    }
}

/// User-owned Tripos Bank state persisted cleanly to `Past papers/tripos-bank-state.json`
/// so re-running the fetcher (`tripos-bank.json`) never overwrites user mock locks or attempt history.
struct TriposBankState: Codable, Hashable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var mockLockedPaperIDs: Set<String> = []
    var unlockedPaperIDs: Set<String> = []
    var completedMockPaperIDs: Set<String> = []
    var mockElapsedSecondsByPaper: [String: Int] = [:]
    var questionProgress: [String: TriposQuestionProgress] = [:]
    var updatedAt: Date = Date()

    init(
        schemaVersion: Int = currentSchemaVersion,
        mockLockedPaperIDs: Set<String> = [],
        unlockedPaperIDs: Set<String> = [],
        completedMockPaperIDs: Set<String> = [],
        mockElapsedSecondsByPaper: [String: Int] = [:],
        questionProgress: [String: TriposQuestionProgress] = [:],
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.mockLockedPaperIDs = mockLockedPaperIDs
        self.unlockedPaperIDs = unlockedPaperIDs
        self.completedMockPaperIDs = completedMockPaperIDs
        self.mockElapsedSecondsByPaper = mockElapsedSecondsByPaper
        self.questionProgress = questionProgress
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, mockLockedPaperIDs, unlockedPaperIDs, completedMockPaperIDs
        case mockElapsedSecondsByPaper, questionProgress, updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? Self.currentSchemaVersion
        mockLockedPaperIDs = (try? c.decode(Set<String>.self, forKey: .mockLockedPaperIDs)) ?? []
        unlockedPaperIDs = (try? c.decode(Set<String>.self, forKey: .unlockedPaperIDs)) ?? []
        completedMockPaperIDs = (try? c.decode(Set<String>.self, forKey: .completedMockPaperIDs)) ?? []
        mockElapsedSecondsByPaper = (try? c.decode([String: Int].self, forKey: .mockElapsedSecondsByPaper)) ?? [:]
        questionProgress = (try? c.decode([String: TriposQuestionProgress].self, forKey: .questionProgress)) ?? [:]
        updatedAt = (try? c.decode(Date.self, forKey: .updatedAt)) ?? Date()
    }

    // MARK: Mock Lock & Completion

    /// Effective mock-lock state: user unlock/lock overrides always take precedence over `tripos-bank.json`.
    func isMockLocked(_ paper: TriposPaper) -> Bool {
        if unlockedPaperIDs.contains(paper.id) { return false }
        if mockLockedPaperIDs.contains(paper.id) { return true }
        return paper.mockLocked
    }

    mutating func setMockLocked(_ locked: Bool, for paperID: String, at now: Date = Date()) {
        if locked {
            mockLockedPaperIDs.insert(paperID)
            unlockedPaperIDs.remove(paperID)
        } else {
            unlockedPaperIDs.insert(paperID)
            mockLockedPaperIDs.remove(paperID)
        }
        updatedAt = now
    }

    func isMockCompleted(_ paperID: String) -> Bool {
        completedMockPaperIDs.contains(paperID)
    }

    mutating func markMockCompleted(paperID: String, elapsedSeconds: Int, unlockPaper: Bool = true, at now: Date = Date()) {
        completedMockPaperIDs.insert(paperID)
        if elapsedSeconds > 0 {
            mockElapsedSecondsByPaper[paperID] = max(elapsedSeconds, mockElapsedSecondsByPaper[paperID] ?? 0)
        }
        if unlockPaper {
            setMockLocked(false, for: paperID, at: now)
        } else {
            updatedAt = now
        }
    }

    // MARK: Question Progress & Unattempted Tracking

    func progress(for questionID: String) -> TriposQuestionProgress {
        questionProgress[questionID] ?? TriposQuestionProgress()
    }

    func isUnattempted(_ questionID: String) -> Bool {
        progress(for: questionID).isUnattempted
    }

    /// Questions in `paper` that have not yet been attempted or graded.
    func unattemptedQuestions(in paper: TriposPaper) -> [TriposQuestion] {
        paper.questions.filter { isUnattempted($0.id) }
    }

    func attemptedCount(in paper: TriposPaper) -> Int {
        paper.questions.filter { !isUnattempted($0.id) }.count
    }

    /// Compact grade tally for a paper (e.g. `"2α 1β"`).
    func gradeSummary(for paper: TriposPaper) -> String? {
        var alphas = 0, betas = 0, partials = 0, stucks = 0
        for q in paper.questions {
            let p = progress(for: q.id)
            switch p.grade {
            case .alpha: alphas += 1
            case .beta: betas += 1
            case .partial: partials += 1
            case .stuck: stucks += 1
            case nil:
                if p.attemptStatus == .stuck { stucks += 1 }
            }
        }
        var greek: [String] = []
        if alphas > 0 { greek.append("\(alphas)α") }
        if betas > 0 { greek.append("\(betas)β") }
        var parts: [String] = []
        if !greek.isEmpty { parts.append(greek.joined(separator: " ")) }
        if partials > 0 { parts.append("\(partials) partial") }
        if stucks > 0 { parts.append("\(stucks) stuck") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    mutating func updateQuestion(
        _ questionID: String,
        status: QuestionStatus? = nil,
        grade: TriposGrade?? = nil,
        elapsedSeconds: Int? = nil,
        incrementAttemptCount: Bool = false,
        at now: Date = Date()
    ) {
        var entry = questionProgress[questionID] ?? TriposQuestionProgress()
        let wasUnattempted = entry.isUnattempted
        if let status {
            entry.attemptStatus = status
        }
        if let gradeBox = grade {
            entry.grade = gradeBox
            if let g = gradeBox {
                switch g {
                case .alpha: entry.attemptStatus = .done
                case .stuck: entry.attemptStatus = .stuck
                case .beta, .partial:
                    if entry.attemptStatus == .notStarted { entry.attemptStatus = .attempted }
                }
            }
        }
        if let elapsedSeconds, elapsedSeconds > 0 {
            entry.elapsedSeconds = max(entry.elapsedSeconds, elapsedSeconds)
        }
        if incrementAttemptCount || (wasUnattempted && !entry.isUnattempted) {
            entry.attemptCount = max(1, entry.attemptCount + (incrementAttemptCount ? 1 : 0))
            entry.lastAttemptedAt = now
        } else if !entry.isUnattempted {
            entry.lastAttemptedAt = now
        }
        questionProgress[questionID] = entry
        updatedAt = now
    }

    // MARK: Lock Notes & Conflict Merge

    func lockedYears(in papers: [TriposPaper]) -> [Int] {
        Array(Set(papers.filter { isMockLocked($0) }.map(\.year))).sorted()
    }

    /// Clear banner note describing which exam years are hidden for Full Mock practice.
    func lockedPapersNote(in papers: [TriposPaper]) -> String? {
        let locked = papers.filter { isMockLocked($0) }
        guard !locked.isEmpty else { return nil }
        let years = Array(Set(locked.map(\.year))).sorted()
        if years.count == 1, let y = years.first {
            return "\(y) papers locked for Full Mock practice"
        }
        if years.count == 2 {
            return "\(years[0]) & \(years[1]) papers locked for Full Mock practice"
        }
        return "\(locked.count) papers locked for Full Mock practice"
    }

    /// Deterministic merge for iCloud Drive conflict copies of `tripos-bank-state.json`.
    static func merge(_ a: TriposBankState, _ b: TriposBankState) -> TriposBankState {
        let newer = a.updatedAt >= b.updatedAt ? a : b
        let older = a.updatedAt >= b.updatedAt ? b : a

        var locked = older.mockLockedPaperIDs
        var unlocked = older.unlockedPaperIDs
        for id in newer.mockLockedPaperIDs {
            locked.insert(id)
            unlocked.remove(id)
        }
        for id in newer.unlockedPaperIDs {
            unlocked.insert(id)
            locked.remove(id)
        }

        let completed = a.completedMockPaperIDs.union(b.completedMockPaperIDs)
        var mockElapsed = older.mockElapsedSecondsByPaper
        for (id, secs) in newer.mockElapsedSecondsByPaper {
            mockElapsed[id] = max(secs, mockElapsed[id] ?? 0)
        }

        var progress = older.questionProgress
        for (qid, entry) in newer.questionProgress {
            if let existing = progress[qid] {
                progress[qid] = TriposQuestionProgress.merge(existing, entry)
            } else {
                progress[qid] = entry
            }
        }

        return TriposBankState(
            schemaVersion: max(a.schemaVersion, b.schemaVersion),
            mockLockedPaperIDs: locked,
            unlockedPaperIDs: unlocked,
            completedMockPaperIDs: completed,
            mockElapsedSecondsByPaper: mockElapsed,
            questionProgress: progress,
            updatedAt: max(a.updatedAt, b.updatedAt)
        )
    }
}

// MARK: - Question Bank Filtering

enum TriposAttemptFilter: String, CaseIterable, Hashable, Sendable {
    case all = "All"
    case unattempted = "Unattempted"
    case stuck = "Stuck"
    case partial = "Partial"
    case beta = "β"
    case alpha = "α"

    func matches(_ progress: TriposQuestionProgress) -> Bool {
        switch self {
        case .all:
            return true
        case .unattempted:
            return progress.isUnattempted
        case .stuck:
            return progress.grade == .stuck || progress.attemptStatus == .stuck
        case .partial:
            return progress.grade == .partial
        case .beta:
            return progress.grade == .beta
        case .alpha:
            return progress.grade == .alpha
        }
    }
}

/// Pure query/filtering engine for the Tripos Past Paper Question Bank (shared by UI and unit tests).
struct TriposBankFilter: Hashable, Sendable {
    var part: String? = nil
    var courseName: String? = nil
    var coursePart: TriposPart? = nil
    var minYear: Int? = nil
    var maxYear: Int? = nil
    var section: TriposSection? = nil
    var attemptStatus: TriposAttemptFilter = .all
    var searchText: String = ""
    var excludeMockLocked: Bool = true

    func filter(papers: [TriposPaper], state: TriposBankState) -> [TriposQuestion] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let activePapers = excludeMockLocked ? papers.filter { !state.isMockLocked($0) } : papers
        var out: [TriposQuestion] = []

        for paper in activePapers {
            if let part, !part.isEmpty, paper.part.caseInsensitiveCompare(part) != .orderedSame {
                continue
            }
            if let minYear, paper.year < minYear { continue }
            if let maxYear, paper.year > maxYear { continue }

            for q in paper.questions {
                if let section, q.section != section { continue }
                if let courseName, !courseName.isEmpty, !q.matchesCourse(name: courseName, part: coursePart) {
                    continue
                }
                let prog = state.progress(for: q.id)
                if !attemptStatus.matches(prog) { continue }
                if !query.isEmpty {
                    let hay = [q.courseName, q.number, q.paper, "\(q.year)", q.part, q.snippet ?? ""]
                        .joined(separator: " ")
                        .lowercased()
                    if !hay.contains(query) { continue }
                }
                out.append(q)
            }
        }
        return out
    }

    /// Count of questions for a specific course that are currently hidden because their paper is mock-locked.
    static func hiddenMockLockedCount(
        papers: [TriposPaper],
        state: TriposBankState,
        courseName: String,
        coursePart: TriposPart? = nil
    ) -> Int {
        papers
            .filter { state.isMockLocked($0) }
            .flatMap(\.questions)
            .filter { $0.matchesCourse(name: courseName, part: coursePart) }
            .count
    }

    /// Distinct unlocked course names available in the bank (optionally restricted to one part), sorted alphabetically.
    static func availableCourses(
        papers: [TriposPaper],
        state: TriposBankState,
        part: String? = nil,
        excludeMockLocked: Bool = true
    ) -> [String] {
        let active = excludeMockLocked ? papers.filter { !state.isMockLocked($0) } : papers
        var set = Set<String>()
        for paper in active {
            if let part, !part.isEmpty, paper.part.caseInsensitiveCompare(part) != .orderedSame { continue }
            for q in paper.questions where !q.courseName.isEmpty {
                set.insert(q.courseName)
            }
        }
        return set.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
