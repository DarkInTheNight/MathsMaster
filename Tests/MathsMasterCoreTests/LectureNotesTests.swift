import Foundation
import Testing
@testable import MathsMasterCore

struct LectureNotesTests {
    static let t0 = Date(timeIntervalSince1970: 1_793_523_600)
    let course = UUID()

    private func card(_ front: String, order: Int? = nil, lecture: Int? = nil, page: Int? = nil) -> Card {
        var c = Card.new(courseID: course, front: front, back: "back of \(front)", now: Self.t0)
        c.courseOrder = order
        c.lecture = lecture
        c.sourcePage = page
        return c
    }

    // MARK: lectures.json

    @Test func lectureIndexRoundTripsAndKeepsMainNotes() throws {
        let a = LectureSection(number: 1, title: "Lecture 1: Groups", startPage: 1, endPage: 6, cardsGeneratedAt: Self.t0, sourceFileName: "lecture1.pdf")
        let b = LectureSection(number: 2, startPage: 7, endPage: 12)
        let file = LectureIndexFile(sections: [a, b], mainNotes: MainNotesRef(kind: .notebook, fileName: "My notes.mmnote"))
        let data = try JSONCoding.encode(file)
        let back = LectureIndexFile.decode(data)
        #expect(back == file)
        #expect(back.sections[0].sourceFileName == "lecture1.pdf")
        #expect(back.sections[0].cardsGeneratedAt == Self.t0)
        #expect(back.sections[1].title == "Lecture 2")
        #expect(back.mainNotes?.kind == .notebook)
    }

    @Test func lectureIndexDecodesMinimalAndCorruptFiles() {
        let minimal = #"{"sections":[{"number":3,"startPage":10,"endPage":14}]}"#
        let f = LectureIndexFile.decode(Data(minimal.utf8))
        #expect(f.sections.count == 1 && f.sections[0].title == "Lecture 3" && f.mainNotes == nil)
        #expect(LectureIndexFile.decode(Data("not json".utf8)).sections.isEmpty)
        #expect(LectureIndexFile.decode(Data("{}".utf8)).sections.isEmpty)
        #expect(throws: Error.self) {
            _ = try LectureIndexFile.decodeStrict(Data("not json".utf8))
        }
        #expect(throws: Error.self) {
            _ = try LectureIndexFile.decodeStrict(Data(#"{"sections":"bad"}"#.utf8))
        }
    }

    // MARK: Natural sorting and multi-PDF page ranges

    @Test func naturalSortPutsLecture2BeforeLecture10() {
        let names = ["lecture10.pdf", "lecture2.pdf", "lecture1.pdf", "lecture16.pdf", "lecture3.pdf"]
        #expect(LectureLogic.naturalSorted(names) == ["lecture1.pdf", "lecture2.pdf", "lecture3.pdf", "lecture10.pdf", "lecture16.pdf"])
    }

    @Test func importItemsAreSortedAndNumberedFromNames() {
        let files = [("lecture10.pdf", 5), ("lecture2.pdf", 4), ("lecture1.pdf", 3)]
        let items = LectureLogic.makeImportItems(files)
        #expect(items.map(\.fileName) == ["lecture1.pdf", "lecture2.pdf", "lecture10.pdf"])
        #expect(items.map(\.number) == [1, 2, 10])
        // Names without usable numbers: sequential after firstNumber.
        let plain = LectureLogic.makeImportItems([("b.pdf", 1), ("a.pdf", 1)], firstNumber: 14)
        #expect(plain.map(\.fileName) == ["a.pdf", "b.pdf"] && plain.map(\.number) == [14, 15])
        #expect(LectureLogic.guessNumber(fromFileName: "Lecture_12 (v3).pdf") == 3)
        #expect(LectureLogic.guessNumber(fromFileName: "notes.pdf") == nil)
    }

