import Foundation
import Testing
@testable import MathsMasterCore

@Suite(.serialized) struct BackupEngineTests {
    private func makeLibrary(_ files: [String: Data]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mm-backup-\(UUID().uuidString)", isDirectory: true)
        for (path, data) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        return root
    }

    private func engine(_ root: URL, _ server: MockVPSServer, cache: URL? = nil) -> BackupEngine {
        let client = VPSClient(configuration: VPSConfiguration(baseURL: URL(string: "https://vps.example.test")!, token: server.token),
                               transport: MockVPSTransport(server: server))
        return BackupEngine(root: root, client: client, cacheURL: cache)
    }

    @Test func rulesKeepNoiseOut() {
        #expect(BackupRules.shouldUpload("library.json"))
        #expect(BackupRules.shouldUpload("Courses/Linear Algebra/Lecture notes/LA notes.pdf"))
        #expect(BackupRules.shouldUpload("Courses/LA/Lecture notes/LA notes.pdf.ink/pages/ABC.drawing"))
        #expect(BackupRules.shouldUpload("Inbox/jobs/job_1.json"))
        #expect(!BackupRules.shouldUpload(".open-1234"))
        #expect(!BackupRules.shouldUpload("Courses/LA/.DS_Store"))
        #expect(!BackupRules.shouldUpload(".trash/2026 old.pdf"))
        #expect(!BackupRules.shouldUpload("Logs/abc.log"))
        #expect(!BackupRules.shouldUpload("Exports/sheet.pdf"))
        #expect(!BackupRules.shouldUpload("Courses/LA/.notes.pdf.icloud"))
        // iCloud conflict copies of app-managed files are never uploaded (A13),
        // while user-numbered PDFs and notebooks still are.
        #expect(!BackupRules.shouldUpload("library(1).json"))
        #expect(!BackupRules.shouldUpload("library (1).json"))
        #expect(!BackupRules.shouldUpload("library 2.json"))
        #expect(!BackupRules.shouldUpload("Courses/LA/cards(1).json"))
        #expect(!BackupRules.shouldUpload("Courses/LA/cards (1).json"))
        #expect(!BackupRules.shouldUpload("Courses/LA/cards 2.json"))
        #expect(!BackupRules.shouldUpload("Courses/LA/Lecture notes/Notes.pdf.ink/document(1).json"))
        #expect(!BackupRules.shouldUpload("Courses/LA/Lecture notes/Notes.pdf.ink/document (2).json"))
        #expect(!BackupRules.shouldUpload("Courses/LA/Lecture notes/Notes.pdf.ink/pages/ABC (1).drawing"))
        #expect(!BackupRules.shouldUpload("Reviews/inst/2026-11(1).jsonl"))
        #expect(BackupRules.shouldUpload("Courses/LA/Example sheets/Sheet 2.pdf"))
        #expect(BackupRules.shouldUpload("Courses/LA/Lecture notes/Notes 2.pdf"))
        #expect(BackupRules.shouldUpload("Courses/LA/Lecture notes/Notes (1).pdf"))
        #expect(BackupRules.shouldUpload("Courses/LA/Notebooks/Week 2.mmnote/document.json"))
        #expect(BackupRules.priority("library.json") < BackupRules.priority("Courses/LA/notes.pdf"))
        // Local VPS server config and its conflict copies must never be uploaded back to the VPS.
        #expect(!BackupRules.shouldUpload("AI/server-config.json"))
        #expect(!BackupRules.shouldUpload("AI/server-config(1).json"))
        #expect(!BackupRules.shouldUpload("AI/server-config (1).json"))
        #expect(!BackupRules.shouldUpload("AI/server-config 2.json"))
        #expect(BackupRules.shouldUpload("AI/card-guidelines.md"))
    }

