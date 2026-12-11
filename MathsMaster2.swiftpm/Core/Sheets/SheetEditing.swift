import Foundation

// Pure edits and export planning for example sheets (design plan §3.7). The editor applies these
// to the document's manifest; keeping them here means they are unit-tested.

extension ExampleSheetInfo {
    /// Makes `questions` agree with `layout`: every detected or drawn band has an entry (statuses of existing
    /// ones are kept) and each entry's crop rectangles & display label are refreshed. Entries without a band stay,
    /// without rectangles; nothing the owner marked is thrown away.
    mutating func syncQuestions() {
        guard let layout else { return }
        let resolved = layout.resolvedBands
        for band in resolved where !questions.contains(where: { $0.number == band.number }) {
            questions.append(SheetQuestion(number: band.number, label: band.label))
        }
        for i in questions.indices {
            let num = questions[i].number
            questions[i].regions = layout.regions(for: num)
            questions[i].label = layout.band(of: num)?.label
        }
        questions.sort { $0.number < $1.number }
    }

    /// The questions in sheet order.
    var questionOrder: [Int] { questions.map(\.number).sorted() }

    func region(of number: Int) -> [QuestionRegion] {
        questions.first { $0.number == number }?.regions ?? []
    }

    /// "3 of 8 done", for tiles and the question header.
    var progressLine: String? {
        guard !questions.isEmpty else { return nil }
        return "\(doneCount) of \(questions.count) done"
    }
}

extension DocumentManifest {
    /// Stores a freshly detected layout (first open, AI upgrade, or "Auto-detect"): the questions get their
    /// rectangles, statuses of questions with the same number are kept, and an untouched single placeholder
    /// question created when a previous scan found nothing is cleanly replaced instead of orphaned.
    mutating func applyDetectedLayout(_ layout: SheetLayout) {
        var info = sheet ?? ExampleSheetInfo()
        let detectedNumbers = layout.questionNumbers
        if !detectedNumbers.isEmpty,
           info.questions.count == 1,
           let only = info.questions.first,
           only.regions.isEmpty,
           only.status == .notStarted,
           !detectedNumbers.contains(only.number) {
            let firstDetected = detectedNumbers[0]
            for i in pages.indices where pages[i].question == only.number { pages[i].question = firstDetected }
            for i in info.printPages.indices where info.printPages[i].question == only.number { info.printPages[i].question = firstDetected }
            if info.lastQuestion == only.number { info.lastQuestion = firstDetected }
            info.questions.removeAll()
        }
        info.layout = layout
        info.syncQuestions()
        if let last = info.lastQuestion, !info.questions.contains(where: { $0.number == last }) {
            info.lastQuestion = info.questionOrder.first
        }
        sheet = info
    }

