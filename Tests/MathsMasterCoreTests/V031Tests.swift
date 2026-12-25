import Foundation
import Testing
@testable import MathsMasterCore

struct V031Tests {
    static let t0 = Date(timeIntervalSince1970: 1_793_523_600)
    private func deck(_ n: Int, course: UUID = UUID()) -> [Card] {
        (1...n).map { i in
            var c = Card.new(courseID: course, front: "card \(i)", back: "b", now: Self.t0.addingTimeInterval(Double(i)))
            c.courseOrder = i
            return c
        }
    }
    private func fresh(_ front: String, _ course: UUID) -> Card { Card.new(courseID: course, front: front, back: "b", now: Self.t0) }
    /// Applies changed cards over `cards` and returns fronts in course order.
    private func fronts(_ cards: [Card], applying changed: [Card]) -> [String] {
        var all = cards
        for c in changed { if let i = all.firstIndex(where: { $0.id == c.id }) { all[i] = c } else { all.append(c) } }
        let sorted = all.filter { !$0.isDeleted }.sorted { ($0.courseOrder ?? 0) < ($1.courseOrder ?? 0) }
        #expect(sorted.map(\.courseOrder) == Array(1...sorted.count).map { Optional($0) })
        return sorted.map(\.front)
    }

    // MARK: Insert

    @Test func insertAtFront() {
        let d = deck(3)
        let n = fresh("NEW", d[0].courseID)
        let changed = CourseOrder.insert([.init(card: n, order: 1, insertAfter: nil)], into: d, courseID: n.courseID)
        #expect(fronts(d, applying: changed) == ["NEW", "card 1", "card 2", "card 3"])
    }

    @Test func insertInMiddle() {
        let d = deck(20)
        let n = fresh("NEW", d[0].courseID)
        let changed = CourseOrder.insert([.init(card: n, order: 15, insertAfter: nil)], into: d, courseID: n.courseID)
        let f = fronts(d, applying: changed)
        #expect(f[14] == "NEW" && f[13] == "card 14" && f[15] == "card 15" && f.count == 21)
        // Cards before the slot are not even rewritten.
        #expect(!changed.contains { $0.front == "card 3" })
    }

    @Test func insertAtEndAndBeyondClampsAndNilAppends() {
        let d = deck(3)
        let c = d[0].courseID
        let a = fresh("A", c), b = fresh("B", c), z = fresh("Z", c)
        let changed = CourseOrder.insert([.init(card: a, order: 99, insertAfter: nil), .init(card: b, order: nil, insertAfter: nil),
                                          .init(card: z, order: 0, insertAfter: nil)], into: d, courseID: c)
        // order 0 is clamped to the front; 99 lands at the end, then B is appended.
        #expect(fronts(d, applying: changed) == ["Z", "card 1", "card 2", "card 3", "A", "B"])
    }

    @Test func insertAfterAnchor() {
        let d = deck(5)
        let n = fresh("NEW", d[0].courseID)
        let changed = CourseOrder.insert([.init(card: n, order: 1, insertAfter: d[1].id.uuidString.lowercased())], into: d, courseID: n.courseID)
        #expect(fronts(d, applying: changed) == ["card 1", "card 2", "NEW", "card 3", "card 4", "card 5"])
        // Unknown anchor falls back to the numeric slot.
        let m = fresh("M", d[0].courseID)
        let c2 = CourseOrder.insert([.init(card: m, order: 2, insertAfter: UUID().uuidString)], into: d, courseID: m.courseID)
        #expect(fronts(d, applying: c2)[1] == "M")
    }

    @Test func insertSeveralAtOnceLandsExactly() {
        let d = deck(4)
        let c = d[0].courseID
        let x = fresh("X", c), y = fresh("Y", c)
        let changed = CourseOrder.insert([.init(card: y, order: 4, insertAfter: nil), .init(card: x, order: 2, insertAfter: nil)], into: d, courseID: c)
        #expect(fronts(d, applying: changed) == ["card 1", "X", "card 2", "Y", "card 3", "card 4"])
    }

    @Test func insertHealsGapsAndIgnoresOtherCourses() {
        var d = deck(3)
        d[1].courseOrder = 7   // gap
        let other = deck(2)
        let n = fresh("NEW", d[0].courseID)
        let changed = CourseOrder.insert([.init(card: n, order: 2, insertAfter: nil)], into: d + other, courseID: n.courseID)
        #expect(fronts(d, applying: changed) == ["card 1", "NEW", "card 3", "card 2"])  // card 2 carried #7, so it sorts after card 3
        #expect(!changed.contains { $0.courseID == other[0].courseID })
    }

    @Test func makePlacedCardsKeepsSlotAndDedupes() {
        let d = deck(2)
        let placed = DeckAssistant.makePlacedCards(
            courseID: d[0].courseID,
            proposals: [(front: "card 1", back: "b", tags: [], lecture: nil, courseOrder: 1, insertAfter: nil),
                        (front: "New", back: "b", tags: ["t"], lecture: 3, courseOrder: 2, insertAfter: nil)],
            existing: d)
        #expect(placed.count == 1 && placed[0].order == 2 && placed[0].card.lecture == 3)
    }

