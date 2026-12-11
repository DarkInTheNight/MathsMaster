import Foundation
import Testing
@testable import MathsMasterCore

// MARK: - B4: FSRS-6 Study-Day Elapsed Time & DST-Safe StudyDay

@Suite struct B4StudyDayFSRSTests {
    private func londonCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/London")!
        return cal
    }

    private func date(
        year: Int, month: Int, day: Int,
        hour: Int, minute: Int = 0, second: Int = 0,
        calendar: Calendar
    ) -> Date {
        let comps = DateComponents(
            timeZone: calendar.timeZone,
            year: year, month: month, day: day,
            hour: hour, minute: minute, second: second
        )
        return calendar.date(from: comps)!
    }

    @Test func lateNightToNextMorningCountsAsOneFullStudyDay() {
        let london = londonCalendar()
        let f = FSRS(FSRSParameters(enableFuzz: false), calendar: london)

        // Study at 23:30 Monday (GMT) and graduate into .review phase.
        let monNightStart = date(year: 2026, month: 11, day: 2, hour: 23, minute: 20, calendar: london)
        let monNightGrad = date(year: 2026, month: 11, day: 2, hour: 23, minute: 30, calendar: london)
        var card = CardSchedule.new
        card = f.review(card, rating: .again, at: monNightStart)
        card = f.review(card, rating: .good, at: monNightGrad)
        #expect(card.phase == .review)

        // Review next morning at 09:00 Tuesday (only 9.5 wall-clock hours later, across 4:00 AM rollover).
        let tueMorning = date(year: 2026, month: 11, day: 3, hour: 9, minute: 0, calendar: london)
        #expect(FSRS.wholeDays(from: monNightGrad, to: tueMorning) == 0)
        #expect(f.elapsedDays(of: card, at: tueMorning) == 1)

        let r = f.retrievability(of: card, at: tueMorning)
        let expectedR = f.retrievability(elapsedDays: 1, stability: card.stability!)
        #expect(abs(r - expectedR) < 1e-12)
        #expect(r < 1.0)

        let next = f.review(card, rating: .good, at: tueMorning)
        let expectedLongTerm = f.nextStability(d: card.difficulty!, s: card.stability!, r: expectedR, rating: .good)
        let wrongShortTerm = f.shortTermStability(card.stability!, .good)
        #expect(abs(next.stability! - expectedLongTerm) < 1e-9)
        #expect(next.stability! > wrongShortTerm * 2)
    }

    @Test func sameStudyDayReviewStaysShortTerm() {
        let london = londonCalendar()
        let f = FSRS(FSRSParameters(enableFuzz: false), calendar: london)

        let monNight = date(year: 2026, month: 11, day: 2, hour: 23, minute: 30, calendar: london)
        var card = CardSchedule.new
        card = f.review(card, rating: .easy, at: monNight)
        #expect(card.phase == .review)

        // 01:30 Tuesday is still before the 4:00 AM rollover -> same study day (2026-11-02).
        let tue130AM = date(year: 2026, month: 11, day: 3, hour: 1, minute: 30, calendar: london)
        #expect(StudyDay.day(of: monNight, calendar: london) == StudyDay.day(of: tue130AM, calendar: london))
        #expect(f.elapsedDays(of: card, at: tue130AM) == 0)

        let afterSameNight = f.review(card, rating: .good, at: tue130AM)
        let expectedShort = f.shortTermStability(card.stability!, .good)
        #expect(abs(afterSameNight.stability! - expectedShort) < 1e-9)

        // Also 09:00 -> 17:00 same day stays short-term.
        let morning = date(year: 2026, month: 11, day: 4, hour: 9, minute: 0, calendar: london)
        let afternoon = date(year: 2026, month: 11, day: 4, hour: 17, minute: 0, calendar: london)
        let card2 = f.review(CardSchedule.new, rating: .easy, at: morning)
        #expect(f.elapsedDays(of: card2, at: afternoon) == 0)
        let afterAfternoon = f.review(card2, rating: .good, at: afternoon)
        #expect(abs(afterAfternoon.stability! - f.shortTermStability(card2.stability!, .good)) < 1e-9)
    }

    @Test func studyDayRolloverStaysAtFourAMAcrossBSTAndGMTDSTTransitions() {
        let london = londonCalendar()

        // 1. Spring forward in Cambridge: 2026-03-29 (clocks jump 01:00 GMT -> 02:00 BST).
        let springMorning = date(year: 2026, month: 3, day: 29, hour: 9, minute: 0, calendar: london)
        let springStart = StudyDay.start(of: springMorning, calendar: london)
        let springStartComps = london.dateComponents([.year, .month, .day, .hour, .minute, .second], from: springStart)
        #expect(springStartComps.year == 2026 && springStartComps.month == 3 && springStartComps.day == 29)
        #expect(springStartComps.hour == 4 && springStartComps.minute == 0 && springStartComps.second == 0)

        // 03:30 BST on spring-forward day is still BEFORE 4:00 AM -> study day is 2026-03-28.
        let springBefore4 = date(year: 2026, month: 3, day: 29, hour: 3, minute: 30, calendar: london)
        #expect(StudyDay.day(of: springBefore4, calendar: london) == CalendarDate(year: 2026, month: 3, day: 28))
        let springBefore4Start = StudyDay.start(of: springBefore4, calendar: london)
        let prevComps = london.dateComponents([.day, .hour, .minute], from: springBefore4Start)
        #expect(prevComps.day == 28 && prevComps.hour == 4 && prevComps.minute == 0)

        // 04:05 BST on spring-forward day is AFTER 4:00 AM -> study day is 2026-03-29.
        let springAfter4 = date(year: 2026, month: 3, day: 29, hour: 4, minute: 5, calendar: london)
        #expect(StudyDay.day(of: springAfter4, calendar: london) == CalendarDate(year: 2026, month: 3, day: 29))

        // End of Saturday 2026-03-28 study day is exactly 04:00 BST on 2026-03-29.
        let satNoon = date(year: 2026, month: 3, day: 28, hour: 12, minute: 0, calendar: london)
        let satEnd = StudyDay.end(of: satNoon, calendar: london)
        let satEndComps = london.dateComponents([.day, .hour, .minute], from: satEnd)
        #expect(satEndComps.day == 29 && satEndComps.hour == 4 && satEndComps.minute == 0)

        // Studying at 23:30 GMT Sat -> 09:00 BST Sun (only 8.5 real hours!) still counts as 1 full study day.
        let satLate = date(year: 2026, month: 3, day: 28, hour: 23, minute: 30, calendar: london)
        #expect(StudyDay.elapsedDays(from: satLate, to: springMorning, calendar: london) == 1)

        // 2. Fall back in Cambridge: 2026-10-25 (clocks repeat 01:00–02:00 BST -> GMT).
        let fallMorning = date(year: 2026, month: 10, day: 25, hour: 9, minute: 0, calendar: london)
        let fallStart = StudyDay.start(of: fallMorning, calendar: london)
        let fallStartComps = london.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fallStart)
        #expect(fallStartComps.year == 2026 && fallStartComps.month == 10 && fallStartComps.day == 25)
        #expect(fallStartComps.hour == 4 && fallStartComps.minute == 0 && fallStartComps.second == 0)

        // 03:30 GMT on fall-back day is BEFORE 4:00 AM -> study day is 2026-10-24.
        let fallBefore4 = date(year: 2026, month: 10, day: 25, hour: 3, minute: 30, calendar: london)
        #expect(StudyDay.day(of: fallBefore4, calendar: london) == CalendarDate(year: 2026, month: 10, day: 24))

        // 04:05 GMT on fall-back day is AFTER 4:00 AM -> study day is 2026-10-25.
        let fallAfter4 = date(year: 2026, month: 10, day: 25, hour: 4, minute: 5, calendar: london)
        #expect(StudyDay.day(of: fallAfter4, calendar: london) == CalendarDate(year: 2026, month: 10, day: 25))

        let oct24Noon = date(year: 2026, month: 10, day: 24, hour: 12, minute: 0, calendar: london)
        let oct24End = StudyDay.end(of: oct24Noon, calendar: london)
        let oct24EndComps = london.dateComponents([.day, .hour, .minute], from: oct24End)
        #expect(oct24EndComps.day == 25 && oct24EndComps.hour == 4 && oct24EndComps.minute == 0)

        let oct24Late = date(year: 2026, month: 10, day: 24, hour: 23, minute: 30, calendar: london)
        #expect(StudyDay.elapsedDays(from: oct24Late, to: fallMorning, calendar: london) == 1)
    }
}

