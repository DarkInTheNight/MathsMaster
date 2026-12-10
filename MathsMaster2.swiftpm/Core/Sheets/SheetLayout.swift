import Foundation

// Where the questions are on an example sheet's PDF (design plan §3.7).
//
// Each question has explicit start+end crop rectangles (`QuestionBand`), either detected automatically
// (AI vision on the VPS or local PDFKit text analysis) or drawn directly by dragging on the page.
// Legacy manifests that only stored start heights (`starts`) are migrated into `bands` on decode.
// All coordinates are points from the TOP-LEFT of the page, in the page's own size (the same space the
// editor's page list uses), so nothing here depends on PDFKit.

/// One rectangle of a question on one page of the question PDF.
struct QuestionRegion: Codable, Hashable, Sendable {
    var page: Int
    var rect: Rect
}

/// The content area of one PDF page (page numbers, headers, footers and rotated margins left out).
struct SheetPageBand: Codable, Hashable, Sendable {
    var width: Double
    var height: Double
    var left: Double
    var right: Double
    /// Where the writing starts on a continuation page.
    var top: Double
    /// Where the writing may run to (just above any footer / page number).
    var bottom: Double
}

struct QuestionStart: Codable, Hashable, Sendable {
    var number: Int
    var page: Int
    /// Top of the question's first line.
    var y: Double
}

/// How a sheet's question regions were produced.
enum DetectionSource: String, Codable, Hashable, Sendable {
    case ai, local, manual
}

/// An explicit question region (start + end on one or more pages).
struct QuestionBand: Codable, Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var number: Int
    /// Optional display label when the sheet marks a question specially (e.g. "11*", "12†").
    var label: String?
    /// Ordered slices of this question across pages (usually 1; 2+ if it spans a page break).
    var regions: [QuestionRegion]

    var displayTitle: String {
        if let label, !label.isEmpty {
            return label.lowercased().hasPrefix("q") ? label : "Q\(label)"
        }
        return "Q\(number)"
    }

    init(id: UUID = UUID(), number: Int, label: String? = nil, regions: [QuestionRegion]) {
        self.id = id
        self.number = number
        self.label = label
        self.regions = regions
    }

    enum CodingKeys: String, CodingKey { case id, number, label, regions }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        number = try c.decode(Int.self, forKey: .number)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        regions = try c.decodeIfPresent([QuestionRegion].self, forKey: .regions) ?? []
    }
}

struct SheetLayout: Codable, Hashable, Sendable {
    /// One per page of the question PDF.
    var pages: [SheetPageBand]
    /// Legacy/summary question starts in reading order (kept in sync with `bands` for scroll-to-question and older readers).
    var starts: [QuestionStart]
    /// Explicit start+end regions per question. Source of truth when present; legacy manifests without it synthesise on decode.
    var bands: [QuestionBand]?
    /// The owner moved, added or removed a question by hand.
    var edited: Bool = false
    /// Where this layout came from (AI vision, local text analysis, or manual edits).
    var source: DetectionSource?

    /// A little air above a question's first line, and below the previous question's last.
    static let boundaryGap: Double = 4
    /// Minimum height of a dragged band / minimum separation between two starts on a page.
    static let minimumSeparation: Double = 12

    init(pages: [SheetPageBand], starts: [QuestionStart], edited: Bool = false,
         bands: [QuestionBand]? = nil, source: DetectionSource? = nil) {
        self.pages = pages
        self.starts = starts
        self.edited = edited
        self.source = source
        if let bands {
            self.bands = bands
        } else if !starts.isEmpty {
            self.bands = Self.bandsFromStarts(starts, pages: pages)
        } else {
            self.bands = nil
        }
    }

    init(pages: [SheetPageBand], bands: [QuestionBand], edited: Bool = false, source: DetectionSource? = nil) {
        self.pages = pages
        self.bands = bands
        self.starts = Self.startsFromBands(bands)
        self.edited = edited
        self.source = source
    }

