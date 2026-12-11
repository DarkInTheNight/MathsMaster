import Foundation
import Testing
@testable import MathsMasterCore

/// `AnkiImportIO` on a temp folder.
private struct DirIO: AnkiImportIO {
    let root: URL
    func read(_ path: String) async throws -> Data? { try? Data(contentsOf: root.appendingPathComponent(path)) }
    func write(_ data: Data, to path: String) async throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
    func append(_ data: Data, to path: String) async throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: url) { defer { try? h.close() }; try h.seekToEnd(); try h.write(contentsOf: data) }
        else { try data.write(to: url) }
    }
    func list(_ folder: String) async throws -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(folder).path)) ?? []
    }
}

private func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("anki-test-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let courseID = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
private let target = AnkiCourseTarget(courseID: courseID, folder: "Courses/Methods")
private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
private let cat = UUID(uuidString: "57A4C06B-625F-5089-BEA8-408FD4116648")!

private func sample() throws -> AnkiImportResult {
    try AnkiImportResult.decode(Data(MockVPSServer.sampleImportResult.utf8))
}

private func allReviews(_ io: DirIO) async throws -> [ReviewEntry] {
    var all: [ReviewEntry] = []
    for name in try await io.list("Reviews/anki-import") {
        all += JSONCoding.decodeLines(ReviewEntry.self, from: try await io.read("Reviews/anki-import/" + name) ?? Data())
    }
    return all
}

private func readDeck(_ io: DirIO) async throws -> DeckFile {
    try JSONCoding.decode(DeckFile.self, from: try #require(try await io.read("Courses/Methods/cards.json")))
}

@Suite struct AnkiImportTests {
    @Test func decodesTheContractShape() throws {
        let r = try sample()
        #expect(r.decks.count == 1 && r.cards.count == 3 && r.reviews.count == 6 && r.media.count == 1)
        #expect(r.decks[0].shortName == "Methods")
        #expect(r.decks[0].scheduler?.fsrsParams?.count == 21)
        #expect(r.decks[0].scheduler?.desiredRetention == 0.92)
        #expect(r.cards[0].id == cat)
        #expect(r.cards[0].label == .theorem && r.cards[0].lecture == 14 && r.cards[0].flagged)
        #expect(r.cards[0].noteGUID == "G};A01]J3_")
        #expect(r.cards[1].suspended)
        #expect(r.reviews[0].anki?.revlogId == 1790134240395)
    }

    @Test func malformedLinesAreCountedNotFatal() throws {
        let json = #"""
        {"decks": [{"id": "1", "name": "D"}],
         "cards": [{"id": "not-a-uuid", "deck": "1"}, {"id": "11111111-1111-5111-8111-111111111111", "deck": "1", "front": "f", "back": "b"}],
         "reviews": [{"id": "oops"}], "media": [], "warnings": [1, 2]}
        """#
        let r = try AnkiImportResult.decode(Data(json.utf8))
        #expect(r.cards.count == 1 && r.malformedCards == 1 && r.reviews.isEmpty && r.malformedReviews == 1 && r.warningCount == 2)
    }

    @Test func importWritesCardsReviewsMediaAndScheduler() async throws {
        let io = DirIO(root: tempDir())
        let summary = try await AnkiImporter.apply(try sample(), targets: ["1795318240149": target], installID: "abcdef12-0000", io: io,
                                                   fetchMedia: { _ in png })
        #expect(summary.cardsAdded == 3 && summary.reviewsAdded == 5 && summary.reviewsSkipped == 1)
        #expect(summary.mediaStored == 1 && summary.mediaFailed == 0 && summary.cardsPerCourse[courseID] == 3)

        let deck = try await readDeck(io)
        #expect(deck.cards.count == 3 && deck.courseID == courseID)
        #expect(deck.scheduler?.fsrsParams?.count == 21 && deck.scheduler?.desiredRetention == 0.92)
        let c = try #require(deck.cards.first { $0.id == cat })
        #expect(c.courseID == courseID && c.origin.kind == .anki && c.origin.ankiGUID == "G};A01]J3_" && c.origin.ankiNoteID == 1795318240212)
        #expect(c.front.contains("\\(-\\)") && c.back.contains("\\[\\chi_A(A) = 0.\\]") && !c.front.contains("$"))
        #expect(c.back.contains("<img src=\"diagram.png\">"))
        #expect(c.flagged && c.label == .theorem)
        #expect(deck.cards.first { $0.suspended } != nil)
        #expect(try await io.read("Courses/Methods/cards-media/diagram.png") == png)

        // Per-install import log, split by month.
        #expect(Set(try await io.list("Reviews/anki-import")) == ["abcdef12-2026-09.jsonl", "abcdef12-2026-10.jsonl"])
        let reviews = try await allReviews(io)
        #expect(reviews.count == 5 && reviews.allSatisfy { $0.source == "anki" })
    }

    @Test func fsrsContinuesFromTheImportedHistory() async throws {
        let io = DirIO(root: tempDir())
        let result = try sample()
        _ = try await AnkiImporter.apply(result, targets: ["1795318240149": target], installID: "abcdef12", io: io, fetchMedia: { _ in png })
        let reviews = try await allReviews(io)
        let params = FSRSParameters(weights: result.decks[0].scheduler?.fsrsParams, desiredRetention: 0.92)
        let states = FSRS(FSRSParameters()).replay(reviews, parameters: { _ in params })
        let s = try #require(states[cat])
        #expect(s.phase == .review && s.reps >= 3)
        #expect(s.lastReview == JSONCoding.parseISODate("2026-10-20T08:00:00.000Z"))
        let due = try #require(s.due)
        #expect(due > (s.lastReview ?? .distantFuture))
        #expect(s.stability ?? 0 > 1)
        // A card whose only review was "Again" is still being learned; a card with no history stays new.
        let again = try #require(states[UUID(uuidString: "22222222-2222-5222-8222-222222222222")!])
        #expect(again.isLearning)
        #expect(states[UUID(uuidString: "33333333-3333-5333-8333-333333333333")!] == nil)
    }

    @Test func reImportAddsNothingAndNeverDuplicates() async throws {
        let io = DirIO(root: tempDir())
        let result = try sample()
        let targets = ["1795318240149": target]
        _ = try await AnkiImporter.apply(result, targets: targets, installID: "install1", io: io, fetchMedia: { _ in png })
        let deckBefore = try await io.read("Courses/Methods/cards.json")
        // Same install, then another install (its own log files, but the ids are the same).
        for install in ["install1", "install2"] {
            let again = try await AnkiImporter.apply(result, targets: targets, installID: install, io: io, fetchMedia: { _ in png })
            #expect(again.cardsAdded == 0 && again.cardsAlreadyThere == 3)
            #expect(again.reviewsAdded == 0 && again.reviewsAlreadyThere == 5)
        }
        #expect(try await io.read("Courses/Methods/cards.json") == deckBefore)
        #expect(try await allReviews(io).count == 5)
        #expect(try await io.list("Reviews/anki-import").allSatisfy { $0.hasPrefix("install1") })
    }

    @Test func newReviewsFromALaterExportAreAdded() async throws {
        let io = DirIO(root: tempDir())
        let first = try sample()
        _ = try await AnkiImporter.apply(first, targets: ["1795318240149": target], installID: "i1", io: io, fetchMedia: { _ in png })
        var later = first
        later.reviews.append(ReviewEntry(id: UUID(), card: cat, t: Date(timeIntervalSince1970: 1_800_000_000), rating: .good, ms: 3000, kind: .review, source: "anki"))
        let s = try await AnkiImporter.apply(later, targets: ["1795318240149": target], installID: "i1", io: io, fetchMedia: { _ in png })
        #expect(s.cardsAdded == 0 && s.reviewsAdded == 1 && s.reviewsAlreadyThere == 5)
    }

    @Test func cardsDeletedInTheAppStayDeleted() async throws {
        let io = DirIO(root: tempDir())
        let result = try sample()
        _ = try await AnkiImporter.apply(result, targets: ["1795318240149": target], installID: "i1", io: io, fetchMedia: { _ in png })
        var deck = try await readDeck(io)
        deck.cards[0].deletedAt = Date()
        try await io.write(try JSONCoding.encode(deck), to: "Courses/Methods/cards.json")
        let s = try await AnkiImporter.apply(result, targets: ["1795318240149": target], installID: "i1", io: io, fetchMedia: { _ in png })
        #expect(s.cardsAdded == 0 && s.cardsDeletedLocally == 1 && s.cardsAlreadyThere == 2)
        #expect(try await readDeck(io).cards.count == 3)
    }

    @Test func skippedDecksAndUnmappedReviewsAreCounted() async throws {
        let io = DirIO(root: tempDir())
        let s = try await AnkiImporter.apply(try sample(), targets: [:], installID: "i1", io: io, fetchMedia: { _ in png })
        #expect(s.cardsAdded == 0 && s.cardsSkipped == 3 && s.reviewsAdded == 0 && s.reviewsSkipped == 6)
        #expect(try await io.read("Courses/Methods/cards.json") == nil)
    }

    @Test func existingDeckIsMergedNotReplaced() async throws {
        let io = DirIO(root: tempDir())
        var deck = DeckFile(courseID: courseID, cards: [Card.new(courseID: courseID, front: "mine", back: "b")])
        deck.scheduler = DeckScheduler(fsrsParams: nil, fsrsVersion: nil, desiredRetention: 0.85)
        try await io.write(try JSONCoding.encode(deck), to: "Courses/Methods/cards.json")
        _ = try await AnkiImporter.apply(try sample(), targets: ["1795318240149": target], installID: "i1", io: io, fetchMedia: { _ in png })
        let merged = try await readDeck(io)
        #expect(merged.cards.count == 4 && merged.cards.contains { $0.front == "mine" })
        #expect(merged.scheduler?.desiredRetention == 0.85)   // the owner's own scheduler settings win
    }

    @Test func unreadableDeckFileIsNeverOverwritten() async throws {
        let io = DirIO(root: tempDir())
        try await io.write(Data("not json".utf8), to: "Courses/Methods/cards.json")
        await #expect(throws: (any Error).self) {
            _ = try await AnkiImporter.apply(try sample(), targets: ["1795318240149": target], installID: "i1", io: io, fetchMedia: { _ in png })
        }
        #expect(try await io.read("Courses/Methods/cards.json") == Data("not json".utf8))
    }

    @Test func mediaNameClashKeepsBothFilesAndFixesReferences() async throws {
        let io = DirIO(root: tempDir())
        try await io.write(Data([1, 2, 3]), to: "Courses/Methods/cards-media/diagram.png")
        let s = try await AnkiImporter.apply(try sample(), targets: ["1795318240149": target], installID: "i1", io: io, fetchMedia: { _ in png })
        #expect(s.mediaStored == 1)
        #expect(try await io.read("Courses/Methods/cards-media/diagram.png") == Data([1, 2, 3]))
        let c = try #require(try await readDeck(io).cards.first { $0.id == cat })
        let name = try #require(AnkiImporter.referencedMedia(in: c.back).first)
        #expect(name != "diagram.png" && name.hasSuffix("-diagram.png"))
        #expect(try await io.read("Courses/Methods/cards-media/" + name) == png)
    }

    @Test func failedMediaDownloadStillImportsTheCard() async throws {
        struct Boom: Error {}
        let io = DirIO(root: tempDir())
        let s = try await AnkiImporter.apply(try sample(), targets: ["1795318240149": target], installID: "i1", io: io, fetchMedia: { _ in throw Boom() })
        #expect(s.cardsAdded == 3 && s.mediaFailed == 1 && s.mediaStored == 0)
    }

    @Test func mediaReferencesAreFoundAndRewritten() {
        let html = #"A <img src="my pic.png"> and <IMG class='x' src='b%20c.jpg'/> and <img src="https://x/y.png"> <img src="data:image/png;base64,AA">"#
        #expect(AnkiImporter.referencedMedia(in: html) == ["my pic.png", "b c.jpg"])
        let out = AnkiImporter.rewriteMedia(html, renames: ["my pic.png": "ab12-my pic.png", "b c.jpg": "ab12-b c.jpg"])
        #expect(out.contains(#"src="ab12-my pic.png""#) && out.contains("src='ab12-b c.jpg'") && out.contains("https://x/y.png"))
        #expect(AnkiImporter.rewriteMedia("<b>x</b>", renames: [:]) == "<b>x</b>")
    }

    @Test func suggestsCoursesForDecks() {
        func course(_ name: String, id: UUID = UUID(), archived: Bool = false) -> Course {
            Course(id: id, name: name, yearID: UUID(), term: .michaelmas, colour: .indigo, folder: "Courses/\(name)", lectures: nil, examDate: nil, order: 0, archived: archived)
        }
        let la = course("Linear Algebra"), methods = course("Methods")
        let deck = { (name: String, suggested: String?) in AnkiImportResult.Deck(id: "1", name: name, suggestedCourseId: suggested) }
        #expect(AnkiDeckMapping.suggest(deck: deck("x", la.id.uuidString), courses: [la, methods]) == .existing(la.id))
        #expect(AnkiDeckMapping.suggest(deck: deck("IB::Methods", "c-methods"), courses: [la, methods]) == .existing(methods.id))
        #expect(AnkiDeckMapping.suggest(deck: deck("Part IB::linear  algebra", nil), courses: [la, methods]) == .existing(la.id))
        #expect(AnkiDeckMapping.suggest(deck: deck("IB::Complex Methods", nil), courses: [la, methods]) == .new(name: "Complex Methods"))
        #expect(AnkiDeckMapping.suggest(deck: deck("Methods", nil), courses: [course("Methods", archived: true)]) == .new(name: "Methods"))

        // Opening Anki import from a specific course page targets that course for single-deck or Default imports,
        // while an explicit name match to another course still wins.
        #expect(AnkiDeckMapping.suggest(deck: deck("My Revision Deck", nil), courses: [la, methods], preferredCourseID: methods.id, deckCount: 1) == .existing(methods.id))
        #expect(AnkiDeckMapping.suggest(deck: deck("Default", nil), courses: [la, methods], preferredCourseID: methods.id, deckCount: 3) == .existing(methods.id))
        #expect(AnkiDeckMapping.suggest(deck: deck("IB::Linear Algebra", nil), courses: [la, methods], preferredCourseID: methods.id, deckCount: 1) == .existing(la.id))
        #expect(AnkiDeckMapping.suggest(deck: deck("Complex Methods", nil), courses: [la, methods], preferredCourseID: methods.id, deckCount: 2) == .new(name: "Complex Methods"))
    }

    @Test func sm2ReviewHistoryWithLapsesAndIntervalsReplaysWithoutClobbering() async throws {
        let io = DirIO(root: tempDir())
        let existingCard = Card.new(courseID: courseID, front: "Existing card", back: "Keep me")
        try await io.write(try JSONCoding.encode(DeckFile(courseID: courseID, cards: [existingCard])), to: "Courses/Methods/cards.json")

        let cardID = UUID(uuidString: "44444444-4444-5444-8444-444444444444")!
        let json = #"""
        {
          "decks": [{"id": "42", "name": "SM2::Methods", "cardCount": 1, "reviewCount": 5}],
          "cards": [{
            "id": "\#(cardID.uuidString)",
            "deck": "42",
            "front": "State Fourier inversion for \\(f \\in L^1(\\mathbb{R})\\).",
            "back": "\\[f(x) = \\frac{1}{2\\pi} \\int_{-\\infty}^{\\infty} \\hat{f}(k) e^{ikx}\\,dk\\]<br><img src=\"fourier%20plot.png\">",
            "tags": ["fourier", "sm2"],
            "anki": {"type": "review", "intervalDays": 18, "easeFactor": 2.35, "reps": 5, "lapses": 1}
          }],
          "reviews": [
            {"id": "55555555-0000-5000-8000-000000000001", "card": "\#(cardID.uuidString)", "t": "2026-08-01T09:00:00Z", "rating": 3, "ms": 12000, "kind": "learn", "source": "anki", "anki": {"revlogId": 1, "intervalSeconds": 600}},
            {"id": "55555555-0000-5000-8000-000000000002", "card": "\#(cardID.uuidString)", "t": "2026-08-01T09:15:00Z", "rating": 3, "ms": 9000, "kind": "learn", "source": "anki", "anki": {"revlogId": 2, "intervalDays": 1}},
            {"id": "55555555-0000-5000-8000-000000000003", "card": "\#(cardID.uuidString)", "t": "2026-08-03T09:00:00Z", "rating": 3, "ms": 15000, "kind": "review", "source": "anki", "anki": {"revlogId": 3, "intervalDays": 6}},
            {"id": "55555555-0000-5000-8000-000000000004", "card": "\#(cardID.uuidString)", "t": "2026-08-10T09:00:00Z", "rating": 1, "ms": 22000, "kind": "review", "source": "anki", "anki": {"revlogId": 4, "intervalSeconds": 600}},
            {"id": "55555555-0000-5000-8000-000000000005", "card": "\#(cardID.uuidString)", "t": "2026-08-10T09:12:00Z", "rating": 3, "ms": 10000, "kind": "relearn", "source": "anki", "anki": {"revlogId": 5, "intervalDays": 4}}
          ],
          "media": [{"name": "fourier plot.png", "size": 8, "referencedBy": ["\#(cardID.uuidString)"]}]
        }
        """#

        let result = try AnkiImportResult.decode(Data(json.utf8))
        let summary = try await AnkiImporter.apply(result, targets: ["42": target], installID: "ipad0001", io: io, fetchMedia: { name in
            #expect(name == "fourier plot.png")
            return png
        })
        #expect(summary.cardsAdded == 1 && summary.reviewsAdded == 5 && summary.mediaStored == 1 && summary.mediaFailed == 0)

        let deck = try await readDeck(io)
        #expect(deck.cards.count == 2)
        #expect(deck.cards.contains { $0.id == existingCard.id })
        #expect(try await io.read("Courses/Methods/cards-media/fourier plot.png") == png)

        let replayed = FSRS(FSRSParameters()).replay(try await allReviews(io))
        let state = try #require(replayed[cardID])
        #expect(state.reps == 5)
        #expect(state.lapses == 1)
        #expect(state.phase == .review)
        #expect(state.intervalDays >= 1)
        #expect((state.stability ?? 0) > 0)
        #expect((state.due ?? .distantPast) > (state.lastReview ?? .distantFuture))
    }

    @Test func largeDeckImportsWithProgress() async throws {
        var cards: [String] = [], reviews: [String] = []
        for i in 0..<3000 {
            let id = String(format: "00000000-0000-5000-8000-%012ld", i)
            cards.append(#"{"id": "\#(id)", "deck": "1", "front": "Q\#(i) \\(x\\)", "back": "A", "anki": {"type": "review"}}"#)
            for j in 0..<4 {
                reviews.append(#"{"id": "\#(String(format: "11111111-0000-5000-8000-%012ld", i * 4 + j))", "card": "\#(id)", "t": "2026-0\#(1 + j)-10T08:00:00Z", "rating": 3, "ms": 1000, "kind": "review"}"#)
            }
        }
        let json = #"{"decks": [{"id": "1", "name": "Big"}], "cards": [\#(cards.joined(separator: ","))], "reviews": [\#(reviews.joined(separator: ","))], "media": []}"#
        let result = try AnkiImportResult.decode(Data(json.utf8))
        let io = DirIO(root: tempDir())
        let seen = ProgressLog()
        let s = try await AnkiImporter.apply(result, targets: ["1": target], installID: "i1", io: io, fetchMedia: { _ in png }, progress: { seen.add($0) })
        #expect(s.cardsAdded == 3000 && s.reviewsAdded == 12000 && s.cardsWithoutHistory == 0)
        #expect(try await readDeck(io).cards.count == 3000)
        #expect(try await allReviews(io).count == 12000)
        let fractions = seen.values.compactMap(\.fraction)
        #expect(fractions.count > 3 && fractions.last == 1 && fractions == fractions.sorted())
    }

    @Test func cardsWithAnkiStateButNoHistoryAreReported() async throws {
        let json = #"""
        {"decks": [{"id": "1", "name": "D"}],
         "cards": [{"id": "11111111-1111-5111-8111-111111111111", "deck": "1", "front": "f", "back": "b", "anki": {"type": "review"}},
                   {"id": "22222222-1111-5111-8111-111111111111", "deck": "1", "front": "f2", "back": "b", "anki": {"type": "new"}}],
         "reviews": [], "media": []}
        """#
        let s = try await AnkiImporter.apply(try AnkiImportResult.decode(Data(json.utf8)), targets: ["1": target], installID: "i", io: DirIO(root: tempDir()), fetchMedia: { _ in png })
        #expect(s.cardsAdded == 2 && s.cardsWithoutHistory == 1)
    }

    @Test func endToEndThroughTheClientAndMockServer() async throws {
        let server = MockVPSServer()
        server.importRunningPolls = 1
        let client = VPSClient(configuration: VPSConfiguration(baseURL: URL(string: "https://vps.example.test/")!, token: "mm_test_token"),
                               transport: MockVPSTransport(server: server))
        let file = tempDir().appendingPathComponent("Methods.apkg")
        try Data("PK".utf8).write(to: file)
        var status = try await client.startImport(package: file)
        while !status.status.isFinished { status = try await client.importStatus(id: status.id) }
        #expect(status.status == .succeeded && status.summary?.cards == 214)
        let result = try AnkiImportResult.decode(try await client.importResult(id: status.id))
        let io = DirIO(root: tempDir())
        let id = status.id
        let s = try await AnkiImporter.apply(result, targets: ["1795318240149": target], installID: "i1", io: io,
                                             fetchMedia: { try await client.importMedia(id: id, name: $0) })
        #expect(s.cardsAdded == 3 && s.mediaStored == 1)
        #expect(try await io.read("Courses/Methods/cards-media/diagram.png") == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        try await client.deleteImport(id: status.id)
        await #expect(throws: (any Error).self) { _ = try await client.importResult(id: id) }
    }

    @Test func serverFailureIsReported() async throws {
        let server = MockVPSServer()
        server.importFailure = VPSRemoteFailure(code: "corrupt_package", message: "This isn't a valid Anki package.")
        let client = VPSClient(configuration: VPSConfiguration(baseURL: URL(string: "https://vps.example.test/")!, token: "mm_test_token"),
                               transport: MockVPSTransport(server: server))
        let file = tempDir().appendingPathComponent("bad.apkg")
        try Data("x".utf8).write(to: file)
        let status = try await client.importStatus(id: try await client.startImport(package: file).id)
        #expect(status.status == .failed && status.error?.code == "corrupt_package")
    }

    @Test func importLogPathUsesUTCMonthAndInstallPrefix() {
        let t = JSONCoding.parseISODate("2026-09-30T23:59:59Z")!
        #expect(AnkiImporter.reviewFilePath(installID: "abcdef1234567", date: t) == "Reviews/anki-import/abcdef12-2026-09.jsonl")
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AnkiImportProgress] = []
    func add(_ p: AnkiImportProgress) { lock.lock(); items.append(p); lock.unlock() }
    var values: [AnkiImportProgress] { lock.lock(); defer { lock.unlock() }; return items }
}