// MARK: - B3: iCloud Conflict Merging & Disposable Local SQLite3 Cache

@Suite struct B3ConflictMergeAndSQLiteCacheTests {
    static let t0 = Date(timeIntervalSince1970: 1_793_523_600)

    private func tempDir(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func plainResolver(root: URL) -> ConflictFileResolver {
        ConflictFileResolver(
            root: root,
            readData: { try Data(contentsOf: $0) },
            writeData: { data, url in
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            },
            move: { try FileManager.default.moveItem(at: $0, to: $1) }
        )
    }

    @Test func libraryJsonMergesConflictCopiesOnReadAndBeforeWriteViaLibraryTrash() throws {
        let root = try tempDir("mm-b3-lib")
        defer { try? FileManager.default.removeItem(at: root) }
        let year = AcademicYear.partIB2026

        let courseA = Course(
            id: UUID(), name: "Linear Algebra", yearID: year.id, term: .michaelmas,
            colour: .indigo, folder: "Courses/Linear Algebra", lectures: 24, examDate: nil, order: 0,
            updatedAt: Self.t0
        )
        var courseANewer = courseA
        courseANewer.name = "Linear Algebra (IB)"
        courseANewer.updatedAt = Self.t0.addingTimeInterval(120)

        let courseB = Course(
            id: UUID(), name: "Analysis II", yearID: year.id, term: .lent,
            colour: .teal, folder: "Courses/Analysis II", lectures: 24, examDate: nil, order: 0,
            updatedAt: Self.t0.addingTimeInterval(60)
        )
        let courseC = Course(
            id: UUID(), name: "Groups, Rings and Modules", yearID: year.id, term: .lent,
            colour: .amber, folder: "Courses/GRM", lectures: 24, examDate: nil, order: 1,
            updatedAt: Self.t0.addingTimeInterval(90)
        )

        let base = LibraryManifest(
            libraryID: UUID(), name: "MathsMaster", years: [year], courses: [courseA],
            createdAt: Self.t0, updatedAt: Self.t0
        )
        var conflict1 = base
        conflict1.courses = [courseANewer, courseB]
        conflict1.updatedAt = Self.t0.addingTimeInterval(120)

        var conflict2 = base
        conflict2.courses = [courseA, courseC]
        conflict2.updatedAt = Self.t0.addingTimeInterval(90)

        let canonicalURL = root.appendingPathComponent("library.json")
        let copy1URL = root.appendingPathComponent("library(1).json")
        let copy2URL = root.appendingPathComponent("library 2.json")
        try JSONCoding.encode(base).write(to: canonicalURL)
        try JSONCoding.encode(conflict1).write(to: copy1URL)
        try JSONCoding.encode(conflict2).write(to: copy2URL)

        // Merge-on-read via LibraryBootstrap.openOrCreate
        let opened = try LibraryBootstrap.openOrCreate(root: root)
        #expect(!opened.created)
        #expect(opened.manifest.courses.count == 3)
        #expect(opened.manifest.course(courseA.id)?.name == "Linear Algebra (IB)")
        #expect(opened.manifest.course(courseB.id) != nil)
        #expect(opened.manifest.course(courseC.id) != nil)
        #expect(!FileManager.default.fileExists(atPath: copy1URL.path))
        #expect(!FileManager.default.fileExists(atPath: copy2URL.path))

        // Both merged conflict copies must be safely stored in LibraryTrash (.conflictCopy).
        let trashRecords = LibraryTrash(root: root).list()
        #expect(trashRecords.count == 2)
        #expect(trashRecords.allSatisfy { $0.kind == .conflictCopy })

        // Merge-before-write when a new conflict `library (1).json` appears while deleting courseC locally.
        let courseD = Course(
            id: UUID(), name: "Complex Analysis", yearID: year.id, term: .lent,
            colour: .violet, folder: "Courses/Complex Analysis", lectures: 16, examDate: nil, order: 2,
            updatedAt: Self.t0.addingTimeInterval(200)
        )
        var remoteCopy = opened.manifest
        remoteCopy.courses.append(courseD)
        remoteCopy.updatedAt = Self.t0.addingTimeInterval(200)
        let copy3URL = root.appendingPathComponent("library (1).json")
        try JSONCoding.encode(remoteCopy).write(to: copy3URL)

        var localEdited = opened.manifest
        localEdited.removeCourse(courseC.id)
        localEdited.updatedAt = Self.t0.addingTimeInterval(300)

        let resolver = plainResolver(root: root)
        let written = try resolver.writeMerging(localEdited, to: canonicalURL) { a, b, aMod, bMod in
            ConflictMerge.merge(a, b, aModified: aMod, bModified: bMod, excludingCourseIDs: [courseC.id])
        }
        #expect(written.mergedConflictCount == 1)
        #expect(written.value.course(courseC.id) == nil)
        #expect(written.value.course(courseD.id) != nil)
        #expect(written.value.courses.count == 3)
        #expect(!FileManager.default.fileExists(atPath: copy3URL.path))
        #expect(LibraryTrash(root: root).list().count == 3)
    }

    @Test func documentJsonMergesConflictCopiesPreservingPagesAndPastPaperMeta() throws {
        let root = try tempDir("mm-b3-doc")
        defer { try? FileManager.default.removeItem(at: root) }
        let pkg = root.appendingPathComponent("Courses/Analysis/Past papers/2024 Paper 2.sheet")
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)

        let docID = UUID()
        let page1 = Page(id: UUID(), background: .template(.default), question: 1)
        let page2 = Page(id: UUID(), background: .template(.default), question: 2)
        let page3 = Page(id: UUID(), background: .template(.default), question: 3)

        let canonicalDoc = DocumentManifest(
            id: docID, kind: .pastPaper, title: "2024 Paper 2", sourcePDF: "2024 Paper 2.pdf",
            pages: [page1, page2],
            bookmarks: [Bookmark(id: UUID(), title: "Q1", pageID: page1.id)],
            tags: ["revision"],
            sheet: ExampleSheetInfo(questions: [
                SheetQuestion(number: 1, status: .done),
                SheetQuestion(number: 2, status: .notStarted),
            ]),
            pastPaperMeta: PastPaperMeta(
                year: 2024, paper: "Paper 2", section: "Section II",
                elapsedSecondsByQuestion: [1: 600, 2: 120],
                gradeByQuestion: [1: .alpha]
            ),
            createdAt: Self.t0, updatedAt: Self.t0
        )

        var conflictDoc = canonicalDoc
        conflictDoc.pages = [page1, page3]
        conflictDoc.tags = ["timed"]
        conflictDoc.sheet = ExampleSheetInfo(questions: [
            SheetQuestion(number: 1, status: .notStarted),
            SheetQuestion(number: 2, status: .stuck),
        ])
        conflictDoc.pastPaperMeta = PastPaperMeta(
            year: 2024, paper: "Paper 2", section: "Section II",
            elapsedSecondsByQuestion: [1: 450, 2: 900],
            gradeByQuestion: [2: .beta]
        )
        conflictDoc.updatedAt = Self.t0.addingTimeInterval(60)

        let canonicalURL = pkg.appendingPathComponent("document.json")
        let conflictURL = pkg.appendingPathComponent("document(1).json")
        try JSONCoding.encode(canonicalDoc).write(to: canonicalURL)
        try JSONCoding.encode(conflictDoc).write(to: conflictURL)

        let resolver = plainResolver(root: root)
        let resolved = try resolver.readMerging(DocumentManifest.self, at: canonicalURL) { a, b, _, _ in
            ConflictMerge.merge(a, b)
        }
        #expect(resolved.mergedConflictCount == 1)
        let merged = resolved.value
        #expect(Set(merged.pages.map(\.id)) == Set([page1.id, page2.id, page3.id]))
        #expect(Set(merged.tags) == Set(["revision", "timed"]))
        #expect(merged.sheet?.status(of: 1) == .done)
        #expect(merged.sheet?.status(of: 2) == .stuck)
        #expect(merged.pastPaperMeta?.elapsedSeconds(for: 1) == 600)
        #expect(merged.pastPaperMeta?.elapsedSeconds(for: 2) == 900)
        #expect(merged.pastPaperMeta?.grade(for: 1) == .alpha)
        #expect(merged.pastPaperMeta?.grade(for: 2) == .beta)
        #expect(!FileManager.default.fileExists(atPath: conflictURL.path))
        #expect(LibraryTrash(root: root).list().first?.kind == .conflictCopy)

        // Independent sidecars for the same PDF (different doc UUIDs) should not double PDF pages.
        let pdfA = DocumentManifest(
            id: UUID(), kind: .lectureNotes, title: "Notes", sourcePDF: "Notes.pdf",
            pages: [Page(background: .pdf(path: "Courses/A/Notes.pdf", pageIndex: 0))],
            createdAt: Self.t0, updatedAt: Self.t0
        )
        let pdfB = DocumentManifest(
            id: UUID(), kind: .lectureNotes, title: "Notes", sourcePDF: "Notes.pdf",
            pages: [
                Page(background: .pdf(path: "Courses/A/Notes.pdf", pageIndex: 0)),
                Page(background: .template(.default)),
            ],
            createdAt: Self.t0, updatedAt: Self.t0.addingTimeInterval(10)
        )
        let mergedPDF = ConflictMerge.merge(pdfA, pdfB)
        #expect(mergedPDF.pages.count == 2)
    }

