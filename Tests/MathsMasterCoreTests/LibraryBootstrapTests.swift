import Foundation
import Testing
@testable import MathsMasterCore

@Suite struct LibraryBootstrapTests {
    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mm-boot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func emptyFolderGetsNewLibrary() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try LibraryBootstrap.openOrCreate(root: root)
        #expect(result.created)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("library.json").path))
    }

    @Test func existingLibraryIsOpenedNotOverwritten() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var manifest = LibraryManifest.makeNew()
        let year = try #require(manifest.years.first)
        manifest.courses = [Course(id: UUID(), name: "Linear Algebra", yearID: year.id, term: .michaelmas, colour: .indigo, folder: "Courses/Linear Algebra", lectures: 24, examDate: nil, order: 0)]
        let url = root.appendingPathComponent("library.json")
        try JSONCoding.encode(manifest).write(to: url)
        let notes = root.appendingPathComponent("Courses/Linear Algebra/notes.txt")
        try FileManager.default.createDirectory(at: notes.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: notes)
        let before = try Data(contentsOf: url)

        let result = try LibraryBootstrap.openOrCreate(root: root)
        #expect(!result.created)
        #expect(result.manifest.libraryID == manifest.libraryID)
        #expect(result.manifest.courses.count == 1)
        #expect(try Data(contentsOf: url) == before)
        #expect(try Data(contentsOf: notes) == Data("keep".utf8))
    }

    @Test func evictedLibraryPlaceholderRefusesToOverwriteWithFreshManifest() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manifestURL = root.appendingPathComponent(LibraryLayout.manifestFile)
        let placeholderURL = LibraryLayout.iCloudPlaceholderURL(for: manifestURL)
        #expect(placeholderURL.lastPathComponent == ".library.json.icloud")
        #expect(LibraryLayout.realNameForICloudPlaceholder(placeholderURL.lastPathComponent) == "library.json")
        try Data("icloud-stub".utf8).write(to: placeholderURL)

        #expect(throws: LibraryBootstrapError.evictedInICloud) {
            _ = try LibraryBootstrap.openOrCreate(root: root)
        }
        #expect(!FileManager.default.fileExists(atPath: manifestURL.path))
        #expect(FileManager.default.fileExists(atPath: placeholderURL.path))
    }

    @Test func corruptExistingLibraryIsNotOverwritten() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manifestURL = root.appendingPathComponent(LibraryLayout.manifestFile)
        let broken = Data("{not valid json".utf8)
        try broken.write(to: manifestURL)

        #expect(throws: (any Error).self) {
            _ = try LibraryBootstrap.openOrCreate(root: root)
        }
        #expect(try Data(contentsOf: manifestURL) == broken)
    }

    @Test func jsonCodingParsesWholeAndFractionalISODatesConcurrently() async throws {
        struct Stamp: Codable, Equatable, Sendable { var at: Date }

        let whole = try #require(JSONCoding.parseISODate("2026-11-01T03:30:40Z"))
        let offset = try #require(JSONCoding.parseISODate("2026-11-01T04:30:40+01:00"))
        #expect(whole == offset)

        let millis = try #require(JSONCoding.parseISODate("2026-11-01T03:30:40.395Z"))
        #expect(abs(millis.timeIntervalSince(whole) - 0.395) < 0.001)

        let micros = try #require(JSONCoding.parseISODate("2026-11-01T03:30:40.125000Z"))
        #expect(abs(micros.timeIntervalSince(whole) - 0.125) < 0.001)

        #expect(JSONCoding.parseISODate("not-a-date") == nil)
        #expect(JSONCoding.parseISODate("") == nil)

        // Concurrent decoding across many tasks verifies thread-safe ISO-8601 parsing (A14).
        let payloads = [
            Data(#"{"at":"2026-11-01T03:30:40Z"}"#.utf8),
            Data(#"{"at":"2026-11-01T03:30:40.395Z"}"#.utf8),
        ]
        try await withThrowingTaskGroup(of: Date.self) { group in
            for i in 0..<64 {
                let payload = payloads[i % payloads.count]
                group.addTask {
                    try JSONCoding.decode(Stamp.self, from: payload).at
                }
            }
            var count = 0
            for try await date in group {
                #expect(date == whole || abs(date.timeIntervalSince(whole) - 0.395) < 0.001)
                count += 1
            }
            #expect(count == 64)
        }
    }
}
