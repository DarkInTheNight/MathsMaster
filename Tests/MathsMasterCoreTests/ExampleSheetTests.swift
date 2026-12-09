import Foundation
import Testing
@testable import MathsMasterCore

// Example sheets: question detection, crop regions, hand corrections, the two answer formats' page runs,
// blank-page trimming and export ordering (design plan §3.7).

func sheetLine(_ text: String, x: Double = 72, y: Double, width: Double = 400, height: Double = 12) -> SheetTextLine {
    SheetTextLine(text, x: x, y: y, width: width, height: height)
}

/// A page of a LaTeX-style sheet: question labels at the margin (x = 72), text indented by 18.
func texPage(_ rows: [(String, Double)], pageNumber: Int? = nil) -> SheetPageText {
    var lines = rows.map { row -> SheetTextLine in
        let isLabel = QuestionLabel.parse(row.0) != nil
        return sheetLine(row.0, x: isLabel ? 72 : 90, y: row.1)
    }
    if let pageNumber { lines.append(sheetLine("\(pageNumber)", x: 295, y: 800, width: 6)) }
    return SheetPageText(lines: lines)
}

@Suite struct QuestionLabelTests {
    @Test func recognisesQuestionStarts() {
        #expect(QuestionLabel.parse("1. Let V be a vector space.")?.number == 1)
        #expect(QuestionLabel.parse("  12.  Prove that")?.number == 12)
        #expect(QuestionLabel.parse("3) Find")?.number == 3)
        #expect(QuestionLabel.parse("Q3. Show that")?.number == 3)
        #expect(QuestionLabel.parse("Q 4")?.number == 4)
        #expect(QuestionLabel.parse("Question 5: Let")?.number == 5)
        #expect(QuestionLabel.parse("Problem 6 Compute")?.number == 6)
        #expect(QuestionLabel.parse("7.")?.number == 7)
    }

    @Test func partsOfAQuestionAreNotStarts() {
        let part = QuestionLabel.parse("3(a) Show that")
        #expect(part?.number == 3)
        #expect(part?.kind == .part)
        #expect(QuestionLabel.parse("(a) Show that") == nil)
        #expect(QuestionLabel.parse("(i) Hence") == nil)
    }

    @Test func numbersAndSectionsAreNotQuestions() {
        #expect(QuestionLabel.parse("1.5 is a number") == nil)
        #expect(QuestionLabel.parse("2.1 Section") == nil)
        #expect(QuestionLabel.parse("2026.") == nil)
        #expect(QuestionLabel.parse("Let V be") == nil)
        #expect(QuestionLabel.parse("Quantum mechanics 1.") == nil)
        #expect(QuestionLabel.parse("3 apples") == nil)
        #expect(QuestionLabel.parse("") == nil)
    }
}

@Suite struct QuestionDetectionTests {
    /// A 3-page sheet: a title, Q1 and Q2 on page 1, Q3 across pages 1–2, Q4 at the top of page 3.
    var sheet: [SheetPageText] {
        [
            texPage([("Linear Algebra Example Sheet 1", 60), ("Michaelmas 2026", 76),
                     ("1. Let V be a vector space.", 120), ("Show that 3.5 is not a question.", 134),
                     ("2. Prove that", 300), ("(a) the first thing", 316),
                     ("3. Find the dimension of", 600), ("3(a) the kernel", 616), ("and the image", 630)], pageNumber: 1),
            texPage([("(b) the cokernel.", 70), ("More about Q3 here.", 90), ("4. Compute", 400)], pageNumber: 2),
            texPage([("5. Last one", 72), ("with a second line", 86)], pageNumber: 3),
        ]
    }

    @Test func findsQuestionsInSequenceWithPositions() {
        let layout = SheetQuestionDetector.detect(pages: sheet)
        #expect(layout.starts.map(\.number) == [1, 2, 3, 4, 5])
        #expect(layout.starts.map(\.page) == [0, 0, 0, 1, 2])
        #expect(layout.starts[0].y == 120)
        #expect(layout.pages.count == 3)
    }

    @Test func pageNumbersAreFurnitureNotContent() {
        let layout = SheetQuestionDetector.detect(pages: sheet)
        // The page number "1" at y=800 caps the writing area instead of extending it.
        #expect(layout.pages[0].bottom < 800)
        #expect(layout.pages[0].bottom > 600)
        #expect(SheetQuestionDetector.looksLikePageNumber("12"))
        #expect(SheetQuestionDetector.looksLikePageNumber("Page 3"))
        #expect(SheetQuestionDetector.looksLikePageNumber("2 of 9"))
        #expect(!SheetQuestionDetector.looksLikePageNumber("1. Let V"))
    }

