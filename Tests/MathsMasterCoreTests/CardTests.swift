import Foundation
import Testing
@testable import MathsMasterCore

struct CardTests {
    static let t0 = Date(timeIntervalSince1970: 1_793_523_600) // 2026-11-01T09:00:00Z

    private func fsrs() -> FSRS {
        FSRS(FSRSParameters(enableFuzz: false))
    }

    /// Values computed with py-fsrs 6.3.3 (default parameters, one 10-minute step, no fuzz).
    @Test func matchesReferenceImplementation() {
        let f = fsrs()
        let expected: [(Double, Rating, Double, Double, Double, CardPhase)] = [
            (0, .again, 0.212, 6.4133, 600, .learning),
            (600, .good, 0.24668918777567272, 6.402115069296838, 86400, .review),
            (87000, .good, 2.021477251638192, 6.3909413235243795, 172800, .review),
            (259800, .hard, 4.6858763336403495, 7.589367037717998, 432000, .review),
            (691800, .again, 0.9013406323035345, 9.192869706898888, 600, .relearning),
            (692400, .good, 0.9535520636018489, 9.178905206488826, 86400, .review),
            (778800, .easy, 2.780444596574164, 8.889761958811608, 259200, .review),
            (1041600, .good, 5.593882392714889, 8.876100566149633, 518400, .review),
        ]
        var card = CardSchedule.new
        for (offset, rating, s, d, due, phase) in expected {
            let now = Self.t0.addingTimeInterval(offset)
            card = f.review(card, rating: rating, at: now)
            #expect(abs(card.stability! - s) < 1e-6)
            #expect(abs(card.difficulty! - d) < 1e-6)
            #expect(abs(card.due!.timeIntervalSince(now) - due) < 1)
            #expect(card.phase == phase)
        }
    }

    @Test func retrievabilityAndIntervals() {
        let f = fsrs()
        #expect(abs(f.retrievability(elapsedDays: 0, stability: 5) - 1) < 1e-12)
        #expect([0.5, 1, 3.3, 10, 100, 1000].map { f.nextInterval(stability: $0) } == [1, 1, 3, 10, 100, 1000])
        // R(t = S) is 90 % by construction
        #expect(abs(f.retrievability(elapsedDays: 10, stability: 10) - 0.9) < 1e-9)
    }

    @Test func replayIsOrderIndependentAndUndoWorks() {
        let f = fsrs()
        let id = UUID()
        let e1 = ReviewEntry(card: id, t: Self.t0, rating: .good, ms: 1000)
        let e2 = ReviewEntry(card: id, t: Self.t0.addingTimeInterval(700), rating: .good, ms: 1000)
        let e3 = ReviewEntry(card: id, t: Self.t0.addingTimeInterval(90_000), rating: .again, ms: 1000)
        let a = f.replay([e1, e2, e3])
        let b = f.replay([e3, e2, e1, e2])           // shuffled + duplicate line
        #expect(a == b)
        let undone = f.replay([e1, e2, e3, .undo(of: e3, at: Self.t0.addingTimeInterval(91_000))])
        #expect(undone == f.replay([e1, e2]))
        #expect(a[id]?.lapses == 1)
    }

    @Test func forgetResetsToNew() {
        let f = fsrs()
        let id = UUID()
        let e1 = ReviewEntry(card: id, t: Self.t0, rating: .easy, ms: 0)
        let forget = ReviewEntry(card: id, t: Self.t0.addingTimeInterval(100), rating: nil, ms: 0,
                                 kind: .manual, anki: AnkiRevlogInfo(revlogId: 1, intervalDays: 0, intervalSeconds: nil))
        #expect(f.replay([e1, forget])[id]?.isNew == true)
    }