    /// Commits a complete list of explicit question bands (from finger-drag editing or AI auto-detection).
    /// Applies question renumbering (`renumberMap`: old → new) simultaneously so swaps never collide, and
    /// moves pages of deleted questions to their chosen targets (`deletedMergeTargets`).
    mutating func applyBands(_ bands: [QuestionBand],
                             source: DetectionSource,
                             renumberMap: [Int: Int] = [:],
                             deletedMergeTargets: [Int: Int] = [:],
                             deletedNumbers: Set<Int> = []) {
        var info = sheet ?? ExampleSheetInfo()

        // 1. Move any pages belonging to deleted questions that chose a merge target.
        if !deletedMergeTargets.isEmpty {
            for i in pages.indices {
                if let q = pages[i].question, let target = deletedMergeTargets[q] {
                    pages[i].question = target
                }
            }
            for i in info.printPages.indices {
                if let q = info.printPages[i].question, let target = deletedMergeTargets[q] {
                    info.printPages[i].question = target
                }
            }
            if let last = info.lastQuestion, let target = deletedMergeTargets[last] {
                info.lastQuestion = target
            }
            if var meta = pastPaperMeta {
                for (oldQ, target) in deletedMergeTargets {
                    meta.removeQuestion(oldQ, mergingInto: target)
                }
                pastPaperMeta = meta
            }
        }

        // 2. Simultaneously remap question numbers so reorders/swaps keep answers & statuses attached.
        if !renumberMap.isEmpty {
            let remap: (Int) -> Int = { renumberMap[$0] ?? $0 }
            for i in pages.indices { pages[i].question = pages[i].question.map(remap) }
            for i in info.printPages.indices { info.printPages[i].question = info.printPages[i].question.map(remap) }
            for i in info.questions.indices { info.questions[i].number = remap(info.questions[i].number) }
            info.lastQuestion = info.lastQuestion.map(remap)
            if var meta = pastPaperMeta {
                meta.remapQuestions(remap)
                pastPaperMeta = meta
            }
        }

        // 3. Drop deleted questions (after their pages were merged or cleared) and any untouched single placeholder.
        let bandNumbers = Set(bands.map(\.number))
        if !deletedNumbers.isEmpty {
            let deletedAfterMap = Set(deletedNumbers.filter { renumberMap[$0] == nil })
            info.questions.removeAll { deletedAfterMap.contains($0.number) && !bandNumbers.contains($0.number) }
            if var meta = pastPaperMeta {
                for q in deletedAfterMap where !bandNumbers.contains(q) && deletedMergeTargets[q] == nil {
                    meta.removeQuestion(q)
                }
                pastPaperMeta = meta
            }
        }
        if !bandNumbers.isEmpty,
           info.questions.count == 1,
           let only = info.questions.first,
           only.regions.isEmpty,
           only.status == .notStarted,
           !bandNumbers.contains(only.number) {
            let firstNum = bands.map(\.number).min() ?? 1
            for i in pages.indices where pages[i].question == only.number { pages[i].question = firstNum }
            if info.lastQuestion == only.number { info.lastQuestion = firstNum }
            info.questions.removeAll()
        }

        // Deduplicate questions if a renumber/merge collided (preferring the non-.notStarted status).
        var mergedQuestions: [Int: SheetQuestion] = [:]
        for q in info.questions {
            if let existing = mergedQuestions[q.number] {
                if existing.status == .notStarted && q.status != .notStarted {
                    mergedQuestions[q.number] = q
                }
            } else {
                mergedQuestions[q.number] = q
            }
        }
        info.questions = mergedQuestions.values.sorted { $0.number < $1.number }

        var layout = info.layout ?? SheetLayout(pages: [], bands: [], edited: source == .manual, source: source)
        layout.setBands(bands, source: source)
        info.layout = layout
        info.syncQuestions()
        if info.questions.isEmpty {
            info.ensureQuestions(count: 1)
        }
        if let last = info.lastQuestion, !info.questions.contains(where: { $0.number == last }) {
            info.lastQuestion = info.questionOrder.first
        }
        sheet = info

        var runs = SheetRuns(manifest: self)
        runs.normalise(order: info.questionOrder)
        runs.write(into: &self)
    }

    /// Adds a question starting at (`page`, `y`) on the question PDF. It gets the number after the question
    /// before it; if that number is taken, the later questions move up by one (their answer pages, statuses and
    /// so on follow). Returns the number, or nil if there is no such page or a question already starts there.
    @discardableResult
    mutating func insertQuestionStart(page: Int, y: Double) -> Int? {
        guard var info = sheet, var layout = info.layout, layout.pages.indices.contains(page) else { return nil }
        if layout.starts.contains(where: { $0.page == page && abs($0.y - y) < SheetLayout.minimumSeparation }) { return nil }
        let number = layout.suggestedNumber(page: page, y: y)
        // If auto-detect found nothing, loadQuestions created a single empty placeholder for Q1.
        // Adopt that placeholder instead of bumping an empty ghost question to Q2/Q3.
        let adoptsEmptyPlaceholder = layout.starts.isEmpty
            && info.questions.count == 1
            && info.questions[0].number == number
            && info.questions[0].regions.isEmpty
        let taken = !adoptsEmptyPlaceholder && (layout.starts.contains { $0.number == number } || info.questions.contains { $0.number == number })
        if taken { renumberQuestions { $0 >= number ? $0 + 1 : $0 } }
        // renumberQuestions changed `sheet`; read it again.
        info = sheet ?? info
        layout = info.layout ?? layout
        layout.insertStart(QuestionStart(number: number, page: page, y: max(0, y)))
        info.layout = layout
        if !info.questions.contains(where: { $0.number == number }) { info.questions.append(SheetQuestion(number: number)) }
        info.syncQuestions()
        sheet = info
        return number
    }

