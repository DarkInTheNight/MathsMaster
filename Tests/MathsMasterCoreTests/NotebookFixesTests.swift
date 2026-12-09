import Foundation
import Testing
@testable import MathsMasterCore

@Suite struct PageHitTestTests {
    // Pages 10–110 and 130–230 vertically, x 10–110.
    let layout = PageStackLayout(sizes: [PageSize(width: 100, height: 100), PageSize(width: 100, height: 100)], gap: 20, margin: 10)

    @Test func pencilMayStartOnlyOnAPage() {
        #expect(layout.pageIndex(containingX: 50, y: 50) == 0)
        #expect(layout.pageIndex(containingX: 50, y: 150) == 1)
        #expect(layout.pageIndex(containingX: 10, y: 10) == 0)      // the corner is on the page
        #expect(layout.pageIndex(containingX: 5, y: 50) == nil)     // left margin
        #expect(layout.pageIndex(containingX: 115, y: 50) == nil)   // right margin
        #expect(layout.pageIndex(containingX: 50, y: 120) == nil)   // gap between pages
        #expect(layout.pageIndex(containingX: 50, y: 5) == nil)     // above the first page
        #expect(layout.pageIndex(containingX: 50, y: 400) == nil)   // below the last page
        #expect(PageStackLayout(sizes: []).pageIndex(containingX: 0, y: 0) == nil)
    }
}

@Suite struct PolylineClipperTests {
    let page = Rect(x: 0, y: 0, width: 100, height: 100)

    func xy(_ pts: [(Double, Double)]) -> [(x: Double, y: Double)] { pts.map { (x: $0.0, y: $0.1) } }

    @Test func insideLineIsOneRunOfAllPoints() {
        let runs = PolylineClipper.clip(xy([(10, 10), (50, 50), (90, 20)]), to: page)
        #expect(runs.count == 1)
        #expect(runs[0].map(\.index) == [0, 1, 2])
        #expect(runs[0].allSatisfy { $0.t == 0 })
    }

    @Test func lineLeavingThePageEndsOnTheEdge() {
        let runs = PolylineClipper.clip(xy([(50, 50), (150, 50)]), to: page)
        #expect(runs.count == 1)
        #expect(runs[0].count == 2)
        #expect(runs[0][1].x == 100 && runs[0][1].y == 50)
        #expect(runs[0][1].index == 0 && abs(runs[0][1].t - 0.5) < 1e-9)
    }

    @Test func lineEnteringStartsOnTheEdge() {
        let runs = PolylineClipper.clip(xy([(-50, 50), (50, 50)]), to: page)
        #expect(runs.count == 1)
        #expect(runs[0][0].x == 0 && runs[0][0].y == 50)
        #expect(runs[0][1].x == 50)
    }

    @Test func lineThatLeavesAndComesBackIsTwoRuns() {
        let runs = PolylineClipper.clip(xy([(50, 50), (150, 50), (150, 80), (50, 80)]), to: page)
        #expect(runs.count == 2)
        #expect(runs[0].last?.x == 100 && runs[0].last?.y == 50)
        #expect(runs[1].first?.x == 100 && runs[1].first?.y == 80)
        #expect(runs[1].last?.x == 50)
    }

    @Test func lineOutsideIsDroppedAndGrazingEdgeToo() {
        #expect(PolylineClipper.clip(xy([(150, 10), (150, 90)]), to: page).isEmpty)
        #expect(PolylineClipper.clip(xy([(-10, -10), (-1, 200)]), to: page).isEmpty)
        #expect(PolylineClipper.clip(xy([(-20, 100), (-5, 100), (0, 100)]), to: page).isEmpty == true)
    }

    @Test func dotsAndEmptyLines() {
        #expect(PolylineClipper.clip(xy([(50, 50)]), to: page).count == 1)
        #expect(PolylineClipper.clip(xy([(150, 50)]), to: page).isEmpty)
        #expect(PolylineClipper.clip([], to: page).isEmpty)
    }

    @Test func strokeRunningThroughTheMiddleIsCutOnBothSides() {
        let runs = PolylineClipper.clip(xy([(-50, 50), (150, 50)]), to: page)
        #expect(runs.count == 1)
        #expect(runs[0].first?.x == 0 && runs[0].last?.x == 100)
    }

    @Test func lengthOfAPolyline() {
        #expect(PolylineClipper.length(of: xy([(0, 0), (3, 4), (3, 14)])) == 15)
        #expect(PolylineClipper.length(of: xy([(5, 5)])) == 0)
    }
}

@Suite struct AutoPagePolicyTests {
    let writing = InkSummary(strokeCount: 4, totalLength: 400)