    @Test func reviewLineDecodesServerFormat() throws {
        let json = #"{"id":"22ef1bdb-d3e6-5b89-b630-6552473f0159","card":"57a4c06b-625f-5089-bea8-408fd4116648","t":"2026-09-23T03:30:40.395Z","rating":0,"ms":41000,"session":null,"kind":"manual","source":"anki","anki":{"revlogId":1,"intervalDays":null,"intervalSeconds":600}}"#
        let e = try JSONCoding.decode(ReviewEntry.self, from: Data(json.utf8))
        #expect(e.rating == nil)
        #expect(e.kind == .manual)
        let again = try JSONCoding.decode(ReviewEntry.self, from: JSONCoding.encodeLine(e))
        #expect(again.id == e.id && again.rating == nil && again.kind == .manual)
    }

    @Test func cardDecodesLoosely() throws {
        let json = #"{"id":"57a4c06b-625f-5089-bea8-408fd4116648","front":"F","back":"B","label":"Theorem"}"#
        let c = try JSONCoding.decode(Card.self, from: Data(json.utf8))
        #expect(c.label == .theorem)
        #expect(c.tags.isEmpty)
        #expect(c.starred == false)

        let starredJSON = #"{"id":"57a4c06b-625f-5089-bea8-408fd4116648","front":"F","back":"B","starred":true}"#
        let starred = try JSONCoding.decode(Card.self, from: Data(starredJSON.utf8))
        #expect(starred.starred == true)
        let encoded = try JSONCoding.encode(starred)
        let roundTripped = try JSONCoding.decode(Card.self, from: encoded)
        #expect(roundTripped.starred == true)
    }

    @Test func sameDayHardIsNotClampedToOneAndOutcomesKeepOneDayGood() {
        let f = fsrs()
        // Same-day Hard may shrink stability slightly (only Good and Easy clamp increase >= 1.0).
        let hardShort = f.shortTermStability(10.0, .hard)
        #expect(hardShort < 10.0)
        // High-stability same-day Good and Easy remain clamped to >= s.
        #expect(f.shortTermStability(1000.0, .good) >= 1000.0)
        #expect(f.shortTermStability(1000.0, .easy) >= 1000.0)

        // When both Hard and Good compute 1-day intervals on a review card, Good stays 1d (Hard <= Good < Easy).
        let card = CardSchedule(
            phase: .review,
            step: 0,
            stability: 0.5,
            difficulty: 9.5,
            due: Self.t0,
            lastReview: Self.t0.addingTimeInterval(-86_400),
            intervalDays: 1,
            reps: 3,
            lapses: 1
        )
        let outcomes = f.outcomes(for: card, at: Self.t0)
        let hard = outcomes[.hard]!
        let good = outcomes[.good]!
        let easy = outcomes[.easy]!
        #expect(hard.intervalDays == 1)
        #expect(good.intervalDays == 1)
        #expect(easy.intervalDays > good.intervalDays)
    }

    @Test func incrementalApplyMatchesReplay() {
        let f = fsrs()
        let id = UUID()
        let entries = [
            ReviewEntry(card: id, t: Self.t0, rating: .again, ms: 2000, kind: .learn),
            ReviewEntry(card: id, t: Self.t0.addingTimeInterval(600), rating: .good, ms: 3500, kind: .learn),
            ReviewEntry(card: id, t: Self.t0.addingTimeInterval(87_000), rating: .good, ms: 4000, kind: .review),
            ReviewEntry(card: id, t: Self.t0.addingTimeInterval(260_000), rating: .again, ms: 5000, kind: .review),
            ReviewEntry(card: id, t: Self.t0.addingTimeInterval(260_600), rating: .good, ms: 2500, kind: .relearn),
        ]
        var incremental = CardSchedule.new
        for e in entries {
            incremental = f.apply(e, to: incremental)
        }
        let replayed = f.replay(entries)[id]
        #expect(incremental == replayed)
    }

