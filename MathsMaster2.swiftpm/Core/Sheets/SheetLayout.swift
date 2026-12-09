import Foundation

// Where the questions are on an example sheet's PDF (design plan §3.7).
//
// Detection and correction work on *question starts* (a page and a height); each question's crop
// rectangles are derived from them, so moving one start by hand moves the end of the question before it.
// All coordinates are points from the TOP-LEFT of the page, in the page's own size (the same space the
// editor's page list uses), so nothing here depends on PDFKit.

/// One rectangle of a question on one page of the question PDF.
struct QuestionRegion: Codable, Hashable, Sendable {
    var page: Int
    var rect: Rect
}

/// The content area of one PDF page (page numbers and margins left out).
struct SheetPageBand: Codable, Hashable, Sendable {
    var width: Double
    var height: Double
    var left: Double
    var right: Double
    /// Where the writing starts on a continuation page.
    var top: Double
    /// Where the writing may run to (just above a page number, if there is one).
    var bottom: Double
}

struct QuestionStart: Codable, Hashable, Sendable {
    var number: Int
    var page: Int
    /// Top of the question's first line.
    var y: Double
}

struct SheetLayout: Codable, Hashable, Sendable {
    /// One per page of the question PDF.
    var pages: [SheetPageBand]
    /// In reading order (page, then height).
    var starts: [QuestionStart]
    /// The owner moved, added or removed a question by hand.
    var edited: Bool = false

    /// A little air above a question's first line, and below the previous question's last.
    static let boundaryGap: Double = 4
    /// Two starts closer than this on a page are the same line, as far as dragging is concerned.
    static let minimumSeparation: Double = 12

    var questionNumbers: [Int] { starts.map(\.number) }

    func start(of number: Int) -> QuestionStart? {
        starts.first { $0.number == number }
    }

    /// The crop rectangles of a question, in reading order: one per page it touches.
    func regions(for number: Int) -> [QuestionRegion] {
        guard let k = starts.firstIndex(where: { $0.number == number }), !pages.isEmpty else { return [] }
        let s = starts[k]
        guard pages.indices.contains(s.page) else { return [] }
        let next: QuestionStart? = k + 1 < starts.count ? starts[k + 1] : nil

        var endPage = pages.count - 1
        /// Nil: the question runs to the bottom of `endPage`.
        var endY: Double?
        if let next, pages.indices.contains(next.page) {
            if next.page > s.page, next.y <= pages[next.page].top + 14 {
                endPage = next.page - 1  // the next question starts at the very top of its page
            } else {
                endPage = next.page
                endY = next.y - Self.boundaryGap
            }
        }
        endPage = max(endPage, s.page)

        var result: [QuestionRegion] = []
        for p in s.page...endPage {
            let band = pages[p]
            let top = p == s.page ? max(0, s.y - Self.boundaryGap) : band.top
            let bottom = (p == endPage ? endY : nil) ?? band.bottom
            guard bottom - top >= 6 else { continue }
            result.append(QuestionRegion(page: p, rect: Rect(x: band.left, y: top, width: max(1, band.right - band.left), height: bottom - top)))
        }
        return result
    }

    // MARK: Editing by hand

    /// The number a new question starting at (`page`, `y`) would get: one after the question before it.
    func suggestedNumber(page: Int, y: Double) -> Int {
        let before = starts.last { ($0.page, $0.y) < (page, y) }
        return (before?.number ?? 0) + 1
    }

    /// Where a question start may be dragged on its page: not onto its neighbours, not off the page.
    func allowedRange(forStartOf number: Int) -> ClosedRange<Double>? {
        guard let k = starts.firstIndex(where: { $0.number == number }), pages.indices.contains(starts[k].page) else { return nil }
        let s = starts[k]
        var low = 0.0
        var high = max(0, pages[s.page].height - 12)
        if k > 0, starts[k - 1].page == s.page { low = starts[k - 1].y + Self.minimumSeparation }
        if k + 1 < starts.count, starts[k + 1].page == s.page { high = starts[k + 1].y - Self.minimumSeparation }
        return low <= high ? low...high : s.y...s.y
    }