    func decide(_ ink: InkSummary, kind: DocumentKind = .notebook, pages: Int = 3, template: Bool = true) -> Bool {
        AutoPagePolicy.shouldAppendPage(kind: kind, pageCount: pages, lastPageIsTemplate: template, lastPageInk: ink)
    }

    @Test func writingOnTheLastPageAppendsOne() {
        #expect(decide(writing))
        #expect(decide(InkSummary(strokeCount: 1, totalLength: 35)))
    }

    @Test func nothingToDoWithoutRealWriting() {
        #expect(!decide(.empty))                                        // a blank last page, or all erased / undone
        #expect(!decide(InkSummary(strokeCount: 1, totalLength: 2)))     // a dot or an accidental tap
        #expect(!decide(InkSummary(strokeCount: 5, totalLength: 12)))    // several tiny marks
    }

    @Test func noRunawayPages() {
        // Simulate a loop of "stroke ends, policy runs": after the append the new last page is empty,
        // so no more pages are added however often the policy runs or strokes are undone.
        var manifest = DocumentManifest.notebook(title: "N", pageCount: 2)
        var lastInk = writing
        for _ in 0..<10 {
            if decide(lastInk, pages: manifest.pages.count, template: manifest.lastPageIsTemplate) {
                manifest.appendBlankPage()
                lastInk = .empty
            }
        }
        #expect(manifest.pages.count == 3)
        // Undo the stroke on page 2: both trailing pages are empty and stay that way.
        for _ in 0..<5 where decide(.empty, pages: manifest.pages.count) { manifest.appendBlankPage() }
        #expect(manifest.pages.count == 3)
        // Writing on page 3 adds page 4, then page 5, one per page written on.
        for expected in [4, 5] {
            lastInk = writing
            for _ in 0..<5 where decide(lastInk, pages: manifest.pages.count) {
                manifest.appendBlankPage()
                lastInk = .empty
            }
            #expect(manifest.pages.count == expected)
        }
    }

    @Test func onlyNotebooksAndSheetAnswersGrow() {
        #expect(!decide(writing, kind: .lectureNotes))
        #expect(decide(writing, kind: .exampleSheet))
        #expect(!decide(writing, template: false))  // a PDF page at the end
        #expect(!decide(writing, pages: AutoPagePolicy.maximumPages))
    }

    @Test func appendedPageKeepsThePaperOfTheNotebook() {
        let ruled = PageTemplate(kind: .ruled, spacingMM: 7, paper: .cream)
        var m = DocumentManifest.notebook(title: "N", template: ruled, pageCount: 2)
        let page = m.appendBlankPage()
        #expect(m.pages.last?.id == page.id)
        #expect(page.background == .template(ruled))
        #expect(m.pages.count == 3)
    }

    @Test func emptyTrailingPagesAreLeftOutOfExports() {
        let ink: Set<Int> = [0, 1]
        func drop(_ indices: [Int], _ kind: DocumentKind = .notebook) -> [Int] {
            AutoPagePolicy.droppingTrailingBlankPages(indices, kind: kind) { ink.contains($0) }
        }
        #expect(drop([0, 1, 2]) == [0, 1])
        #expect(drop([0, 1, 2, 3]) == [0, 1])
        #expect(drop([0, 2, 1]) == [0, 2, 1])            // the last one has ink
        #expect(drop([3, 4]) == [3])                      // never exports nothing
        #expect(drop([2]) == [2])
        #expect(drop([0, 1, 2], .exampleSheet) == [0, 1, 2])
        #expect(drop([0, 1, 2], .lectureNotes) == [0, 1, 2])
    }

    @Test func newNotebooksAreBlankWhitePaper() {
        let m = DocumentManifest.notebook(title: "N")
        #expect(m.pages[0].background == .template(PageTemplate(kind: .blank, spacingMM: 5, paper: .white)))
        #expect(PageTemplate.default.paper == .white)
        // An existing notebook keeps its dot grid, and new pages in it match.
        var old = DocumentManifest.notebook(title: "Old", template: PageTemplate(kind: .dotGrid, spacingMM: 5, paper: .white), pageCount: 1)
        let appended = old.appendBlankPage()
        #expect(appended.background == .template(PageTemplate(kind: .dotGrid, spacingMM: 5, paper: .white)))
        // Other templates stay available.
        #expect(TemplateKind.allCases.contains(.squared) && TemplateKind.allCases.contains(.ruled) && TemplateKind.allCases.contains(.dotGrid))
    }

    @Test func dotGridManifestsStillDecode() throws {
        let json = #"{"kind":"dotGrid","spacingMM":5,"paper":"white"}"#
        let t = try JSONDecoder().decode(PageTemplate.self, from: Data(json.utf8))
        #expect(t.kind == .dotGrid)
    }
}