    enum CodingKeys: String, CodingKey { case pages, starts, bands, edited, source }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pages = try c.decodeIfPresent([SheetPageBand].self, forKey: .pages) ?? []
        let decodedStarts = try c.decodeIfPresent([QuestionStart].self, forKey: .starts) ?? []
        let decodedBands = try c.decodeIfPresent([QuestionBand].self, forKey: .bands)
        edited = try c.decodeIfPresent(Bool.self, forKey: .edited) ?? false
        source = try c.decodeIfPresent(DetectionSource.self, forKey: .source)
        if let decodedBands {
            bands = decodedBands
            starts = decodedStarts.isEmpty ? Self.startsFromBands(decodedBands) : decodedStarts
        } else if !decodedStarts.isEmpty {
            starts = decodedStarts
            bands = Self.bandsFromStarts(decodedStarts, pages: pages)
        } else {
            starts = []
            bands = nil
        }
    }

    /// The explicit bands, synthesising from `starts` if absent.
    var resolvedBands: [QuestionBand] {
        bands ?? Self.bandsFromStarts(starts, pages: pages)
    }

    var questionNumbers: [Int] {
        if let bands { return bands.map(\.number) }
        return starts.map(\.number)
    }

    func start(of number: Int) -> QuestionStart? {
        if let s = starts.first(where: { $0.number == number }) { return s }
        guard let first = band(of: number)?.regions.first else { return nil }
        return QuestionStart(number: number, page: first.page, y: first.rect.y)
    }

    func band(of number: Int) -> QuestionBand? {
        resolvedBands.first { $0.number == number }
    }

    /// The crop rectangles of a question, in reading order: one per page it touches.
    func regions(for number: Int) -> [QuestionRegion] {
        if let bands {
            return bands.first { $0.number == number }?.regions ?? []
        }
        return Self.regionsFromStarts(starts, pages: pages, for: number)
    }

    /// Default horizontal content span for a manually drawn band on `page`.
    func horizontalSpan(on page: Int) -> (x: Double, width: Double) {
        guard pages.indices.contains(page) else { return (36, 523) }
        let b = pages[page]
        let w = max(1, b.right - b.left)
        return (b.left, w)
    }

    /// Builds a clamped region on `page` from a top-to-bottom drag (`yStart`..`yEnd`), or nil if too short.
    func makeRegion(page: Int, yStart: Double, yEnd: Double) -> QuestionRegion? {
        guard pages.indices.contains(page) else { return nil }
        let h = pages[page].height
        let top = max(0, min(h, min(yStart, yEnd)))
        let bottom = max(0, min(h, max(yStart, yEnd)))
        guard bottom - top >= Self.minimumSeparation else { return nil }
        let span = horizontalSpan(on: page)
        return QuestionRegion(page: page, rect: Rect(x: span.x, y: top, width: span.width, height: bottom - top))
    }

    /// Derives start markers from explicit bands (used to scroll the reference pane and keep `starts` synced).
    static func startsFromBands(_ bands: [QuestionBand]) -> [QuestionStart] {
        bands.compactMap { band in
            guard let first = band.regions.first else { return nil }
            return QuestionStart(number: band.number, page: first.page, y: first.rect.y)
        }.sorted { ($0.page, $0.y, $0.number) < ($1.page, $1.y, $1.number) }
    }

    /// Converts legacy start-only positions into explicit bands.
    static func bandsFromStarts(_ starts: [QuestionStart], pages: [SheetPageBand],
                                existing: [QuestionBand] = [], labels: [Int: String] = [:]) -> [QuestionBand] {
        let existingByNumber = Dictionary(existing.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
        return starts.map { start in
            let prev = existingByNumber[start.number]
            return QuestionBand(
                id: prev?.id ?? UUID(),
                number: start.number,
                label: labels[start.number] ?? prev?.label,
                regions: regionsFromStarts(starts, pages: pages, for: start.number)
            )
        }
    }

    static func regionsFromStarts(_ starts: [QuestionStart], pages: [SheetPageBand], for number: Int) -> [QuestionRegion] {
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
            let defaultBottom = top >= band.bottom - 6 ? max(band.bottom, band.height - 20) : band.bottom
            let bottom = (p == endPage ? endY : nil) ?? defaultBottom
            guard bottom - top >= 6 else { continue }
            result.append(QuestionRegion(page: p, rect: Rect(x: band.left, y: top, width: max(1, band.right - band.left), height: bottom - top)))
        }
        return result
    }

    // MARK: Editing by hand

    /// Replaces the layout's bands directly (from finger-drag editing or AI detection).
    mutating func setBands(_ newBands: [QuestionBand], source: DetectionSource) {
        bands = newBands
        starts = Self.startsFromBands(newBands)
        edited = (source == .manual)
        self.source = source
    }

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
        bands = Self.bandsFromStarts(starts, pages: pages, existing: bands ?? [])
        edited = true
        source = .manual
        return true
    }

    /// Inserts a start. The caller makes sure no other question has this number (see `DocumentManifest.insertQuestionStart`).
    mutating func insertStart(_ start: QuestionStart) {
        starts.append(start)
        starts.sort { ($0.page, $0.y) < ($1.page, $1.y) }
        bands = Self.bandsFromStarts(starts, pages: pages, existing: bands ?? [])
        edited = true
        source = .manual
    }

    mutating func removeStart(of number: Int) {
        starts.removeAll { $0.number == number }
        bands = Self.bandsFromStarts(starts, pages: pages, existing: bands ?? [])
        edited = true
        source = .manual
    }

    /// Renumbers starts and bands (`map` is applied to every number).
    mutating func renumber(_ map: (Int) -> Int) {
        for i in starts.indices { starts[i].number = map(starts[i].number) }
        if var b = bands {
            for i in b.indices { b[i].number = map(b[i].number) }
            bands = b
        }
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
    /// Optional marker attached to the question number on Cambridge sheets (e.g. "*", "†", "‡", "+").
    var marker: String?

    init(number: Int, kind: Kind, marker: String? = nil) {
        self.number = number
        self.kind = kind
        self.marker = marker
    }

    /// Display label when marked (e.g. "11*"), nil for ordinary numbered questions.
    var displayLabel: String? {
        guard let marker, !marker.isEmpty else { return nil }
        return "\(number)\(marker)"
    }

    private static func isSpace(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" || c == "\u{00A0}" }
    private static func isDigit(_ c: Unicode.Scalar) -> Bool { c.value >= 0x30 && c.value <= 0x39 }
    private static func isLetter(_ c: Unicode.Scalar) -> Bool { (c.value >= 0x41 && c.value <= 0x5A) || (c.value >= 0x61 && c.value <= 0x7A) }
    private static func isUpper(_ c: Unicode.Scalar) -> Bool { c.value >= 0x41 && c.value <= 0x5A }
    private static func isMarker(_ c: Unicode.Scalar) -> Bool { c == "*" || c == "\u{2020}" || c == "\u{2021}" || c == "+" }

    /// "1. Let V…", "2) Show…", "1*", "1.*", "*1.", "11†", "Q3.", "Question 4:", "Problem 5", "3(a) Prove…".
    /// Not: "3.5 is…", "2.1 Section", "(a)", "2026.", "3 apples", "1+z".
    static func parse(_ line: String) -> QuestionLabel? {
        let chars = Array(line.unicodeScalars)
        var i = 0
        while i < chars.count, isSpace(chars[i]) { i += 1 }

        // Optional leading Cambridge optional-question marker: "*1.", "†10.", "+12.".
        var leadingMarker: String?
        if i < chars.count, isMarker(chars[i]) {
            leadingMarker = String(chars[i])
            i += 1
            while i < chars.count, isSpace(chars[i]) { i += 1 }
        }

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

        // Optional trailing marker right after digits: "1*", "1*.", "11† ", "1+.".
        var trailingMarker: String?
        if i < chars.count, isMarker(chars[i]) {
            let m = chars[i]
            // Avoid mistaking math like "1+z", "2+ |y|" for a question number: '+' needs '.'/')'/end or space+word.
            if m == "+" {
                let nextIdx = i + 1
                if nextIdx == chars.count || chars[nextIdx] == "." || chars[nextIdx] == ")" {
                    trailingMarker = "+"
                    i += 1
                } else if isSpace(chars[nextIdx]) {
                    var j = nextIdx
                    while j < chars.count, isSpace(chars[j]) { j += 1 }
                    if j + 1 < chars.count, isLetter(chars[j]), isLetter(chars[j + 1]) {
                        trailingMarker = "+"
                        i += 1
                    } else if j == chars.count {
                        trailingMarker = "+"
                        i += 1
                    } else {
                        return nil
                    }
                } else {
                    return nil
                }
            } else {
                trailingMarker = String(m)
                i += 1
            }
        }
        let marker = trailingMarker ?? leadingMarker

        guard i < chars.count else {
            return (prefixed || marker != nil) ? QuestionLabel(number: value, kind: prefixed ? .prefixed : .plain, marker: marker) : nil
        }

        let c = chars[i]
        switch c {
        case ".":
            // "1.5" and "2.1" are numbers and sections.
            if i + 1 < chars.count, isDigit(chars[i + 1]) { return nil }
            // "1.*" or "1.†": marker after the dot.
            var finalMarker = marker
            if finalMarker == nil, i + 1 < chars.count, isMarker(chars[i + 1]), chars[i + 1] != "+" {
                finalMarker = String(chars[i + 1])
            }
            return QuestionLabel(number: value, kind: prefixed ? .prefixed : .plain, marker: finalMarker)
        case ")":
            return QuestionLabel(number: value, kind: prefixed ? .prefixed : .plain, marker: marker)
        case ":":
            return prefixed ? QuestionLabel(number: value, kind: .prefixed, marker: marker) : nil
        case "(":
            return QuestionLabel(number: value, kind: .part, marker: marker)
        default:
            // "Question 3 Let…", "Q3 Show…", "1* Show…", "*1 Let…": ends at space.
            return (prefixed || marker != nil) && isSpace(c)
                ? QuestionLabel(number: value, kind: prefixed ? .prefixed : .plain, marker: marker)
                : nil
        }
    }

    /// Bare numbered line fallback ("1 Let V…", "2 Show…", or standalone "1") for sheets without punctuation.
    /// Rejects prose like "3 apples" by requiring end-of-line, an uppercase letter, or '(' after the space.
    static func parseBare(_ line: String) -> QuestionLabel? {
        let chars = Array(line.unicodeScalars)
        var i = 0
        while i < chars.count, isSpace(chars[i]) { i += 1 }
        let digitsStart = i
        var value = 0
        while i < chars.count, isDigit(chars[i]), i - digitsStart < 2 {
            value = value * 10 + Int(chars[i].value - 0x30)
            i += 1
        }
        guard i > digitsStart, value > 0 else { return nil }
        if i < chars.count, isDigit(chars[i]) { return nil }
        if i == chars.count { return QuestionLabel(number: value, kind: .plain) }
        guard isSpace(chars[i]) else { return nil }
        while i < chars.count, isSpace(chars[i]) { i += 1 }
        if i == chars.count || isUpper(chars[i]) || chars[i] == "(" {
            return QuestionLabel(number: value, kind: .plain)
        }
        return nil
    }
}

enum SheetQuestionDetector {
    /// Finds question bands in the text of a question PDF, in sequence 1, 2, 3… (or N, N+1, … when a sheet
    /// continues numbering from an earlier sheet). Filters rotated margin stamps (e.g. Cambridge DAMTP copyright
    /// notices), repeated headers/footers and page numbers before computing margins.
    /// Returns a layout even when nothing is found (no bands), so the owner can drag-select by hand.
    static func detect(pages: [SheetPageText]) -> SheetLayout {
        let repeatedKeys = repeatedHeaderFooterKeys(in: pages)
        let pageContents = pages.map { contentLines(of: $0, repeatedFurniture: repeatedKeys) }
        let leftEdges = zip(pages, pageContents).map { bodyLeftEdge(lines: $1, pageWidth: $0.width) }
        let pageBands = zip(pages, zip(pageContents, leftEdges)).map { page, pair in
            band(of: page, content: pair.0, bodyLeft: pair.1, repeatedFurniture: repeatedKeys)
        }

        struct Candidate {
            var label: QuestionLabel
            var page: Int
            var x: Double
            var y: Double
        }

        func collectCandidates(bareFallback: Bool) -> [Candidate] {
            var list: [Candidate] = []
            for (p, content) in pageContents.enumerated() {
                for line in content.sorted(by: { ($0.y, $0.x) < ($1.y, $1.x) }) {
                    if let label = QuestionLabel.parse(line.text) {
                        list.append(Candidate(label: label, page: p, x: line.x, y: line.y))
                    } else if bareFallback, let bare = QuestionLabel.parseBare(line.text) {
                        list.append(Candidate(label: bare, page: p, x: line.x, y: line.y))
                    }
                }
            }
            return list
        }

        let xTolerance = 18.0

        func runSequence(on candidates: [Candidate], includeParts: Bool, startNumber: Int, minCount: Int) -> ([QuestionStart], [Int: String]) {
            let filtered = includeParts ? candidates : candidates.filter { $0.label.kind != .part }
            var starts: [QuestionStart] = []
            var labels: [Int: String] = [:]
            var expected = startNumber
            var labelX: Double?

            for (index, c) in filtered.enumerated() {
                let aligned: Bool
                if let labelX {
                    aligned = abs(c.x - labelX) <= xTolerance
                } else {
                    aligned = c.x <= leftEdges[c.page] + 40
                }
                guard aligned else { continue }
                if c.label.number == expected {
                    // fine
                } else if c.label.number > expected, c.label.number <= expected + 2, labelX != nil {
                    // Skipped ahead: only if the expected question never shows up later.
                    let comesLater = filtered[(index + 1)...].contains {
                        $0.label.number == expected && abs($0.x - (labelX ?? $0.x)) <= xTolerance
                    }
                    if comesLater { continue }
                } else {
                    continue
                }
                starts.append(QuestionStart(number: c.label.number, page: c.page, y: c.y))
                if let display = c.label.displayLabel { labels[c.label.number] = display }
                labelX = labelX ?? c.x
                expected = c.label.number + 1
            }
            return starts.count >= minCount ? (starts, labels) : ([], [:])
        }

        let candidates = collectCandidates(bareFallback: false)

        // Pass 1: standard labels starting at 1 (1., 2), 1*, Q3., etc.), ignoring inline 3(a) parts.
        var (starts, labels) = runSequence(on: candidates, includeParts: false, startNumber: 1, minCount: 1)

        // Pass 2: sheets where questions themselves are formatted "1(a)", "2(a)", "3(a)" without a dot.
        if starts.isEmpty {
            (starts, labels) = runSequence(on: candidates, includeParts: true, startNumber: 1, minCount: 2)
        }

        // Pass 3: sheets continuing numbering from an earlier sheet (e.g. Q14, Q15, …) or where Q1 was unreadable.
        if starts.isEmpty {
            var triedStarts: Set<Int> = [1]
            for c in candidates where c.label.kind != .part && c.x <= leftEdges[c.page] + 40 {
                guard triedStarts.insert(c.label.number).inserted else { continue }
                let (run, runLabels) = runSequence(on: candidates, includeParts: false, startNumber: c.label.number, minCount: 2)
                if run.count > starts.count {
                    starts = run
                    labels = runLabels
                }
            }
        }

        // Pass 4: bare numbers at the left margin ("1 Let V…", "2 Show…") requiring ≥ 2 sequential questions.
        if starts.isEmpty {
            let bareCandidates = collectCandidates(bareFallback: true)
            (starts, labels) = runSequence(on: bareCandidates, includeParts: false, startNumber: 1, minCount: 2)
        }

        if starts.isEmpty {
            return SheetLayout(pages: pageBands, starts: [], edited: false, bands: nil, source: .local)
        }
        let questionBands = SheetLayout.bandsFromStarts(starts, pages: pageBands, labels: labels)
        return SheetLayout(pages: pageBands, starts: starts, edited: false, bands: questionBands, source: .local)
    }

    /// True for rotated vertical margin lines (such as the Cambridge DAMTP copyright stamp along x ≈ 11 pt).
    static func isRotatedMarginLine(_ line: SheetTextLine, pageWidth: Double) -> Bool {
        let trimmed = line.text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        // A vertical/rotated multi-character string has a tall, narrow bounding box.
        if trimmed.count >= 4, line.height > max(line.width * 1.5, 24) {
            return true
        }
        // Belt-and-suspenders: copyright text tucked inside the outer 6% left/right margin.
        let lower = trimmed.lowercased()
        if (line.x < pageWidth * 0.06 || line.right > pageWidth * 0.94),
           (lower.contains("copyright") || lower.contains("not to be quoted") || lower.contains("reproduced without permission")) {
            return true
        }
        return false
    }

    /// Page numbers, URLs, comment/contact footers at the top or bottom of a page are furniture, not part of any question.
    static func isFurniture(_ line: SheetTextLine, pageHeight: Double) -> Bool {
        let trimmed = line.text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        let inTopBand = line.y < pageHeight * 0.08
        let inBottomBand = line.bottom > pageHeight * 0.91
        if (inTopBand || inBottomBand) && looksLikePageNumber(trimmed) {
            return true
        }
        // Cambridge DAMTP/DPMMS top URL banner ("Copies available at http://www.damtp.cam.ac.uk/...")
        if inTopBand && (lower.contains("http://") || lower.contains("https://") || lower.contains("www.") || lower.contains("copies available")) {
            return true
        }
        // Bottom-of-page email/comments/tripos footer ("Comments to: ...", "...@cam.ac.uk")
        if line.y > pageHeight * 0.85 && (lower.hasPrefix("comments to") || lower.contains("@cam.ac.uk") || lower.contains("http://") || lower.contains("https://")) {
            return true
        }
        return false
    }

    static func looksLikePageNumber(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty, t.count <= 14, t.contains(where: { $0.isNumber }) else { return false }
        let body = t.hasPrefix("page") ? String(t.dropFirst(4)) : t
        return body.allSatisfy { $0.isNumber || $0 == " " || $0 == "/" || $0 == "-" || $0 == "–" || $0 == "." } || body.contains(" of ")
    }

    /// Normalised text signature of top/bottom-10% lines that repeat across 2+ pages (running headers & footers).
    private static func repeatedHeaderFooterKeys(in pages: [SheetPageText]) -> Set<String> {
        guard pages.count >= 2 else { return [] }
        var counts: [String: Int] = [:]
        for page in pages {
            var seenOnPage: Set<String> = []
            for line in page.lines where !isRotatedMarginLine(line, pageWidth: page.width) {
                guard line.y < page.height * 0.10 || line.bottom > page.height * 0.90 else { continue }
                let key = furnitureSignature(line.text)
                guard key.count >= 6, seenOnPage.insert(key).inserted else { continue }
                counts[key, default: 0] += 1
            }
        }
        return Set(counts.filter { $0.value >= 2 }.keys)
    }

    private static func furnitureSignature(_ text: String) -> String {
        // Strip digits and spaces so "... 1 ..." on page 1 matches "... 2 ..." on page 2.
        String(text.lowercased().unicodeScalars.filter { !($0.value >= 0x30 && $0.value <= 0x39) && $0 != " " && $0 != "\t" })
    }

    private static func isAnyFurniture(_ line: SheetTextLine, page: SheetPageText, repeatedFurniture: Set<String>) -> Bool {
        if isRotatedMarginLine(line, pageWidth: page.width) { return true }
        if isFurniture(line, pageHeight: page.height) { return true }
        if !repeatedFurniture.isEmpty, (line.y < page.height * 0.10 || line.bottom > page.height * 0.90) {
            let key = furnitureSignature(line.text)
            if repeatedFurniture.contains(key) { return true }
        }
        return false
    }

    private static func contentLines(of page: SheetPageText, repeatedFurniture: Set<String>) -> [SheetTextLine] {
        page.lines.filter {
            !$0.text.trimmingCharacters(in: .whitespaces).isEmpty && !isAnyFurniture($0, page: page, repeatedFurniture: repeatedFurniture)
        }
    }

    /// Computes the horizontal left margin of the page's body text using the 10th percentile / clustered minimum,
    /// so stray far-left glyphs or rotated margin noise never pull `leftEdge` away from the real text column.
    private static func bodyLeftEdge(lines: [SheetTextLine], pageWidth: Double) -> Double {
        let candidates = lines.filter {
            $0.text.trimmingCharacters(in: .whitespaces).count >= 3 && $0.width >= $0.height * 0.8
        }
        let xs = candidates.map(\.x).sorted()
        guard !xs.isEmpty else {
            return lines.map(\.x).min() ?? 0
        }
        // Drop extreme far-left outliers (< 4% of page width) when most lines sit further right.
        let inner = xs.filter { $0 >= pageWidth * 0.04 }
        let pool = inner.isEmpty ? xs : inner
        guard pool.count >= 6 else { return pool[0] }
        let p10 = pool[pool.count / 10]
        // If pool[0] is within 18 pt of the 10th percentile (e.g. "10." slightly left of "1."/"body"), keep pool[0];
        // otherwise pool[0] is a lone margin outlier, so anchor at the 10th percentile.
        return (p10 - pool[0] <= 18) ? pool[0] : p10
    }

    private static func band(of page: SheetPageText, content: [SheetTextLine], bodyLeft: Double, repeatedFurniture: Set<String>) -> SheetPageBand {
        let bottomFurniture = page.lines.filter {
            !isRotatedMarginLine($0, pageWidth: page.width) && isAnyFurniture($0, page: page, repeatedFurniture: repeatedFurniture) && $0.y > page.height / 2
        }
        // Keep horizontal lines near or right of bodyLeft so stray left-margin fragments don't widen the crop.
        let horizontal = content.filter { $0.x >= bodyLeft - 24 }
        let measure = horizontal.isEmpty ? content : horizontal

        let marginX = page.width * 0.1
        let left = measure.map(\.x).min().map { max(0, $0 - 8) } ?? marginX
        let right = measure.map(\.right).max().map { min(page.width, $0 + 8) } ?? page.width - marginX
        let top = measure.map(\.y).min().map { max(0, $0 - 4) } ?? 0

        let furnitureCap = bottomFurniture.map(\.y).min().map { $0 - 4 }
        let contentBottom = measure.map(\.bottom).max().map { min(page.height - 8, $0 + 8) }
        let bottom: Double
        if let furnitureCap, let contentBottom {
            bottom = min(furnitureCap, max(contentBottom, top + 1))
        } else if let furnitureCap {
            bottom = furnitureCap
        } else if let contentBottom {
            bottom = contentBottom
        } else {
            bottom = page.height - 20
        }
        return SheetPageBand(width: page.width, height: page.height,
                             left: left, right: max(left + 1, right), top: top, bottom: max(top + 1, bottom))
    }
}