    @Test func combinePageRangesAreContiguousAndAppendAfterExisting() {
        let items = LectureLogic.makeImportItems([("lecture1.pdf", 4), ("lecture2.pdf", 6), ("lecture3.pdf", 0), ("lecture4.pdf", 5)])
        let fresh = LectureLogic.sections(for: items)
        #expect(fresh.map(\.startPage) == [1, 5, 11])
        #expect(fresh.map(\.endPage) == [4, 10, 15])
        #expect(fresh.map(\.number) == [1, 2, 4])
        #expect(fresh[1].sourceFileName == "lecture2.pdf")
        let appended = LectureLogic.sections(for: LectureLogic.makeImportItems([("lecture5.pdf", 3)]), existingPages: 15)
        #expect(appended[0].startPage == 16 && appended[0].endPage == 18)
        let merged = LectureLogic.appending(appended, to: fresh)
        #expect(merged.map(\.number) == [1, 2, 4, 5])
        // A clashing lecture number moves to the next free one instead of duplicating.
        let clash = LectureLogic.appending([LectureSection(number: 2, startPage: 19, endPage: 20)], to: merged)
        #expect(clash.last?.number == 6 && clash.last?.title == "Lecture 6")
    }

    // MARK: Lecture queries and boundaries

    @Test func lecturesForPageUncoveredAndButtonTitle() {
        let secs = [LectureSection(number: 1, startPage: 1, endPage: 5),
                    LectureSection(number: 2, startPage: 6, endPage: 9, cardsGeneratedAt: Self.t0),
                    LectureSection(number: 3, startPage: 10, endPage: 14)]
        #expect(LectureLogic.lecture(forPage: 7, in: secs)?.number == 2)
        #expect(LectureLogic.lecture(forPage: 99, in: secs) == nil)
        let cards = [card("a", lecture: 1), card("b", lecture: 1)]
        #expect(LectureCards.cardsPerLecture(cards) == [1: 2])
        let uncovered = LectureLogic.uncovered(secs, cards: cards)
        #expect(uncovered.map(\.number) == [3])
        #expect(LectureLogic.generateButtonTitle(for: uncovered) == "Generate cards for Lecture 3")
        #expect(LectureLogic.generateButtonTitle(for: LectureLogic.uncovered(secs, cards: [])) == "Generate cards for 2 new lectures")
        #expect(LectureLogic.generateButtonTitle(for: []) == nil)
        #expect(LectureLogic.rangeLabel([3, 1, 2]) == "Lectures 1–3")
        #expect(LectureLogic.rangeLabel([11]) == "Lecture 11")
    }

    @Test func markerSplitsLectureAndRenumbersFollowing() {
        let secs = [LectureSection(number: 1, startPage: 1, endPage: 10), LectureSection(number: 2, startPage: 11, endPage: 20)]
        let out = LectureLogic.addingMarker(atPage: 5, totalPages: 20, to: secs)
        #expect(out.map(\.number) == [1, 2, 3])
        #expect(out.map(\.startPage) == [1, 5, 11])
        #expect(out.map(\.endPage) == [4, 10, 20])
        #expect(out[2].title == "Lecture 3")
        let first = LectureLogic.addingMarker(atPage: 8, totalPages: 30, to: [])
        #expect(first.map(\.startPage) == [1, 8] && first.map(\.endPage) == [7, 30])
        let norm = LectureLogic.normalised([LectureSection(number: 2, startPage: 9, endPage: 9), LectureSection(number: 1, startPage: 1, endPage: 1)], totalPages: 12)
        #expect(norm.map(\.endPage) == [8, 12])
    }

    @Test func normalisedPreservesMultiPageEndYAndClampsSamePageSplits() {
        // Multi-page lecture 1 starts low on p.1 (0.60) and ends at 0.45 on p.3, before lecture 2 at 0.50 on p.3.
        // Because startPage (1) != endPage (3), endY (0.45) must NOT be compared against startY (0.60) and clobbered.
        let l1 = LectureSection(number: 1, startPage: 1, endPage: 3, startY: 0.60, endY: 0.45)
        let l2 = LectureSection(number: 2, startPage: 3, endPage: 6, startY: 0.50)
        let multi = LectureLogic.normalised([l1, l2], totalPages: 6)
        #expect(multi[0].endPage == 3)
        #expect(multi[0].endY == 0.45)

        // Same-page split with a small vertical gap (0.01 <= 0.02): endY must be clamped, not cleared to nil.
        let s1 = LectureSection(number: 1, startPage: 5, endPage: 5, startY: 0.50, endY: nil)
        let s2 = LectureSection(number: 2, startPage: 5, endPage: 8, startY: 0.51)
        let samePageSmallGap = LectureLogic.normalised([s1, s2], totalPages: 8)
        #expect(samePageSmallGap[0].endPage == 5)
        #expect(samePageSmallGap[0].endY == 0.51)

        // Same-page split where next lecture starts near the top (0.06 <= 0.08): endY must be clamped, not nil.
        let t1 = LectureSection(number: 1, startPage: 2, endPage: 2, startY: 0.02, endY: nil)
        let t2 = LectureSection(number: 2, startPage: 2, endPage: 4, startY: 0.06)
        let samePageTop = LectureLogic.normalised([t1, t2], totalPages: 4)
        #expect(samePageTop[0].endPage == 2)
        #expect(samePageTop[0].endY == 0.06)
    }