    /// Takes a question's start away: the question joins the one before it (or the one after, for the first).
    /// Pages written for it move to that question; the answers are never deleted. Returns false if it is the
    /// only question, or doesn't exist.
    @discardableResult
    mutating func removeQuestionStart(number: Int) -> Bool {
        guard var info = sheet, var layout = info.layout, let k = layout.starts.firstIndex(where: { $0.number == number }),
              layout.starts.count > 1 else { return false }
        let target = k > 0 ? layout.starts[k - 1].number : layout.starts[k + 1].number
        for i in pages.indices where pages[i].question == number { pages[i].question = target }
        for i in info.printPages.indices where info.printPages[i].question == number { info.printPages[i].question = target }
        layout.removeStart(of: number)
        info.layout = layout
        info.questions.removeAll { $0.number == number }
        if info.lastQuestion == number { info.lastQuestion = target }
        if var meta = pastPaperMeta {
            meta.removeQuestion(number, mergingInto: target)
            pastPaperMeta = meta
        }
        info.syncQuestions()
        sheet = info
        // Keep the pages of one question together, in question order.
        var runs = SheetRuns(manifest: self)
        runs.normalise(order: info.questionOrder)
        runs.write(into: &self)
        return true
    }

    /// Moves a question's start up or down its page.
    @discardableResult
    mutating func moveQuestionStart(number: Int, toY y: Double) -> Bool {
        guard var info = sheet, var layout = info.layout, layout.moveStart(of: number, toY: y) else { return false }
        info.layout = layout
        info.syncQuestions()
        sheet = info
        return true
    }

    /// Applies `map` to every question number: layout, statuses, answer pages (both formats), last question.
    mutating func renumberQuestions(_ map: (Int) -> Int) {
        for i in pages.indices { pages[i].question = pages[i].question.map(map) }
        guard var info = sheet else { return }
        for i in info.printPages.indices { info.printPages[i].question = info.printPages[i].question.map(map) }
        for i in info.questions.indices { info.questions[i].number = map(info.questions[i].number) }
        info.questions.sort { $0.number < $1.number }
        info.lastQuestion = info.lastQuestion.map(map)
        if var layout = info.layout {
            layout.renumber(map)
            info.layout = layout
        }
        if var meta = pastPaperMeta {
            meta.remapQuestions(map)
            pastPaperMeta = meta
        }
        sheet = info
    }
}

// MARK: Pure band editing helpers (used by finger-drag QuestionEditorSheet & unit tests)

enum BandEdge: Hashable, Sendable {
    case top, bottom
}

enum SheetBandEditing {
    /// Adds a dragged region: either appends it as a continuation slice on `extendingBandID`, or creates a new
    /// question band in reading order (numbering after the last band, or shifting later bands if inserted earlier).
    static func addRegion(_ region: QuestionRegion,
                          to bands: [QuestionBand],
                          extending bandID: UUID? = nil) -> (bands: [QuestionBand], affectedID: UUID) {
        var result = bands
        if let bandID, let idx = result.firstIndex(where: { $0.id == bandID }) {
            result[idx].regions.append(region)
            result[idx].regions.sort { ($0.page, $0.rect.y) < ($1.page, $1.rect.y) }
            return (result, bandID)
        }

        let newPos = (region.page, region.rect.y)
        let insertIndex = result.firstIndex { band in
            guard let first = band.regions.first else { return false }
            return newPos < (first.page, first.rect.y)
        } ?? result.count

        let newNumber: Int
        if insertIndex == result.count {
            newNumber = (result.map(\.number).max() ?? 0) + 1
        } else if insertIndex == 0 {
            newNumber = max(1, result[0].number)
            for i in result.indices { result[i].number += 1 }
        } else {
            newNumber = result[insertIndex - 1].number + 1
            if result[insertIndex].number <= newNumber {
                let bump = newNumber - result[insertIndex].number + 1
                for i in insertIndex..<result.count { result[i].number += bump }
            }
        }
        let created = QuestionBand(number: newNumber, regions: [region])
        result.insert(created, at: insertIndex)
        return (result, created.id)
    }

