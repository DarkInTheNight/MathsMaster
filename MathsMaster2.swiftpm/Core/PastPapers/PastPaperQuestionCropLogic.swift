import Foundation

/// One line of text on a PDF page, in points from the TOP-LEFT of the page (same space as `QuestionRegion`).
struct CropTextLine: Hashable, Sendable {
    var text: String
    var minX: Double
    var minY: Double
    var maxX: Double
    var maxY: Double
}

/// The text lines and size of one page, used by `PastPaperQuestionCropLogic`.
struct CropPageText: Hashable, Sendable {
    var width: Double
    var height: Double
    var lines: [CropTextLine]
}

/// Pure (PDFKit-free) logic that works out the exact vertical slices of a Cambridge Tripos paper that make up
/// one question: from its header line down to the next question's header (same page), and, if it runs over a
/// page break, the top of the following page(s) down to the next header. Returns nil if the header can't be
/// found so callers fall back to the whole page.
enum PastPaperQuestionCropLogic {
    /// Padding above and below the slice, in points.
    static let padding: Double = 16
    /// Header lines must start within this fraction of the page width from the left.
    static let leftMarginFraction = 0.35
    /// A header on a continuation page this close to the top means the question ended on the previous page.
    static let continuationTopThreshold: Double = 70

    /// Does `text` start with the question label as a standalone token (`"1A Linear Algebra"`, `"11E"`, `"1"`)?
    static func lineStartsWith(label: String, text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var lab = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if lab.lowercased().hasPrefix("q"), lab.count > 1, lab.dropFirst().first?.isNumber == true { lab.removeFirst() }
        guard !lab.isEmpty, t.count >= lab.count else { return false }
        guard t.lowercased().hasPrefix(lab.lowercased()) else { return false }
        let rest = t.dropFirst(lab.count)
        guard let next = rest.first else { return true }
        // Token boundary: the label must not continue into another digit/letter (so "1" doesn't match "11E", "1A" not "1AB").
        return !(next.isLetter || next.isNumber)
    }

    /// Finds the top-left-origin Y of the header of `label` on `page`, plus its left edge. Prefers the
    /// topmost matching line inside the left margin.
    static func findHeader(label: String, in page: CropPageText, after minY: Double = -1) -> CropTextLine? {
        page.lines
            .filter { $0.minY > minY && $0.minX <= page.width * leftMarginFraction && lineStartsWith(label: label, text: $0.text) }
            .min { $0.minY < $1.minY }
    }

    /// The topmost header of any of `labels` below `afterY` on `page`, aligned with `leftEdge` (within 24pt).
    static func findNextHeader(labels: [String], in page: CropPageText, afterY: Double, leftEdge: Double?) -> CropTextLine? {
        page.lines
            .filter { line in
                guard line.minY > afterY, line.minX <= page.width * leftMarginFraction else { return false }
                if let leftEdge, abs(line.minX - leftEdge) > 24 { return false }
                return labels.contains { lineStartsWith(label: $0, text: line.text) }
            }
            .min { $0.minY < $1.minY }
    }

    private static func contentBottom(of page: CropPageText) -> Double {
        let last = page.lines.map(\.maxY).max() ?? page.height
        return min(page.height, last + padding)
    }

    private static func region(page: Int, top: Double, bottom: Double, width: Double, pageHeight: Double) -> QuestionRegion? {
        let t = max(0, top)
        let b = min(pageHeight, bottom)
        guard b - t >= 8 else { return nil }
        return QuestionRegion(page: page, rect: Rect(x: 0, y: t, width: width, height: b - t))
    }

    /// Slices for the question `label`.
    /// - Parameters:
    ///   - pages: page text for every page index (0-based) that may be needed; missing/short arrays → nil.
    ///   - startPage / endPage: 0-based pages from the bank (`endPage` ≥ `startPage`).
    ///   - otherLabels: labels of all the other questions in the same paper (any order).
    static func regions(
        label: String,
        startPage: Int,
        endPage: Int,
        otherLabels: [String],
        pages: [CropPageText]
    ) -> [QuestionRegion]? {
        guard pages.indices.contains(startPage) else { return nil }
        let others = otherLabels.filter { $0 != label }
        let startText = pages[startPage]
        guard let header = findHeader(label: label, in: startText) else { return nil }

        var result: [QuestionRegion] = []
        let top = header.minY - padding
        let next = findNextHeader(labels: others, in: startText, afterY: header.maxY, leftEdge: header.minX)
        if let next {
            guard let r = region(page: startPage, top: top, bottom: next.minY - padding / 2,
                                 width: startText.width, pageHeight: startText.height) else { return nil }
            return [r]
        }
        guard let first = region(page: startPage, top: top, bottom: contentBottom(of: startText),
                                 width: startText.width, pageHeight: startText.height) else { return nil }
        result.append(first)

        // Continuation pages (up to the bank's end page, or just the next page when the bank has none).
        let last = max(startPage, endPage)
        var p = startPage + 1
        while p <= last, pages.indices.contains(p) {
            let text = pages[p]
            let nextHeader = findNextHeader(labels: others, in: text, afterY: -1, leftEdge: nil)
            if let nextHeader, nextHeader.minY < continuationTopThreshold { break }
            let contentTop = max(0, (text.lines.map(\.minY).min() ?? 0) - padding)
            let bottom = nextHeader.map { $0.minY - padding / 2 } ?? contentBottom(of: text)
            guard let r = region(page: p, top: contentTop, bottom: bottom, width: text.width, pageHeight: text.height) else { break }
            result.append(r)
            if nextHeader != nil { break }
            p += 1
        }
        return result
    }

    /// Converts the shared sheet text reader's pages into crop pages.
    static func cropPages(from texts: [SheetPageText]) -> [CropPageText] {
        texts.map { t in
            CropPageText(width: t.width, height: t.height, lines: t.lines.map {
                CropTextLine(text: $0.text, minX: $0.x, minY: $0.y, maxX: $0.right, maxY: $0.bottom)
            })
        }
    }

    /// Cropped regions for every question of `paper` whose header could be located, keyed by question id.
    /// Questions not in the result should fall back to the whole page(s).
    static func regionsByQuestionID(paper: TriposPaper, pages: [CropPageText]) -> [String: [QuestionRegion]] {
        let labels = paper.questions.map(\.number)
        var out: [String: [QuestionRegion]] = [:]
        for q in paper.questions {
            if let r = regions(label: q.number, startPage: q.pageStartZeroBased, endPage: q.pageEndZeroBased,
                               otherLabels: labels, pages: pages) {
                out[q.id] = r
            }
        }
        return out
    }

    /// True if a region covers (nearly) a whole page, i.e. is the uncropped fallback.
    static func isFullPage(_ region: QuestionRegion, pageHeight: Double?) -> Bool {
        guard region.rect.y <= 1 else { return false }
        guard let pageHeight else { return true }
        return region.rect.height >= pageHeight - 2
    }
}
