import Foundation
import Observation

/// Decks, review logs and derived scheduling state (workstream C).
/// Files are the truth: `Courses/<course>/cards.json` and every `Reviews/**/*.jsonl`.
/// This install appends only to its own `Reviews/<installID>/<yyyy-MM>.jsonl`.
@MainActor
@Observable
final class CardStore {
    private static let buriedDefaultsKey = "cards.buriedToday"

    private(set) var cards: [Card] = []
    private(set) var states: [UUID: CardSchedule] = [:]
    private(set) var entries: [ReviewEntry] = []
    /// Cached graded reviews that count (no undone, cram or non-review lines), updated on change rather than in `View.body`.
    private(set) var effectiveReviews: [ReviewEntry] = []
    /// Cached consecutive study-day streak, updated on change rather than in `View.body`.
    private(set) var streak: Int = 0
    /// Cards skipped ("buried") for the current study day (auto-resets at 4 AM).
    private(set) var buried: BuriedCards = CardStore.loadBuried()
    private(set) var loaded = false
    private(set) var newPerDay = 15
    private(set) var desiredRetention = 0.9
    @ObservationIgnored private var schedulers: [UUID: DeckScheduler] = [:]
    @ObservationIgnored private var deckFiles: [UUID: DeckFile] = [:]
    /// Courses whose existing/evicted `cards.json` failed to read during `load`: never overwrite them on disk.
    @ObservationIgnored private var unreadableDecks: Set<UUID> = []
    @ObservationIgnored private var reviewedStudyDays: Set<CalendarDate> = []
    @ObservationIgnored private var effectiveIDs: Set<UUID> = []
    @ObservationIgnored private var latestEffectiveTime: Date = .distantPast
    @ObservationIgnored private weak var library: LibraryStore?

    var fsrs: FSRS { FSRS(FSRSParameters(desiredRetention: desiredRetention)) }

    /// Scheduler for a specific card, honouring its course's imported Anki FSRS weights if present.
    func fsrs(for card: Card) -> FSRS {
        fsrs(forCourse: card.courseID)
    }

    func fsrs(forCourse courseID: UUID) -> FSRS {
        if let params = fsrsParameters(forCourse: courseID) {
            return FSRS(params)
        }
        return fsrs
    }

    func fsrsParameters(forCourse courseID: UUID) -> FSRSParameters? {
        guard let s = schedulers[courseID], let w = s.fsrsParams else { return nil }
        return FSRSParameters(weights: w, desiredRetention: s.desiredRetention ?? desiredRetention)
    }

    /// Snapshot of all per-course custom FSRS parameters (safe to pass off `@MainActor`, e.g. to `Stats.computeSnapshot`).
    func allDeckParameters() -> [UUID: FSRSParameters] {
        var result: [UUID: FSRSParameters] = [:]
        for (courseID, s) in schedulers {
            guard let w = s.fsrsParams else { continue }
            result[courseID] = FSRSParameters(weights: w, desiredRetention: s.desiredRetention ?? desiredRetention)
        }
        return result
    }

    // MARK: Loading

    func load(from library: LibraryStore) async {
        self.library = library
        guard let store = library.fileStore else { return }
        if let settings = try? await store.readJSON(LibrarySettings.self, at: store.url(LibraryLayout.settingsFile)) {
            newPerDay = settings.newCardsPerDay
            desiredRetention = settings.desiredRetention
        }
        var all: [Card] = []
        deckFiles = [:]
        schedulers = [:]
        unreadableDecks = []
        for course in library.manifest.courses {
            guard let url = library.deckURL(course) else { continue }
            let folder = url.deletingLastPathComponent()
            var deck: DeckFile
            if await store.existsOrEvicted(url) {
                do {
                    deck = try await store.readJSON(DeckFile.self, at: url)
                } catch {
                    AppLog.shared.error("Couldn't read deck for \(course.name) (refusing to overwrite): \(error.localizedDescription)")
                    unreadableDecks.insert(course.id)
                    continue
                }
            } else {
                deck = DeckFile(courseID: course.id, cards: [])
            }
            // iCloud conflict copies (cards 2.json, cards(1).json, cards (1).json): merge card by card, then trash the copy.
            for item in (try? await store.listDirectory(folder)) ?? [] where DeckMerge.isConflictCopy(fileName: item.lastPathComponent) {
                if let other = try? await store.readJSON(DeckFile.self, at: item) {
                    deck = DeckMerge.merge(deck, other)
                    try? await store.moveToTrash(item)
                    deckFiles[course.id] = deck
                    try? await store.writeJSON(deck, to: url)
                }
            }
            for i in deck.cards.indices where deck.cards[i].courseID != course.id { deck.cards[i].courseID = course.id }
            deckFiles[course.id] = deck
            schedulers[course.id] = deck.scheduler
            all += deck.cards
        }
        cards = all
        buried.prune()
        saveBuried()
        await loadReviews(store)
        loaded = true
    }