    @Test func aQuestionRunningOverThePageGetsOneRegionPerPage() {
        let layout = SheetQuestionDetector.detect(pages: sheet)
        let q3 = layout.regions(for: 3)
        #expect(q3.map(\.page) == [0, 1])
        // From just above its first line to the bottom of page 1, then page 2 down to the start of Q4.
        #expect(q3[0].rect.y == 600 - SheetLayout.boundaryGap)
        #expect(q3[0].rect.maxY == layout.pages[0].bottom)
        #expect(q3[1].rect.y == layout.pages[1].top)
        #expect(q3[1].rect.maxY == 400 - SheetLayout.boundaryGap)
    }

    @Test func regionsTileTheSheetWithoutGapsOrOverlaps() {
        let layout = SheetQuestionDetector.detect(pages: sheet)
        let q1 = layout.regions(for: 1)[0]
        let q2 = layout.regions(for: 2)[0]
        #expect(q1.page == 0 && q2.page == 0)
        #expect(q1.rect.maxY == q2.rect.y)
        #expect(layout.regions(for: 2)[0].rect.maxY == layout.regions(for: 3)[0].rect.y)
        // The last question runs to the end of the last page.
        let q5 = layout.regions(for: 5)
        #expect(q5.count == 1 && q5[0].page == 2)
        #expect(q5[0].rect.y == 72 - SheetLayout.boundaryGap)
        #expect(layout.regions(for: 9).isEmpty)
    }

    @Test func aQuestionStartingAtTheTopOfAPageEndsThePreviousOneOnTheEarlierPage() {
        let pages = [
            texPage([("1. First", 100), ("text", 114)]),
            texPage([("2. Second", 40)]),
        ]
        let layout = SheetQuestionDetector.detect(pages: pages)
        let q1 = layout.regions(for: 1)
        #expect(q1.map(\.page) == [0])
        #expect(layout.regions(for: 2).map(\.page) == [1])
    }

    @Test func numberedListsInsideAQuestionAreIgnored() {
        let pages = [
            texPage([("1. Question", 100), ("2. Second", 200)]),
            SheetPageText(lines: [sheetLine("3. Third", x: 72, y: 100), sheetLine("1. an indented list item", x: 120, y: 130),
                                  sheetLine("2) another one", x: 120, y: 150), sheetLine("4. Fourth", x: 72, y: 300)]),
        ]
        let layout = SheetQuestionDetector.detect(pages: pages)
        #expect(layout.starts.map(\.number) == [1, 2, 3, 4])
    }

    @Test func aSpuriousNumberDoesNotHideTheRealQuestions() {
        // A stray aligned "9." must not be accepted; Q2 is missing from the text, Q3 is then accepted by skipping ahead.
        let pages = [texPage([("1. One", 100), ("9. stray", 150), ("3. Three", 300), ("4. Four", 400)])]
        let layout = SheetQuestionDetector.detect(pages: pages)
        #expect(layout.starts.map(\.number) == [1, 3, 4])
        // But if the expected number shows up later, an early jump is not taken.
        let pages2 = [texPage([("1. One", 100), ("3. early", 150), ("2. Two", 300), ("3. Three", 400)])]
        #expect(SheetQuestionDetector.detect(pages: pages2).starts.map(\.number) == [1, 2, 3])
    }

    @Test func noTextGivesALayoutWithNoQuestionsSoTheyCanBeMarkedByHand() {
        let layout = SheetQuestionDetector.detect(pages: [SheetPageText(lines: []), SheetPageText(lines: [])])
        #expect(layout.starts.isEmpty)
        #expect(layout.pages.count == 2)
        #expect(layout.regions(for: 1).isEmpty)
    }
}

@Suite struct SheetCorrectionTests {
    func manifest() -> DocumentManifest {
        let pages = [
            texPage([("1. One", 100), ("2. Two", 300), ("3. Three", 500)]),
            texPage([("4. Four", 100)]),
        ]
        var m = DocumentManifest(id: UUID(), kind: .exampleSheet, title: "Sheet", sourcePDF: "Sheet.pdf", pages: [],
                                 sheet: ExampleSheetInfo(), createdAt: Date(), updatedAt: Date())
        m.applyDetectedLayout(SheetQuestionDetector.detect(pages: pages))
        return m
    }

