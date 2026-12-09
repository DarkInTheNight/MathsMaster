import Foundation
import Testing
@testable import MathsMasterCore

/// Scanned / handwritten PDF notes: upload progress, the server's page-reading progress, and "Try again".
@Suite(.serialized) struct ScannedPDFTests {
    private func client(_ server: MockVPSServer) -> VPSClient {
        VPSClient(configuration: VPSConfiguration(baseURL: URL(string: "https://vps.example.test")!, token: server.token),
                  transport: MockVPSTransport(server: server))
    }

    // MARK: server progress (job.scan)

    @Test func scanProgressExampleFromTheAPIDecodesAndReads() throws {
        let json = #"""
        {"mode": "pages", "note": "Probability.pdf has no text layer (64 MB, 66 pages of photos), so the server is reading its page images instead. This can take a while (9 parts, one after the other).",
         "documents": [{"path": "Lecture notes/Probability.pdf", "pages": 66, "sizeBytes": 67108864, "reason": "no_text_layer"}],
         "pagesTotal": 66, "pagesDone": 24, "partsTotal": 9, "partsDone": 3,
         "current": {"unit": 3, "label": "Pages 25–32 of 66 (part 4 of 9)", "first": 25, "last": 32},
         "etaSeconds": 1800,
         "units": [{"i": 0, "kind": "pages", "status": "done"}]}
        """#
        let scan = try JSONCoding.decode(VPSScanProgress.self, from: Data(json.utf8))
        #expect(scan.pagesDone == 24 && scan.pagesTotal == 66 && scan.current?.first == 25)
        #expect(scan.summary == "24 of 66 pages read")
        #expect(scan.etaText == "about 30 min left")
        #expect(scan.line == "24 of 66 pages read · about 30 min left")
        #expect(abs((scan.fraction ?? 0) - 24.0 / 66.0) < 0.0001)
    }

    @Test func etaIsReadableAndAbsentWhenUnknown() {
        func eta(_ s: Int?) -> String? { VPSScanProgress(pagesTotal: 66, pagesDone: 8, etaSeconds: s).etaText }
        #expect(eta(nil) == nil && eta(0) == nil)
        #expect(eta(20) == "about 1 min left")
        #expect(eta(3600) == "about 1 h left")
        #expect(eta(4200) == "about 1 h 10 min left")
        #expect(VPSScanProgress(pagesTotal: 66, pagesDone: 8).line == "8 of 66 pages read")
        #expect(VPSScanProgress().line == nil && VPSScanProgress().fraction == nil)
    }

    @Test func pollingAScannedJobSurfacesProgressAndSuccess() async throws {
        let server = MockVPSServer()
        server.scannedPDF = true
        server.seed(path: "library.json", data: Data("{}".utf8))
        server.seed(path: "AI/card-guidelines.md", data: Data("x".utf8))
        let c = client(server)
        let submitted = try await c.submitJob(.generateCards(courseId: "c-la", documents: ["Lecture notes/Probability.pdf"]))
        let seen = Log<VPSScanProgress>()
        let done = try await c.waitForJob(submitted, sleep: { _ in }, onUpdate: { if let s = $0.scan { seen.add(s) } })
        #expect(done.status == .succeeded)
        #expect(seen.all.first?.pagesDone == 24 && seen.all.first?.line == "24 of 66 pages read · about 30 min left")
    }

    @Test func aFailedJobCanBeTriedAgain() async throws {
        let server = MockVPSServer()
        server.seed(path: "library.json", data: Data("{}".utf8))
        server.seed(path: "AI/card-guidelines.md", data: Data("x".utf8))
        server.jobFailure = VPSRemoteFailure(code: "claude_error", message: "Pages 25–32 couldn't be read: Claude stopped. The 24 pages already read are kept. Tap “Try again” to carry on from there.")
        let c = client(server)
        let failed = try await c.waitForJob(try await c.submitJob(.generateCards(courseId: "c-la")), sleep: { _ in })
        #expect(failed.status == .failed)
        let message = VPSError.server(status: 0, code: failed.error?.code ?? "", message: failed.error?.message ?? "").userMessage
        #expect(message.contains("Pages 25–32") && message.contains("Try again"))

        server.jobFailure = nil
        let queued = try await c.retryJob(id: failed.id)
        #expect(queued.status == .queued)
        #expect(server.requests.contains("POST /v1/jobs/\(failed.id)/retry"))
        let done = try await c.waitForJob(queued, sleep: { _ in })
        #expect(done.status == .succeeded)
        await #expect(throws: VPSError.self) { _ = try await c.retryJob(id: "job_nope") }
    }

    @Test func statusSaysWhetherTheServerCanReadScannedPDFs() async throws {
        let server = MockVPSServer()
        let with = try await client(server).status()
        #expect(with.pdf?.renderer == true)
        server.pdfRenderer = false
        let without = try await client(server).status()
        #expect(without.pdf?.renderer == false)
        let old = try JSONCoding.decode(VPSStatus.self, from: Data(#"{"version": "0.1.0"}"#.utf8))
        #expect(old.pdf == nil)
    }

    @Test func pendingJobKeepsScanProgressAcrossARelaunch() throws {
        var item = PendingJob(id: "job_1", courseID: UUID(), courseName: "Probability", title: "Probability, whole course", options: InboxJobOptions(),
                              submittedAt: Date(timeIntervalSince1970: 100), state: .waiting, statusLine: "Pages 25–32: Asking Claude")
        item.scan = VPSScanProgress(pagesTotal: 66, pagesDone: 24, etaSeconds: 1800)
        let back = try JSONCoding.decode([PendingJob].self, from: JSONCoding.encode([item]))
        #expect(back == [item] && back[0].scan?.line == "24 of 66 pages read · about 30 min left")
        // a pending file written before this feature still reads
        let old = #"[{"id": "j", "courseID": "11111111-1111-1111-1111-111111111111", "courseName": "LA", "title": "T", "options": {}, "submittedAt": "2026-11-22T09:14:03Z", "state": "waiting"}]"#
        #expect((try? JSONCoding.decode([PendingJob].self, from: Data(old.utf8)))?.first?.scan == nil)
    }

    // MARK: upload progress

    @Test func uploadingABigPDFReportsBytesAndShowsThem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mm-scan-\(UUID().uuidString)", isDirectory: true)
        let pdf = root.appendingPathComponent("Courses/Probability/Lecture notes/Probability.pdf")
        try FileManager.default.createDirectory(at: pdf.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 9, count: 6_000_000).write(to: pdf)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MockVPSServer()
        let engine = BackupEngine(root: root, client: client(server), cacheURL: nil)
        let seen = Log<BackupProgress>()
        let report = try await engine.run { seen.add($0) }
        #expect(report.uploaded == 1 && report.isClean)
        #expect(server.fileData("Courses/Probability/Lecture notes/Probability.pdf")?.count == 6_000_000)
        let uploading = seen.all.filter { $0.phase == .uploading && $0.bytesTotal > 0 }
        #expect(uploading.contains { $0.bytesSent == 3_000_000 } && uploading.last?.bytesSent == 6_000_000)
        #expect(uploading.last?.text == "Uploading 1/1: Probability.pdf (6 of 6 MB)")
        #expect(uploading.first?.fileFraction == 0.5)
    }

    @Test func progressTextForSmallAndPhaseOnlyStates() {
        #expect(BackupProgress(phase: .scanning, done: 0, total: 0).text == "Looking for changes…")
        #expect(BackupProgress(phase: .comparing, done: 2, total: 9).text == "Comparing 2/9")
        let small = BackupProgress(phase: .uploading, done: 1, total: 3, currentPath: "Courses/LA/cards.json", bytesSent: 10, bytesTotal: 20)
        #expect(small.text == "Uploading 2/3: cards.json" && small.fileFraction == nil)
    }
}

/// Collects values from Sendable callbacks.
private final class Log<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}