    @Test func cardsJsonMergesConflictCopiesOnReadAndBeforeWrite() throws {
        let root = try tempDir("mm-b3-cards")
        defer { try? FileManager.default.removeItem(at: root) }
        let courseDir = root.appendingPathComponent("Courses/Linear Algebra")
        try FileManager.default.createDirectory(at: courseDir, withIntermediateDirectories: true)
        let courseID = UUID()

        let c1Old = Card.new(courseID: courseID, front: "Old front", back: "Old back", now: Self.t0)
        var c1New = c1Old
        c1New.edit(front: "Updated front", back: "Updated back", now: Self.t0.addingTimeInterval(60))
        let c2 = Card.new(courseID: courseID, front: "Rank-nullity", back: "dim ker + dim im = n", now: Self.t0.addingTimeInterval(30))
        let c3 = Card.new(courseID: courseID, front: "Cayley-Hamilton", back: "Every matrix satisfies its char poly", now: Self.t0.addingTimeInterval(45))

        let canonicalURL = courseDir.appendingPathComponent("cards.json")
        let copy1URL = courseDir.appendingPathComponent("cards(1).json")
        let copy2URL = courseDir.appendingPathComponent("cards 2.json")

        try JSONCoding.encode(DeckFile(courseID: courseID, cards: [c1Old])).write(to: canonicalURL)
        try JSONCoding.encode(DeckFile(courseID: courseID, cards: [c1New, c2])).write(to: copy1URL)
        try JSONCoding.encode(DeckFile(courseID: courseID, cards: [c3])).write(to: copy2URL)

        let resolver = plainResolver(root: root)
        let readRes = try resolver.readMerging(DeckFile.self, at: canonicalURL) { a, b, _, _ in
            DeckMerge.merge(a, b)
        }
        #expect(readRes.mergedConflictCount == 2)
        #expect(readRes.value.cards.count == 3)
        #expect(readRes.value.cards.first(where: { $0.id == c1Old.id })?.front == "Updated front")
        #expect(!FileManager.default.fileExists(atPath: copy1URL.path))
        #expect(!FileManager.default.fileExists(atPath: copy2URL.path))
        #expect(LibraryTrash(root: root).list().count == 2)

        // Merge-before-write: another device added c4 directly to cards.json AND created cards (1).json with c5.
        let c4 = Card.new(courseID: courseID, front: "Spectral theorem", back: "Hermitian => ONB of eigenvectors", now: Self.t0.addingTimeInterval(120))
        let c5 = Card.new(courseID: courseID, front: "Jordan normal form", back: "Upper triangular blocks", now: Self.t0.addingTimeInterval(130))
        let c6 = Card.new(courseID: courseID, front: "Local card", back: "Added on this iPad", now: Self.t0.addingTimeInterval(140))

        var remoteCanonical = readRes.value
        remoteCanonical.cards.append(c4)
        try JSONCoding.encode(remoteCanonical).write(to: canonicalURL)
        let copy3URL = courseDir.appendingPathComponent("cards (1).json")
        try JSONCoding.encode(DeckFile(courseID: courseID, cards: [c5])).write(to: copy3URL)

        var localDeck = readRes.value
        localDeck.cards.append(c6)
        let writeRes = try resolver.writeMerging(localDeck, to: canonicalURL, mergeWithExistingCanonical: true) { a, b, _, _ in
            ConflictMerge.merge(a, b)
        }
        #expect(writeRes.mergedConflictCount == 1)
        #expect(writeRes.value.cards.count == 6)
        #expect(Set(writeRes.value.cards.map(\.id)) == Set([c1Old.id, c2.id, c3.id, c4.id, c5.id, c6.id]))
        #expect(!FileManager.default.fileExists(atPath: copy3URL.path))
    }

