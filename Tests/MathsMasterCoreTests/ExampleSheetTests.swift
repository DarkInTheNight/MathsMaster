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

@Suite struct CambridgeSheetRegressionTests {
    /// Reproduces the exact DAMTP Part IA Vectors & Matrices Example Sheet 1 layout that broke v0.8:
    /// vertical rotated copyright stamp at x ≈ 11 pt, top URL banner, Q1–Q9 at x = 66.33, Q10–Q13 at x = 60.61,
    /// "Comments to:" line, and running Tripos footer.
    @Test func detectsAll13QuestionsOnDAMTPVectorsAndMatricesSheet() {
        let copyright = SheetTextLine(
            "Copyright © 2025 University of Cambridge. Not to be quoted or reproduced without permission.",
            x: 11.09, y: 220, width: 10, height: 402
        )
        let damtpURL = SheetTextLine(
            "Copies available at http://www.damtp.cam.ac.uk/user/examples/",
            x: 316.72, y: 38.08, width: 210, height: 8
        )
        let page1 = SheetPageText(width: 595, height: 842, lines: [
            copyright,
            damtpURL,
            SheetTextLine("Mathematical Tripos Part IA Michaelmas Term 2025", x: 66.33, y: 76.39, width: 460, height: 12),
            SheetTextLine("Vectors and Matrices Dr A. Capel Cuevas", x: 66.33, y: 94.63, width: 460, height: 12),
            SheetTextLine("Example Sheet 1", x: 254.78, y: 137.08, width: 90, height: 12),
            SheetTextLine("1. Let D be the interior of the circle |z - 1 - i| = 1.", x: 66.33, y: 173.25, width: 450, height: 10),
            SheetTextLine("Obtain the same result geometrically.", x: 80.23, y: 215.09, width: 420, height: 10),
            SheetTextLine("2. Given |z| = 1 and arg z = theta, find both forms.", x: 66.33, y: 246.98, width: 450, height: 10),
            SheetTextLine("3. Consider a triangle in the complex plane.", x: 66.33, y: 362.89, width: 450, height: 10),
            SheetTextLine("4. Express I = (z^5 - 1)/(z - 1) as a polynomial.", x: 66.33, y: 406.72, width: 450, height: 10),
            SheetTextLine("5. Find all complex numbers z that satisfy sin z = 2.", x: 66.33, y: 508.64, width: 450, height: 10),
            SheetTextLine("6. (a) Let z, a, b in C correspond to points P, A, B.", x: 66.33, y: 528.57, width: 450, height: 10),
            SheetTextLine("(b) For the case a = -b = p, show that S is a circle.", x: 79.68, y: 598.31, width: 430, height: 10),
            SheetTextLine("7. Show by vector methods that the altitudes are concurrent.", x: 66.33, y: 681.45, width: 450, height: 10),
            SheetTextLine("[Hint: let the altitudes AD, BE meet at H.]", x: 80.23, y: 697.38, width: 420, height: 10),
            SheetTextLine("Mathematical Tripos Part IA: Vectors and Matrices 1 ac2722@cam.ac.uk, Michaelmas Term 2025",
                          x: 66.33, y: 790.80, width: 460, height: 8),
        ])
        let page2 = SheetPageText(width: 595, height: 842, lines: [
            copyright,
            damtpURL,
            SheetTextLine("8. In three dimensions, the vectors x, y and a satisfy", x: 66.33, y: 76.39, width: 450, height: 10),
            SheetTextLine("9. (a) In triangle ABC, let AB = u, BC = v and CA = w.", x: 66.33, y: 235.81, width: 450, height: 10),
            SheetTextLine("10. Interpret geometrically the equations", x: 60.61, y: 353.60, width: 450, height: 10),
            SheetTextLine("11. (a) Using the identity a x (b x c) = (a.c)b - (a.b)c", x: 60.61, y: 449.67, width: 450, height: 10),
            SheetTextLine("12. Let a, b, c, d be fixed vectors in three dimensions.", x: 60.61, y: 584.65, width: 450, height: 10),
            SheetTextLine("13. The vectors e_r, e_theta, e_phi are defined by", x: 60.61, y: 643.62, width: 450, height: 10),
            SheetTextLine("right-handed set.", x: 80.23, y: 723.68, width: 200, height: 10),
            SheetTextLine("Comments to: ac2722@cam.ac.uk", x: 224.55, y: 753.76, width: 160, height: 10),
            SheetTextLine("Mathematical Tripos Part IA: Vectors and Matrices 2 ac2722@cam.ac.uk, Michaelmas Term 2025",
                          x: 66.33, y: 790.80, width: 460, height: 8),
        ])

        let layout = SheetQuestionDetector.detect(pages: [page1, page2])
        #expect(layout.questionNumbers == Array(1...13))
        #expect(layout.source == .local)
        #expect(layout.resolvedBands.count == 13)
        // Rotated copyright at x = 11.09 must not leak into crop margins.
        #expect(layout.pages[0].left > 50)
        #expect(layout.pages[1].left > 50)
        // Top DAMTP URL and bottom footers / "Comments to:" must not leak into crops.
        #expect(layout.pages[0].bottom < 750)
        #expect(layout.pages[1].top > 60)
        #expect(layout.pages[1].bottom < 750)
        // Q7 ends on page 1 since Q8 starts at the top of page 2.
        #expect(layout.regions(for: 7).map(\.page) == [0])
        #expect(layout.regions(for: 8).map(\.page) == [1])
    }