    @Test func detectedQuestionsGetRegionsAndKeepStatuses() {
        var m = manifest()
        #expect(m.sheet?.questions.map(\.number) == [1, 2, 3, 4])
        #expect(m.sheet?.region(of: 2).count == 1)
        m.sheet?.setStatus(.done, for: 2)
        m.applyDetectedLayout(m.sheet!.layout!)  // detecting again keeps what the owner marked
        #expect(m.sheet?.status(of: 2) == .done)
        #expect(m.sheet?.progressLine == "1 of 4 done")
    }

    @Test func movingASplitChangesBothNeighbours() {
        var m = manifest()
        let q1Before = m.sheet!.region(of: 1)[0].rect
        let moved = m.moveQuestionStart(number: 2, toY: 250)
        #expect(moved)
        let q1After = m.sheet!.region(of: 1)[0].rect
        #expect(q1After.maxY == 250 - SheetLayout.boundaryGap)
        #expect(q1After.maxY < q1Before.maxY)
        #expect(m.sheet!.region(of: 2)[0].rect.y == 250 - SheetLayout.boundaryGap)
        #expect(m.sheet?.layout?.edited == true)
        // Can't be dragged onto its neighbour or off the page.
        let movedFar = m.moveQuestionStart(number: 2, toY: 99999)
        #expect(movedFar)
        #expect(m.sheet!.layout!.start(of: 2)!.y == 500 - SheetLayout.minimumSeparation)
        let movedBack = m.moveQuestionStart(number: 2, toY: -50)
        #expect(movedBack)
        #expect(m.sheet!.layout!.start(of: 2)!.y == 100 + SheetLayout.minimumSeparation)
        let movedMissing = m.moveQuestionStart(number: 42, toY: 10)
        #expect(!movedMissing)
    }

    @Test func removingASplitMergesTheQuestionIntoThePreviousOne() {
        var m = manifest()
        m.pages = [Page(background: .template(.default), question: 1), Page(background: .template(.default), question: 2),
                   Page(background: .template(.default), question: 2), Page(background: .template(.default), question: 3)]
        let q2pages = m.pages.filter { $0.question == 2 }.map(\.id)
        let removed = m.removeQuestionStart(number: 2)
        #expect(removed)
        #expect(m.sheet?.questions.map(\.number) == [1, 3, 4])
        #expect(m.pages.compactMap(\.question) == [1, 1, 1, 3])
        // Nothing written was lost: the pages are still there, now Q1's.
        #expect(Set(m.pages.map(\.id)).isSuperset(of: q2pages))
        // The merged question's region now spans both.
        #expect(m.sheet!.region(of: 1)[0].rect.maxY == 500 - SheetLayout.boundaryGap)
    }

    @Test func removingTheFirstSplitMergesIntoTheNextAndTheLastOneIsKept() {
        var m = manifest()
        let removedFirst = m.removeQuestionStart(number: 1)
        #expect(removedFirst)
        #expect(m.sheet?.layout?.questionNumbers == [2, 3, 4])
        var single = DocumentManifest(id: UUID(), kind: .exampleSheet, title: "S", sourcePDF: nil, pages: [], sheet: ExampleSheetInfo(),
                                      createdAt: Date(), updatedAt: Date())
        single.applyDetectedLayout(SheetQuestionDetector.detect(pages: [texPage([("1. Only", 100)])]))
        let removedOnly = single.removeQuestionStart(number: 1)
        #expect(!removedOnly)
    }

    @Test func addingASplitNumbersItAndShiftsLaterQuestions() {
        var m = manifest()
        m.pages = [Page(background: .template(.default), question: 1), Page(background: .template(.default), question: 3),
                   Page(background: .template(.default), question: 4)]
        m.sheet?.setStatus(.stuck, for: 3)
        m.sheet?.printPages = [Page(background: .template(.default), question: nil)]
        // A missed question between Q1 and Q2.
        let inserted = m.insertQuestionStart(page: 0, y: 200)
        #expect(inserted == 2)
        #expect(m.sheet?.layout?.questionNumbers == [1, 2, 3, 4, 5])
        #expect(m.sheet?.layout?.start(of: 2)?.y == 200)
        // The old Q2 is Q3 now; answers and statuses followed their questions.
        #expect(m.sheet?.layout?.start(of: 3)?.y == 300)
        #expect(m.pages.compactMap(\.question) == [1, 4, 5])
        #expect(m.sheet?.status(of: 4) == .stuck)
        #expect(m.sheet?.region(of: 2).count == 1)
        // Too close to an existing start, or off the sheet: refused.
        let tooClose = m.insertQuestionStart(page: 0, y: 205)
        let offSheet = m.insertQuestionStart(page: 7, y: 10)
        #expect(tooClose == nil)
        #expect(offSheet == nil)
    }

