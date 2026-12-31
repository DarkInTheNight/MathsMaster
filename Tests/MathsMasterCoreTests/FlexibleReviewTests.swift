import Foundation
import Testing
@testable import MathsMasterCore

struct FlexibleReviewTests {
    static let t0 = Date(timeIntervalSince1970: 1_793_523_600) // 2026-11-01T09:00:00Z

    private func makeCard(
        course: UUID,
        front: String,
        back: String = "Back",
        tags: [String] = [],
        lecture: Int? = nil,
        starred: Bool = false,
        suspended: Bool = false,
        deleted: Bool = false
    ) -> Card {
        var c = Card.new(courseID: course, front: front, back: back, now: Self.t0)
        c.tags = tags
        c.lecture = lecture
        c.starred = starred
        c.suspended = suspended
        if deleted { c.deletedAt = Self.t0 }
        return c
    }

    @Test func freeStudyFiltersAndPreservesCustomOrder() {
        let courseA = UUID()
        let courseB = UUID()
        let c1 = makeCard(course: courseA, front: "Definition of group", tags: ["groups"], lecture: 1, starred: true)
        let c2 = makeCard(course: courseA, front: "Lagrange's Theorem", tags: ["groups", "cosets"], lecture: 3)
        let c3 = makeCard(course: courseB, front: "Cauchy's Theorem", tags: ["complex"], lecture: 2, starred: true)
        let cSuspended = makeCard(course: courseA, front: "Suspended card", tags: ["groups"], starred: true, suspended: true)
        let cDeleted = makeCard(course: courseA, front: "Deleted card", tags: ["groups"], starred: true, deleted: true)

        let cards = [c1, c2, c3, cSuspended, cDeleted]
        var states: [UUID: CardSchedule] = [:]
        states[c2.id] = CardSchedule(phase: .review, stability: 4, difficulty: 8.2, reps: 5, lapses: 2)

        // Full Course (All) in course A includes all live cards (including legacy suspended / full-course-only), excludes deleted
        let allA = FreeStudyBuilder.build(cards: cards, states: states, scope: .course(courseA), filter: .all)
        #expect(allA.map(\.id) == [c1.id, c2.id, cSuspended.id])

        // Starred across all courses includes starred cards across all pool tiers (orthogonal ★)
        let starredAll = FreeStudyBuilder.build(cards: cards, states: states, scope: .all, filter: .starred)
        #expect(Set(starredAll.map(\.id)) == Set([c1.id, c3.id, cSuspended.id]))

        // Struggling cards (lapses > 0 or difficulty >= 7)
        let struggling = FreeStudyBuilder.build(cards: cards, states: states, scope: .all, filter: .struggling)
        #expect(struggling.map(\.id) == [c2.id])

        // Tag filter excludes full-course-only / legacy suspended cards by default
        let cosets = FreeStudyBuilder.build(cards: cards, states: states, scope: .all, filter: .tag("COSETS"))
        #expect(cosets.map(\.id) == [c2.id])

        // Custom AI list preserves exact order when `inOrder: false`, deduplicates IDs, and excludes deleted cards
        let custom = FreeStudyBuilder.build(
            cards: cards,
            states: states,
            scope: .all,
            filter: .custom([c3.id, c1.id, c3.id, cDeleted.id]),
            inOrder: false
        )
        #expect(custom.map(\.id) == [c3.id, c1.id])
    }

    @Test func freeStudyDeterministicShufflePreservesSet() {
        let course = UUID()
        let cards = (0..<12).map { makeCard(course: course, front: "Card \($0)", lecture: $0) }
        let unshuffled = FreeStudyBuilder.build(cards: cards, states: [:], scope: .all, filter: .all, shuffled: false)
        let shuffled1 = FreeStudyBuilder.build(cards: cards, states: [:], scope: .all, filter: .all, shuffled: true, seed: 42)
        let shuffled2 = FreeStudyBuilder.build(cards: cards, states: [:], scope: .all, filter: .all, shuffled: true, seed: 42)
        #expect(shuffled1.map(\.id) == shuffled2.map(\.id))
        #expect(shuffled1.map(\.id) != unshuffled.map(\.id))
        #expect(Set(shuffled1.map(\.id)) == Set(unshuffled.map(\.id)))
    }

    @Test func buriedCardsExcludeFromScheduledQueueAndResetNextStudyDay() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let today = Self.t0 // 2026-11-01 09:00 UTC
        let tomorrowMorning = today.addingTimeInterval(24 * 3600) // 2026-11-02 09:00 UTC

