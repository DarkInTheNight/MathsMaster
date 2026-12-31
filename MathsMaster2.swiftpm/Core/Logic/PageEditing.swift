import Foundation

/// Pure edits on a document's page list (design plan §3.5, §3.7). The editor applies these and
/// moves ink files to match; keeping them here means they can be unit-tested.
extension DocumentManifest {
    /// The template a new page inserted at `index` should get: the nearest template page's
    /// (so a notebook keeps its paper), else the answer sheet for example sheets, else the default.
    /// In a PDF-backed document without existing template pages, inherits the adjacent PDF page's
    /// normalized width and A4 proportion cleanly.
    func templateForNewPage(near index: Int) -> (PageTemplate, PageSize) {
        let order = pages.indices.sorted { abs($0 - index) < abs($1 - index) }
        for i in order {
            if case .template(let template) = pages[i].background {
                return (template, pages[i].size)
            }
        }
        let defaultTemplate: PageTemplate = kind.isQuestionDocument ? .answerSheet : .default
        if let nearestIndex = order.first {
            let raw = pages[nearestIndex].size
            let normalized = PageSize.normalizedForCanvas(rawWidth: raw.width, rawHeight: raw.height)
            let isLandscape = normalized.width > normalized.height
            let a4Ratio = PageSize.a4Portrait.height / PageSize.a4Portrait.width
            let size: PageSize
            if !isLandscape && abs(normalized.width - PageSize.a4Portrait.width) < 0.5 {
                size = .a4Portrait
            } else if isLandscape && abs(normalized.width - PageSize.a4Landscape.width) < 0.5 {
                size = .a4Landscape
            } else if isLandscape {
                size = PageSize(width: normalized.width, height: (normalized.width / a4Ratio * 10).rounded() / 10)
            } else {
                size = PageSize(width: normalized.width, height: (normalized.width * a4Ratio * 10).rounded() / 10)
            }
            return (defaultTemplate, size)
        }
        return (defaultTemplate, .a4Portrait)
    }

    /// Inserts a template page at `index` (clamped). Returns the new page.
    @discardableResult
    mutating func insertTemplatePage(at index: Int, template: PageTemplate? = nil, question: Int? = nil) -> Page {
        let i = min(max(0, index), pages.count)
        let (nearTemplate, nearSize) = templateForNewPage(near: i)
        let page = Page(size: nearSize, background: .template(template ?? nearTemplate), question: question)
        pages.insert(page, at: i)
        return page
    }

    /// Copies the page at `index` (same background and question) right after it, with a new ID.
    /// Returns the new page; the caller copies the ink.
    @discardableResult
    mutating func duplicatePage(at index: Int) -> Page? {
        guard pages.indices.contains(index) else { return nil }
        var copy = pages[index]
        copy.id = UUID()
        pages.insert(copy, at: index + 1)
        return copy
    }

    /// Removes a page. A document always keeps at least one page, so removing the last one fails.
    @discardableResult
    mutating func removePage(at index: Int) -> Page? {
        guard pages.indices.contains(index), pages.count > 1 else { return nil }
        bookmarks.removeAll { $0.pageID == pages[index].id }
        return pages.remove(at: index)
    }

    /// Moves the pages at `offsets` so they land before `destination` (SwiftUI `onMove` semantics).
    mutating func movePages(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        let moving = offsets.filter { pages.indices.contains($0) }.map { pages[$0] }
        guard !moving.isEmpty else { return }
        let before = offsets.filter { $0 < destination }.count
        for i in offsets.sorted(by: >) where pages.indices.contains(i) { pages.remove(at: i) }
        let target = min(max(0, destination - before), pages.count)
        pages.insert(contentsOf: moving, at: target)
    }

    /// Changes the template of the given pages (PDF pages are left alone).
    mutating func setTemplate(_ template: PageTemplate, at indices: [Int]) {
        for i in indices where pages.indices.contains(i) {
            if case .template = pages[i].background {
                pages[i].background = .template(template)
            }
        }
    }

    // MARK: Example sheets

    /// The first answer page tagged with question `number`.
    func firstPageIndex(forQuestion number: Int) -> Int? {
        pages.firstIndex { $0.question == number }
    }

    /// Adds an answer page for question `number`, after the pages for earlier questions,
    /// so answers stay in question order. Returns its index.
    @discardableResult
    mutating func addAnswerPage(forQuestion number: Int) -> Int {
        let index = (pages.lastIndex { ($0.question ?? 0) <= number }).map { $0 + 1 } ?? 0
        insertTemplatePage(at: index, template: kind.isQuestionDocument ? .answerSheet : nil, question: number)
        return index
    }

    /// The question a page answers: its own tag, else the nearest tagged page before it.
    func effectiveQuestion(ofPageAt index: Int) -> Int? {
        guard pages.indices.contains(index) else { return nil }
        for i in stride(from: index, through: 0, by: -1) {
            if let q = pages[i].question { return q }
        }
        return nil
    }

    /// Page indices for a hand-in: answers in question order, pages for the same question in
    /// their current order; untagged pages at the start stay at the start.
    func handInPageOrder() -> [Int] {
        pages.indices
            .map { (index: $0, question: effectiveQuestion(ofPageAt: $0) ?? 0) }
            .sorted { ($0.question, $0.index) < ($1.question, $1.index) }
            .map(\.index)
    }
}

extension ExampleSheetInfo {
    func status(of number: Int) -> QuestionStatus {
        questions.first { $0.number == number }?.status ?? .notStarted
    }

    mutating func setStatus(_ status: QuestionStatus, for number: Int) {
        if let i = questions.firstIndex(where: { $0.number == number }) {
            questions[i].status = status
        } else {
            questions.append(SheetQuestion(number: number, status: status))
            questions.sort { $0.number < $1.number }
        }
    }

    /// Makes sure questions 1…count exist (keeping existing statuses).
    mutating func ensureQuestions(count: Int) {
        guard count > 0 else { return }
        for n in 1...count where !questions.contains(where: { $0.number == n }) {
            questions.append(SheetQuestion(number: n))
        }
        questions.sort { $0.number < $1.number }
    }
}

extension QuestionStatus {
    var displayName: String {
        switch self {
        case .notStarted: return "Not started"
        case .attempted: return "Attempted"
        case .done: return "Done"
        case .stuck: return "Stuck"
        }
    }
}