    @Test func serverConfigFileIsExcludedFromBackupAndAutoLoadsCleanly() async throws {
        let config = ServerConfigSync.makeFile(urlText: "  https://mm.example.test  ", token: "Bearer mm_secret_123")
        #expect(config.normalizedURL == "https://mm.example.test")
        #expect(config.normalizedToken == "mm_secret_123")

        let encoded = try JSONCoding.encode(config)
        let decoded = try JSONCoding.decode(ServerConfigFile.self, from: encoded)
        #expect(decoded.normalizedURL == "https://mm.example.test")
        #expect(decoded.normalizedToken == "mm_secret_123")

        // Fresh build (no local URL or token): adopts both from AI/server-config.json.
        let fresh = ServerConfigSync.autoLoad(localURL: "", hasLocalToken: false, from: decoded)
        #expect(fresh.adoptURL == "https://mm.example.test")
        #expect(fresh.adoptToken == "mm_secret_123")
        #expect(fresh.shouldApply)

        // Already configured locally: never overwrites existing values.
        let existing = ServerConfigSync.autoLoad(localURL: "https://other.example.test", hasLocalToken: true, from: decoded)
        #expect(existing.adoptURL == nil)
        #expect(existing.adoptToken == nil)
        #expect(!existing.shouldApply)

        // Partially configured locally (URL only): adopts only the missing token.
        let partial = ServerConfigSync.autoLoad(localURL: "https://other.example.test", hasLocalToken: false, from: decoded)
        #expect(partial.adoptURL == nil)
        #expect(partial.adoptToken == "mm_secret_123")

        // Invalid URL in file is ignored while valid token still loads.
        let badURL = ServerConfigFile(baseURL: "not a url", token: "mm_tok")
        let badDecision = ServerConfigSync.autoLoad(localURL: "", hasLocalToken: false, from: badURL)
        #expect(badDecision.adoptURL == nil)
        #expect(badDecision.adoptToken == "mm_tok")

        // BackupEngine never uploads AI/server-config.json even when AI/card-guidelines.md is uploaded.
        let root = try makeLibrary([
            "library.json": Data("{}".utf8),
            "AI/card-guidelines.md": Data("# rules".utf8),
            "AI/server-config.json": encoded,
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MockVPSServer()
        let report = try await engine(root, server).run()
        #expect(report.uploaded == 2)
        #expect(server.storedPaths == ["AI/card-guidelines.md", "library.json"])
        #expect(!server.storedPaths.contains("AI/server-config.json"))
    }

    @Test func backupSkipsAndReportsICloudConflictCopies() async throws {
        let root = try makeLibrary([
            "library.json": Data("{}".utf8),
            "library(1).json": Data("{\"conflict\":true}".utf8),
            "Courses/LA/cards.json": Data("[]".utf8),
            "Courses/LA/cards (1).json": Data("[]".utf8),
            "Courses/LA/Lecture notes/Notes 2.pdf": Data("pdf".utf8),
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MockVPSServer()

        let report = try await engine(root, server).run()
        #expect(report.uploaded == 3)
        #expect(report.skippedConflicts == ["Courses/LA/cards (1).json", "library(1).json"])
        #expect(server.storedPaths == ["Courses/LA/Lecture notes/Notes 2.pdf", "Courses/LA/cards.json", "library.json"])
    }

    @Test func uploadsEverythingThenSkipsUnchangedFiles() async throws {
        let root = try makeLibrary([
            "library.json": Data("{}".utf8),
            "AI/card-guidelines.md": Data("# rules".utf8),
            "Courses/Linear Algebra/cards.json": Data("[]".utf8),
            "Courses/Linear Algebra/Lecture notes/LA notes.pdf": Data(repeating: 7, count: 300_000),
            ".open-abc": Data("x".utf8),
            "Logs/a.log": Data("x".utf8),
            ".trash/old.txt": Data("x".utf8),
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MockVPSServer()
        let cache = root.deletingLastPathComponent().appendingPathComponent("cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cache) }

        let first = try await engine(root, server, cache: cache).run()
        #expect(first.uploaded == 4)
        #expect(first.isClean)
        #expect(server.storedPaths == ["AI/card-guidelines.md", "Courses/Linear Algebra/Lecture notes/LA notes.pdf",
                                       "Courses/Linear Algebra/cards.json", "library.json"])
        // the small important files go first
        let puts = server.requests.filter { $0.hasPrefix("PUT") }
        #expect(puts.first?.hasSuffix("library.json") == true || puts.first?.hasSuffix("card-guidelines.md") == true)
        #expect(puts.last?.hasSuffix("LA notes.pdf") == true)

        let second = try await engine(root, server, cache: cache).run()
        #expect(second.uploaded == 0)
        #expect(second.skipped == 4)
        #expect(server.requests.filter { $0.hasPrefix("PUT") }.count == 4)   // no new uploads

        // one file changes → only it goes up
        try Data("[1]".utf8).write(to: root.appendingPathComponent("Courses/Linear Algebra/cards.json"))
        let third = try await engine(root, server, cache: cache).run()
        #expect(third.uploaded == 1)
        #expect(server.fileData("Courses/Linear Algebra/cards.json") == Data("[1]".utf8))
    }

    @Test func existingMirrorFilesAreRecognisedWithoutACache() async throws {
        let data = Data("{}".utf8)
        let root = try makeLibrary(["library.json": data])
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MockVPSServer()
        server.seed(path: "library.json", data: data)
        let report = try await engine(root, server).run()
        #expect(report.uploaded == 0)
        #expect(report.skipped == 1)
    }

    @Test func offlineStopsTheWholePass() async throws {
        let root = try makeLibrary(["library.json": Data("{}".utf8)])
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MockVPSServer()
        server.failure = .notConnectedToInternet
        do { _ = try await engine(root, server).run(); Issue.record("expected offline") }
        catch let error as VPSError { #expect(error == .offline) }
    }

    @Test func wrongTokenIsReportedNotRetriedPerFile() async throws {
        let root = try makeLibrary(["library.json": Data("{}".utf8), "a.txt": Data("a".utf8)])
        defer { try? FileManager.default.removeItem(at: root) }
        let server = MockVPSServer()
        let client = VPSClient(configuration: VPSConfiguration(baseURL: URL(string: "https://vps.example.test")!, token: "wrong"),
                               transport: MockVPSTransport(server: server))
        do { _ = try await BackupEngine(root: root, client: client, cacheURL: nil).run(); Issue.record("expected 401") }
        catch let error as VPSError { if case .unauthorized = error {} else { Issue.record("got \(error)") } }
        #expect(server.requests.count == 1)
    }

    @Test func hashingMatchesTheServersView() throws {
        let root = try makeLibrary(["x.bin": Data(repeating: 3, count: 2_500_000)])
        defer { try? FileManager.default.removeItem(at: root) }
        let sha = try BackupHashing.sha256Hex(of: root.appendingPathComponent("x.bin"))
        #expect(sha == MockVPSServer.sha(Data(repeating: 3, count: 2_500_000)))
    }

    @Test func refusesToOverwriteNonEmptyRemoteWithZeroByteFileOrZeroCourseLibrary() async throws {
        let originalNotes = Data("non-empty pdf bytes".utf8)
        var populatedLibrary = LibraryManifest.makeNew(name: "MathsMaster")
        let yearID = populatedLibrary.years[0].id
        populatedLibrary.courses = [
            Course(id: UUID(), name: "Groups", yearID: yearID, term: .michaelmas, colour: .indigo, folder: "Courses/Groups", order: 0)
        ]
        let populatedLibraryData = try JSONCoding.encode(populatedLibrary)
        let emptyLibraryData = try JSONCoding.encode(LibraryManifest.makeNew(name: "MathsMaster"))

        let server = MockVPSServer()
        server.seed(path: "Courses/Groups/notes.pdf", data: originalNotes)
        server.seed(path: "library.json", data: populatedLibraryData)

        let root = try makeLibrary([
            "Courses/Groups/notes.pdf": Data(),
            "library.json": emptyLibraryData,
            "AI/card-guidelines.md": Data("# ok".utf8),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let report = try await engine(root, server).run()
        #expect(report.uploaded == 1)
        #expect(report.failures.count == 2)
        #expect(Set(report.failures.map(\.path)) == Set(["Courses/Groups/notes.pdf", "library.json"]))
        #expect(server.fileData("Courses/Groups/notes.pdf") == originalNotes)
        #expect(server.fileData("library.json") == populatedLibraryData)
        #expect(server.fileData("AI/card-guidelines.md") == Data("# ok".utf8))
    }

    @Test func allowsInitialUploadOfZeroCourseLibraryWhenRemoteIsMissing() async throws {
        let emptyLibraryData = try JSONCoding.encode(LibraryManifest.makeNew(name: "MathsMaster"))
        let server = MockVPSServer()
        let root = try makeLibrary(["library.json": emptyLibraryData])
        defer { try? FileManager.default.removeItem(at: root) }

        let report = try await engine(root, server).run()
        #expect(report.uploaded == 1)
        #expect(report.isClean)
        #expect(server.fileData("library.json") == emptyLibraryData)
    }
}