    @Test func importItemsWithIDsPreserveDuplicateFilenames() {
        let idA = UUID()
        let idB = UUID()
        let items = LectureLogic.makeImportItems([
            (id: idA, name: "notes.pdf", pageCount: 3),
            (id: idB, name: "notes.pdf", pageCount: 5),
        ], firstNumber: 1)
        #expect(items.count == 2)
        #expect(Set(items.map(\.id)) == Set([idA, idB]))
        #expect(items.map(\.pageCount).sorted() == [3, 5])
    }

    @Test func detectsLectureHeadings() {
        let texts = ["Cover page", "Lecture 1: Groups\nA group is…", "more text", "LECTURE 2 - Subgroups\n…", "Lecture notes are on the website", "x", "Lecture 3\nHomomorphisms"]
        let secs = LectureLogic.detectSections(pageTexts: texts)
        #expect(secs.map(\.number) == [1, 2, 3])
        #expect(secs.map(\.startPage) == [1, 4, 7])
        #expect(secs.map(\.endPage) == [3, 6, 7])
        #expect(secs[0].title == "Lecture 1: Groups")
        #expect(LectureLogic.detectSections(pageTexts: ["no headings", "here"]).isEmpty)
    }

    @Test func mainNotesAutoAndExplicit() {
        let pdf = NotesEntry(kind: .pdf, fileName: "LA.pdf")
        let nb = NotesEntry(kind: .notebook, fileName: "Mine.mmnote")
        #expect(LectureLogic.resolveMain(nil, entries: []) == nil)
        #expect(LectureLogic.resolveMain(nil, entries: [nb]) == nb)
        #expect(LectureLogic.resolveMain(MainNotesRef(kind: .pdf, fileName: "gone.pdf"), entries: [pdf]) == pdf)
        #expect(LectureLogic.resolveMain(nil, entries: [nb, pdf]) == pdf)
        #expect(LectureLogic.resolveMain(MainNotesRef(kind: .notebook, fileName: "Mine.mmnote"), entries: [pdf, nb]) == nb)
    }

    // MARK: Incremental generation

    @Test func incrementalMergeKeepsEarlierCardsExactlyAndAppendsInLectureOrder() {
        var old1 = card("Definition of a group", order: 1, lecture: 1, page: 2)
        old1.starred = true
        old1.revisions = [CardRevision(at: Self.t0, by: .you, front: "old", back: "old")]
        let old2 = card("Lagrange", order: 2, lecture: 2, page: 8)
        let existing = [old1, old2]
        let dup = card("Lagrange", lecture: 13)                       // same front as an existing card
        let l13b = card("Sylow 2", lecture: 13, page: 40)
        let l13a = card("Sylow 1", lecture: 13, page: 38)
        let l12 = card("Orbit-stabiliser", lecture: 12, page: 35)
        let result = LectureCards.appendIncremental(existing: existing, incoming: [dup, l13b, l13a, l12, l13a])
        #expect(Array(result.cards.prefix(2)) == existing)            // untouched, byte for byte
        #expect(result.added.map(\.front) == ["Orbit-stabiliser", "Sylow 1", "Sylow 2"])
        #expect(result.added.map(\.courseOrder) == [3, 4, 5])
        #expect(result.cards.count == 5)
        #expect(result.cards[0].starred && result.cards[0].revisions.count == 1)
    }