    @Test func statsSnapshotUsesDeckSpecificParameters() {
        let courseA = UUID()
        let card = Card.new(courseID: courseA, front: "F", back: "B", now: Self.t0)
        let customParams = FSRSParameters(desiredRetention: 0.95, enableFuzz: false)
        let customFSRS = FSRS(customParams)
        let entries = [
            ReviewEntry(card: card.id, t: Self.t0, rating: .easy, ms: 30_000, kind: .learn),
            ReviewEntry(card: card.id, t: Self.t0.addingTimeInterval(2 * 86_400), rating: .good, ms: 30_000, kind: .review),
        ]
        let states = customFSRS.replay(entries)
        let effective = FSRS.effective(entries).filter { $0.rating != nil && $0.kind != .cram }
        let snap = Stats.computeSnapshot(
            cards: [card],
            states: states,
            entries: entries,
            effectiveReviews: effective,
            baseParameters: FSRSParameters(desiredRetention: 0.90, enableFuzz: false),
            deckParameters: [courseA: customParams],
            now: Self.t0.addingTimeInterval(2 * 86_400)
        )
        #expect(snap.cardCount == 1)
        #expect(snap.total30Days == 2)
        #expect(snap.retention30Days == 1.0)
        #expect(snap.retentionText == "100%")
        #expect(snap.streak == 1)
    }

    @Test func queueInterleavesCoursesAndLimitsNew() {
        let f = fsrs()
        let now = Self.t0.addingTimeInterval(10 * 86_400)
        let courseA = UUID(), courseB = UUID()
        var cards: [Card] = []
        var states: [UUID: CardSchedule] = [:]
        for i in 0..<3 {
            for course in [courseA, courseB] {
                let c = Card.new(courseID: course, front: "f\(i)", back: "b", now: Self.t0)
                cards.append(c)
                var s = CardSchedule.new
                s = f.review(s, rating: .easy, at: Self.t0)
                states[c.id] = s
            }
        }
        for _ in 0..<5 { cards.append(Card.new(courseID: courseA, front: "new", back: "b", now: Self.t0)) }
        let queue = ReviewQueue(fsrs: f, now: now)
        let built = queue.build(cards: cards, states: states, newLimit: 2, allowsNew: { _ in true })
        #expect(built.count == 6 + 2)
        let reviewOnly = built.filter { states[$0.id] != nil }
        #expect(reviewOnly[0].courseID != reviewOnly[1].courseID)
        let none = queue.build(cards: cards, states: states, newLimit: 5, allowsNew: { $0.courseID != courseA })
        #expect(none.count == 6)
    }

    @Test func lintFindsGuidelineProblems() {
        let issues = CardText.lint(front: "Show $x^2$ and **bold**, see Theorem 3.2", back: "<b>Proof:</b> \\( a < b \\) \\[ x")
        let kinds = Set(issues.map(\.kind))
        #expect(kinds.contains(.dollar))
        #expect(kinds.contains(.markdownBold))
        #expect(kinds.contains(.contextualNumbering))
        #expect(kinds.contains(.unbalancedDisplay))
        #expect(CardText.fixDollars("a $x$ and $$y$$ and \\$5") == "a \\(x\\) and \\[y\\] and \\$5")
        #expect(CardText.lint(front: "Definition of a group", back: "<b>1. Motivation:</b> \\(x\\)<br><ul><li>a</li></ul>").isEmpty)
        #expect(CardText.sections(in: "<b>1. Motivation:</b> x <b>Intuition:</b> y") == ["Motivation", "Intuition"])
    }

