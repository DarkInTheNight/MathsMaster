import Foundation
import Testing
@testable import MathsMasterCore

/// Deleting: the catalogue no longer offers Introduction to Mechanics, and everything the user deletes goes to
/// Recently Deleted (files, with a record) or becomes a tombstone (cards), so it can be restored.
@Suite struct DeleteTests {
    // MARK: Helpers

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mm-trash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ text: String, to root: URL, _ path: String) throws {
        let url = path.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1)) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ root: URL, _ path: String) -> String? {
        let url = path.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1)) }
        return (try? Data(contentsOf: url)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func exists(_ root: URL, _ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1)) }.path)
    }

    private func course(_ name: String, in manifest: LibraryManifest, order: Int = 0) -> Course {
        Course(id: UUID(), name: name, yearID: manifest.years[0].id, term: .michaelmas, colour: .teal,
               folder: "Courses/\(name)", lectures: 24, examDate: nil, order: order)
    }

    // MARK: Catalogue

    @Test func introductionToMechanicsIsGoneFromTheCatalogue() {
        #expect(CourseTemplate.all.allSatisfy { $0.name != "Introduction to Mechanics" })
        #expect(CourseTemplate.template(named: "Introduction to Mechanics") == nil)
        #expect(CourseTemplate.partIA.count == 10)
    }

    @Test func aSavedIntroductionToMechanicsKeepsItsDataAndCanBeDeleted() throws {
        var m = LibraryManifest.makeNew()
        let saved = course("Introduction to Mechanics", in: m)
        m.courses = [saved, course("Linear Algebra", in: m, order: 1)]
        m.migrateCatalogue()
        #expect(m.courses.count == 2)
        let kept = try #require(m.course(saved.id))
        #expect(kept.name == "Introduction to Mechanics")
        #expect(kept.folder == "Courses/Introduction to Mechanics")
        let removed = m.removeCourse(saved.id)
        #expect(removed?.id == saved.id)
        #expect(m.courses.map(\.name) == ["Linear Algebra"])
    }

    // MARK: Moving files to Recently Deleted and back

    @Test func deletingANotebookMovesItAndRestoreBringsItBack() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("{}", to: root, "Courses/LA/Notebooks/Week 1.mmnote/document.json")
        try write("ink", to: root, "Courses/LA/Notebooks/Week 1.mmnote/pages/a.drawing")
        let trash = LibraryTrash(root: root)

        let record = try trash.trash(kind: .document, title: "Week 1", detail: "Notebook in LA",
                                     relativePaths: ["Courses/LA/Notebooks/Week 1.mmnote"], courseID: UUID(), courseName: "LA")
        #expect(!exists(root, "Courses/LA/Notebooks/Week 1.mmnote"))
        #expect(trash.list().map(\.id) == [record.id])
        #expect(trash.list().first?.title == "Week 1")
        // The files are still on disk, inside .trash.
        let stored = try #require(record.items.first?.stored)
        #expect(read(root, ".trash/\(record.id.uuidString)/\(stored)/pages/a.drawing") == "ink")

        let restored = try trash.restore(record)
        #expect(restored == ["Courses/LA/Notebooks/Week 1.mmnote"])
        #expect(read(root, "Courses/LA/Notebooks/Week 1.mmnote/pages/a.drawing") == "ink")
        #expect(trash.list().isEmpty)
        #expect(!exists(root, ".trash/\(record.id.uuidString)"))
    }

    @Test func aPDFAndItsAnnotationsMoveAndRestoreTogether() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("pdf", to: root, "Courses/LA/Lecture notes/Notes.pdf")
        try write("{}", to: root, "Courses/LA/Lecture notes/Notes.pdf.ink/document.json")
        let trash = LibraryTrash(root: root)
        let paths = ["Courses/LA/Lecture notes/Notes.pdf", "Courses/LA/Lecture notes/Notes.pdf.ink"]
        let record = try trash.trash(kind: .document, title: "Notes", detail: "", relativePaths: paths)
        #expect(!exists(root, paths[0]) && !exists(root, paths[1]))

        // The old place was taken in the meantime (the PDF was imported again): both come back under one new name.
        try write("new pdf", to: root, paths[0])
        let restored = try trash.restore(record)
        #expect(restored == ["Courses/LA/Lecture notes/Notes 2.pdf", "Courses/LA/Lecture notes/Notes 2.pdf.ink"])
        #expect(read(root, paths[0]) == "new pdf")
        #expect(read(root, restored[0]) == "pdf")
        #expect(read(root, restored[1] + "/document.json") == "{}")
    }

    @Test func renamedDocumentRestoreRewritesPDFLinksInManifest() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let oldPDF = "Courses/LA/Lecture notes/Notes.pdf"
        let oldSidecar = "Courses/LA/Lecture notes/Notes.pdf.ink"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let manifest = DocumentManifest(
            id: UUID(),
            kind: .lectureNotes,
            title: "Notes",
            sourcePDF: "Notes.pdf",
            pages: [
                Page(background: .pdf(path: oldPDF, pageIndex: 0)),
                Page(background: .template(.default)),
                Page(background: .pdf(path: oldPDF, pageIndex: 1)),
            ],
            createdAt: now,
            updatedAt: now
        )
        try write("old pdf", to: root, oldPDF)
        let manifestURL = root.appendingPathComponent(oldSidecar).appendingPathComponent("document.json")
        try FileManager.default.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONCoding.encode(manifest).write(to: manifestURL)

        let trash = LibraryTrash(root: root)
        let record = try trash.trash(kind: .document, title: "Notes", detail: "", relativePaths: [oldPDF, oldSidecar])
        // A different Notes.pdf takes the original slot before restore.
        try write("new pdf", to: root, oldPDF)

        let restored = try trash.restore(record)
        #expect(restored == ["Courses/LA/Lecture notes/Notes 2.pdf", "Courses/LA/Lecture notes/Notes 2.pdf.ink"])

        let restoredManifestURL = root.appendingPathComponent(restored[1]).appendingPathComponent("document.json")
        let updated = try JSONCoding.decode(DocumentManifest.self, from: try Data(contentsOf: restoredManifestURL))
        #expect(updated.sourcePDF == "Notes 2.pdf")
        #expect(updated.pages[0].background == .pdf(path: "Courses/LA/Lecture notes/Notes 2.pdf", pageIndex: 0))
        #expect(updated.pages[1].background == .template(.default))
        #expect(updated.pages[2].background == .pdf(path: "Courses/LA/Lecture notes/Notes 2.pdf", pageIndex: 1))
    }

    @Test func renamedCourseRestoreRewritesDocumentPDFPrefixes() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let manifest = DocumentManifest(
            id: UUID(),
            kind: .lectureNotes,
            title: "Notes",
            sourcePDF: "Notes.pdf",
            pages: [Page(background: .pdf(path: "Courses/Groups/Lecture notes/Notes.pdf", pageIndex: 0))],
            createdAt: now,
            updatedAt: now
        )
        let manifestURL = root.appendingPathComponent("Courses/Groups/Lecture notes/Notes.pdf.ink/document.json")
        try FileManager.default.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONCoding.encode(manifest).write(to: manifestURL)

        let trash = LibraryTrash(root: root)
        var lib = LibraryManifest.makeNew()
        let old = course("Groups", in: lib)
        lib.courses = [old]
        try trash.trash(kind: .course, title: "Groups", detail: "", relativePaths: [old.folder], course: old, courseID: old.id)
        try write("new", to: root, "Courses/Groups/cards.json")

        let paths = try trash.restore(try #require(trash.list().first))
        #expect(paths == ["Courses/Groups 2"])
        let updatedURL = root.appendingPathComponent("Courses/Groups 2/Lecture notes/Notes.pdf.ink/document.json")
        let updated = try JSONCoding.decode(DocumentManifest.self, from: try Data(contentsOf: updatedURL))
        #expect(updated.pages[0].background == .pdf(path: "Courses/Groups 2/Lecture notes/Notes.pdf", pageIndex: 0))
    }

    @Test func aCourseFolderIsDeletedWithEverythingInItAndRestoredWhole() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("{}", to: root, "Courses/Groups/course.json")
        try write("[]", to: root, "Courses/Groups/cards.json")
        try write("x", to: root, "Courses/Groups/Notebooks/N.mmnote/document.json")
        let trash = LibraryTrash(root: root)
        var m = LibraryManifest.makeNew()
        let groups = course("Groups", in: m)
        m.courses = [groups]

        let record = try trash.trash(kind: .course, title: "Groups", detail: "With 1 notebook.", relativePaths: [groups.folder],
                                     course: groups, courseID: groups.id, courseName: "Groups")
        m.removeCourse(groups.id)
        #expect(m.courses.isEmpty)
        #expect(!exists(root, "Courses/Groups"))

        let listed = try #require(trash.list().first)
        #expect(listed.course == groups)
        let paths = try trash.restore(listed)
        #expect(paths == ["Courses/Groups"])
        let restoredCourse = m.restoreCourse(groups, folder: paths[0])
        let back = try #require(restoredCourse)
        #expect(back.id == groups.id && back.folder == "Courses/Groups")
        #expect(read(root, "Courses/Groups/Notebooks/N.mmnote/document.json") == "x")
        #expect(read(root, "Courses/Groups/cards.json") == "[]")
        _ = record
    }

    @Test func restoringACourseWhoseNameWasReusedGetsAFreeFolder() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("old", to: root, "Courses/Groups/cards.json")
        let trash = LibraryTrash(root: root)
        var m = LibraryManifest.makeNew()
        let old = course("Groups", in: m)
        m.courses = [old]
        try trash.trash(kind: .course, title: "Groups", detail: "", relativePaths: [old.folder], course: old, courseID: old.id)
        m.removeCourse(old.id)
        try write("new", to: root, "Courses/Groups/cards.json")   // the owner added Groups again

        let paths = try trash.restore(try #require(trash.list().first))
        #expect(paths == ["Courses/Groups 2"])
        #expect(read(root, "Courses/Groups/cards.json") == "new")
        #expect(read(root, "Courses/Groups 2/cards.json") == "old")
        let restoredCourse = m.restoreCourse(old, folder: paths[0])
        let back = try #require(restoredCourse)
        #expect(back.folder == "Courses/Groups 2")
        // Restoring twice does nothing.
        let again = m.restoreCourse(old, folder: "Courses/Groups 3")
        #expect(again == nil)
        #expect(m.courses.count == 1)
    }

    @Test func aCourseWhoseYearIsGoneComesBackInTheCurrentYear() {
        var m = LibraryManifest.makeNew()
        var c = course("Groups", in: m)
        c.yearID = UUID()
        let back = m.restoreCourse(c, folder: c.folder)
        #expect(back?.yearID == m.currentYear?.id)
    }

    @Test func aCourseWithNoFolderYetCanStillBeDeletedAndRestored() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let trash = LibraryTrash(root: root)
        let m = LibraryManifest.makeNew()
        let c = course("Empty", in: m)
        let record = try trash.trash(kind: .course, title: "Empty", detail: "", relativePaths: [c.folder], course: c, courseID: c.id)
        #expect(record.items.isEmpty)
        #expect(try trash.restore(trash.list()[0]).isEmpty)
        #expect(trash.list().isEmpty)
    }

    @Test func deletingSomethingThatIsNotThereFailsAndLeavesNothingBehind() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let trash = LibraryTrash(root: root)
        #expect(throws: TrashError.nothingToDelete) {
            try trash.trash(kind: .document, title: "x", detail: "", relativePaths: ["Courses/Nope/x.pdf"])
        }
        #expect(trash.list().isEmpty)
    }

    @Test func aFailedMovePutsEverythingBack() throws {
        struct Boom: Error {}
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("a", to: root, "Courses/LA/a.pdf")
        try write("b", to: root, "Courses/LA/a.pdf.ink/document.json")
        var calls = 0
        let trash = LibraryTrash(root: root, move: { from, to in
            calls += 1
            if calls == 2 { throw Boom() }          // the second item can't be moved
            try FileManager.default.moveItem(at: from, to: to)
        })
        #expect(throws: Boom.self) {
            try trash.trash(kind: .document, title: "a", detail: "", relativePaths: ["Courses/LA/a.pdf", "Courses/LA/a.pdf.ink"])
        }
        #expect(read(root, "Courses/LA/a.pdf") == "a")
        #expect(read(root, "Courses/LA/a.pdf.ink/document.json") == "b")
        #expect(LibraryTrash(root: root).list().isEmpty)
    }

    @Test func newestFirstAndEmptyingRemovesEverything() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("1", to: root, "Courses/LA/one.pdf")
        try write("2", to: root, "Courses/LA/two.pdf")
        try write("loose", to: root, ".trash/2026-11-01T10-00-00Z old.drawing")   // left by an older version: not listed, not touched
        let trash = LibraryTrash(root: root)
        let first = try trash.trash(kind: .document, title: "one", detail: "", relativePaths: ["Courses/LA/one.pdf"], now: Date(timeIntervalSince1970: 1000))
        let second = try trash.trash(kind: .document, title: "two", detail: "", relativePaths: ["Courses/LA/two.pdf"], now: Date(timeIntervalSince1970: 2000))
        #expect(trash.list().map(\.id) == [second.id, first.id])

        trash.purge(first)
        #expect(trash.list().map(\.id) == [second.id])
        trash.purgeAll()
        #expect(trash.list().isEmpty)
        #expect(!exists(root, "Courses/LA/two.pdf"))                // permanently gone
        #expect(read(root, ".trash/2026-11-01T10-00-00Z old.drawing") == "loose")
    }

    @Test func recordsSurviveTheJSONRoundTrip() throws {
        let m = LibraryManifest.makeNew()
        let c = course("Groups", in: m)
        let record = TrashRecord(id: UUID(), kind: .course, title: "Groups", detail: "d", deletedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                 items: [TrashItem(original: "Courses/Groups", stored: "items/0/Groups")], course: c, courseID: c.id, courseName: "Groups")
        let data = try JSONCoding.encode(record)
        #expect(try JSONCoding.decode(TrashRecord.self, from: data) == record)
    }

    @Test func restoredNamesKeepTheExtensionAndPairing() {
        #expect(LibraryTrash.stem(ofFileName: "Notes.pdf") == "Notes")
        #expect(LibraryTrash.stem(ofFileName: "Week 1.mmnote") == "Week 1")
        #expect(LibraryTrash.stem(ofFileName: "Probability 1.5") == "Probability 1.5")
        #expect(LibraryTrash.renamed(path: "Courses/A/Notes.pdf.ink", stem: "Notes", number: 3) == "Courses/A/Notes 3.pdf.ink")
        #expect(LibraryTrash.renamed(path: "Courses/Probability 1.5", stem: "Probability 1.5", number: 2) == "Courses/Probability 1.5 2")
    }

    // MARK: Cards

    @Test func aDeletedCardLeavesReviewButItsHistoryIsKeptAndRestoreResumesIt() {
        let t0 = Date(timeIntervalSince1970: 1_793_523_600)
        let f = FSRS(FSRSParameters(enableFuzz: false))
        let course = UUID()
        let card = Card.new(courseID: course, front: "Define a group", back: "…", now: t0)
        let log = [ReviewEntry(card: card.id, t: t0, rating: .good, ms: 4000),
                   ReviewEntry(card: card.id, t: t0.addingTimeInterval(600), rating: .good, ms: 3000)]
        let states = f.replay(log)
        let later = t0.addingTimeInterval(30 * 86_400)
        let queue = ReviewQueue(fsrs: f, now: later)

        #expect(queue.build(cards: [card], states: states, newLimit: 5, allowsNew: { _ in true }).count == 1)

        let deleted = CardTrash.deleted(card, at: later)
        #expect(deleted.isDeleted)
        #expect(queue.build(cards: [deleted], states: states, newLimit: 5, allowsNew: { _ in true }).isEmpty)
        // The log is never edited, so the schedule replays exactly as before.
        #expect(f.replay(log) == states)

        let back = CardTrash.restored(deleted, at: later.addingTimeInterval(5))
        #expect(!back.isDeleted)
        #expect(queue.build(cards: [back], states: states, newLimit: 5, allowsNew: { _ in true }).count == 1)
    }

    @Test func aRestoredCardBeatsItsDeletionInADeckMerge() {
        let t0 = Date(timeIntervalSince1970: 1_793_523_600)
        let card = Card.new(courseID: UUID(), front: "f", back: "b", now: t0)
        let deleted = CardTrash.deleted(card, at: t0.addingTimeInterval(100))
        let restored = CardTrash.restored(deleted, at: t0.addingTimeInterval(200))
        #expect(DeckMerge.merge([deleted], [restored])[0].isDeleted == false)
        #expect(DeckMerge.merge([restored], [deleted])[0].isDeleted == false)
        // Even a clock that is behind can't make the restore lose.
        let skewed = CardTrash.restored(deleted, at: t0)
        #expect(skewed.updatedAt > deleted.deletedAt!)
        #expect(DeckMerge.merge([deleted], [skewed])[0].isDeleted == false)
    }

    @Test func recentlyDeletedCardsAreNewestFirstAndExpireAfterSixtyDays() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let course = UUID()
        let live = Card.new(courseID: course, front: "live", back: "b", now: now)
        let recent = CardTrash.deleted(Card.new(courseID: course, front: "recent", back: "b", now: now), at: now.addingTimeInterval(-86_400))
        let newest = CardTrash.deleted(Card.new(courseID: course, front: "newest", back: "b", now: now), at: now.addingTimeInterval(-60))
        let old = CardTrash.deleted(Card.new(courseID: course, front: "old", back: "b", now: now), at: now.addingTimeInterval(-61 * 86_400))
        let shown = CardTrash.recentlyDeleted([live, recent, newest, old], now: now)
        #expect(shown.map(\.front) == ["newest", "recent"])
        #expect(CardTrash.daysLeft(recent, now: now) == 59)
        #expect(CardTrash.daysLeft(live, now: now) == nil)
        #expect(DeckMerge.purgeTombstones([live, recent, old], now: now).count == 2)
    }

    // MARK: Wording

    @Test func theCourseConfirmationSaysWhatElseGoesWithIt() {
        let contents = CourseContents(lectureNotes: 1, exampleSheets: 4, notebooks: 2, cards: 120)
        #expect(contents.summary == "1 lecture notes PDF, 4 example sheets, 2 notebooks and 120 cards")
        let message = DeleteCopy.course(contents: contents)
        #expect(message.contains("4 example sheets"))
        #expect(message.contains("120 cards"))
        #expect(message.contains("Recently Deleted"))
        #expect(CourseContents(notebooks: 1).summary == "1 notebook")
        #expect(CourseContents(lectureNotes: 2, cards: 1).summary == "2 lecture notes PDFs and 1 card")
        #expect(CourseContents().isEmpty && CourseContents().summary == nil)
        #expect(DeleteCopy.course(contents: CourseContents()).contains("nothing in it"))
        #expect(DeleteCopy.title("Linear Algebra") == "Delete “Linear Algebra”?")
        for kind in DocumentKind.allCases { #expect(DeleteCopy.document(kind: kind).contains("Recently Deleted")) }
    }
}