    /// Moves a question's start up or down its page. Returns false if there is no such question.
    @discardableResult
    mutating func moveStart(of number: Int, toY y: Double) -> Bool {
        guard let k = starts.firstIndex(where: { $0.number == number }), let range = allowedRange(forStartOf: number) else { return false }
        starts[k].y = min(max(y, range.lowerBound), range.upperBound)
        edited = true
        return true
    }

    /// Inserts a start. The caller makes sure no other question has this number (see `DocumentManifest.insertQuestionStart`).
    mutating func insertStart(_ start: QuestionStart) {
        starts.append(start)
        starts.sort { ($0.page, $0.y) < ($1.page, $1.y) }
        edited = true
    }

    mutating func removeStart(of number: Int) {
        starts.removeAll { $0.number == number }
        edited = true
    }

    /// Renumbers starts (`map` is applied to every number).
    mutating func renumber(_ map: (Int) -> Int) {
        for i in starts.indices { starts[i].number = map(starts[i].number) }
    }
}

// MARK: Detection

/// One line of text on a page of the question PDF (top-left origin, points).
struct SheetTextLine: Equatable, Sendable {
    var text: String
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var right: Double { x + width }
    var bottom: Double { y + height }

    init(_ text: String, x: Double, y: Double, width: Double = 100, height: Double = 12) {
        self.text = text
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

struct SheetPageText: Equatable, Sendable {
    var width: Double
    var height: Double
    var lines: [SheetTextLine]

    init(width: Double = PageSize.a4Portrait.width, height: Double = PageSize.a4Portrait.height, lines: [SheetTextLine]) {
        self.width = width
        self.height = height
        self.lines = lines
    }
}

/// What a line's first words say about it being the start of a question.
struct QuestionLabel: Equatable, Sendable {
    enum Kind: Sendable { case plain, prefixed, part }
    var number: Int
    var kind: Kind

    /// "1. Let V…", "2) Show…", "Q3.", "Question 4:", "Problem 5", "3(a) Prove…" (a part of question 3).
    /// Not: "3.5 is…", "2.1 Section", "(a)", "2026."
    static func parse(_ line: String) -> QuestionLabel? {
        let chars = Array(line.unicodeScalars)
        var i = 0
        func isSpace(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" || c == "\u{00A0}" }
        func isDigit(_ c: Unicode.Scalar) -> Bool { c.value >= 0x30 && c.value <= 0x39 }
        func isLetter(_ c: Unicode.Scalar) -> Bool { (c.value >= 0x41 && c.value <= 0x5A) || (c.value >= 0x61 && c.value <= 0x7A) }
        while i < chars.count, isSpace(chars[i]) { i += 1 }

        // Optional "Q", "Question", "Problem", "Exercise".
        var prefixed = false
        let wordStart = i
        while i < chars.count, isLetter(chars[i]) { i += 1 }
        if i > wordStart {
            let word = String(String.UnicodeScalarView(chars[wordStart..<i])).lowercased()
            guard ["q", "qu", "question", "problem", "exercise"].contains(word) else { return nil }
            prefixed = true
            if i < chars.count, chars[i] == "." { i += 1 }
            while i < chars.count, isSpace(chars[i]) { i += 1 }
        }

        let digitsStart = i
        var value = 0
        while i < chars.count, isDigit(chars[i]), i - digitsStart < 2 {
            value = value * 10 + Int(chars[i].value - 0x30)
            i += 1
        }
        guard i > digitsStart, value > 0 else { return nil }
        if i < chars.count, isDigit(chars[i]) { return nil }  // three digits: a year or a number, not a question

        guard i < chars.count else { return prefixed ? QuestionLabel(number: value, kind: .prefixed) : nil }
        let c = chars[i]
        switch c {
        case ".":
            // "1.5" and "2.1" are numbers and sections.
            if i + 1 < chars.count, isDigit(chars[i + 1]) { return nil }
            return QuestionLabel(number: value, kind: prefixed ? .prefixed : .plain)
        case ")":
            return QuestionLabel(number: value, kind: prefixed ? .prefixed : .plain)
        case ":":
            return prefixed ? QuestionLabel(number: value, kind: .prefixed) : nil
        case "(":
            return QuestionLabel(number: value, kind: .part)
        default:
            // "Question 3 Let…" or "Q3 Show…": the number ends at a space or the line end.
            return prefixed && isSpace(c) ? QuestionLabel(number: value, kind: .prefixed) : nil
        }
    }
}

enum SheetQuestionDetector {
    /// Finds the question starts in the text of a question PDF, in sequence 1, 2, 3… (a number that skips ahead is
    /// accepted only if the expected one never shows up). Labels must line up with the first question's label, so
    /// numbered lists inside a question aren't mistaken for questions.
    /// Returns a layout even when nothing is found (no starts), so the owner can mark questions by hand.
    static func detect(pages: [SheetPageText]) -> SheetLayout {
        let bands = pages.map(band(of:))

        struct Candidate {
            var label: QuestionLabel
            var page: Int
            var x: Double
            var y: Double
        }
        var candidates: [Candidate] = []
        var leftEdge: [Double] = []
        for (p, page) in pages.enumerated() {
            let content = contentLines(of: page)
            leftEdge.append(content.filter { $0.text.trimmingCharacters(in: .whitespaces).count >= 3 }.map(\.x).min() ?? 0)
            for line in content.sorted(by: { ($0.y, $0.x) < ($1.y, $1.x) }) {
                if let label = QuestionLabel.parse(line.text) {
                    candidates.append(Candidate(label: label, page: p, x: line.x, y: line.y))
                }
            }
        }

        var starts: [QuestionStart] = []
        var expected = 1
        var labelX: Double?
        for (index, c) in candidates.enumerated() where c.label.kind != .part {
            let aligned: Bool
            if let labelX { aligned = abs(c.x - labelX) <= 14 } else { aligned = c.x <= leftEdge[c.page] + 40 }
            guard aligned else { continue }
            if c.label.number == expected {
                // fine
            } else if c.label.number > expected, c.label.number <= expected + 2, labelX != nil {
                // Skipped ahead: only if the expected question never shows up later.
                let comesLater = candidates[(index + 1)...].contains { $0.label.kind != .part && $0.label.number == expected && abs($0.x - (labelX ?? $0.x)) <= 14 }
                if comesLater { continue }
            } else {
                continue
            }
            starts.append(QuestionStart(number: c.label.number, page: c.page, y: c.y))
            labelX = labelX ?? c.x
            expected = c.label.number + 1
        }
        return SheetLayout(pages: bands, starts: starts)
    }

    /// Page numbers at the very top or bottom of a page are furniture, not part of any question.
    static func isFurniture(_ line: SheetTextLine, pageHeight: Double) -> Bool {
        let inBand = line.y < pageHeight * 0.07 || line.bottom > pageHeight * 0.93
        return inBand && looksLikePageNumber(line.text)
    }

    static func looksLikePageNumber(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty, t.count <= 14, t.contains(where: { $0.isNumber }) else { return false }
        let body = t.hasPrefix("page") ? String(t.dropFirst(4)) : t
        return body.allSatisfy { $0.isNumber || $0 == " " || $0 == "/" || $0 == "-" || $0 == "–" || $0 == "." } || body.contains(" of ")
    }

    private static func contentLines(of page: SheetPageText) -> [SheetTextLine] {
        page.lines.filter { !isFurniture($0, pageHeight: page.height) && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private static func band(of page: SheetPageText) -> SheetPageBand {
        let content = contentLines(of: page)
        let furniture = page.lines.filter { isFurniture($0, pageHeight: page.height) && $0.y > page.height / 2 }
        let marginX = page.width * 0.1
        let left = content.map(\.x).min().map { max(0, $0 - 8) } ?? marginX
        let right = content.map(\.right).max().map { min(page.width, $0 + 8) } ?? page.width - marginX
        let top = content.map(\.y).min().map { max(0, $0 - 4) } ?? 0
        let bottom = furniture.map(\.y).min().map { $0 - 4 } ?? (page.height - 20)
        return SheetPageBand(width: page.width, height: page.height,
                             left: left, right: max(left + 1, right), top: top, bottom: max(top + 1, bottom))
    }
}