    @Test func recognisesStarredDaggerAndPlusCambridgeQuestions() {
        #expect(QuestionLabel.parse("1* Show that")?.number == 1)
        #expect(QuestionLabel.parse("1* Show that")?.displayLabel == "1*")
        #expect(QuestionLabel.parse("2*. Prove that")?.displayLabel == "2*")
        #expect(QuestionLabel.parse("3.* Let V be")?.displayLabel == "3*")
        #expect(QuestionLabel.parse("*4. Find the")?.displayLabel == "4*")
        #expect(QuestionLabel.parse("11† Prove that")?.displayLabel == "11†")
        #expect(QuestionLabel.parse("12+ Show that")?.displayLabel == "12+")
        #expect(QuestionLabel.parse("12+. Show that")?.displayLabel == "12+")
        // Inline maths with '+' must NOT be parsed as questions.
        #expect(QuestionLabel.parse("1+z") == nil)
        #expect(QuestionLabel.parse("2+ |y|^2") == nil)

        let page = SheetPageText(lines: [
            sheetLine("1. First question", x: 66, y: 100),
            sheetLine("2*. Optional starred question", x: 66, y: 220),
            sheetLine("3† Harder dagger question", x: 66, y: 340),
            sheetLine("*4. Leading star question", x: 62, y: 460),
        ])
        let layout = SheetQuestionDetector.detect(pages: [page])
        #expect(layout.questionNumbers == [1, 2, 3, 4])
        #expect(layout.band(of: 1)?.label == nil)
        #expect(layout.band(of: 2)?.label == "2*")
        #expect(layout.band(of: 3)?.label == "3†")
        #expect(layout.band(of: 4)?.label == "4*")
    }

    @Test func supportsSequentialPartNumberingContinuationSheetsAndBareNumbers() {
        let partSheet = SheetPageText(lines: [
            sheetLine("1(a) Prove the first part", x: 66, y: 100),
            sheetLine("1(b) Deduce the corollary", x: 66, y: 150),
            sheetLine("2(a) Find all solutions", x: 66, y: 260),
            sheetLine("3(a) Show convergence", x: 66, y: 380),
        ])
        #expect(SheetQuestionDetector.detect(pages: [partSheet]).questionNumbers == [1, 2, 3])

        let sheet2 = SheetPageText(lines: [
            sheetLine("Example Sheet 2", x: 240, y: 60),
            sheetLine("14. Let G be a finite group.", x: 60, y: 140),
            sheetLine("15. Show that every subgroup", x: 60, y: 280),
            sheetLine("16. Prove Sylow's theorem.", x: 60, y: 420),
        ])
        #expect(SheetQuestionDetector.detect(pages: [sheet2]).questionNumbers == [14, 15, 16])

        let bareSheet = SheetPageText(lines: [
            sheetLine("1 Let V be a finite-dimensional space.", x: 66, y: 120),
            sheetLine("2 Show that every linear map has a matrix.", x: 66, y: 260),
            sheetLine("3 Prove the rank-nullity theorem.", x: 66, y: 400),
        ])
        #expect(SheetQuestionDetector.detect(pages: [bareSheet]).questionNumbers == [1, 2, 3])
    }

