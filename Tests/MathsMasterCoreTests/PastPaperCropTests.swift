import Foundation
import Testing
@testable import MathsMasterCore

@Suite struct PastPaperCropTests {
    private func line(_ t: String, y: Double, x: Double = 50) -> CropTextLine {
        CropTextLine(text: t, minX: x, minY: y, maxX: x + 300, maxY: y + 12)
    }
    private func page(_ lines: [CropTextLine]) -> CropPageText { CropPageText(width: 595, height: 842, lines: lines) }

    @Test func headerMatchingIsTokenBased() {
        #expect(PastPaperQuestionCropLogic.lineStartsWith(label: "1A", text: "1A Linear Algebra"))
        #expect(PastPaperQuestionCropLogic.lineStartsWith(label: "11E", text: "  11E"))
        #expect(PastPaperQuestionCropLogic.lineStartsWith(label: "Q2", text: "2 Analysis"))
        #expect(!PastPaperQuestionCropLogic.lineStartsWith(label: "1", text: "11E Groups"))
        #expect(!PastPaperQuestionCropLogic.lineStartsWith(label: "1A", text: "1AB foo"))
        #expect(!PastPaperQuestionCropLogic.lineStartsWith(label: "2B", text: "Let 2B be"))
    }

    @Test func nextQuestionOnSamePage() throws {
        let p = page([line("1A Linear Algebra", y: 100), line("body", y: 130), line("2B Analysis", y: 400), line("body", y: 430)])
        let r = try #require(PastPaperQuestionCropLogic.regions(label: "1A", startPage: 0, endPage: 0, otherLabels: ["2B"], pages: [p]))
        #expect(r.count == 1)
        #expect(r[0].page == 0)
        #expect(r[0].rect.y == 84)
        #expect(r[0].rect.y + r[0].rect.height < 400)
        #expect(r[0].rect.width == 595)
    }

    @Test func lastQuestionOnPageRunsToContentBottom() throws {
        let p = page([line("1A Foo", y: 100), line("2B Bar", y: 300), line("body", y: 600)])
        let r = try #require(PastPaperQuestionCropLogic.regions(label: "2B", startPage: 0, endPage: 0, otherLabels: ["1A"], pages: [p]))
        #expect(r.count == 1)
        #expect(r[0].rect.y == 284)
        #expect(r[0].rect.y + r[0].rect.height == 612 + 16)
    }

    @Test func multiPageContinuationStopsAtNextHeader() throws {
        let p0 = page([line("3C Topic", y: 500), line("body", y: 700)])
        let p1 = page([line("more", y: 60), line("4D Next", y: 300)])
        let r = try #require(PastPaperQuestionCropLogic.regions(label: "3C", startPage: 0, endPage: 1, otherLabels: ["4D"], pages: [p0, p1]))
        #expect(r.count == 2)
        #expect(r[0].page == 0)
        #expect(r[1].page == 1)
        #expect(r[1].rect.y == 44)
        #expect(r[1].rect.y + r[1].rect.height < 300)
    }

    @Test func questionEndingAtPageBottomHasNoEmptyContinuation() throws {
        let p0 = page([line("3C Topic", y: 500), line("body", y: 700)])
        let p1 = page([line("4D Next", y: 40), line("body", y: 80)])
        let r = try #require(PastPaperQuestionCropLogic.regions(label: "3C", startPage: 0, endPage: 1, otherLabels: ["4D"], pages: [p0, p1]))
        #expect(r.count == 1)
    }

    @Test func bodyTextInsideIndentedMarginIsNotAHeader() {
        let p = page([line("1A Foo", y: 100), line("2B in a sentence", y: 300, x: 300)])
        let r = PastPaperQuestionCropLogic.regions(label: "1A", startPage: 0, endPage: 0, otherLabels: ["2B"], pages: [p])
        #expect(r?.count == 1)
        #expect((r?[0].rect.height ?? 0) > 200)
    }

    @Test func fallsBackWhenHeaderNotFound() {
        let p = page([line("Some unrelated text", y: 100)])
        #expect(PastPaperQuestionCropLogic.regions(label: "5E", startPage: 0, endPage: 0, otherLabels: [], pages: [p]) == nil)
        #expect(PastPaperQuestionCropLogic.regions(label: "5E", startPage: 3, endPage: 3, otherLabels: [], pages: [p]) == nil)
    }
}