    @Test func existingFrontsAreCompactAndSkipDeleted() {
        var gone = card("deleted one"); gone.deletedAt = Self.t0
        let long = card(String(repeating: "x", count: 500))
        let fronts = LectureCards.existingFronts([card("a"), gone, long], limit: 10, maxLength: 20)
        #expect(fronts.count == 2 && fronts[1].count == 20)
    }

    @Test func generateRequestCarriesLectureRange() throws {
        let opts = InboxJobOptions(documents: ["Lecture notes/QM.pdf"], lectureNumber: 13, lectureTitle: "Lecture 13", pageStart: 80, pageEnd: 92)
        let request = InboxLogic.request(course: UUID(), options: opts, existingCardFronts: ["Front A"])
        #expect(request.params["lecture_number"] == .number(13))
        #expect(request.params["lecture_title"] == .string("Lecture 13"))
        #expect(request.params["page_start"] == .number(80) && request.params["page_end"] == .number(92))
        #expect(request.params["existing_card_fronts"] == .array([.string("Front A")]))
        #expect(!opts.isWholeCourse)
        #expect(InboxTitle.make(courseName: "QM", options: opts) == "QM, Lecture 13")
        // Whole-course requests are unchanged.
        let whole = InboxLogic.request(course: UUID(), options: InboxJobOptions())
        #expect(whole.params["page_start"] == nil && whole.params["existing_card_fronts"] == nil && whole.params["lecture_number"] == nil)
        // Round trip of a pending job's options from an older file.
        let old = try JSONCoding.decode(InboxJobOptions.self, from: Data(#"{"lectures":"13-16"}"#.utf8))
        #expect(old.lectures == "13-16" && old.pageStart == nil)
    }

    @Test func serverCardsKeepLectureAndPage() throws {
        let json = #"{"id":"\#(UUID().uuidString)","front":"f","back":"b","lectureNumber":13,"source":{"document":"Lecture notes/QM.pdf","page":84}}"#
        let proposal = try JSONCoding.decode(InboxCard.self, from: Data(json.utf8))
        #expect(proposal.lecture == 13)
        let job = InboxJobFile(id: "j", courseID: course, courseName: "QM", title: "t", options: InboxJobOptions(), createdAt: Self.t0,
                               finishedAt: Self.t0, cards: [proposal], report: InboxReport())
        let made = InboxLogic.makeDeckCard(proposal, job: job, anchor: nil, now: Self.t0)
        #expect(made.lecture == 13 && made.sourcePage == 84)
    }

    // MARK: link-notes

    @Test func linkNotesWireFormatIsSnakeCase() throws {
        let req = VPSLinkNotesRequest(courseName: "QM", cards: [VPSLinkNotesCard(id: "1", front: "f", back: "b")],
                                      pages: [VPSLinkNotesPage(page: 1, lectureNumber: 1, lectureTitle: "Lecture 1", text: "t")])
        let text = String(decoding: try JSONCoding.encode(req, pretty: false), as: UTF8.self)
        #expect(text.contains("\"course_name\"") && text.contains("\"lecture_number\"") && text.contains("\"lecture_title\""))
        let reply = #"{"links":[{"card_id":"A","lecture_number":3,"lecture_title":"Lecture 3","source_page":14,"section":"Commutators","confidence":0.92,"suggested_order":12},{"card_id":"B","lecture_number":null,"source_page":null,"confidence":0}],"provider":"agy"}"#
        let decoded = try JSONCoding.decode(VPSLinkNotesResponse.self, from: Data(reply.utf8))
        #expect(decoded.links[0].sourcePage == 14 && decoded.links[0].suggestedOrder == 12 && decoded.links[0].isMatch)
        #expect(!decoded.links[1].isMatch)
    }

    @Test func applyingLinksNeverChangesTextOrHistory() {
        var a = card("Definition of a commutator", order: 7)
        a.revisions = [CardRevision(at: Self.t0, by: .anki, front: "older", back: "older")]
        a.flagged = true
        let b = card("Stone-von Neumann", order: 3)
        let c = card("Unmatched card", order: 5)
        var cards = [a, b, c]
        let originals = cards
        let links = [
            VPSLinkNotesLink(cardID: a.id.uuidString.lowercased(), lectureNumber: 3, lectureTitle: "Lecture 3", sourcePage: 14, section: " Commutators ", confidence: 0.92, suggestedOrder: 12),
            VPSLinkNotesLink(cardID: b.id.uuidString, lectureNumber: 2, sourcePage: 9, section: nil, confidence: 0.8, suggestedOrder: 4),
            VPSLinkNotesLink(cardID: c.id.uuidString, lectureNumber: nil, sourcePage: nil, confidence: 0),
        ]
        let summary = LectureCards.summary(links: links, cardIDs: cards.map(\.id))
        #expect(summary.matched == 2 && summary.total == 3 && summary.lectures.sorted() == [2, 3])
        #expect(summary.text == "Matched 2 of 3 cards across Lectures 2–3")

        let docID = UUID(), pageID = UUID()
        let n = LectureCards.applyLinks(links, to: &cards, updateOrder: false, now: Self.t0.addingTimeInterval(5)) { page in
            page == 14 ? Anchor(documentID: docID, pageID: pageID, rect: nil) : nil
        }
        #expect(n == 2)
        for (before, after) in zip(originals, cards) {
            #expect(before.id == after.id && before.front == after.front && before.back == after.back)
            #expect(before.revisions == after.revisions && before.flagged == after.flagged && before.origin == after.origin)
            #expect(before.courseOrder == after.courseOrder)
        }
        #expect(cards[0].lecture == 3 && cards[0].sourcePage == 14 && cards[0].section == "Commutators")
        #expect(cards[0].source == Anchor(documentID: docID, pageID: pageID, rect: nil))
        #expect(cards[1].lecture == 2 && cards[1].sourcePage == 9 && cards[1].source == nil)
        #expect(cards[2].lecture == nil && cards[2].sourcePage == nil)
    }

    @Test func applyingLinksCanReorderChronologically() {
        let a = card("late", order: 1), b = card("early", order: 2), c = card("none", order: 3), d = card("early2", order: 4)
        var cards = [a, b, c, d]
        let links = [
            VPSLinkNotesLink(cardID: a.id.uuidString, lectureNumber: 5, sourcePage: 40, confidence: 0.9, suggestedOrder: 4),
            VPSLinkNotesLink(cardID: b.id.uuidString, lectureNumber: 1, sourcePage: 3, confidence: 0.9, suggestedOrder: 1),
            VPSLinkNotesLink(cardID: d.id.uuidString, lectureNumber: 1, sourcePage: 3, confidence: 0.9, suggestedOrder: 2),
        ]
        LectureCards.applyLinks(links, to: &cards, updateOrder: true)
        #expect(cards.map(\.courseOrder) == [3, 1, 4, 2])
        #expect(cards.map(\.front) == ["late", "early", "none", "early2"])
        let forLecture1 = LectureCards.cards(forLecture: 1, in: cards)
        #expect(forLecture1.map(\.front) == ["early", "early2"])
        #expect(LectureCards.notePage(of: cards[0]) == 40)
    }

    @Test func linkPagesCarryLectureLabels() {
        let secs = [LectureSection(number: 1, startPage: 1, endPage: 2), LectureSection(number: 2, startPage: 3, endPage: 3)]
        let pages = LectureCards.linkPages(pageTexts: ["a", "b", String(repeating: "z", count: 10)], sections: secs, maxCharacters: 4)
        #expect(pages.map(\.page) == [1, 2, 3])
        #expect(pages.map(\.lectureNumber) == [1, 1, 2])
        #expect(pages[2].text == "zzzz" && pages[1].lectureTitle == "Lecture 1")
    }

    @Test func cardsWithoutLinkFieldsStillDecode() throws {
        let old = try JSONDecoder().decode(Card.self, from: Data(#"{"id":"\#(UUID().uuidString)","front":"f","back":"b","lecture":4}"#.utf8))
        #expect(old.lecture == 4 && old.sourcePage == nil && old.section == nil)
        var linked = old
        linked.sourcePage = 12; linked.section = "S"
        let back = try JSONDecoder().decode(Card.self, from: JSONEncoder().encode(linked))
        #expect(back.sourcePage == 12 && back.section == "S")
    }
}
