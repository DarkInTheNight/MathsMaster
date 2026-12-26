import Foundation

// v0.25: the per-course lecture index (`lectures.json` in the course folder) and the pure logic around it.
// Optional and backward-compatible: a course without the file behaves exactly as before. Foundation only.

/// One lecture of a course's unified lecture-notes PDF. Pages are 1-indexed and inclusive.
struct LectureSection: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var number: Int
    var title: String
    var startPage: Int
    var endPage: Int
    var cardsGeneratedAt: Date?
    var sourceFileName: String?
    /// v0.27: where the lecture starts on `startPage` / ends on `endPage`, as a top-down fraction of the page height
    /// (0 = top, 1 = bottom). nil = whole page (`0.0` / `1.0`), so older `lectures.json` files behave exactly as before.
    var startY: Double?
    var endY: Double?

    init(id: UUID = UUID(), number: Int, title: String? = nil, startPage: Int, endPage: Int,
         cardsGeneratedAt: Date? = nil, sourceFileName: String? = nil, startY: Double? = nil, endY: Double? = nil) {
        self.id = id
        self.number = number
        self.title = title ?? "Lecture \(number)"
        self.startPage = max(1, startPage)
        self.endPage = max(self.startPage, endPage)
        self.cardsGeneratedAt = cardsGeneratedAt
        self.sourceFileName = sourceFileName
        self.startY = startY.map { min(max($0, 0), 0.95) }
        self.endY = endY.map { min(max($0, 0.05), 1) }
    }

    enum CodingKeys: String, CodingKey { case id, number, title, startPage, endPage, cardsGeneratedAt, sourceFileName, startY, endY }

    /// Start fraction on the first page (0 when not cropped).
    var effectiveStartY: Double { min(max(startY ?? 0, 0), 0.95) }
    /// End fraction on the last page (1 when not cropped).
    var effectiveEndY: Double { min(max(endY ?? 1, 0.05), 1) }
    /// True when the first or last page is only partly this lecture's.
    var hasSubPageCrop: Bool { effectiveStartY > 0.01 || effectiveEndY < 0.99 }

    /// The vertical band `(top, bottom)` of `page` that belongs to this lecture (whole page for pages outside / in the middle).
    func verticalSlice(forPage page: Int) -> (top: Double, bottom: Double) {
        var top = 0.0, bottom = 1.0
        if page == startPage, effectiveStartY > 0.01 { top = effectiveStartY }
        if page == endPage, effectiveEndY < 0.99 { bottom = effectiveEndY }
        if bottom - top < 0.02 { return (0, 1) }
        return (top, bottom)
    }

    /// Tolerant: only `number`, `startPage` and `endPage` are needed.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let number = try c.decode(Int.self, forKey: .number)
        let start = max(1, try c.decode(Int.self, forKey: .startPage))
        let end = max(start, try c.decode(Int.self, forKey: .endPage))
        self.id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.number = number
        self.title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? "Lecture \(number)"
        self.startPage = start
        self.endPage = end
        self.cardsGeneratedAt = try? c.decodeIfPresent(Date.self, forKey: .cardsGeneratedAt)
        self.sourceFileName = try? c.decodeIfPresent(String.self, forKey: .sourceFileName)
        self.startY = (try? c.decodeIfPresent(Double.self, forKey: .startY)).map { min(max($0, 0), 0.95) }
        self.endY = (try? c.decodeIfPresent(Double.self, forKey: .endY)).map { min(max($0, 0.05), 1) }
    }

    var pageCount: Int { endPage - startPage + 1 }
    func contains(page: Int) -> Bool { page >= startPage && page <= endPage }
    var pageRangeLabel: String {
        guard hasSubPageCrop else { return startPage == endPage ? "p. \(startPage)" : "pp. \(startPage)–\(endPage)" }
        func pct(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
        let a = effectiveStartY > 0.01 ? "p. \(startPage) (\(pct(effectiveStartY)))" : "p. \(startPage)"
        let b = effectiveEndY < 0.99 ? "p. \(endPage) (\(pct(effectiveEndY)))" : "p. \(endPage)"
        return startPage == endPage && a != "p. \(startPage)" && b != "p. \(endPage)" ? "p. \(startPage) (\(pct(effectiveStartY))–\(pct(effectiveEndY)))" : "\(a) – \(b)"
    }
}

/// Which document is a course's Main Notes (the lecturer's PDF or the student's own notebook).
struct MainNotesRef: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable { case pdf, notebook }
    var kind: Kind
    /// The PDF's file name ("LA notes.pdf") or the notebook package's name ("My notes.mmnote").
    var fileName: String
}

