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

/// `POST /v1/notes/detect-lectures/start` reply.
struct DetectLecturesJobStartResponse: Codable, Hashable, Sendable {
    var jobId: String
    var status: String
    var progress: String
    var pagesDone: Int
    var pageCount: Int

    enum CodingKeys: String, CodingKey { case jobId = "job_id", status, progress, pagesDone = "pages_done", pageCount = "page_count" }

    init(jobId: String, status: String = "queued", progress: String = "Starting…", pagesDone: Int = 0, pageCount: Int = 0) {
        self.jobId = jobId; self.status = status; self.progress = progress; self.pagesDone = pagesDone; self.pageCount = pageCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        jobId = try c.decode(String.self, forKey: .jobId)
        status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "queued"
        progress = (try? c.decodeIfPresent(String.self, forKey: .progress)) ?? "Starting…"
        pagesDone = (try? c.decodeIfPresent(Int.self, forKey: .pagesDone)) ?? 0
        pageCount = (try? c.decodeIfPresent(Int.self, forKey: .pageCount)) ?? 0
    }
}

/// `GET /v1/notes/detect-lectures/{job_id}` reply. `result` is set when `status == "done"`, `error` when `"error"`.
struct DetectLecturesJobStatusResponse: Codable, Hashable, Sendable {
    var jobId: String
    var status: String
    var progress: String
    var pagesDone: Int
    var pageCount: Int
    var result: DetectedLecturesResponse?
    var error: String?

    enum CodingKeys: String, CodingKey { case jobId = "job_id", status, progress, pagesDone = "pages_done", pageCount = "page_count", result, error }

    init(jobId: String, status: String, progress: String = "", pagesDone: Int = 0, pageCount: Int = 0,
         result: DetectedLecturesResponse? = nil, error: String? = nil) {
        self.jobId = jobId; self.status = status; self.progress = progress; self.pagesDone = pagesDone
        self.pageCount = pageCount; self.result = result; self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        jobId = (try? c.decodeIfPresent(String.self, forKey: .jobId)) ?? ""
        status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "running"
        progress = (try? c.decodeIfPresent(String.self, forKey: .progress)) ?? ""
        pagesDone = (try? c.decodeIfPresent(Int.self, forKey: .pagesDone)) ?? 0
        pageCount = (try? c.decodeIfPresent(Int.self, forKey: .pageCount)) ?? 0
        result = try? c.decodeIfPresent(DetectedLecturesResponse.self, forKey: .result)
        error = try? c.decodeIfPresent(String.self, forKey: .error)
    }
}

extension VPSClient {
    private func detectMultipart(pdfURL: URL, courseName: String) throws -> (Data, String) {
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
        return (body, boundary)
    }

    /// Async job flow: upload to `/start`, then poll `GET /{job_id}` every 2 s (up to 10 min), reporting
    /// `(progress, pagesDone, pageCount)`. Falls back to the synchronous endpoint if `/start` is a 404.
    func detectLectures(pdfURL: URL, courseName: String, timeout: TimeInterval = 180,
                        onProgress: (@Sendable (String, Int, Int) -> Void)? = nil) async throws -> DetectedLecturesResponse {
        let (body, boundary) = try detectMultipart(pdfURL: pdfURL, courseName: courseName)
        let headers = ["Content-Type": "multipart/form-data; boundary=\(boundary)"]
        let start: DetectLecturesJobStartResponse
        do {
            start = try await json(DetectLecturesJobStartResponse.self, "POST", "/v1/notes/detect-lectures/start",
                                   body: .data(body), headers: headers, timeout: 120)
        } catch let VPSError.server(status, _, _) where status == 404 {
            return try await json(DetectedLecturesResponse.self, "POST", "/v1/notes/detect-lectures",
                                  body: .data(body), headers: headers, timeout: max(timeout, 300))
        }
        onProgress?(start.progress, start.pagesDone, start.pageCount)
        let deadline = Date().addingTimeInterval(600)
        var failures = 0
        let path = "/v1/notes/detect-lectures/" + Self.encodedSegment(start.jobId)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            try Task.checkCancellation()
            let status: DetectLecturesJobStatusResponse
            do {
                status = try await json(DetectLecturesJobStatusResponse.self, "GET", path, timeout: 30)
                failures = 0
            } catch {
                let e = VPSError.from(error)
                if case .cancelled = e { throw e }
                if case .server(let st, _, _) = e, st == 404 { throw e }
                if case .unauthorized = e { throw e }
                failures += 1
                if failures >= 8 { throw e }
                continue
            }
            switch status.status {
            case "done":
                if let r = status.result { return r }
                throw VPSError.badResponse("DetectLecturesJobStatusResponse")
            case "error":
                throw VPSError.server(status: 500, code: "detect_failed", message: status.error ?? "Detection failed on the server.")
            default:
                onProgress?(status.progress, status.pagesDone, status.pageCount)
            }
        }
        throw VPSError.timeout
    }
}
