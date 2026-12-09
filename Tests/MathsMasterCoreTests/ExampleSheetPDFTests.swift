#if canImport(PDFKit) && canImport(CoreText) && canImport(CoreGraphics)
import Foundation
import CoreGraphics
import CoreText
import PDFKit
import Testing
@testable import MathsMasterCore

// Question detection end to end on a generated PDF (real, extractable text, like the LaTeX sheets):
// PDF → PDFKit text lines → question starts → crop rectangles. Runs where PDFKit exists (the macOS CI runner).

/// A text row to draw: `top` is the distance from the top of the page to the top of the line.
struct PDFRow {
    var text: String
    var x: CGFloat
    var top: CGFloat
}

func makeSheetPDF(pages: [[PDFRow]], size: CGSize = CGSize(width: 595.276, height: 841.89)) -> Data {
    let data = NSMutableData()
    var box = CGRect(origin: .zero, size: size)
    guard let consumer = CGDataConsumer(data: data as CFMutableData), let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else {
        return Data()
    }
    let font = CTFontCreateWithName("Helvetica" as CFString, 11, nil)
    for rows in pages {
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        for row in rows {
            let attributed = NSAttributedString(string: row.text, attributes: [NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font])
            let line = CTLineCreateWithAttributedString(attributed as CFAttributedString)
            ctx.textPosition = CGPoint(x: row.x, y: size.height - row.top - 11)
            CTLineDraw(line, ctx)
        }
        ctx.endPDFPage()
    }
    ctx.closePDF()
    return data as Data
}

@Suite struct SheetPDFDetectionTests {
    let sheet: [[PDFRow]] = [
        [PDFRow(text: "Example Sheet 1", x: 72, top: 60),
         PDFRow(text: "1. Let V be a vector space over F.", x: 72, top: 120),
         PDFRow(text: "Show that V has a basis.", x: 90, top: 136),
         PDFRow(text: "2. Prove that every linear map", x: 72, top: 300),
         PDFRow(text: "is determined by its values on a basis.", x: 90, top: 316),
         PDFRow(text: "3. Find the kernel of the map", x: 72, top: 600),
         PDFRow(text: "1", x: 295, top: 800)],
        [PDFRow(text: "and the image.", x: 90, top: 80),
         PDFRow(text: "4. Compute the determinant.", x: 72, top: 300),
         PDFRow(text: "2", x: 295, top: 800)],
    ]

    @Test func findsQuestionsAndTheirRegionsInARealPDF() throws {
        let data = makeSheetPDF(pages: sheet)
        let pages = try #require(SheetPDFReader.pageTexts(data: data))
        #expect(pages.count == 2)
        #expect(abs(pages[0].width - 595.276) < 0.5)
        let layout = SheetQuestionDetector.detect(pages: pages)
        #expect(layout.starts.map(\.number) == [1, 2, 3, 4])
        #expect(layout.starts.map(\.page) == [0, 0, 0, 1])
        // Start heights are measured from the top of the page (the lines were drawn at 120, 300, 600).
        #expect(abs(layout.starts[0].y - 120) < 6)
        #expect(abs(layout.starts[1].y - 300) < 6)
        #expect(abs(layout.starts[2].y - 600) < 6)
        // Q3 runs over the page break: a region on each page.
        let q3 = layout.regions(for: 3)
        #expect(q3.map(\.page) == [0, 1])
        #expect(q3[0].rect.y < 600 && q3[0].rect.y > 580)
        #expect(q3[1].rect.maxY < 300)
        // The page numbers are not part of any question.
        #expect(layout.pages[0].bottom < 800)
        // The regions of Q1 and Q2 meet.
        #expect(abs(layout.regions(for: 1)[0].rect.maxY - layout.regions(for: 2)[0].rect.y) < 0.01)
    }

    @Test func aPDFWithoutTextGivesNoQuestionsButUsablePages() throws {
        let data = makeSheetPDF(pages: [[], []])
        let pages = try #require(SheetPDFReader.pageTexts(data: data))
        let layout = SheetQuestionDetector.detect(pages: pages)
        #expect(layout.starts.isEmpty)
        #expect(layout.pages.count == 2)
    }

    @Test func notAPDFGivesNothing() {
        #expect(SheetPDFReader.pageTexts(data: Data("not a pdf".utf8)) == nil)
    }
}
#endif