    /// Resizes the top or bottom edge of one region inside a band, clamped to `0...pageHeight` and minimum height.
    static func resizeRegion(bandID: UUID,
                             regionIndex: Int,
                             edge: BandEdge,
                             toY proposedY: Double,
                             pageHeight: Double,
                             in bands: [QuestionBand]) -> [QuestionBand] {
        var result = bands
        guard let bIdx = result.firstIndex(where: { $0.id == bandID }),
              result[bIdx].regions.indices.contains(regionIndex) else { return result }
        var rect = result[bIdx].regions[regionIndex].rect
        let minH = SheetLayout.minimumSeparation
        let clampedY = max(0, min(pageHeight, proposedY))
        switch edge {
        case .top:
            let bottom = rect.y + rect.height
            let newTop = min(clampedY, bottom - minH)
            rect.y = max(0, newTop)
            rect.height = max(minH, bottom - rect.y)
        case .bottom:
            let newBottom = max(clampedY, rect.y + minH)
            rect.height = min(pageHeight - rect.y, max(minH, newBottom - rect.y))
        }
        result[bIdx].regions[regionIndex].rect = rect
        return result
    }

    /// Moves the band at `index` up (`delta = -1`) or down (`delta = 1`), swapping question numbers with its neighbour.
    static func moveBand(at index: Int, by delta: Int, in bands: [QuestionBand]) -> [QuestionBand] {
        let target = index + delta
        guard bands.indices.contains(index), bands.indices.contains(target), index != target else { return bands }
        var result = bands
        let numA = result[index].number
        let numB = result[target].number
        result[index].number = numB
        result[target].number = numA
        result.swapAt(index, target)
        return result
    }

    /// Removes one band (or one continuation slice if `regionIndex` is given and the band has multiple slices).
    static func deleteBand(id: UUID, regionIndex: Int? = nil, from bands: [QuestionBand]) -> [QuestionBand] {
        var result = bands
        guard let idx = result.firstIndex(where: { $0.id == id }) else { return result }
        if let rIdx = regionIndex, result[idx].regions.count > 1, result[idx].regions.indices.contains(rIdx) {
            result[idx].regions.remove(at: rIdx)
            return result
        }
        result.remove(at: idx)
        return result
    }

    /// Computes the simultaneous `renumberMap` and `deletedNumbers` for committing `finalBands` back to the manifest.
    static func commitPlan(originalNumbers: [UUID: Int], finalBands: [QuestionBand]) -> (renumberMap: [Int: Int], deletedNumbers: Set<Int>) {
        var renumberMap: [Int: Int] = [:]
        var survivingIDs: Set<UUID> = []
        for band in finalBands {
            survivingIDs.insert(band.id)
            if let orig = originalNumbers[band.id], orig != band.number {
                renumberMap[orig] = band.number
            }
        }
        var deleted: Set<Int> = []
        for (id, origNum) in originalNumbers where !survivingIDs.contains(id) {
            deleted.insert(origNum)
        }
        return (renumberMap, deleted)
    }
}

// MARK: Page runs

/// An example sheet keeps two independent runs of answer pages, so switching the answer format never
/// loses ink: the Print format's continuous run, and the per-question format's pages (each tagged
/// with its question, kept grouped in question order). On disk the per-question pages are
/// `DocumentManifest.pages` (as they always were) and the print run is `ExampleSheetInfo.printPages`.
struct SheetRuns: Equatable, Sendable {
    var printPages: [Page]
    var questionPages: [Page]

    init(printPages: [Page] = [], questionPages: [Page] = []) {
        self.printPages = printPages
        self.questionPages = questionPages
    }

    init(manifest: DocumentManifest) {
        self.init(printPages: manifest.sheet?.printPages ?? [], questionPages: manifest.pages)
    }

    func pages(forQuestion number: Int) -> [Page] {
        questionPages.filter { $0.question == number }
    }

    /// Replaces one question's pages, keeping the groups in `order`.
    mutating func setPages(_ pages: [Page], forQuestion number: Int, order: [Int]) {
        var tagged = pages
        for i in tagged.indices { tagged[i].question = number }
        let others = questionPages.filter { $0.question != number }
        questionPages = others + tagged
        regroup(order: order)
    }

    /// Gives every page a question (pages saved before the formats existed may have none: they belong to the
    /// question before them, or the first) and keeps each question's pages together in `order`.
    mutating func normalise(order: [Int]) {
        var current = order.first ?? 1
        for i in questionPages.indices {
            if let q = questionPages[i].question { current = q } else { questionPages[i].question = current }
        }
        regroup(order: order)
    }

