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
    /// v0.34: Per-card Two-Phase Exam Mastery derived state (replayed from append-only review logs).
    private(set) var masteryStates: [UUID: CardMasterySchedule] = [:]
    /// v0.34: Monotonically incremented on every card/deck/mastery mutation so open `ReviewSessionView`s sync live.
    private(set) var mutationGeneration: Int = 0
    /// v0.34: Card IDs created by the most recent AI mutation batch (for live splicing into `ReviewSessionView`).
    private(set) var lastAICreatedCardIDs: [UUID] = []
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
    /// v0.34: Global default Exam Mastery target passes and exam readiness target date (from `settings.json`).
    private(set) var defaultTargetPasses = 3
    private(set) var examTargetDate: CalendarDate? = nil
    /// Number of review `.jsonl` files that could not be read (e.g. evicted/offline in iCloud) during the last load.
    private(set) var unreadableReviewFileCount = 0
    @ObservationIgnored private var schedulers: [UUID: DeckScheduler] = [:]
    @ObservationIgnored private var deckFiles: [UUID: DeckFile] = [:]
    /// Courses whose existing/evicted `cards.json` failed to read during `load`: never overwrite them on disk.
    @ObservationIgnored private var unreadableDecks: Set<UUID> = []
    @ObservationIgnored private var reviewedStudyDays: Set<CalendarDate> = []
    @ObservationIgnored private var effectiveIDs: Set<UUID> = []
    @ObservationIgnored private var latestEffectiveTime: Date = .distantPast
    @ObservationIgnored private var reviewsHydrated = false
    @ObservationIgnored private var cachedEntryCount = 0
    @ObservationIgnored private var hydrateReviewsTask: Task<Void, Never>?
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
        hydrateReviewsTask?.cancel()
        hydrateReviewsTask = nil
        reviewsHydrated = false
        guard let store = library.fileStore else { return }
        if let resolvedSettings = try? await store.readLibrarySettings() {
            let settings = resolvedSettings.value
            newPerDay = settings.newCardsPerDay
            desiredRetention = settings.desiredRetention
            defaultTargetPasses = settings.defaultTargetPasses
            examTargetDate = settings.examTargetDate
        }
        var all: [Card] = []
        var needsOrderWrite: [UUID] = []
        deckFiles = [:]
        schedulers = [:]
        unreadableDecks = []
        for course in library.manifest.courses {
            guard let url = library.deckURL(course) else { continue }
            var deck: DeckFile
            let exists = await store.existsOrEvicted(url)
            let hasConflicts = await store.hasConflictCopies(for: url)
            if exists || hasConflicts {
                do {
                    let resolved = try await store.readDeckFile(at: url, courseID: course.id)
                    deck = resolved.value
                    if resolved.mergedConflictCount > 0 {
                        AppLog.shared.info("Merged \(resolved.mergedConflictCount) iCloud conflict copy(ies) for \(course.name) cards.json")
                    }
                } catch {
                    AppLog.shared.error("Couldn't read deck for \(course.name) (refusing to overwrite): \(error.localizedDescription)")
                    unreadableDecks.insert(course.id)
                    continue
                }
            } else {
                deck = DeckFile(courseID: course.id, cards: [])
            }
            for i in deck.cards.indices where deck.cards[i].courseID != course.id { deck.cards[i].courseID = course.id }
            if CourseOrder.backfill(&deck.cards) { needsOrderWrite.append(course.id) }
            deckFiles[course.id] = deck
            schedulers[course.id] = deck.scheduler
            all += deck.cards
        }
        cards = all
        // Persist freshly backfilled course numbers once so they stay stable across launches.
        for id in needsOrderWrite { await writeDeck(id) }
        buried.prune()
        saveBuried()

        // Keep local FTS5 search index up to date off @MainActor so loading never stalls the UI.
        if let cache = library.indexCache {
            let liveCards = all.filter { !$0.isDeleted }
            Task.detached(priority: .utility) {
                let searchItems = liveCards.map { LocalIndexCache.searchItem(for: $0) }
                cache.replaceSearchEntries(searchItems, forEntityType: .card)
            }
        }

        let watermark = await currentReviewWatermark(store: store)
        if let watermark, let cache = library.indexCache, let snapshot = cache.loadFSRSSnapshot(matchingWatermark: watermark) {
            // Instant cache hit: schedules & streak are ready in <10ms without reading every .jsonl log.
            states = snapshot.states
            masteryStates = snapshot.masteryStates
            reviewedStudyDays = snapshot.reviewedStudyDays
            latestEffectiveTime = snapshot.latestEffectiveTime
            cachedEntryCount = snapshot.entryCount
            streak = Stats.streak(studyDays: reviewedStudyDays)
            entries = []
            effectiveReviews = []
            effectiveIDs = []
            loaded = true
            hydrateReviewsTask = Task(priority: .utility) { [weak self] in
                await self?.hydrateFullReviewEntries(store: store)
            }
            return
        }

        await loadReviews(store, watermark: watermark)
        loaded = true
    }

    /// Ensures full `entries` and `effectiveReviews` are loaded from disk (e.g. before `StatsView`, `undo`, or retention changes).
    func ensureReviewsLoaded() async {
        if reviewsHydrated { return }
        if let task = hydrateReviewsTask {
            await task.value
            if reviewsHydrated { return }
        }
        guard let store = library?.fileStore else { return }
        await loadReviews(store, watermark: nil)
    }

    private func hydrateFullReviewEntries(store: FileStore) async {
        let result = await readAllReviewEntries(store)
        guard !Task.isCancelled else { return }
        unreadableReviewFileCount = result.unreadableCount
        if result.unreadableCount > 0 {
            AppLog.shared.error("Review history is incomplete: \(result.unreadableCount) review log file(s) could not be read.")
        }
        // Merge any entries graded in-memory while background hydration was running.
        let pending = entries
        var merged = result.entries
        if !pending.isEmpty {
            let existingIDs = Set(result.entries.map(\.id))
            for e in pending where !existingIDs.contains(e.id) {
                merged.append(e)
            }
        }
        entries = merged
        reviewsHydrated = true
        recompute()
    }

    private func loadReviews(_ store: FileStore, watermark: String?) async {
        let result = await readAllReviewEntries(store)
        entries = result.entries
        unreadableReviewFileCount = result.unreadableCount
        reviewsHydrated = true
        recompute()
        guard result.unreadableCount == 0 else {
            AppLog.shared.error("Skipping FSRS cache persistence because \(result.unreadableCount) review log file(s) could not be read.")
            return
        }
        let wm: String?
        if let watermark {
            wm = watermark
        } else {
            wm = await currentReviewWatermark(store: store)
        }
        persistFSRSSnapshot(watermark: wm)
    }

    private struct ReviewReadResult {
        var entries: [ReviewEntry]
        var unreadableCount: Int
    }

    private func readAllReviewEntries(_ store: FileStore) async -> ReviewReadResult {
        var all: [ReviewEntry] = []
        var unreadable = 0
        let root = store.url(LibraryLayout.reviewsDir)
        let dirs: [URL]
        do {
            dirs = try await store.listDirectory(root)
        } catch {
            AppLog.shared.error("Couldn't list Reviews directory: \(error.localizedDescription)")
            return ReviewReadResult(entries: [], unreadableCount: 1)
        }
        for dir in dirs where await store.isDirectory(dir) {
            let files: [URL]
            do {
                files = try await store.listDirectory(dir)
            } catch {
                unreadable += 1
                AppLog.shared.error("Couldn't list review folder \(dir.lastPathComponent): \(error.localizedDescription)")
                continue
            }
            for file in files where file.pathExtension == "jsonl" {
                do {
                    let data = try await store.readData(at: file)
                    all += JSONCoding.decodeLines(ReviewEntry.self, from: data)
                } catch {
                    unreadable += 1
                    AppLog.shared.error("Couldn't read review log \(store.relativePath(of: file)): \(error.localizedDescription)")
                }
            }
        }
        return ReviewReadResult(entries: all, unreadableCount: unreadable)
    }

    private func currentReviewWatermark(store: FileStore) async -> String? {
        var stamps: [ReviewFileStamp] = []
        let root = store.url(LibraryLayout.reviewsDir)
        guard let dirs = try? await store.listDirectory(root) else { return nil }
        for dir in dirs where await store.isDirectory(dir) {
            guard let files = try? await store.listDirectory(dir) else { return nil }
            for file in files where file.pathExtension == "jsonl" {
                guard let stamp = await store.fileStamp(file) else {
                    // Evicted or unreadable .jsonl file: watermark would be incomplete, so bypass/skip cache.
                    return nil
                }
                stamps.append(ReviewFileStamp(
                    relativePath: store.relativePath(of: file),
                    size: stamp.size,
                    mtimeMillis: Int64((stamp.mtime.timeIntervalSince1970 * 1000).rounded())
                ))
            }
        }
        let courseEpochs: [UUID: Int] = deckFiles.mapValues { max(1, $0.mastery?.epoch ?? 1) }
        return LocalIndexCache.computeReviewWatermark(
            files: stamps,
            desiredRetention: desiredRetention,
            schedulers: schedulers,
            courseEpochs: courseEpochs
        )
    }

    private func persistFSRSSnapshot(watermark: String?) {
        guard unreadableReviewFileCount == 0, let watermark, let cache = library?.indexCache else {
            if unreadableReviewFileCount > 0 {
                AppLog.shared.error("Refusing to persist incomplete FSRS snapshot (\(unreadableReviewFileCount) unreadable review log(s)).")
            }
            return
        }
        cachedEntryCount = entries.count
        cache.saveFSRSSnapshot(CachedFSRSSnapshot(
            watermark: watermark,
            states: states,
            masteryStates: masteryStates,
            reviewedStudyDays: reviewedStudyDays,
            latestEffectiveTime: latestEffectiveTime,
            entryCount: entries.count
        ))
    }

    private func recompute() {
        let courseOf = Dictionary(cards.map { ($0.id, $0.courseID) }, uniquingKeysWith: { a, _ in a })
        let base = fsrs
        let deckParams = schedulers
        let retention = desiredRetention
        let epochs = deckFiles.mapValues { max(1, $0.mastery?.epoch ?? 1) }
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
        masteryStates = ExamMastery.replay(entries, courseEpochOfCard: { cardID in
            guard let course = courseOf[cardID] else { return 1 }
            return epochs[course] ?? 1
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
            guard !card.isDeleted, card.starred else { return false }
            if case .course(let id) = scope { return card.courseID == id }
            return true
        }.count
    }

    func strugglingCount(scope: ReviewScope) -> Int {
        cards.filter { card in
            guard !card.isDeleted && !card.isFullCourseOnly else { return false }
            if case .course(let id) = scope, card.courseID != id { return false }
            return FreeStudyBuilder.isStruggling(states[card.id] ?? .new)
        }.count
    }

    func bookworkCount(scope: ReviewScope) -> Int {
        cards.filter { card in
            guard !card.isDeleted && !card.isFullCourseOnly, card.isBookwork else { return false }
            if case .course(let id) = scope { return card.courseID == id }
            return true
        }.count
    }

    func ridersCount(scope: ReviewScope) -> Int {
        cards.filter { card in
            guard !card.isDeleted && !card.isFullCourseOnly, card.isRiderOrPractice else { return false }
            if case .course(let id) = scope { return card.courseID == id }
            return true
        }.count
    }

    // MARK: Settings (A23 & v0.34 Exam Mastery Goals)

    func currentSettings() -> LibrarySettings {
        LibrarySettings(
            newCardsPerDay: newPerDay,
            desiredRetention: desiredRetention,
            defaultTargetPasses: defaultTargetPasses,
            examTargetDate: examTargetDate
        )
    }

    func updateSettings(newCardsPerDay: Int, desiredRetention: Double) async {
        let clampedNew = min(max(newCardsPerDay, 0), 200)
        let clampedRetention = min(max(desiredRetention, 0.80), 0.97)
        let retentionChanged = abs(self.desiredRetention - clampedRetention) > 0.0001
        self.newPerDay = clampedNew
        self.desiredRetention = clampedRetention
        if retentionChanged {
            await ensureReviewsLoaded()
            recompute()
            if let store = library?.fileStore {
                let wm = await currentReviewWatermark(store: store)
                persistFSRSSnapshot(watermark: wm)
            }
        }
        guard let library, let store = library.fileStore else { return }
        var settings = (try? await store.readLibrarySettings().value) ?? LibrarySettings()
        settings.newCardsPerDay = clampedNew
        settings.desiredRetention = clampedRetention
        settings.updatedAt = Date()
        do {
            _ = try await store.writeLibrarySettings(settings)
        } catch {
            AppLog.shared.error("Saving flashcard settings failed: \(error)")
        }
    }

    func updateGlobalExamGoal(defaultTargetPasses: Int, examTargetDate: CalendarDate?, now: Date = Date()) async {
        let clampedPasses = min(max(defaultTargetPasses, 1), 20)
        self.defaultTargetPasses = clampedPasses
        self.examTargetDate = examTargetDate
        bumpMutationGeneration()
        guard let library, let store = library.fileStore else { return }
        var settings = (try? await store.readLibrarySettings().value) ?? LibrarySettings()
        settings.defaultTargetPasses = clampedPasses
        settings.examTargetDate = examTargetDate
        settings.updatedAt = now
        do {
            _ = try await store.writeLibrarySettings(settings)
        } catch {
            AppLog.shared.error("Saving global exam mastery settings failed: \(error)")
        }
    }

    // MARK: Mutation Tracking (v0.34 Live Review Sync)

    func bumpMutationGeneration(createdCardIDs: [UUID]? = nil) {
        if let createdCardIDs {
            lastAICreatedCardIDs = createdCardIDs
        }
        mutationGeneration += 1
    }

    func recordAICreatedCardIDs(_ ids: [UUID]) {
        lastAICreatedCardIDs = ids
    }

    // MARK: Two-Phase Exam Mastery (v0.34)

    func masteryConfig(for courseID: UUID) -> CourseMasteryConfig {
        _ = mutationGeneration
        return deckFiles[courseID]?.mastery ?? CourseMasteryConfig()
    }

    func scheduledSpotRepeatCount(on day: CalendarDate, calendar: Calendar = .current) -> Int {
        _ = mutationGeneration
        var configs: [UUID: CourseMasteryConfig] = [:]
        for (cid, deck) in deckFiles {
            if let m = deck.mastery { configs[cid] = m }
        }
        return ExamMastery.scheduledSpotRepeatCount(
            on: day,
            cards: cards,
            masteryStates: masteryStates,
            fsrsStates: states,
            masteryConfigs: configs,
            calendar: calendar
        )
    }

    func masteryState(of card: Card) -> CardMasterySchedule {
        masteryStates[card.id] ?? .empty
    }

    func courseMasterySummary(for courseID: UUID, now: Date = Date()) -> CourseMasterySummary {
        let config = masteryConfig(for: courseID)
        let courseExamDate = library?.manifest.course(courseID)?.examDate
        return ExamMastery.evaluate(
            courseID: courseID,
            cards: cards,
            masteryStates: masteryStates,
            fsrsStates: states,
            config: config,
            courseExamDate: courseExamDate,
            settings: currentSettings(),
            buried: buriedTodayIDs(at: now),
            now: now
        )
    }

    func allCoursesMasterySummaries(now: Date = Date()) -> [CourseMasterySummary] {
        guard let courses = library?.manifest.courses else { return [] }
        return courses.filter { !$0.archived }.map { courseMasterySummary(for: $0.id, now: now) }
    }

    func todayMasteryQueue(scope: ReviewScope, now: Date = Date()) -> [Card] {
        switch scope {
        case .course(let id):
            return courseMasterySummary(for: id, now: now).todayQueue
        case .all:
            let summaries = allCoursesMasterySummaries(now: now)
            return summaries.flatMap(\.todayQueue)
        }
    }

    func spotRepeatQueue(scope: ReviewScope, now: Date = Date()) -> [Card] {
        let buriedIDs = buriedTodayIDs(at: now)
        switch scope {
        case .course(let id):
            return courseMasterySummary(for: id, now: now).dueSpotRepeat.filter { !buriedIDs.contains($0.id) }
        case .all:
            return allCoursesMasterySummaries(now: now).flatMap { $0.dueSpotRepeat.filter { !buriedIDs.contains($0.id) } }
        }
    }

    func continuePassQueue(courseID: UUID, count: Int = 10, now: Date = Date()) -> [Card] {
        let summary = courseMasterySummary(for: courseID, now: now)
        return ExamMastery.continuePassQueue(from: summary, buried: buriedTodayIDs(at: now), count: count)
    }

    func initialisationQueue(courseID: UUID) -> [Card] {
        ExamMastery.initialisationQueue(cards: cards, courseID: courseID, config: masteryConfig(for: courseID))
    }

    func setInitResumeCard(_ cardID: UUID?, for courseID: UUID) async {
        await updateCourseMasteryConfig(courseID) { config in
            config.initResumeCardID = cardID
        }
    }

    /// 1-tap bootstrap for an existing course deck into Phase 2 Active.
    func bootstrapCourse(
        _ courseID: UUID,
        preset: BootstrapPreset = .activeToMainPausedToFullCourse,
        targetPasses: Int? = nil,
        targetDate: CalendarDate? = nil,
        startPass: Int = 1,
        now: Date = Date()
    ) async {
        let existing = deckFiles[courseID]?.mastery
        let (updatedCards, config) = ExamMastery.bootstrapCards(
            cards,
            courseID: courseID,
            preset: preset,
            targetPasses: targetPasses,
            targetDate: targetDate,
            startPass: startPass,
            existingConfig: existing,
            now: now
        )
        var deck = deckFiles[courseID] ?? DeckFile(courseID: courseID, cards: [])
        deck.mastery = config
        deckFiles[courseID] = deck
        if !updatedCards.isEmpty {
            await saveMany(updatedCards)
        } else {
            await writeDeck(courseID)
        }
    }

    /// Updates a course's `CourseMasteryConfig` in `cards.json`, recomputing mastery states if `epoch` changed.
    func updateCourseMasteryConfig(_ courseID: UUID, now: Date = Date(), mutate: (inout CourseMasteryConfig) -> Void) async {
        var deck = deckFiles[courseID] ?? DeckFile(courseID: courseID, cards: [])
        var config = deck.mastery ?? CourseMasteryConfig()
        let oldEpoch = config.epoch
        mutate(&config)
        config.currentPass = max(1, config.currentPass)
        config.epoch = max(1, config.epoch)
        config.updatedAt = now
        deck.mastery = config
        deckFiles[courseID] = deck
        await writeDeck(courseID)
        if config.epoch != oldEpoch {
            await ensureReviewsLoaded()
            recompute()
            if let store = library?.fileStore {
                let wm = await currentReviewWatermark(store: store)
                persistFSRSSnapshot(watermark: wm)
            }
            bumpMutationGeneration()
        }
    }

    func updateCourseGoal(
        _ courseID: UUID,
        targetPasses: Int?,
        targetDate: CalendarDate?,
        currentPass: Int? = nil,
        markInitialised: Bool? = nil,
        resetPasses: Bool = false,
        now: Date = Date()
    ) async {
        await updateCourseMasteryConfig(courseID, now: now) { config in
            if let targetPasses { config.targetPasses = min(max(targetPasses, 1), 20) }
            if let targetDate { config.targetDate = targetDate }
            if let markInitialised {
                config.initialisedAt = markInitialised ? (config.initialisedAt ?? now) : nil
            }
            if resetPasses {
                config.epoch += 1
                config.currentPass = max(1, currentPass ?? 1)
            } else if let currentPass {
                config.currentPass = max(1, currentPass)
            }
        }
        if resetPasses {
            unburyAll(in: courseID)
        }
    }

    func setPoolTier(_ tier: CardPoolTier, for card: Card, now: Date = Date()) async {
        var updated = card
        updated.setPoolTier(tier, now: now)
        await save(updated)
    }

    func setPoolTier(_ tier: CardPoolTier, for cardIDs: [UUID], now: Date = Date()) async {
        let idSet = Set(cardIDs)
        var changed: [Card] = []
        for card in cards where idSet.contains(card.id) && !card.isDeleted {
            var updated = card
            updated.setPoolTier(tier, now: now)
            changed.append(updated)
        }
        if !changed.isEmpty {
            await saveMany(changed)
        }
    }

    /// Marks `card` as "Good until next pass" using frontier-aware `targetPass` when `pass == nil`.
    @discardableResult
    func clearCardForPass(
        _ card: Card,
        pass: Int? = nil,
        ms: Int,
        session: UUID?,
        reflips: Int = 0,
        source: String = "app",
        at now: Date = Date()
    ) async -> ReviewEntry {
        let summary = courseMasterySummary(for: card.courseID, now: now)
        let config = masteryConfig(for: card.courseID)
        let resolvedPass = pass ?? ExamMastery.targetPassForClearance(
            card: card,
            schedule: masteryState(of: card),
            currentPass: summary.currentPass,
            frontierOrder: summary.frontierOrder,
            dailyPassTarget: summary.dailyPassTarget
        )
        let entry = ExamMastery.clearPassEntry(
            cardID: card.id,
            epoch: config.epoch,
            pass: resolvedPass,
            ms: ms,
            session: session,
            reflips: reflips,
            source: source,
            at: now
        )
        await append(entry, cardForIncremental: card)
        await autoRolloverIfNeeded(courseID: card.courseID, at: now)
        return entry
    }

    @discardableResult
    func unclearCardForPass(
        _ card: Card,
        pass: Int? = nil,
        source: String = "app",
        at now: Date = Date()
    ) async -> ReviewEntry {
        let config = masteryConfig(for: card.courseID)
        let targetPass = pass ?? config.currentPass
        let entry = ExamMastery.unclearPassEntry(
            cardID: card.id,
            epoch: config.epoch,
            pass: targetPass,
            source: source,
            at: now
        )
        await append(entry, cardForIncremental: card)
        return entry
    }

    @discardableResult
    func scheduleSpotRepeat(
        _ card: Card,
        days: Int,
        ms: Int,
        session: UUID?,
        reflips: Int = 0,
        source: String = "app",
        at now: Date = Date()
    ) async -> ReviewEntry {
        let clampedDays = max(1, days)
        let dueDay = StudyDay.day(of: now).adding(days: clampedDays)
        return await scheduleSpotRepeat(
            card,
            dueDay: dueDay,
            intervalDays: clampedDays,
            ms: ms,
            session: session,
            reflips: reflips,
            source: source,
            at: now
        )
    }

    @discardableResult
    func scheduleSpotRepeat(
        _ card: Card,
        dueDay: CalendarDate,
        intervalDays: Int? = nil,
        ms: Int = 0,
        session: UUID? = nil,
        reflips: Int = 0,
        source: String = "app",
        at now: Date = Date()
    ) async -> ReviewEntry {
        let config = masteryConfig(for: card.courseID)
        let summary = courseMasterySummary(for: card.courseID, now: now)
        let entry = ExamMastery.spotRepeatEntry(
            cardID: card.id,
            epoch: config.epoch,
            pass: summary.currentPass,
            intervalDays: intervalDays,
            dueDay: dueDay,
            ms: ms,
            session: session,
            reflips: reflips,
            source: source,
            at: now
        )
        await append(entry, cardForIncremental: card)
        await autoRolloverIfNeeded(courseID: card.courseID, at: now)
        return entry
    }

    @discardableResult
    func clearSpotRepeat(
        _ card: Card,
        source: String = "app",
        at now: Date = Date()
    ) async -> ReviewEntry {
        let config = masteryConfig(for: card.courseID)
        let entry = ExamMastery.clearSpotRepeatEntry(
            cardID: card.id,
            epoch: config.epoch,
            source: source,
            at: now
        )
        await append(entry, cardForIncremental: card)
        return entry
    }

    private func autoRolloverIfNeeded(courseID: UUID, at now: Date) async {
        let config = masteryConfig(for: courseID)
        let courseCards = cards.filter { $0.courseID == courseID }
        guard let nextPass = ExamMastery.shouldRolloverPass(
            config: config,
            cards: courseCards,
            masteryStates: masteryStates,
            fsrsStates: states,
            settings: currentSettings(),
            now: now
        ) else { return }
        await updateCourseMasteryConfig(courseID, now: now) { cfg in
            cfg.currentPass = nextPass
        }
    }

    // MARK: Editing

    func save(_ card: Card) async {
        var card = card
        card.updatedAt = Date()
        if card.courseOrder == nil {
            var one = [card]
            CourseOrder.assign(&one, after: cards)
            card = one[0]
        }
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
        var newCards = newCards
        CourseOrder.assign(&newCards, after: cards)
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
        for course in courses { await writeDeck(course, excludingCardIDs: ids) }
    }

    /// Deleted cards still within their 60 days.
    var recentlyDeletedCards: [Card] { CardTrash.recentlyDeleted(cards) }

    private func writeDeck(_ courseID: UUID, excludingCardIDs: Set<UUID> = []) async {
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
        do {
            let resolved = try await store.writeDeckFile(deck, to: url, excludingCardIDs: excludingCardIDs)
            var mergedDeck = resolved.value
            for i in mergedDeck.cards.indices where mergedDeck.cards[i].courseID != courseID {
                mergedDeck.cards[i].courseID = courseID
            }
            deckFiles[courseID] = mergedDeck
            if resolved.mergedConflictCount > 0 {
                AppLog.shared.info("Merged \(resolved.mergedConflictCount) iCloud conflict copy(ies) while saving \(course.name) cards.json")
            }
            // Keep in-memory cards aligned with any remote additions merged in before write.
            let otherCourses = cards.filter { $0.courseID != courseID }
            cards = otherCourses + mergedDeck.cards
            bumpMutationGeneration()
            if let cache = library.indexCache {
                let liveCards = mergedDeck.cards.filter { !$0.isDeleted }
                Task.detached(priority: .utility) {
                    let items = liveCards.map { LocalIndexCache.searchItem(for: $0) }
                    cache.replaceSearchEntries(items, forEntityType: .card, courseID: courseID)
                }
            }
        } catch {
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
        bumpMutationGeneration()
    }

    func unbury(_ cardIDs: Set<UUID>) {
        guard !cardIDs.isEmpty else { return }
        for id in cardIDs {
            buried.unbury(id)
        }
        saveBuried()
        bumpMutationGeneration()
    }

    func unburyAll(in courseID: UUID) {
        let ids = Set(cards.filter { $0.courseID == courseID }.map(\.id))
        unbury(ids)
    }

    /// Clears all stale `cards.buriedToday` entries from UserDefaults.
    func clearAllBuried() {
        buried = BuriedCards()
        saveBuried()
        bumpMutationGeneration()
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

    func freeStudyQueue(scope: ReviewScope, filter: FreeStudyFilter, shuffled: Bool = false, inOrder: Bool? = nil) -> [Card] {
        FreeStudyBuilder.build(cards: cards, states: states, scope: scope, filter: filter, shuffled: shuffled, inOrder: inOrder)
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
    func grade(_ card: Card, rating: Rating, ms: Int, session: UUID, reflips: Int = 0, at now: Date = Date()) async -> ReviewEntry {
        let phase = state(of: card).phase
        let kind: ReviewKind
        switch phase {
        case .new, .learning: kind = .learn
        case .review: kind = .review
        case .relearning: kind = .relearn
        }
        let entry = ReviewEntry(card: card.id, t: now, rating: rating, ms: ms, session: session,
                                kind: kind, source: "app", reflips: reflips)
        await append(entry, cardForIncremental: card)
        return entry
    }

    // MARK: Antigravity deck assistant (v0.27): applied only after the owner approves a previewed proposal

    /// Applies an approved `proposed_schedule`. Never changes FSRS stability/difficulty and never deletes anything.
    @discardableResult
    func applyDeckSchedule(_ actions: [VPSScheduleAction], now: Date = Date()) async -> DeckAssistant.ScheduleOutcome {
        let outcome = DeckAssistant.applySchedule(actions, cards: cards, states: states, now: now)
        if !outcome.updatedCards.isEmpty { await saveMany(outcome.updatedCards) }
        for entry in outcome.entries {
            if let card = cards.first(where: { $0.id == entry.card }) {
                await append(entry, cardForIncremental: card)
            }
        }
        return outcome
    }

    /// Applies approved `proposed_edits` (old text is kept as a card revision; review history is untouched). Returns how many cards changed.
    @discardableResult
    func applyDeckEdits(_ edits: [VPSProposedEdit], now: Date = Date()) async -> Int {
        var changed: [Card] = []
        for edit in edits {
            guard let current = cards.first(where: { $0.id.uuidString.lowercased() == edit.cardID.lowercased() }),
                  let updated = DeckAssistant.applyEdit(edit, to: changed.first(where: { $0.id == current.id }) ?? current, now: now) else { continue }
            changed.removeAll { $0.id == updated.id }
            changed.append(updated)
        }
        if !changed.isEmpty { await saveMany(changed) }
        return changed.count
    }

    /// Adds approved new cards at their requested slots and renumbers the deck 1…N. Existing cards only get a new number.
    func addPlacedCards(_ placed: [CourseOrder.Placement], courseID: UUID) async {
        guard !placed.isEmpty else { return }
        await saveMany(CourseOrder.insert(placed, into: cards, courseID: courseID))
    }

    /// Applies an approved `proposed_reorder`. Returns how many cards changed number. Review history is never touched.
    @discardableResult
    func applyDeckReorder(_ reorder: VPSProposedReorder) async -> Int {
        let changed = DeckAssistant.applyReorder(reorder, cards: cards)
        if !changed.isEmpty { await saveMany(changed) }
        return changed.count
    }

    /// Resumes every paused card in `courseID` (nil = all courses).
    @discardableResult
    func resumePausedCards(in courseID: UUID?) async -> Int {
        let paused = DeckAssistant.pausedCards(cards(in: courseID)).map { card -> Card in var c = card; c.suspended = false; return c }
        if !paused.isEmpty { await saveMany(paused) }
        return paused.count
    }

    func undo(_ entry: ReviewEntry) async {
        await ensureReviewsLoaded()
        await append(.undo(of: entry), cardForIncremental: nil)
    }

    func appendReviewEntry(_ entry: ReviewEntry, cardForIncremental: Card? = nil) async {
        await append(entry, cardForIncremental: cardForIncremental)
    }

    private func append(_ entry: ReviewEntry, cardForIncremental: Card?) async {
        var didIncremental = false
        entries.append(entry)
        cachedEntryCount += 1
        // O(1) incremental update for normal chronological grades; full replay for undo or out-of-order entries.
        if let card = cardForIncremental,
           entry.kind != .undo,
           entry.kind != .cram,
           entry.t >= latestEffectiveTime,
           effectiveIDs.insert(entry.id).inserted {
            let before = states[entry.card] ?? .new
            states[entry.card] = fsrs(for: card).apply(entry, to: before)
            if entry.kind == .mastery {
                let epoch = max(1, deckFiles[card.courseID]?.mastery?.epoch ?? 1)
                let beforeMastery = masteryStates[entry.card] ?? .empty
                masteryStates[entry.card] = ExamMastery.apply(entry, to: beforeMastery, courseEpoch: epoch)
            }
            latestEffectiveTime = entry.t
            if entry.rating != nil {
                effectiveReviews.append(entry)
                reviewedStudyDays.insert(StudyDay.day(of: entry.t))
                streak = Stats.streak(studyDays: reviewedStudyDays)
            }
            didIncremental = true
        } else {
            await ensureReviewsLoaded()
            recompute()
        }
        bumpMutationGeneration()
        guard let library, let store = library.fileStore, let url = library.reviewLogURL(for: entry.t) else { return }
        do {
            try await store.append(JSONCoding.encodeLine(entry), to: url)
            if unreadableReviewFileCount == 0, let wm = await currentReviewWatermark(store: store) {
                if didIncremental, let updated = states[entry.card] {
                    library.indexCache?.updateFSRSCard(
                        entry.card,
                        schedule: updated,
                        mastery: masteryStates[entry.card],
                        reviewedStudyDays: reviewedStudyDays,
                        latestEffectiveTime: latestEffectiveTime,
                        entryCount: reviewsHydrated ? entries.count : cachedEntryCount,
                        watermark: wm
                    )
                } else {
                    persistFSRSSnapshot(watermark: wm)
                }
            }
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