    @Test func proofStagesSplitHeadersListsAndParagraphsSafely() {
        // 1. Standard numbered bold section headers (with and without colons)
        let structured = """
        <b>1. Statement:</b> Every compact subset of a Hausdorff space is closed.
        <br><b>2. Key Idea</b> Separate each outside point from the compact set by disjoint open neighbourhoods.
        <br><b>3. Proof:</b> Fix \\(y \\notin K\\). For each \\(x \\in K\\) choose disjoint open \\(U_x, V_x\\).
        """
        let stages1 = CardText.proofStages(in: structured)
        #expect(stages1.count == 3)
        #expect(stages1.map(\.title) == ["Statement", "Key Idea", "Proof"])
        let partial1 = CardText.progressiveHTML(stages: stages1, revealedCount: 1)
        #expect(partial1.contains("Statement"))
        #expect(!partial1.contains("Key Idea"))
        let partial2 = CardText.progressiveHTML(stages: stages1, revealedCount: 2)
        #expect(partial2.contains("Statement") && partial2.contains("Key Idea"))
        #expect(!partial2.contains("Fix \\(y"))

        // 2. Top-level ordered/unordered list items when there are <2 section headers
        let listBack = "<b>Proof steps:</b><ol><li><b>Base case:</b> Holds for \\(n=1\\).</li><li>Inductive step for \\(n+1\\).</li><li>Conclude by induction.</li></ol>"
        let stages2 = CardText.proofStages(in: listBack)
        #expect(stages2.count == 4) // intro + 3 steps
        #expect(stages2[1].title == "Base case")
        #expect(stages2[1].html.contains("<ol start=\"1\">"))
        #expect(stages2[2].html.contains("<ol start=\"2\">"))

        // 3. Paragraph / double-<br> blocks without splitting inside display math or <svg>
        let paraBack = "First idea with \\[\n\\begin{aligned}\na &= b \\\\\n\nc &= d\n\\end{aligned}\n\\]<br><br>Second idea with <svg><text>A\n\nB</text></svg><br><br>Final step."
        let stages3 = CardText.proofStages(in: paraBack)
        #expect(stages3.count == 3)
        #expect(stages3[0].html.contains("\\begin{aligned}"))
        #expect(stages3[1].html.contains("<svg>"))
        #expect(stages3[2].html == "Final step.")

        // 4. Atomic single-line card stays a single stage
        let atomic = CardText.proofStages(in: "A group is a set \\(G\\) with an associative binary operation, identity, and inverses.")
        #expect(atomic.count == 1)
        #expect(CardText.proofStages(in: "   ").isEmpty)
    }

    @Test func deckMergeNewestWinsAndDeleteSticks() {
        let course = UUID()
        var a = Card.new(courseID: course, front: "old", back: "b", now: Self.t0)
        var b = a
        b.edit(front: "new", back: "b", now: Self.t0.addingTimeInterval(60))
        #expect(DeckMerge.merge([a], [b])[0].front == "new")
        #expect(b.revisions.count == 1)
        a.deletedAt = Self.t0.addingTimeInterval(120)
        #expect(DeckMerge.merge([a], [b])[0].isDeleted)
        #expect(DeckMerge.isConflictCopy(fileName: "cards 2.json"))
        #expect(DeckMerge.isConflictCopy(fileName: "cards 12.json"))
        #expect(DeckMerge.isConflictCopy(fileName: "cards(1).json"))
        #expect(DeckMerge.isConflictCopy(fileName: "cards (1).json"))
        #expect(DeckMerge.isConflictCopy(fileName: "cards (23).json"))
        #expect(!DeckMerge.isConflictCopy(fileName: "cards.json"))
        #expect(!DeckMerge.isConflictCopy(fileName: "cards ().json"))
        #expect(!DeckMerge.isConflictCopy(fileName: "cards (a).json"))
        #expect(!DeckMerge.isConflictCopy(fileName: "cards backup.json"))
        #expect(DeckMerge.isConflictCopy(fileName: "library(1).json", of: "library.json"))
        #expect(DeckMerge.isConflictCopy(fileName: "document (2).json", of: "document.json"))
    }
}

struct SanitizeTests {
    @Test func stripsScriptsAndHandlers() {
        let out = CardText.sanitize(#"<b onclick="x()">hi</b><script>alert(1)</script><img src="a.png" onerror=bad()>"#)
        #expect(!out.contains("script"))
        #expect(!out.contains("onclick"))
        #expect(!out.contains("onerror"))
        #expect(out.contains("<b>hi</b>"))
    }
}