    private mutating func regroup(order: [Int]) {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        questionPages = questionPages.enumerated().sorted { a, b in
            let ra = rank[a.element.question ?? 0] ?? Int.max
            let rb = rank[b.element.question ?? 0] ?? Int.max
            if ra != rb { return ra < rb }
            if a.element.question != b.element.question { return (a.element.question ?? 0) < (b.element.question ?? 0) }
            return a.offset < b.offset
        }.map { $0.element }
    }

    func write(into manifest: inout DocumentManifest) {
        manifest.pages = questionPages
        var info = manifest.sheet ?? ExampleSheetInfo()
        info.printPages = printPages
        manifest.sheet = info
    }

    /// The per-question pages as one run for the Print format: question order, trailing blank pages of each
    /// question left out (the unused auto-added ones), at least one page. Returns copies with new IDs and
    /// no question tags, plus which page each came from, so the caller can copy the ink across.
    func concatenatedForPrint(order: [Int], hasInk: (UUID) -> Bool) -> (pages: [Page], sources: [UUID: UUID]) {
        let entries = SheetExportPlanner.perQuestion(order: order, pages: questionPages, hasInk: hasInk, includeUnanswered: false)
        var pages: [Page] = []
        var sources: [UUID: UUID] = [:]
        for entry in entries {
            var copy = entry.page
            copy.id = UUID()
            copy.question = nil
            pages.append(copy)
            sources[copy.id] = entry.page.id
        }
        if pages.isEmpty, let first = questionPages.first {
            var copy = first
            copy.id = UUID()
            copy.question = nil
            pages.append(copy)
        }
        return (pages, sources)
    }
}

// MARK: Export

/// What goes into an exported or printed PDF, and in which order (design plan §3.7, §3.8).
/// "Blank" is "the drawing has no strokes" (the caller's `hasInk`): simple and predictable.
enum SheetExportPlanner {
    struct Entry: Equatable, Sendable {
        var page: Page
        var question: Int?
        /// The first page of its question (the per-question export puts a label and a bookmark here).
        var firstOfQuestion: Bool
    }

    /// Print format: the run without its trailing blank pages (the one that was added automatically and
    /// never used), but never fewer than one page.
    static func printRun(_ pages: [Page], hasInk: (UUID) -> Bool) -> [Page] {
        var result = pages
        while result.count > 1, let last = result.last, !hasInk(last.id) { result.removeLast() }
        return result
    }

    /// Per-question format: question by question in `order`, each without its trailing blank pages. A question
    /// with no writing at all is left out, or (`includeUnanswered`) given one blank page so it still shows up.
    static func perQuestion(order: [Int], pages: [Page], hasInk: (UUID) -> Bool, includeUnanswered: Bool) -> [Entry] {
        var entries: [Entry] = []
        for q in order {
            var group = pages.filter { $0.question == q }
            while let last = group.last, !hasInk(last.id) { group.removeLast() }
            if group.isEmpty {
                if includeUnanswered {
                    entries.append(Entry(page: Page(background: .template(.default), question: q), question: q, firstOfQuestion: true))
                }
                continue
            }
            for (i, page) in group.enumerated() {
                entries.append(Entry(page: page, question: q, firstOfQuestion: i == 0))
            }
        }
        return entries
    }

    /// The question numbers to export in order: the sheet's, then any other tag the pages carry.
    static func order(questions: [Int], pages: [Page]) -> [Int] {
        var result = questions.sorted()
        for tag in Set(pages.compactMap(\.question)).sorted() where !result.contains(tag) { result.append(tag) }
        return result
    }
}

// MARK: Print guides

/// The safe-margin guides drawn on pages of the Print format (never exported): most printers can't print
/// within about 5 mm of the edge, and writing that crosses the gap between two pages is split when printed.
struct PrintGuides: Equatable, Sendable {
    var topBottomMM: Double = 12
    var sideMM: Double = 8

    static let standard = PrintGuides()
    /// The gap between pages in the Print format (a plain notebook uses `PageStackLayout.gap`): wide enough to
    /// show that this is where the paper ends.
    static let pageGap: Double = 44

    private static let pointsPerMM = 72.0 / 25.4

    var topBottom: Double { topBottomMM * Self.pointsPerMM }
    var side: Double { sideMM * Self.pointsPerMM }

    /// The writing area inside a page frame.
    func safeRect(in frame: Rect) -> Rect {
        Rect(x: frame.x + side, y: frame.y + topBottom, width: max(0, frame.width - 2 * side), height: max(0, frame.height - 2 * topBottom))
    }
}
