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
}