    private func loadReviews(_ store: FileStore) async {
        var all: [ReviewEntry] = []
        let root = store.url(LibraryLayout.reviewsDir)
        for dir in (try? await store.listDirectory(root)) ?? [] where await store.isDirectory(dir) {
            for file in (try? await store.listDirectory(dir)) ?? [] where file.pathExtension == "jsonl" {
                if let data = try? await store.readData(at: file) {
                    all += JSONCoding.decodeLines(ReviewEntry.self, from: data)
                }
            }
        }
        entries = all
        recompute()
    }

    private func recompute() {
        let courseOf = Dictionary(cards.map { ($0.id, $0.courseID) }, uniquingKeysWith: { a, _ in a })
        let base = fsrs
        let deckParams = schedulers
        let retention = desiredRetention
        let allEffective = FSRS.effective(entries)
        let graded = allEffective.filter { $0.rating != nil && $0.kind != .cram }
        effectiveReviews = graded
        effectiveIDs = Set(allEffective.map(\.id))
        latestEffectiveTime = allEffective.last?.t ?? .distantPast
        reviewedStudyDays = Set(graded.map { StudyDay.day(of: $0.t) })
        streak = Stats.streak(studyDays: reviewedStudyDays)

        states = base.replay(entries, parameters: { cardID in
            guard let course = courseOf[cardID], let s = deckParams[course], let w = s.fsrsParams else { return nil }
            return FSRSParameters(weights: w, desiredRetention: s.desiredRetention ?? retention)
        })
    }

    func state(of card: Card) -> CardSchedule { states[card.id] ?? .new }

    func card(id: UUID) -> Card? {
        cards.first(where: { $0.id == id && !$0.isDeleted })
    }

    func cards(in courseID: UUID?) -> [Card] {
        let live = cards.filter { !$0.isDeleted }
        guard let courseID else { return live }
        return live.filter { $0.courseID == courseID }
    }

    func starredCount(scope: ReviewScope) -> Int {
        cards.filter { card in
            guard ReviewQueue.isStudyable(card), card.starred else { return false }
            if case .course(let id) = scope { return card.courseID == id }
            return true
        }.count
    }

    func strugglingCount(scope: ReviewScope) -> Int {
        cards.filter { card in
            guard ReviewQueue.isStudyable(card) else { return false }
            if case .course(let id) = scope, card.courseID != id { return false }
            return FreeStudyBuilder.isStruggling(states[card.id] ?? .new)
        }.count
    }

    func bookworkCount(scope: ReviewScope) -> Int {
        cards.filter { card in
            guard ReviewQueue.isStudyable(card), card.isBookwork else { return false }
            if case .course(let id) = scope { return card.courseID == id }
            return true
        }.count
    }

    func ridersCount(scope: ReviewScope) -> Int {
        cards.filter { card in
            guard ReviewQueue.isStudyable(card), card.isRiderOrPractice else { return false }
            if case .course(let id) = scope { return card.courseID == id }
            return true
        }.count
    }

    // MARK: Settings (A23)

    func updateSettings(newCardsPerDay: Int, desiredRetention: Double) async {
        let clampedNew = min(max(newCardsPerDay, 0), 200)
        let clampedRetention = min(max(desiredRetention, 0.80), 0.97)
        let retentionChanged = abs(self.desiredRetention - clampedRetention) > 0.0001
        self.newPerDay = clampedNew
        self.desiredRetention = clampedRetention
        if retentionChanged {
            recompute()
        }
        guard let library, let store = library.fileStore else { return }
        let url = store.url(LibraryLayout.settingsFile)
        var settings = (try? await store.readJSON(LibrarySettings.self, at: url)) ?? LibrarySettings()
        settings.newCardsPerDay = clampedNew
        settings.desiredRetention = clampedRetention
        do {
            try await store.writeJSON(settings, to: url)
        } catch {
            AppLog.shared.error("Saving flashcard settings failed: \(error)")
        }
    }