        let course = UUID()
        let c1 = makeCard(course: course, front: "Card 1")
        let c2 = makeCard(course: course, front: "Card 2")

        var buried = BuriedCards()
        buried.bury(c1.id, at: today, calendar: cal)
        #expect(buried.isBuried(c1.id, at: today, calendar: cal))

        let queue = ReviewQueue(fsrs: FSRS(), now: today, calendar: cal)
        let built = queue.build(cards: [c1, c2], states: [:], newLimit: 10, buried: buried.activeIDs(at: today, calendar: cal), allowsNew: { _ in true })
        #expect(built.map(\.id) == [c2.id])
        let counts = queue.counts(cards: [c1, c2], states: [:], newLimit: 10, buried: buried.activeIDs(at: today, calendar: cal), allowsNew: { _ in true })
        #expect(counts.new == 1)

        // Undo unburies immediately
        buried.unbury(c1.id)
        #expect(!buried.isBuried(c1.id, at: today, calendar: cal))

        // Burying expires automatically after the 4 AM study-day rollover
        buried.bury(c1.id, at: today, calendar: cal)
        #expect(buried.activeIDs(at: tomorrowMorning, calendar: cal).isEmpty)
    }

    @Test func freeStudyProgressTracksMarksAndUndo() {
        let course = UUID()
        let c1 = makeCard(course: course, front: "A")
        let c2 = makeCard(course: course, front: "B")
        let c3 = makeCard(course: course, front: "C")

        var progress = FreeStudyProgress()
        progress.set(.gotIt, for: c1.id)
        progress.set(.stillLearning, for: c2.id)
        progress.set(.skipped, for: c3.id)

        #expect(progress.gotItCount == 1)
        #expect(progress.stillLearningCount == 1)
        #expect(progress.skippedCount == 1)
        #expect(progress.stillLearningIDs(from: [c1, c2, c3]) == [c2.id])

        // Undo c2 back to nil
        progress.set(nil, for: c2.id)
        #expect(progress.stillLearningCount == 0)
        #expect(progress.stillLearningIDs(from: [c1, c2, c3]).isEmpty)
    }

    @Test func localCardGathererRanksRelevantCardsFirst() {
        let course = UUID()
        let c1 = makeCard(course: course, front: "Definition of hitting time", back: "Minimal time to reach set A", tags: ["markov", "hitting-times"])
        let c2 = makeCard(course: course, front: "Cauchy's integral formula", back: "Mentions hitting a pole once", tags: ["complex"])
        let c3 = makeCard(course: course, front: "Rank-nullity theorem", back: "dim ker + dim im = n", tags: ["linear-algebra"])

        let res = LocalCardGatherer.search(query: "hitting times", in: [c3, c2, c1])
        #expect(res.cards.first?.id == c1.id)
        #expect(!res.cards.contains(where: { $0.id == c3.id }))
        #expect(res.summary.contains("Offline keyword search"))
    }

    @Test func bookworkAndRidersFiltersPartitionStudyCardsCleanly() {
        let course = UUID()
        var defCard = makeCard(course: course, front: "Definition of compactness", lecture: 1)
        defCard.label = .definition
        var thmCard = makeCard(course: course, front: "Heine–Borel Theorem", lecture: 2)
        thmCard.label = .theorem
        var pracCard = makeCard(course: course, front: "Practice: Show S^1 is compact", lecture: 3)
        pracCard.label = .practice
        var synthCard = makeCard(course: course, front: "Synthesis: Compactness vs sequential compactness", lecture: 4)
        synthCard.label = .synthesis
        var taggedRider = makeCard(course: course, front: "Prove every continuous map on [0,1] is bounded", tags: ["rider"], lecture: 5)
        taggedRider.label = .other
        var plainOther = makeCard(course: course, front: "Course overview", lecture: 6)
        plainOther.label = .other

        let all = [defCard, thmCard, pracCard, synthCard, taggedRider, plainOther]
        let bookwork = FreeStudyBuilder.build(cards: all, states: [:], scope: .course(course), filter: .bookwork)
        #expect(bookwork.map(\.id) == [defCard.id, thmCard.id])

        let riders = FreeStudyBuilder.build(cards: all, states: [:], scope: .course(course), filter: .riders)
        #expect(riders.map(\.id) == [pracCard.id, synthCard.id, taggedRider.id])
    }
}
