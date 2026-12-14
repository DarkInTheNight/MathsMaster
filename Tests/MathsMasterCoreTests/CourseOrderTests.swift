import Foundation
import Testing
@testable import MathsMasterCore

struct CourseOrderTests {
    static let t0 = Date(timeIntervalSince1970: 1_793_523_600)
    private func card(_ course: UUID, _ front: String, order: Int? = nil) -> Card {
        var c = Card.new(courseID: course, front: front, back: "b", now: Self.t0)
        c.courseOrder = order
        return c
    }

    @Test func oldJSONDecodesWithoutCourseOrder() throws {
        let json = #"{"id":"\#(UUID().uuidString)","front":"f","back":"b"}"#
        let c = try JSONDecoder().decode(Card.self, from: Data(json.utf8))
        #expect(c.courseOrder == nil)
        let withOrder = try JSONDecoder().decode(Card.self, from: Data(#"{"id":"\#(UUID().uuidString)","courseOrder":7}"#.utf8))
        #expect(withOrder.courseOrder == 7)
    }

    @Test func backfillKeepsStoredOrderAndExistingNumbers() {
        let a = UUID(), b = UUID()
        var cards = [card(a, "1"), card(b, "x"), card(a, "2", order: 5), card(a, "3"), card(b, "y")]
        #expect(CourseOrder.backfill(&cards))
        #expect(cards.map(\.courseOrder) == [6, 1, 5, 7, 2])
        #expect(!CourseOrder.backfill(&cards))
        var fresh = [card(a, "p"), card(a, "q")]
        CourseOrder.backfill(&fresh)
        #expect(fresh.map(\.courseOrder) == [1, 2])
    }

    @Test func assignContinuesAfterExisting() {
        let a = UUID()
        let existing = [card(a, "1", order: 1), card(a, "2", order: 2)]
        var incoming = [card(a, "n1"), card(a, "n2")]
        CourseOrder.assign(&incoming, after: existing)
        #expect(incoming.map(\.courseOrder) == [3, 4])
    }

    @Test func subsetSortsByCourseOrderUnnumberedLast() {
        let a = UUID()
        let cards = [card(a, "c", order: 3), card(a, "none"), card(a, "a", order: 1), card(a, "b", order: 2)]
        #expect(CourseOrder.sorted(cards).map(\.front) == ["a", "b", "c", "none"])
    }

    @Test func freeStudyInOrderOverridesShuffleAndCustomOrder() {
        let a = UUID()
        let cards = [card(a, "c", order: 3), card(a, "a", order: 1), card(a, "b", order: 2)]
        let ids = cards.map(\.id)
        let q = FreeStudyBuilder.build(cards: cards, states: [:], scope: .all, filter: .custom(ids), shuffled: true, inOrder: true)
        #expect(q.map(\.front) == ["a", "b", "c"])
        let all = FreeStudyBuilder.build(cards: cards, states: [:], scope: .course(a), filter: .all, inOrder: true)
        #expect(all.map(\.courseOrder) == [1, 2, 3])
    }

    @Test func skipDoesNotRecordFailedReview() {
        var p = FreeStudyProgress()
        p.set(.skipped, for: UUID())
        #expect(p.skippedCount == 1 && p.answeredCount == 0 && p.stillLearningCount == 0)
    }

    @Test func ankiSortUsesCreationOrderNotRowOrder() throws {
        func wire(_ i: Int, created: String, note: Int64) throws -> AnkiImportResult.WireCard {
            let json = #"{"id":"\#(UUID().uuidString)","deck":"1","front":"\#(i)","back":"b","createdAt":"\#(created)","origin":{"noteId":\#(note)}}"#
            return try JSONCoding.decoder().decode(AnkiImportResult.WireCard.self, from: Data(json.utf8))
        }
        let cards = [try wire(3, created: "2024-03-01T00:00:00Z", note: 30), try wire(1, created: "2024-01-01T00:00:00Z", note: 10),
                     try wire(2, created: "2024-02-01T00:00:00Z", note: 20)]
        #expect(CourseOrder.ankiSorted(cards).map(\.front) == ["1", "2", "3"])
    }
}