    @Test func addingAfterTheLastQuestionNeedsNoShifting() {
        var m = manifest()
        let inserted = m.insertQuestionStart(page: 1, y: 400)
        #expect(inserted == 5)
        #expect(m.sheet?.layout?.questionNumbers == [1, 2, 3, 4, 5])
        #expect(m.sheet?.region(of: 4)[0].rect.maxY == 400 - SheetLayout.boundaryGap)
    }

    @Test func suggestedNumberFollowsPosition() {
        let layout = manifest().sheet!.layout!
        #expect(layout.suggestedNumber(page: 0, y: 50) == 1)
        #expect(layout.suggestedNumber(page: 0, y: 400) == 3)
        #expect(layout.suggestedNumber(page: 1, y: 600) == 5)
    }
}

@Suite struct SheetPersistenceTests {
    @Test func sheetsSavedBeforeTheFormatsExistedStillDecode() throws {
        let json = #"""
        {"questions":[{"number":1,"status":"done"},{"number":2,"status":"stuck"}],"supervisionDate":"2026-12-03"}
        """#
        let info = try JSONCoding.decode(ExampleSheetInfo.self, from: Data(json.utf8))
        #expect(info.questions.map(\.number) == [1, 2])
        #expect(info.status(of: 1) == .done)
        #expect(info.questions[0].regions.isEmpty)
        #expect(info.format == nil)
        #expect(info.layout == nil)
        #expect(info.printPages.isEmpty)
        let empty = try JSONCoding.decode(ExampleSheetInfo.self, from: Data("{}".utf8))
        #expect(empty.questions.isEmpty)
    }

    @Test func layoutFormatAndRunsRoundTrip() throws {
        var info = ExampleSheetInfo()
        info.format = .perQuestion
        info.layout = SheetQuestionDetector.detect(pages: [texPage([("1. One", 100), ("2. Two", 300)])])
        info.printPages = [Page(background: .template(.default))]
        info.lastQuestion = 2
        info.syncQuestions()
        let data = try JSONCoding.encode(info)
        let back = try JSONCoding.decode(ExampleSheetInfo.self, from: data)
        #expect(back == info)
        #expect(back.questions[1].regions.count == 1)
    }
}

@Suite struct SheetRunsTests {
    func page(_ q: Int?) -> Page { Page(background: .template(.default), question: q) }

    @Test func runsAreStoredWherePagesAlwaysWere() {
        var m = DocumentManifest(id: UUID(), kind: .exampleSheet, title: "S", sourcePDF: nil,
                                 pages: [page(1), page(2)], sheet: ExampleSheetInfo(), createdAt: Date(), updatedAt: Date())
        var runs = SheetRuns(manifest: m)
        #expect(runs.questionPages.count == 2 && runs.printPages.isEmpty)
        runs.printPages = [page(nil), page(nil), page(nil)]
        runs.write(into: &m)
        #expect(m.pages.count == 2)
        #expect(m.sheet?.printPages.count == 3)
        #expect(SheetRuns(manifest: m) == runs)
    }

    @Test func oldUntaggedPagesJoinTheQuestionBeforeThem() {
        var runs = SheetRuns(questionPages: [page(nil), page(3), page(nil), page(1)])
        runs.normalise(order: [1, 2, 3])
        #expect(runs.questionPages.map(\.question) == [1, 1, 3, 3])
    }

    @Test func settingAQuestionsPagesKeepsQuestionOrder() {
        var runs = SheetRuns(questionPages: [page(1), page(2), page(3)])
        runs.setPages([page(nil), page(nil)], forQuestion: 2, order: [1, 2, 3])
        #expect(runs.questionPages.map(\.question) == [1, 2, 2, 3])
        runs.setPages([page(nil)], forQuestion: 4, order: [1, 2, 3, 4])
        #expect(runs.questionPages.map(\.question) == [1, 2, 2, 3, 4])
        #expect(runs.pages(forQuestion: 2).count == 2)
        runs.setPages([], forQuestion: 2, order: [1, 2, 3, 4])
        #expect(runs.questionPages.map(\.question) == [1, 3, 4])
    }

    @Test func switchingToPrintCanCopyTheAnswersAcross() {
        let a1 = page(1), a2 = page(1), b1 = page(2), c1 = page(3)
        let runs = SheetRuns(questionPages: [a1, a2, b1, c1])
        let withInk: Set<UUID> = [a1.id, b1.id]   // Q1 page 2 and Q3 were never written on
        let result = runs.concatenatedForPrint(order: [1, 2, 3]) { withInk.contains($0) }
        #expect(result.pages.count == 2)
        #expect(result.pages.allSatisfy { $0.question == nil })
        #expect(result.sources[result.pages[0].id] == a1.id)
        #expect(result.sources[result.pages[1].id] == b1.id)
        #expect(Set(result.pages.map(\.id)).isDisjoint(with: [a1.id, a2.id, b1.id, c1.id]))
        // Nothing written at all: still one page to start from.
        let blank = runs.concatenatedForPrint(order: [1, 2, 3]) { _ in false }
        #expect(blank.pages.count == 1 && blank.sources.isEmpty)
    }
}

@Suite struct SheetExportPlanTests {
    func page(_ q: Int?) -> Page { Page(background: .template(.default), question: q) }

    @Test func printRunDropsTrailingBlankPagesOnly() {
        let p = (0..<5).map { _ in page(nil) }
        let ink: Set<UUID> = [p[0].id, p[2].id]
        let out = SheetExportPlanner.printRun(p) { ink.contains($0) }
        #expect(out.map(\.id) == [p[0].id, p[1].id, p[2].id])   // the blank page in the middle stays
        #expect(SheetExportPlanner.printRun(p) { _ in false }.map(\.id) == [p[0].id])   // never exports nothing
        #expect(SheetExportPlanner.printRun([]) { _ in true }.isEmpty)
        #expect(SheetExportPlanner.printRun(p) { _ in true }.count == 5)
    }

    @Test func perQuestionExportIsInQuestionOrderWithTrailingBlankPagesRemoved() {
        // Stored out of order on purpose: the export follows the question order, not the storage order.
        let q2a = page(2), q2b = page(2), q2c = page(2)
        let q1a = page(1), q1b = page(1)
        let q3a = page(3)
        let all = [q2a, q2b, q2c, q1a, q1b, q3a]
        let ink: Set<UUID> = [q1a.id, q2a.id, q2c.id]   // Q1: p1 written, p2 blank; Q2: p1 written, p2 blank in the middle, p3 written; Q3 nothing
        let entries = SheetExportPlanner.perQuestion(order: [1, 2, 3], pages: all, hasInk: { ink.contains($0) }, includeUnanswered: false)
        #expect(entries.map(\.page.id) == [q1a.id, q2a.id, q2b.id, q2c.id])
        #expect(entries.map(\.question) == [1, 2, 2, 2])
        #expect(entries.map(\.firstOfQuestion) == [true, true, false, false])
    }

    @Test func unansweredQuestionsCanBeKeptAsOneBlankPage() {
        let q1 = page(1)
        let entries = SheetExportPlanner.perQuestion(order: [1, 2], pages: [q1], hasInk: { _ in true }, includeUnanswered: true)
        #expect(entries.map(\.question) == [1, 2])
        #expect(entries[1].firstOfQuestion)
        #expect(SheetExportPlanner.perQuestion(order: [1, 2], pages: [q1], hasInk: { _ in true }, includeUnanswered: false).count == 1)
    }

    @Test func questionOrderIncludesOddTags() {
        #expect(SheetExportPlanner.order(questions: [3, 1, 2], pages: [page(2), page(7), page(nil)]) == [1, 2, 3, 7])
    }
}

@Suite struct PrintGuidesTests {
    @Test func safeRectIsInsideThePage() {
        let frame = Rect(x: 24, y: 24, width: 595.276, height: 841.89)
        let safe = PrintGuides.standard.safeRect(in: frame)
        #expect(frame.contains(safe))
        #expect(abs(safe.y - frame.y - 12 * 72 / 25.4) < 0.001)
        #expect(abs(safe.width - (frame.width - 2 * 8 * 72 / 25.4)) < 0.001)
        #expect(PrintGuides.pageGap > PageStackLayout.gap)
    }
}
