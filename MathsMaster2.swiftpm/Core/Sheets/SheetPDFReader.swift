#if canImport(PDFKit)
import Foundation
import PDFKit

/// Reads the text lines of a question PDF, with their positions, through PDFKit. This is the one place in Core that
/// imports more than Foundation: it exists so the whole detection (PDF → lines → question rectangles) can be tested
/// on a generated PDF. The app and the macOS test runner both have PDFKit; the file is empty anywhere else.
enum SheetPDFReader {
    static func pageTexts(data: Data) -> [SheetPageText]? {
        guard let document = PDFDocument(data: data) else { return nil }
        return pageTexts(of: document)
    }

    static func pageTexts(of document: PDFDocument) -> [SheetPageText] {
        (0..<document.pageCount).map { index -> SheetPageText in
            guard let page = document.page(at: index) else { return SheetPageText(lines: []) }
            let media = page.bounds(for: .mediaBox)
            var lines: [SheetTextLine] = []
            if let whole = page.selection(for: media) {
                for line in whole.selectionsByLine() {
                    guard let raw = line.string else { continue }
                    let text = raw.replacingOccurrences(of: "\r\n", with: " ")
                        .replacingOccurrences(of: "\n", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let b = line.bounds(for: page)
                    guard b.width > 0 || b.height > 0 else { continue }
                    // PDF space has its origin bottom-left; the sheet layout's is top-left.
                    lines.append(SheetTextLine(text, x: Double(b.minX - media.minX), y: Double(media.maxY - b.maxY),
                                               width: Double(b.width), height: Double(b.height)))
                }
            }
            if media.width > 0, media.height > 0 {
                return SheetPageText(width: Double(media.width), height: Double(media.height), lines: lines)
            }
            return SheetPageText(lines: lines)
        }
    }
}
#endif