/// `Courses/<course>/lectures.json`
struct LectureIndexFile: Codable, Hashable, Sendable {
    static let fileName = "lectures.json"
    static let currentSchema = 1
    var schemaVersion: Int = LectureIndexFile.currentSchema
    var sections: [LectureSection] = []
    /// The designated Main Notes; nil = automatic (the only notes document, or the first lecture-notes PDF).
    var mainNotes: MainNotesRef?

    init(sections: [LectureSection] = [], mainNotes: MainNotesRef? = nil) {
        self.sections = sections
        self.mainNotes = mainNotes
    }

    enum CodingKeys: String, CodingKey { case schemaVersion, sections, mainNotes }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? LectureIndexFile.currentSchema
        sections = try c.decodeIfPresent([LectureSection].self, forKey: .sections) ?? []
        mainNotes = try? c.decodeIfPresent(MainNotesRef.self, forKey: .mainNotes)
    }

    static func decodeStrict(_ data: Data) throws -> LectureIndexFile {
        try JSONCoding.decode(LectureIndexFile.self, from: data)
    }

    static func decode(_ data: Data) -> LectureIndexFile {
        (try? decodeStrict(data)) ?? LectureIndexFile()
    }
}

/// One PDF picked for combining, with the number of pages it has.
struct LectureImportItem: Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var fileName: String
    var pageCount: Int
    var number: Int
    var title: String
}

/// A document in a course's unified Notes section (PDF notes or an own notebook).
struct NotesEntry: Hashable, Sendable {
    var kind: MainNotesRef.Kind
    var fileName: String
}

enum LectureLogic {
    // MARK: Names and ordering