    // MARK: Move

    @Test func moveEarlierAndLater() {
        let d = deck(6)
        let up = CourseOrder.move([(d[4].id.uuidString, 2)], in: d)
        #expect(fronts(d, applying: up) == ["card 1", "card 5", "card 2", "card 3", "card 4", "card 6"])
        let down = CourseOrder.move([(d[0].id.uuidString, 4)], in: d)
        #expect(fronts(d, applying: down) == ["card 2", "card 3", "card 4", "card 1", "card 5", "card 6"])
    }

    @Test func moveMultiplePreservesUnmovedRelativeOrder() {
        let d = deck(8)
        let changed = CourseOrder.move([(d[6].id.uuidString, 1), (d[7].id.uuidString, 2), (d[0].id.uuidString, 8)], in: d)
        #expect(fronts(d, applying: changed) == ["card 7", "card 8", "card 2", "card 3", "card 4", "card 5", "card 6", "card 1"])
    }

    @Test func moveClampsAndIgnoresUnknownDeletedAndDuplicates() {
        var d = deck(4)
        d[3] = CardTrash.deleted(d[3])
        let changed = CourseOrder.move([(d[0].id.uuidString, 99), (UUID().uuidString, 1), (d[3].id.uuidString, 1), (d[0].id.uuidString, 1)], in: d)
        #expect(fronts(d, applying: changed) == ["card 2", "card 3", "card 1"])
    }

    @Test func moveToSameSlotChangesNothingAndKeepsContentAndHistoryFields() {
        let d = deck(3)
        #expect(CourseOrder.move([(d[1].id.uuidString, 2)], in: d).isEmpty)
        let moved = CourseOrder.move([(d[2].id.uuidString, 1)], in: d)
        for m in moved {
            let orig = d.first { $0.id == m.id }!
            var a = m; a.courseOrder = orig.courseOrder
            #expect(a == orig)
        }
    }

    @Test func reorderJSONDecodesTolerantly() throws {
        let id = UUID().uuidString
        let json = """
        {"reply":"ok","proposed_new_cards":[{"front":"f","back":"b","course_order":15,"insert_after_card_id":"\(id)"}],
         "proposed_reorder":{"summary":"S","moves":[{"card_id":"\(id)","course_order":12,"reason":"r"},{"card_id":"x","course_order":0},{"bogus":1}]}}
        """
        let r = try JSONDecoder().decode(VPSDeckChatResponse.self, from: Data(json.utf8))
        #expect(r.proposedNewCards[0].courseOrder == 15 && r.proposedNewCards[0].insertAfterCardID == id)
        #expect(r.proposedReorder?.moves.count == 1 && r.proposedReorder?.moves[0].courseOrder == 12)
        let none = try JSONDecoder().decode(VPSDeckChatResponse.self, from: Data(#"{"reply":"x"}"#.utf8))
        #expect(none.proposedReorder == nil)
        let pc = try JSONDecoder().decode(VPSProposedCard.self, from: Data(#"{"front":"f","back":"b","course_order":3}"#.utf8))
        #expect(pc.courseOrder == 3 && pc.insertAfterCardID == nil)
    }

    // MARK: IMG_4213 <ul> regression

    @Test func indentedUlUnderListItemNeverShowsLiterally() {
        let input = """
        - **Continuous set of \\(\\lambda\\)? Yes!** Singular problems.
        - **Isolated "missing points" inside that continuous set? No!** Two reasons:
          <ul>
          <li>At a singular point, \\(\\mathrm{Re}\\,\\sigma_1 < 0\\) and \\(\\sigma_2 > 0\\).</li>
          <li>The region is an <i>open</i> set.</li>
          </ul>
        - More generally, spectra are closed.
        """
        let out = RichMathHTML.render(input, mode: .markdown)
        #expect(!out.contains("&lt;ul"))
        #expect(!out.contains("&lt;/ul"))
        #expect(!out.contains("&lt;li"))
        #expect(!out.contains("&lt;ol"))
        #expect(out.contains("open"))
        // Math keeps its raw angle brackets protected.
        #expect(out.contains("&lt; 0") || out.contains("&lt;"))
        #expect(out.contains("Two reasons"))
    }

    @Test func strayBlockTagVariantsAreStripped() {
        for tag in ["<ul>", "</ul>", "<UL>", "<ul class=\"x\">", "< ul >", "<ol>", "</ol>", "<ol start=\"2\">", "<li>", "</LI>", "<li style=\"a\">"] {
            let out = RichMathHTML.stripStrayBlockTags("before \(tag) after")
            #expect(!out.contains("<ul") && !out.contains("<ol") && !out.lowercased().contains("</ul") && !out.lowercased().contains("</li") && !out.contains("<li") && !out.contains("< ul"), "\(tag) -> \(out)")
        }
        #expect(RichMathHTML.stripStrayBlockTags("0 < x and y > 1") == "0 < x and y > 1")
    }
}