    // MARK: Editing

    func save(_ card: Card) async {
        var card = card
        card.updatedAt = Date()
        let previousCourseID: UUID?
        if let i = cards.firstIndex(where: { $0.id == card.id }) {
            previousCourseID = cards[i].courseID
            cards[i] = card
        } else {
            previousCourseID = nil
            cards.append(card)
        }
        await writeDeck(card.courseID)
        if let previousCourseID, previousCourseID != card.courseID {
            await writeDeck(previousCourseID)
        }
    }

    /// Adds or replaces several cards (Inbox: accept all) and writes each affected deck once.
    func saveMany(_ newCards: [Card]) async {
        var courses = Set<UUID>()
        for var card in newCards {
            card.updatedAt = Date()
            if let i = cards.firstIndex(where: { $0.id == card.id }) {
                let previousCourseID = cards[i].courseID
                cards[i] = card
                if previousCourseID != card.courseID { courses.insert(previousCourseID) }
            } else {
                cards.append(card)
            }
            courses.insert(card.courseID)
        }
        for course in courses { await writeDeck(course) }
    }

    /// Deleting a card leaves a tombstone (`deletedAt`) in `cards.json` for 60 days: it drops out of review and the
    /// browser, appears in Settings › Recently Deleted, and its review history in `Reviews/` is left alone.
    func delete(_ card: Card) async {
        await save(CardTrash.deleted(card))
    }

    /// Deletes every live card of a course's deck (the course itself stays).
    func deleteAll(in courseID: UUID) async {
        var changed = false
        for i in cards.indices where cards[i].courseID == courseID && !cards[i].isDeleted {
            cards[i] = CardTrash.deleted(cards[i])
            changed = true
        }
        if changed { await writeDeck(courseID) }
    }

    func restore(_ card: Card) async {
        await save(CardTrash.restored(card))
    }

    /// Restores several cards at once (one deck write per course).
    func restore(_ restoring: [Card]) async {
        await saveMany(restoring.map { CardTrash.restored($0) })
    }

    /// Removes a deleted card from the deck file for good. Its review lines stay in the logs, but with no card they
    /// no longer count anywhere.
    func purge(_ purging: [Card]) async {
        let ids = Set(purging.map(\.id))
        let courses = Set(purging.map(\.courseID))
        cards.removeAll { ids.contains($0.id) }
        for course in courses { await writeDeck(course) }
    }

    /// Deleted cards still within their 60 days.
    var recentlyDeletedCards: [Card] { CardTrash.recentlyDeleted(cards) }

    private func writeDeck(_ courseID: UUID) async {
        guard let library, let store = library.fileStore, let course = library.manifest.course(courseID),
              let url = library.deckURL(course) else { return }
        if unreadableDecks.contains(courseID) {
            AppLog.shared.error("Refusing to overwrite \(course.name) cards.json: existing deck failed to read")
            return
        }
        if deckFiles[courseID] == nil, await store.existsOrEvicted(url) {
            AppLog.shared.error("Refusing to overwrite \(course.name) cards.json: existing deck has not been loaded")
            return
        }
        var deck = deckFiles[courseID] ?? DeckFile(courseID: courseID, cards: [])
        deck.cards = DeckMerge.purgeTombstones(cards.filter { $0.courseID == courseID })
        deckFiles[courseID] = deck
        do { try await store.writeJSON(deck, to: url) } catch {
            AppLog.shared.error("Saving deck for \(course.name) failed: \(error)")
        }
    }

    // MARK: Buried (Skip for today)

    func buryForToday(_ cardID: UUID, at now: Date = Date()) {
        buried.bury(cardID, at: now)
        saveBuried()
    }

    func unbury(_ cardID: UUID) {
        buried.unbury(cardID)
        saveBuried()
    }

    func buriedTodayIDs(at now: Date = Date()) -> Set<UUID> {
        buried.activeIDs(at: now)
    }

