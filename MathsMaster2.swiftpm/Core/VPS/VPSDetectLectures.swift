import Foundation

// v0.26 `POST /v1/notes/detect-lectures` (server/API.md): Antigravity finds where each lecture starts in a
// notes PDF (typed or handwritten scans). Wire format is snake_case; pages are 1-indexed and inclusive.

struct DetectedLecture: Codable, Hashable, Sendable {
    var number: Int
    var title: String
    var startPage: Int
    var endPage: Int
    var confidence: Double?
    /// Normalised top-down fractions (0 = top of page); nil = whole page.
    var startY: Double?
    var endY: Double?

    enum CodingKeys: String, CodingKey {
        case number, title, confidence, startPage = "start_page", endPage = "end_page", startY = "start_y", endY = "end_y"
    }
    private enum CamelKeys: String, CodingKey { case startY, endY }

    init(number: Int, title: String, startPage: Int, endPage: Int, confidence: Double? = nil, startY: Double? = nil, endY: Double? = nil) {
        self.number = number; self.title = title; self.startPage = startPage; self.endPage = endPage; self.confidence = confidence
        self.startY = startY; self.endY = endY
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        number = try c.decode(Int.self, forKey: .number)
        startPage = try c.decode(Int.self, forKey: .startPage)
        endPage = try c.decode(Int.self, forKey: .endPage)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? "Lecture \(number)"
        confidence = try? c.decodeIfPresent(Double.self, forKey: .confidence)
        let camel = try? decoder.container(keyedBy: CamelKeys.self)
        let sy = (try? c.decodeIfPresent(Double.self, forKey: .startY)) ?? (try? camel?.decodeIfPresent(Double.self, forKey: .startY))
        let ey = (try? c.decodeIfPresent(Double.self, forKey: .endY)) ?? (try? camel?.decodeIfPresent(Double.self, forKey: .endY))
        startY = sy.flatMap { $0 }.map { min(max($0, 0), 0.95) }
        endY = ey.flatMap { $0 }.map { min(max($0, 0.05), 1) }
    }
}

struct DetectedLecturesResponse: Codable, Hashable, Sendable {
    var lectures: [DetectedLecture]
    var pageCount: Int
    /// "text", "vision" or "hybrid".
    var method: String

    enum CodingKeys: String, CodingKey { case lectures, method, pageCount = "page_count" }

    init(lectures: [DetectedLecture], pageCount: Int, method: String) {
        self.lectures = lectures; self.pageCount = pageCount; self.method = method
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lectures = (try? c.decodeIfPresent([DetectedLecture].self, forKey: .lectures)) ?? []
        pageCount = (try? c.decodeIfPresent(Int.self, forKey: .pageCount)) ?? 0
        method = (try? c.decodeIfPresent(String.self, forKey: .method)) ?? "text"
    }

    /// "Read from handwriting/images" vs "typed text".
    var methodLabel: String {
        switch method {
        case "vision": return "Vision"
        case "hybrid": return "Hybrid"
        default: return "Text"
        }
    }
}

extension LectureLogic {
    /// Turns detected lectures into sections for a document of `totalPages` pages. A lecture whose number matches an
    /// `existing` section keeps that section's id and `cardsGeneratedAt` / `sourceFileName`, so re-running detection
    /// never forgets which lectures already have cards.
    static func sections(from detected: [DetectedLecture], totalPages: Int, merging existing: [LectureSection] = []) -> [LectureSection] {
        let total = max(1, totalPages)
        var seen = Set<Int>()
        let cleaned = detected
            .filter { seen.insert($0.number).inserted }
            .sorted { $0.startPage != $1.startPage ? $0.startPage < $1.startPage : $0.number < $1.number }
        let made: [LectureSection] = cleaned.map { d in
            let start = min(max(1, d.startPage), total)
            let title = d.title.trimmingCharacters(in: .whitespacesAndNewlines)
            var s = LectureSection(number: d.number, title: title.isEmpty ? nil : title, startPage: start, endPage: max(start, min(d.endPage, total)),
                                startY: d.startY, endY: d.endY)
            if let old = existing.first(where: { $0.number == d.number }) {
                s.id = old.id
                s.cardsGeneratedAt = old.cardsGeneratedAt
                s.sourceFileName = old.sourceFileName
            }
            return s
        }
        return normalised(made, totalPages: total)
    }
}

extension VPSClient {
    /// `POST /v1/notes/detect-lectures` as multipart/form-data. Scanning a long handwritten PDF can take a minute.
    func detectLectures(pdfURL: URL, courseName: String, timeout: TimeInterval = 180) async throws -> DetectedLecturesResponse {
        let pdf = try Data(contentsOf: pdfURL)
        let boundary = "mm-" + UUID().uuidString
        var body = Data()
        func add(_ s: String) { body.append(Data(s.utf8)) }
        let name = String(courseName.prefix(200))
        if !name.isEmpty {
            add("--\(boundary)\r\nContent-Disposition: form-data; name=\"course_name\"\r\n\r\n\(name)\r\n")
        }
        add("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"notes.pdf\"\r\nContent-Type: application/pdf\r\n\r\n")
        body.append(pdf)
        add("\r\n--\(boundary)--\r\n")
        return try await json(
            DetectedLecturesResponse.self, "POST", "/v1/notes/detect-lectures",
            body: .data(body),
            headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"],
            timeout: timeout
        )
    }
}