    @Test func sqliteCacheRoundTripsMetadataFSRSSnapshotsAndFTS5Search() throws {
        let dir = try tempDir("mm-b3-sqlite")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("cache.sqlite")
        let cache = try LocalIndexCache(databaseURL: dbURL)
        defer { cache.close() }

        // 1. Courses round-trip
        let year = AcademicYear.partIB2026
        let course = Course(
            id: UUID(), name: "Complex Analysis", yearID: year.id, term: .lent,
            colour: .violet, folder: "Courses/Complex Analysis", lectures: 16,
            examDate: CalendarDate(year: 2027, month: 6, day: 2), order: 0, part: .partIB,
            updatedAt: Self.t0
        )
        cache.replaceCourses([course])
        let loadedCourses = cache.loadCourses()
        #expect(loadedCourses == [course])

        // 2. Document summaries round-trip (with ExampleSheetInfo & PastPaperMeta)
        let doc = CachedDocumentRecord(
            id: UUID(),
            courseID: course.id,
            kind: .pastPaper,
            title: "2024 Paper 2",
            fileRelativePath: "Courses/Complex Analysis/Past papers/2024 Paper 2.pdf",
            manifestRelativePath: "Courses/Complex Analysis/Past papers/2024 Paper 2.sheet/document.json",
            pageCount: 6,
            updatedAt: Self.t0,
            sheet: ExampleSheetInfo(questions: [SheetQuestion(number: 1, status: .done)]),
            pastPaperMeta: PastPaperMeta(year: 2024, paper: "Paper 2", section: "Section II",
                                         elapsedSecondsByQuestion: [1: 420], gradeByQuestion: [1: .alpha]),
            manifestMtime: Self.t0.timeIntervalSince1970,
            manifestSize: 2048
        )
        cache.replaceDocuments([doc], forCourse: course.id)
        let loadedDocs = cache.loadDocuments(forCourse: course.id)
        #expect(loadedDocs == [doc])

        // 3. FSRS snapshot round-trip + watermark invalidation
        let cardID = UUID()
        let schedule = CardSchedule(
            phase: .review, step: 0, stability: 12.5, difficulty: 4.8,
            due: Self.t0.addingTimeInterval(12 * 86_400), lastReview: Self.t0,
            intervalDays: 12, reps: 5, lapses: 1, firstReview: Self.t0.addingTimeInterval(-30 * 86_400),
            totalMs: 48_000
        )
        let stamps = [ReviewFileStamp(relativePath: "Reviews/ipad-1/2026-11.jsonl", size: 1024, mtimeMillis: 1_793_523_600_000)]
        let wm1 = LocalIndexCache.computeReviewWatermark(files: stamps, desiredRetention: 0.9, schedulers: [:], timeZoneID: "Europe/London")
        let snapshot = CachedFSRSSnapshot(
            watermark: wm1,
            states: [cardID: schedule],
            reviewedStudyDays: [CalendarDate(year: 2026, month: 11, day: 1)],
            latestEffectiveTime: Self.t0,
            entryCount: 5
        )
        cache.saveFSRSSnapshot(snapshot)

        let hit = cache.loadFSRSSnapshot(matchingWatermark: wm1)
        #expect(hit == snapshot)

        // Changing log size, mtime, retention, or timezone invalidates the cache snapshot cleanly.
        let wmDifferentSize = LocalIndexCache.computeReviewWatermark(
            files: [ReviewFileStamp(relativePath: "Reviews/ipad-1/2026-11.jsonl", size: 1280, mtimeMillis: 1_793_523_600_000)],
            desiredRetention: 0.9, schedulers: [:], timeZoneID: "Europe/London"
        )
        #expect(cache.loadFSRSSnapshot(matchingWatermark: wmDifferentSize) == nil)
        let wmDifferentTZ = LocalIndexCache.computeReviewWatermark(files: stamps, desiredRetention: 0.9, schedulers: [:], timeZoneID: "UTC")
        #expect(cache.loadFSRSSnapshot(matchingWatermark: wmDifferentTZ) == nil)

        // Incremental O(1) FSRS update + watermark refresh
        var updatedSchedule = schedule
        updatedSchedule.reps = 6
        updatedSchedule.intervalDays = 25
        cache.updateFSRSCard(
            cardID,
            schedule: updatedSchedule,
            reviewedStudyDays: [CalendarDate(year: 2026, month: 11, day: 1), CalendarDate(year: 2026, month: 11, day: 2)],
            latestEffectiveTime: Self.t0.addingTimeInterval(86_400),
            entryCount: 6,
            watermark: wmDifferentSize
        )
        let hit2 = cache.loadFSRSSnapshot(matchingWatermark: wmDifferentSize)
        #expect(hit2?.states[cardID]?.reps == 6)
        #expect(hit2?.states[cardID]?.intervalDays == 25)
        #expect(hit2?.entryCount == 6)

        // 4. FTS5 search_index round-trip (cards, documents, courses, HTML stripping & safe query escaping)
        let card = Card.new(
            courseID: course.id,
            front: "Statement of Cauchy's Residue Theorem",
            back: "<b>1. Statement:</b> \\(\\oint_\\gamma f(z)\\,dz = 2\\pi i \\sum \\operatorname{Res}(f, a_k)\\)<svg><path d='M0 0'/></svg>",
            now: Self.t0
        )
        cache.replaceSearchEntries([LocalIndexCache.searchItem(for: card)], forEntityType: .card)

        let cardHits = cache.search("Cauchy resid")
        #expect(cardHits.count == 1)
        #expect(cardHits[0].entityID == card.id)
        #expect(cardHits[0].entityType == .card)

        let docHits = cache.search("Paper", entityType: .document)
        #expect(docHits.count == 1)
        #expect(docHits[0].entityID == doc.id)

        // Special characters / LaTeX / punctuation never throw FTS5 syntax errors.
        _ = cache.search(#"(1) \oint: "Cauchy" * - ^"#)
        #expect(cache.search("   ").isEmpty)
        #expect(!LocalIndexCache.plainText(fromHTML: card.back).contains("<svg"))
    }

    @Test func sqliteCacheRebuildsCleanlyAfterCorruptionOrDeletion() throws {
        let dir = try tempDir("mm-b3-corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let libraryID = UUID()
        let dbURL = dir.appendingPathComponent("\(libraryID.uuidString).sqlite")

        // Write corrupt garbage where the SQLite file lives.
        try Data("NOT A VALID SQLITE DATABASE FILE!!!".utf8).write(to: dbURL)

        let recovered = try #require(LocalIndexCache.open(libraryID: libraryID, in: dir))
        let year = AcademicYear.partIB2026
        let course = Course(
            id: UUID(), name: "Metric Spaces", yearID: year.id, term: .michaelmas,
            colour: .green, folder: "Courses/Metric Spaces", lectures: 12, examDate: nil, order: 0
        )
        recovered.replaceCourses([course])
        #expect(recovered.loadCourses() == [course])
        recovered.close()

        // Deleting the cache completely allows clean rebuild from scratch.
        LocalIndexCache.removeDatabaseFiles(at: dbURL)
        let rebuilt = try #require(LocalIndexCache.open(libraryID: libraryID, in: dir))
        #expect(rebuilt.loadCourses().isEmpty)
        rebuilt.replaceCourses([course])
        #expect(rebuilt.loadCourses() == [course])
        rebuilt.close()
    }
}

// MARK: - B1: Dirty-Page Range Detection & Lazy Loading Window

@Suite struct B1DirtyPageTrackerTests {
    private func makeStack(pages count: Int) -> (layout: PageStackLayout, ids: [UUID]) {
        let sizes = Array(repeating: PageSize.a4Portrait, count: count)
        let layout = PageStackLayout(sizes: sizes)
        let ids = (0..<count).map { _ in UUID() }
        return (layout, ids)
    }

    private func rectInsidePage(_ index: Int, in layout: PageStackLayout, dx: Double = 40, dy: Double = 50) -> Rect {
        let f = layout.frames[index]
        return Rect(x: f.x + dx, y: f.y + dy, width: 60, height: 24)
    }

    @Test func detectsSinglePageAddEraseCrossPageMoveAndPixelMaskChanges() {
        let (layout, ids) = makeStack(pages: 100)
        let s0 = StrokeSpan(bounds: rectInsidePage(0, in: layout), pointCount: 12, creationTime: 1)
        let s42 = StrokeSpan(bounds: rectInsidePage(42, in: layout), pointCount: 20, creationTime: 2)
        let base = DirtyPageTracker.snapshotByPage(strokes: [s0], pageIDs: ids, layout: layout)

        // 1. Adding a stroke on page 42 dirties ONLY page 42 (not the other 99 pages).
        let afterAdd = DirtyPageTracker.snapshotByPage(strokes: [s0, s42], pageIDs: ids, layout: layout)
        #expect(DirtyPageTracker.dirtyPages(previous: base, current: afterAdd) == [ids[42]])

        // 2. Erasing the stroke on page 42 dirties ONLY page 42.
        let afterErase = DirtyPageTracker.snapshotByPage(strokes: [s0], pageIDs: ids, layout: layout)
        #expect(DirtyPageTracker.dirtyPages(previous: afterAdd, current: afterErase) == [ids[42]])

        // 3. Lasso-moving a stroke from page 42 to page 43 dirties BOTH page 42 and page 43.
        let s43Moved = StrokeSpan(bounds: rectInsidePage(43, in: layout), pointCount: 20, creationTime: 2)
        let afterMove = DirtyPageTracker.snapshotByPage(strokes: [s0, s43Moved], pageIDs: ids, layout: layout)
        #expect(DirtyPageTracker.dirtyPages(previous: afterAdd, current: afterMove) == [ids[42], ids[43]])

        // 4. Cross-page stroke spanning pages 10 and 11 dirties BOTH page 10 and page 11.
        let f10 = layout.frames[10]
        let f11 = layout.frames[11]
        let crossRect = Rect(x: f10.x + 50, y: f10.maxY - 20, width: 40, height: (f11.y + 30) - (f10.maxY - 20))
        #expect(DirtyPageTracker.affectedPageIndices(for: crossRect, in: layout) == [10, 11])
        let sCross = StrokeSpan(bounds: crossRect, pointCount: 30, creationTime: 3)
        let afterCross = DirtyPageTracker.snapshotByPage(strokes: [s0, sCross], pageIDs: ids, layout: layout)
        #expect(DirtyPageTracker.dirtyPages(previous: base, current: afterCross) == [ids[10], ids[11]])

        // 5. Pixel-erasing (maskBounds changes) on page 0 dirties ONLY page 0.
        var s0Masked = s0
        s0Masked.maskBounds = Rect(x: f10.x + 10, y: 60, width: 10, height: 10)
        let afterMask = DirtyPageTracker.snapshotByPage(strokes: [s0Masked], pageIDs: ids, layout: layout)
        #expect(DirtyPageTracker.dirtyPages(previous: base, current: afterMask) == [ids[0]])

        // 6. Unchanged strokes produce an empty dirty set.
        #expect(DirtyPageTracker.dirtyPages(previous: base, current: base).isEmpty)
    }

    @Test func lazyWindowClampsAroundVisiblePagesPlusMinusThree() {
        #expect(DirtyPageTracker.lazyWindow(around: 0, totalPages: 100) == 0...3)
        #expect(DirtyPageTracker.lazyWindow(around: 50, totalPages: 100) == 47...53)
        #expect(DirtyPageTracker.lazyWindow(around: 99, totalPages: 100) == 96...99)
        #expect(DirtyPageTracker.lazyWindow(around: 48...50, totalPages: 100) == 45...53)
        #expect(DirtyPageTracker.lazyWindow(around: 0...1, totalPages: 3) == 0...2)
        #expect(DirtyPageTracker.lazyWindow(around: 0, totalPages: 1) == 0...0)
        #expect(DirtyPageTracker.lazyWindow(around: 0, totalPages: 0) == nil)
    }
}