    /// Natural numeric order, so `lecture2.pdf` precedes `lecture10.pdf`.
    static func naturalSorted(_ names: [String]) -> [String] {
        names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The lecture number in a file name: the last run of digits in the stem ("Lecture_12.pdf" → 12).
    static func guessNumber(fromFileName name: String) -> Int? {
        let stem = LibraryLayout.stripExtension((name as NSString).lastPathComponent)
        var digits = "", best: String?
        for ch in stem {
            if ch.isASCII && ch.isNumber { digits.append(ch) } else { if !digits.isEmpty { best = digits; digits = "" } }
        }
        if !digits.isEmpty { best = digits }
        return best.flatMap { Int($0.prefix(6)) }
    }

    /// Sorts picked PDFs naturally and numbers them: a guessed number from the name when it is unique, else sequential
    /// after `firstNumber`.
    static func makeImportItems(_ files: [(name: String, pageCount: Int)], firstNumber: Int = 1) -> [LectureImportItem] {
        makeImportItems(files.map { (id: UUID(), name: $0.name, pageCount: $0.pageCount) }, firstNumber: firstNumber)
    }

    /// Sorts picked PDFs naturally while preserving each picked file's unique `id`, so duplicate filenames from
    /// different folders are never collapsed into one file.
    static func makeImportItems(_ files: [(id: UUID, name: String, pageCount: Int)], firstNumber: Int = 1) -> [LectureImportItem] {
        let sorted = files.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let guesses = sorted.map { guessNumber(fromFileName: $0.name) }
        let known = guesses.compactMap { $0 }
        let usable = known.count == sorted.count && Set(known).count == known.count
        return sorted.enumerated().map { i, file in
            let n = usable ? guesses[i]! : firstNumber + i
            return LectureImportItem(id: file.id, fileName: file.name, pageCount: max(0, file.pageCount), number: n, title: "Lecture \(n)")
        }
    }

    // MARK: Multi-PDF combine

    /// Sections for combined PDFs, in the given order, starting after `existingPages` pages already in the unified PDF.
    /// Empty PDFs are skipped.
    static func sections(for items: [LectureImportItem], existingPages: Int = 0) -> [LectureSection] {
        var next = existingPages + 1
        var out: [LectureSection] = []
        for item in items where item.pageCount > 0 {
            out.append(LectureSection(number: item.number, title: item.title, startPage: next,
                                      endPage: next + item.pageCount - 1, sourceFileName: item.fileName))
            next += item.pageCount
        }
        return out
    }

    /// Merges `added` after `existing`, dropping any that overlap, with unique lecture numbers (a clash is moved to the next free number).
    static func appending(_ added: [LectureSection], to existing: [LectureSection]) -> [LectureSection] {
        var result = existing
        var used = Set(existing.map(\.number))
        for var section in added {
            if used.contains(section.number) {
                let n = (used.max() ?? 0) + 1
                if section.title == "Lecture \(section.number)" { section.title = "Lecture \(n)" }
                section.number = n
            }
            used.insert(section.number)
            result.append(section)
        }
        return result
    }

    // MARK: Queries

    static func sorted(_ sections: [LectureSection]) -> [LectureSection] {
        sections.sorted { $0.startPage != $1.startPage ? $0.startPage < $1.startPage : $0.number < $1.number }
    }

    static func lecture(forPage page: Int, in sections: [LectureSection]) -> LectureSection? {
        sections.first { $0.contains(page: page) }
    }

    static func lecture(number: Int, in sections: [LectureSection]) -> LectureSection? {
        sections.first { $0.number == number }
    }

    /// Previous or next lecture in page order (nil at either end).
    static func neighbour(of lecture: LectureSection, in sections: [LectureSection], step: Int) -> LectureSection? {
        let ordered = sorted(sections)
        guard let i = ordered.firstIndex(where: { $0.id == lecture.id }) else { return nil }
        let j = i + step
        return ordered.indices.contains(j) ? ordered[j] : nil
    }

    /// Cards per lecture number (live, non-deleted cards of the course with a `lecture`).
    static func cardCounts(_ cards: [Card]) -> [Int: Int] {
        var counts: [Int: Int] = [:]
        for card in cards where !card.isDeleted { if let n = card.lecture { counts[n, default: 0] += 1 } }
        return counts
    }

    /// Lectures that have no generated cards yet: not stamped `cardsGeneratedAt` and no card linked to them.
    static func uncovered(_ sections: [LectureSection], cards: [Card]) -> [LectureSection] {
        let counts = cardCounts(cards)
        return sorted(sections).filter { $0.cardsGeneratedAt == nil && (counts[$0.number] ?? 0) == 0 }
    }

    /// "Generate cards for Lecture 13" / "Generate cards for 2 new lectures".
    static func generateButtonTitle(for uncovered: [LectureSection]) -> String? {
        switch uncovered.count {
        case 0: return nil
        case 1: return "Generate cards for \(uncovered[0].title)"
        default: return "Generate cards for \(uncovered.count) new lectures"
        }
    }

    /// "Lectures 11–13" for consecutive numbers, else "Lectures 11, 13".
    static func rangeLabel(_ numbers: [Int]) -> String {
        let n = Array(Set(numbers)).sorted()
        guard let first = n.first, let last = n.last else { return "no lectures" }
        if n.count == 1 { return "Lecture \(first)" }
        if last - first + 1 == n.count { return "Lectures \(first)–\(last)" }
        return "Lectures " + n.map(String.init).joined(separator: ", ")
    }

    // MARK: Editing boundaries

    /// Adds a lecture marker at `page`: the lecture containing it is cut there and the new one runs to the old end.
    /// Later lectures are renumbered by one. With no lectures yet, the pages before `page` become Lecture 1.
    static func addingMarker(atPage page: Int, totalPages: Int, to sections: [LectureSection]) -> [LectureSection] {
        let ordered = sorted(sections)
        let total = max(1, totalPages)
        let page = min(max(1, page), total)
        if ordered.isEmpty {
            if page == 1 { return [LectureSection(number: 1, startPage: 1, endPage: total)] }
            return [LectureSection(number: 1, startPage: 1, endPage: page - 1), LectureSection(number: 2, startPage: page, endPage: total)]
        }
        if ordered.contains(where: { $0.startPage == page }) { return ordered }
        var out: [LectureSection] = []
        var inserted = false
        for var s in ordered {
            if inserted {
                s.number += 1
                if s.title == "Lecture \(s.number - 1)" { s.title = "Lecture \(s.number)" }
                out.append(s)
            } else if s.contains(page: page) {
                let newNumber = s.number + 1
                let newEnd = s.endPage
                s.endPage = page - 1
                out.append(s)
                out.append(LectureSection(number: newNumber, startPage: page, endPage: newEnd))
                inserted = true
            } else {
                out.append(s)
            }
        }
        if !inserted, let last = out.last, page > last.endPage {
            out.append(LectureSection(number: last.number + 1, startPage: page, endPage: total))
        }
        return out
    }

    /// Removes a lecture, handing its pages to the previous lecture (or the next if it was first).
    static func removing(_ id: UUID, from sections: [LectureSection]) -> [LectureSection] {
        var ordered = sorted(sections)
        guard let i = ordered.firstIndex(where: { $0.id == id }) else { return ordered }
        let gone = ordered.remove(at: i)
        if i > 0 { ordered[i - 1].endPage = max(ordered[i - 1].endPage, gone.endPage) }
        else if !ordered.isEmpty { ordered[0].startPage = min(ordered[0].startPage, gone.startPage) }
        return ordered
    }

    /// Makes boundaries consistent after manual edits: starts are kept, each lecture ends just before the next one starts, the last
    /// one at `totalPages`. Lectures starting beyond the document are dropped.
    static func normalised(_ sections: [LectureSection], totalPages: Int) -> [LectureSection] {
        let total = max(1, totalPages)
        var ordered = sorted(sections).filter { $0.startPage <= total }
        for i in ordered.indices {
            ordered[i].startPage = max(1, ordered[i].startPage)
            if i + 1 < ordered.count, ordered[i + 1].effectiveStartY > 0.08,
               ordered[i + 1].startPage > ordered[i].startPage || ordered[i + 1].effectiveStartY > ordered[i].effectiveStartY + 0.02 {
                // The next lecture starts partway down its page: this one ends on that same page, just above the heading.
                let next = ordered[i + 1]
                ordered[i].endPage = min(next.startPage, total)
                let limit = next.effectiveStartY
                if let e = ordered[i].endY, ordered[i].endPage == next.startPage, e <= limit,
                   (ordered[i].startPage != ordered[i].endPage || e > ordered[i].effectiveStartY) {
                    ordered[i].endY = e
                } else {
                    ordered[i].endY = limit
                }
                continue
            }
            let end = i + 1 < ordered.count ? ordered[i + 1].startPage - 1 : total
            ordered[i].endPage = max(ordered[i].startPage, min(end, total))
            if i + 1 < ordered.count {
                let next = ordered[i + 1]
                if ordered[i].endPage == next.startPage && next.effectiveStartY > 0.01 {
                    let limit = max(ordered[i].effectiveStartY, next.effectiveStartY)
                    if let e = ordered[i].endY, e <= limit, e >= ordered[i].effectiveStartY {
                        ordered[i].endY = e
                    } else {
                        ordered[i].endY = min(limit, 1.0)
                    }
                } else {
                    ordered[i].endY = nil
                }
            } else if ordered[i].endPage != total {
                ordered[i].endY = nil
            }
        }
        return ordered
    }

    // MARK: Auto-detect "Lecture N" headings

    /// Finds `Lecture N` headings near the top of each page. `pageTexts[0]` is page 1.
    /// Returns sections from the first heading's page; page 1 is folded into the first lecture.
    static func detectSections(pageTexts: [String]) -> [LectureSection] {
        var starts: [(page: Int, number: Int, title: String)] = []
        for (i, text) in pageTexts.enumerated() {
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            for line in lines.prefix(6) {
                if let (n, title) = parseHeading(line) {
                    if starts.last?.number != n { starts.append((i + 1, n, title)) }
                    break
                }
            }
        }
        guard !starts.isEmpty, !pageTexts.isEmpty else { return [] }
        let total = pageTexts.count
        var out: [LectureSection] = []
        for (i, s) in starts.enumerated() {
            let start = i == 0 ? 1 : s.page
            let end = i + 1 < starts.count ? starts[i + 1].page - 1 : total
            guard end >= start else { continue }
            out.append(LectureSection(number: s.number, title: s.title, startPage: start, endPage: end))
        }
        return out
    }

    /// "Lecture 12", "LECTURE 12: Commutators", "Lecture 3 - Groups" → (12, title). Not "Lecture notes" or a sentence.
    static func parseHeading(_ line: String) -> (Int, String)? {
        let lower = line.lowercased()
        guard lower.hasPrefix("lecture") else { return nil }
        let rest = line.dropFirst("lecture".count).drop { $0 == " " || $0 == "\u{00A0}" }
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3, let n = Int(digits) else { return nil }
        let tail = rest.dropFirst(digits.count).trimmingCharacters(in: CharacterSet(charactersIn: " :.–—-\u{00A0}"))
        guard tail.count <= 80 else { return nil }
        return (n, tail.isEmpty ? "Lecture \(n)" : "Lecture \(n): \(tail)")
    }

    // MARK: Main Notes

    /// The designated Main Notes among `entries`. A single document is Main automatically; with several, the saved choice
    /// (if it still exists), else the first lecture-notes PDF, else the first entry.
    static func resolveMain(_ saved: MainNotesRef?, entries: [NotesEntry]) -> NotesEntry? {
        guard !entries.isEmpty else { return nil }
        if entries.count == 1 { return entries[0] }
        if let saved, let hit = entries.first(where: { $0.kind == saved.kind && $0.fileName == saved.fileName }) { return hit }
        return entries.first(where: { $0.kind == .pdf }) ?? entries[0]
    }
}
