import Foundation
import Testing
@testable import MathsMasterCore

@Suite struct LibraryFolderCreatorTests {
    private func tempParent() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mm-parent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func namesAreSanitised() {
        #expect(LibraryFolderCreator.sanitisedName("  My Maths  ") == "My Maths")
        #expect(LibraryFolderCreator.sanitisedName("") == "MathsMaster")
        #expect(LibraryFolderCreator.sanitisedName("   ") == "MathsMaster")
        #expect(LibraryFolderCreator.sanitisedName("..") == "MathsMaster")
        #expect(LibraryFolderCreator.sanitisedName("a/b:c") == "a-b-c")
    }

    @Test func createsMissingFolderThenBootstraps() throws {
        let parent = try tempParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let made = try LibraryFolderCreator.createFolder(named: "MathsMaster", in: parent)
        #expect(!made.existed)
        #expect(try LibraryBootstrap.openOrCreate(root: made.url).created)
    }

    @Test func existingLibraryIsReopenedNotReinitialised() throws {
        let parent = try tempParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let first = try LibraryFolderCreator.createFolder(named: "MathsMaster", in: parent)
        let opened = try LibraryBootstrap.openOrCreate(root: first.url)
        let manifestURL = first.url.appendingPathComponent("library.json")
        let before = try Data(contentsOf: manifestURL)
        let marker = first.url.appendingPathComponent("keep.txt")
        try Data("x".utf8).write(to: marker)

        let again = try LibraryFolderCreator.createFolder(named: " MathsMaster ", in: parent)
        #expect(again.existed)
        #expect(again.url == first.url)
        let reopened = try LibraryBootstrap.openOrCreate(root: again.url)
        #expect(!reopened.created)
        #expect(reopened.manifest.libraryID == opened.manifest.libraryID)
        #expect(try Data(contentsOf: manifestURL) == before)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func aFileWithTheNameIsAnError() throws {
        let parent = try tempParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        try Data("x".utf8).write(to: parent.appendingPathComponent("MathsMaster"))
        #expect(throws: LibraryFolderCreator.CreateError.self) {
            try LibraryFolderCreator.createFolder(named: "MathsMaster", in: parent)
        }
    }
}