    private static func loadBuried() -> BuriedCards {
        guard let data = UserDefaults.standard.data(forKey: buriedDefaultsKey),
              var decoded = try? JSONCoding.decode(BuriedCards.self, from: data) else {
            return BuriedCards()
        }
        decoded.prune()
        return decoded
    }

    private func saveBuried() {
        if let data = try? JSONCoding.encode(buried, pretty: false) {
            UserDefaults.standard.set(data, forKey: Self.buriedDefaultsKey)
        }
    }

    // MARK: Reviewing

    func queue(scope: ReviewScope, now: Date = Date()) -> [Card] {
        guard let library else { return [] }
        let term = library.currentTerm
        let pool = scope == .all ? cards : cards.filter { if case .course(let id) = scope { return $0.courseID == id } else { return true } }
        let q = ReviewQueue(fsrs: fsrs, now: now)
        let remaining = newPerDay - q.newIntroducedToday(states)
        return q.build(cards: pool, states: states, newLimit: remaining, buried: buriedTodayIDs(at: now), allowsNew: { [library] card in
            if case .course = scope { return true }
            return library.manifest.course(card.courseID)?.term == term
        })
    }

    func freeStudyQueue(scope: ReviewScope, filter: FreeStudyFilter, shuffled: Bool = false) -> [Card] {
        FreeStudyBuilder.build(cards: cards, states: states, scope: scope, filter: filter, shuffled: shuffled)
    }

    func counts(scope: ReviewScope, now: Date = Date()) -> ReviewQueue.Counts {
        guard let library else { return .init() }
        let term = library.currentTerm
        let pool = cards.filter { if case .course(let id) = scope { return $0.courseID == id } else { return true } }
        let q = ReviewQueue(fsrs: fsrs, now: now)
        return q.counts(cards: pool, states: states, newLimit: newPerDay - q.newIntroducedToday(states), buried: buriedTodayIDs(at: now), allowsNew: { [library] card in
            if case .course = scope { return true }
            return library.manifest.course(card.courseID)?.term == term
        })
    }

    func nextDue(now: Date = Date()) -> Date? {
        ReviewQueue(fsrs: fsrs, now: now).nextDue(cards: cards, states: states)
    }

    /// Grades a card: appends one line to this install's log and updates the derived state in O(1).
    @discardableResult
    func grade(_ card: Card, rating: Rating, ms: Int, session: UUID, at now: Date = Date()) async -> ReviewEntry {
        let phase = state(of: card).phase
        let kind: ReviewKind
        switch phase {
        case .new, .learning: kind = .learn
        case .review: kind = .review
        case .relearning: kind = .relearn
        }
        let entry = ReviewEntry(card: card.id, t: now, rating: rating, ms: ms, session: session,
                                kind: kind, source: "app")
        await append(entry, cardForIncremental: card)
        return entry
    }

    func undo(_ entry: ReviewEntry) async {
        await append(.undo(of: entry), cardForIncremental: nil)
    }

    private func append(_ entry: ReviewEntry, cardForIncremental: Card?) async {
        entries.append(entry)
        // O(1) incremental update for normal chronological grades; full replay for undo or out-of-order entries.
        if let card = cardForIncremental,
           entry.kind != .undo,
           entry.kind != .cram,
           entry.t >= latestEffectiveTime,
           effectiveIDs.insert(entry.id).inserted {
            let before = states[entry.card] ?? .new
            states[entry.card] = fsrs(for: card).apply(entry, to: before)
            latestEffectiveTime = entry.t
            if entry.rating != nil {
                effectiveReviews.append(entry)
                reviewedStudyDays.insert(StudyDay.day(of: entry.t))
                streak = Stats.streak(studyDays: reviewedStudyDays)
            }
        } else {
            recompute()
        }
        guard let library, let store = library.fileStore, let url = library.reviewLogURL(for: entry.t) else { return }
        do {
            try await store.append(JSONCoding.encodeLine(entry), to: url)
        } catch {
            AppLog.shared.error("Appending review failed: \(error)")
        }
    }

    // MARK: Media

    func mediaFolder(for courseID: UUID) -> URL? {
        guard let library, let course = library.manifest.course(courseID) else { return nil }
        return library.courseFolderURL(course)?.appendingPathComponent(LibraryLayout.cardsMediaDir)
    }
}