    @Test func explicitBandsRoundTripAndLegacyStartsMigrate() throws {
        // Legacy v0.8 JSON without `bands` or `source`.
        let legacyJSON = #"""
        {
          "pages": [{"width": 595, "height": 842, "left": 58, "right": 537, "top": 60, "bottom": 760}],
          "starts": [{"number": 1, "page": 0, "y": 160}, {"number": 2, "page": 0, "y": 300}],
          "edited": false
        }
        """#
        let migrated = try JSONCoding.decode(SheetLayout.self, from: Data(legacyJSON.utf8))
        #expect(migrated.questionNumbers == [1, 2])
        #expect(migrated.resolvedBands.count == 2)
        #expect(migrated.regions(for: 1).first?.rect.maxY == 296)

        // Explicit band with bounded bottom (Q2 ends at y=380, NOT end of page 2!).
        let pages = [
            SheetPageBand(width: 595, height: 842, left: 58, right: 537, top: 60, bottom: 760),
            SheetPageBand(width: 595, height: 842, left: 58, right: 537, top: 60, bottom: 760),
        ]
        let q1 = QuestionBand(number: 1, regions: [QuestionRegion(page: 0, rect: Rect(x: 58, y: 160, width: 479, height: 80))])
        let q2 = QuestionBand(number: 2, label: "2*", regions: [QuestionRegion(page: 0, rect: Rect(x: 58, y: 250, width: 479, height: 130))])
        let explicit = SheetLayout(pages: pages, bands: [q1, q2], edited: true, source: .manual)
        let data = try JSONCoding.encode(explicit)
        let back = try JSONCoding.decode(SheetLayout.self, from: data)
        #expect(back == explicit)
        #expect(back.source == .manual)
        // Q2 stays strictly inside [250, 380] on page 0 and never spills onto page 1.
        #expect(back.regions(for: 2).count == 1)
        #expect(back.regions(for: 2)[0].page == 0)
        #expect(back.regions(for: 2)[0].rect.maxY == 380)
    }

    @Test func phantomPlaceholderIsAdoptedNotBumpedToGhostQuestion() {
        let emptyPage = SheetPageBand(width: 595, height: 842, left: 58, right: 537, top: 60, bottom: 760)
        var info = ExampleSheetInfo(
            questions: [SheetQuestion(number: 1)], // auto-created empty placeholder when initial detect found 0
            layout: SheetLayout(pages: [emptyPage], starts: [], edited: false, bands: nil, source: .local)
        )
        var manifest = DocumentManifest(
            id: UUID(), kind: .exampleSheet, title: "V+M ES1", sourcePDF: "V+M ES1.pdf",
            pages: [Page(background: .template(.default), question: 1)],
            sheet: info, createdAt: Date(), updatedAt: Date()
        )
        let added1 = manifest.insertQuestionStart(page: 0, y: 160)
        let added2 = manifest.insertQuestionStart(page: 0, y: 250)
        #expect(added1 == 1)
        #expect(added2 == 2)
        // No ghost Q3 with empty regions!
        #expect(manifest.sheet?.questions.map(\.number) == [1, 2])
        #expect(manifest.sheet?.region(of: 1).count == 1)
        #expect(manifest.sheet?.region(of: 2).count == 1)

        // Applying an AI layout starting at Q14 also replaces an untouched empty Q1 placeholder.
        info = ExampleSheetInfo(
            questions: [SheetQuestion(number: 1)],
            layout: SheetLayout(pages: [emptyPage], starts: [], edited: false, bands: nil, source: .local)
        )
        var manifest2 = DocumentManifest(
            id: UUID(), kind: .exampleSheet, title: "Sheet 2", sourcePDF: "Sheet2.pdf",
            pages: [Page(background: .template(.default), question: 1)],
            sheet: info, createdAt: Date(), updatedAt: Date()
        )
        let aiBands = [QuestionBand(number: 14, regions: [QuestionRegion(page: 0, rect: Rect(x: 58, y: 100, width: 479, height: 120))])]
        manifest2.applyDetectedLayout(SheetLayout(pages: [emptyPage], bands: aiBands, source: .ai))
        #expect(manifest2.sheet?.questions.map(\.number) == [14])
        #expect(manifest2.pages.first?.question == 14)
    }

    @Test func fingerDragBandEditingResizeReorderAndDeleteWorkCleanly() {
        var bands: [QuestionBand] = []
        let r1 = QuestionRegion(page: 0, rect: Rect(x: 58, y: 100, width: 479, height: 90))
        let r2 = QuestionRegion(page: 0, rect: Rect(x: 58, y: 240, width: 479, height: 110))
        let r2Cont = QuestionRegion(page: 1, rect: Rect(x: 58, y: 60, width: 479, height: 80))

        let res1 = SheetBandEditing.addRegion(r1, to: bands)
        bands = res1.bands
        let res2 = SheetBandEditing.addRegion(r2, to: bands)
        bands = res2.bands
        // Extend Q2 onto page 2.
        bands = SheetBandEditing.addRegion(r2Cont, to: bands, extending: res2.affectedID).bands
        #expect(bands.map(\.number) == [1, 2])
        #expect(bands[1].regions.count == 2)

        // Resize Q1 bottom edge down to 210 and clamp top edge against minimum height.
        bands = SheetBandEditing.resizeRegion(bandID: bands[0].id, regionIndex: 0, edge: .bottom, toY: 210, pageHeight: 842, in: bands)
        #expect(bands[0].regions[0].rect.maxY == 210)
        bands = SheetBandEditing.resizeRegion(bandID: bands[0].id, regionIndex: 0, edge: .top, toY: 500, pageHeight: 842, in: bands)
        #expect(bands[0].regions[0].rect.height == SheetLayout.minimumSeparation)

        // Reorder Q1 & Q2 and verify commitPlan + applyBands swaps answer pages & statuses too.
        let originals = Dictionary(uniqueKeysWithValues: bands.map { ($0.id, $0.number) })
        let swapped = SheetBandEditing.moveBand(at: 0, by: 1, in: bands)
        let plan = SheetBandEditing.commitPlan(originalNumbers: originals, finalBands: swapped)
        #expect(plan.renumberMap == [1: 2, 2: 1])

        let p1 = Page(background: .template(.default), question: 1)
        let p2 = Page(background: .template(.default), question: 2)
        let pageBand = SheetPageBand(width: 595, height: 842, left: 58, right: 537, top: 60, bottom: 760)
        var manifest = DocumentManifest(
            id: UUID(), kind: .exampleSheet, title: "S", sourcePDF: "S.pdf",
            pages: [p1, p2],
            sheet: ExampleSheetInfo(
                questions: [SheetQuestion(number: 1, status: .done), SheetQuestion(number: 2, status: .stuck)],
                layout: SheetLayout(pages: [pageBand, pageBand], bands: bands, source: .manual)
            ),
            createdAt: Date(), updatedAt: Date()
        )
        manifest.applyBands(swapped, source: .manual, renumberMap: plan.renumberMap, deletedNumbers: plan.deletedNumbers)
        #expect(manifest.sheet?.status(of: 2) == .done)
        #expect(manifest.sheet?.status(of: 1) == .stuck)
        #expect(manifest.pages.first { $0.id == p1.id }?.question == 2)
        #expect(manifest.pages.first { $0.id == p2.id }?.question == 1)

        // Deleting even the last remaining band succeeds.
        let oneLeft = SheetBandEditing.deleteBand(id: swapped[0].id, from: swapped)
        let zeroLeft = SheetBandEditing.deleteBand(id: oneLeft[0].id, from: oneLeft)
        #expect(zeroLeft.isEmpty)
    }
}
