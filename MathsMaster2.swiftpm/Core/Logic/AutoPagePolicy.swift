import Foundation

/// How much ink is on a page, as far as the "add the next page" rule cares.
struct InkSummary: Equatable, Sendable {
    var strokeCount: Int = 0
    /// Sum of the stroke path lengths, in points (1 pt = 1/72 in).
    var totalLength: Double = 0

    static let empty = InkSummary()
}

/// When does a notebook grow by itself? As soon as there is real writing on the last page, one
/// new blank page is appended after it. The decision is a function of the current state only
/// (never of "a stroke just ended"), so undo, erasing, many strokes or repeated calls can't pile up
/// pages: once the new last page is empty the answer is no, until the owner writes on it.
enum AutoPagePolicy {
    /// Shorter than this is a dot, a tap or a stray touch, not writing (about 1 cm).
    static let minimumInkLength: Double = 30
    /// A safety stop far above any real notebook.
    static let maximumPages = 1000

    static func isRealWriting(_ ink: InkSummary) -> Bool {
        ink.strokeCount > 0 && ink.totalLength >= minimumInkLength
    }

    /// - Parameters:
    ///   - kind: only notebooks grow; lecture notes follow their PDF and example sheets add
    ///     answer pages per question.
    ///   - lastPageIsTemplate: a notebook page imported from a PDF doesn't extend the notebook.
    static func shouldAppendPage(kind: DocumentKind, pageCount: Int, lastPageIsTemplate: Bool, lastPageInk: InkSummary) -> Bool {
        kind == .notebook
            && pageCount >= 1
            && pageCount < maximumPages
            && lastPageIsTemplate
            && isRealWriting(lastPageInk)
    }

    /// Export and print leave out blank pages at the end of a notebook (the page that was added
    /// automatically and never used), but keep at least one page. `indices` are page indices in
    /// output order.
    static func droppingTrailingBlankPages(_ indices: [Int], kind: DocumentKind, hasInk: (Int) -> Bool) -> [Int] {
        guard kind == .notebook else { return indices }
        var result = indices
        while result.count > 1, let last = result.last, !hasInk(last) { result.removeLast() }
        return result
    }
}

extension DocumentManifest {
    /// Appends a blank page after the last one, in the same paper. Returns it.
    @discardableResult
    mutating func appendBlankPage() -> Page {
        insertTemplatePage(at: pages.count)
    }

    var lastPageIsTemplate: Bool {
        guard let last = pages.last, case .template = last.background else { return false }
        return true
    }
}
