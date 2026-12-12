import Foundation
import Observation

/// Manages `schedule.json` at the root of the library folder: imported `.ics` / `.ical` lectures,
/// subscribed `.ical` URLs, supervisions, exams, and planned study blocks.
///
/// iCloud safety: never overwrites an existing or evicted (`.schedule.json.icloud`) file
/// that failed to read; merges any iCloud conflict copies before trashing them.
@MainActor
@Observable
final class ScheduleStore {
    private(set) var events: [ScheduleEvent] = []
    private(set) var icalURLs: [String] = []
    private(set) var loaded = false
    private(set) var isRefreshingICal = false
    private(set) var isSyncingSupervisions = false
    private(set) var lastSupervisionsSyncAt: Date?
    private(set) var cachedSupervisionsFeedURL: URL?
    /// Instant ~1s Google Calendar push status & last push result (`GET /v1/calendar/gcal-status`, `POST /v1/calendar/gcal-sync`).
    private(set) var gcalStatus: VPSGoogleCalendarStatus?
    private(set) var isCheckingGCalStatus = false
    private(set) var isPushingGCal = false
    private(set) var lastGCalSyncSummary: String?
    private(set) var lastGCalSyncAt: Date?
    var lastError: String?
    var lastImportSummary: ICSImportSummary?
    var supervisionsSyncError: String?
    var gcalSyncError: String?

    @ObservationIgnored private weak var library: LibraryStore?
    @ObservationIgnored private var unreadableSchedule = false
    @ObservationIgnored private var backgroundSyncTask: Task<Void, Never>?

    // MARK: Loading & Persistence

    func load(from library: LibraryStore) async {
        self.library = library
        guard let store = library.fileStore else { return }
        let url = store.url(LibraryLayout.scheduleFile)
        unreadableSchedule = false
        lastError = nil

        var file: ScheduleStoreFile
        if await store.existsOrEvicted(url) {
            do {
                file = try await store.readJSON(ScheduleStoreFile.self, at: url)
            } catch {
                AppLog.shared.error("Couldn't read schedule.json (refusing to overwrite): \(error.localizedDescription)")
                unreadableSchedule = true
                lastError = "Couldn't read schedule.json from iCloud yet. Wait a moment and try reloading."
                loaded = true
                return
            }
        } else {
            file = ScheduleStoreFile()
        }

        // Merge any iCloud conflict copies (e.g. "schedule (1).json", "schedule 2.json"), then trash the copy.
        var mergedConflict = false
        let rootItems = (try? await store.listDirectory(store.root)) ?? []
        for item in rootItems where DeckMerge.isConflictCopy(fileName: item.lastPathComponent, of: LibraryLayout.scheduleFile) {
            if let other = try? await store.readJSON(ScheduleStoreFile.self, at: item) {
                file = ScheduleMerge.merge(file, other)
                try? await store.moveToTrash(item)
                mergedConflict = true
            }
        }

        events = ScheduleMerge.sortEvents(file.events)
        icalURLs = file.icalURLs
        loaded = true
        if mergedConflict {
            await persist()
        }
    }

    func reload() async {
        guard let library else { return }
        await load(from: library)
    }

    private func persist() async {
        guard let store = library?.fileStore else { return }
        let url = store.url(LibraryLayout.scheduleFile)

        if unreadableSchedule {
            AppLog.shared.error("Refusing to overwrite schedule.json: existing file failed to read")
            lastError = "Schedule changes weren't saved because schedule.json couldn't be read from iCloud."
            return
        }
        if !loaded, await store.existsOrEvicted(url) {
            AppLog.shared.error("Refusing to overwrite schedule.json before it has loaded")
            return
        }

        let payload = ScheduleStoreFile(
            version: ScheduleStoreFile.currentVersion,
            events: ScheduleMerge.sortEvents(events),
            icalURLs: icalURLs,
            updatedAt: Date()
        )
        do {
            try await store.writeJSON(payload, to: url)
            lastError = nil
        } catch {
            AppLog.shared.error("Saving schedule.json failed: \(error.localizedDescription)")
            lastError = "Couldn't save schedule: \(error.localizedDescription)"
        }
    }

    // MARK: CRUD

    func add(_ event: ScheduleEvent) async {
        events.append(event)
        events = ScheduleMerge.sortEvents(events)
        await persist()
        if event.kind == .supervision {
            scheduleSupervisionsSyncInBackground()
        }
    }

    func update(_ event: ScheduleEvent) async {
        let wasSupervision = events.first(where: { $0.id == event.id })?.kind == .supervision
        if let index = events.firstIndex(where: { $0.id == event.id }) {
            events[index] = event
        } else {
            events.append(event)
        }
        events = ScheduleMerge.sortEvents(events)
        await persist()
        if event.kind == .supervision || wasSupervision {
            scheduleSupervisionsSyncInBackground()
        }
    }

    func delete(_ event: ScheduleEvent) async {
        events.removeAll { $0.id == event.id }
        await persist()
        if event.kind == .supervision {
            scheduleSupervisionsSyncInBackground()
        }
    }

    func deleteImportedLectures() async {
        events.removeAll { $0.isImported && $0.kind == .lecture }
        await persist()
    }

    // MARK: Estimated Tripos Exam Dates

    /// Adds estimated Cambridge Tripos Papers 1–4 for `part` and `examYear` without duplicating existing exams.
    @discardableResult
    func addEstimatedTriposExams(part: TriposPart, examYear: Int) async -> Int {
        let generated = CambridgeExamEstimator.estimatedExams(part: part, examYear: examYear)
        let merged = CambridgeExamEstimator.mergeEstimated(generated, into: events)
        events = merged.events
        await persist()
        return merged.addedCount
    }

    // MARK: Live .ical URL Subscriptions

    /// Validates, saves, and immediately fetches a new `.ical` subscription URL into `schedule.json`.
    @discardableResult
    func addICalURL(_ rawURL: String, courses: [Course]) async -> ICSImportSummary? {
        lastError = nil
        guard let normalized = ScheduleStoreFile.normalizedICalURL(rawURL) else {
            lastError = "Enter a valid https:// or webcal:// .ical calendar URL."
            return nil
        }
        if !icalURLs.contains(normalized) {
            icalURLs = ScheduleStoreFile.deduplicatedURLs(icalURLs + [normalized])
            await persist()
        }
        return await refreshICalFeeds(courses: courses)
    }

    func removeICalURL(_ urlString: String) async {
        icalURLs.removeAll { $0 == urlString }
        await persist()
    }

    /// Fetches all subscribed `.ical` URLs via direct `URLSession` (falling back to VPS `POST /v1/schedule/fetch-ical`)
    /// and idempotently merges parsed lectures into `schedule.json`.
    @discardableResult
    func refreshICalFeeds(courses: [Course]) async -> ICSImportSummary? {
        guard !icalURLs.isEmpty else {
            lastError = "Add a Cambridge timetable .ical URL first."
            return nil
        }
        guard !isRefreshingICal else { return nil }
        isRefreshingICal = true
        lastError = nil
        defer { isRefreshingICal = false }

        var allParsed: [ScheduleEvent] = []
        var failedCount = 0
        var lastFailureReason: String?

        for urlString in icalURLs {
            do {
                let data = try await fetchICalPayload(urlString: urlString)
                // Parsing a full-year Cambridge timetable (hundreds of recurring events) must not stall the main thread.
                let parsed = await Task.detached(priority: .userInitiated) {
                    ICSParser.parse(data: data, courses: courses)
                }.value
                allParsed.append(contentsOf: parsed)
            } catch {
                failedCount += 1
                lastFailureReason = error.localizedDescription
                AppLog.shared.error("Refreshing .ical feed failed: \(error.localizedDescription)")
            }
        }

        if allParsed.isEmpty {
            if failedCount > 0 {
                lastError = "Couldn't refresh calendar feed\(icalURLs.count > 1 ? "s" : ""): \(lastFailureReason ?? "network error")"
            } else {
                lastError = "No calendar events were found in the subscribed .ical feed\(icalURLs.count > 1 ? "s" : "")."
            }
            return nil
        }

        let merged = ICSParser.mergeImported(allParsed, into: events)
        events = merged.events
        lastImportSummary = merged.summary
        await persist()
        if failedCount > 0 {
            lastError = "Refreshed with \(failedCount) feed error(s): \(lastFailureReason ?? "check URL")"
        }
        AppLog.shared.info("Live .ical refresh: \(merged.summary.headline)")
        return merged.summary
    }

    private func fetchICalPayload(urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw URLError(.badURL)
        }

        // 1. Try direct URLSession fetch first.
        var directError: Error?
        do {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            req.setValue("text/calendar, text/plain, */*", forHTTPHeaderField: "Accept")
            req.setValue("MathsMaster/0.16", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: req)
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let preview = String(data: data.prefix(2048), encoding: .utf8) ?? String(data: data.prefix(2048), encoding: .isoLatin1),
               preview.uppercased().contains("BEGIN:VCALENDAR") {
                return data
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            directError = NSError(
                domain: "MathsMaster.ICal",
                code: status,
                userInfo: [NSLocalizedDescriptionKey: status > 0 ? "Calendar server returned HTTP \(status)." : "Response was not a valid .ical calendar."]
            )
        } catch {
            directError = error
        }

        // 2. Fall back to VPS proxy (`POST /v1/schedule/fetch-ical`) when configured.
        if VPSConnection.shared.isConfigured, urlString.lowercased().hasPrefix("https://") {
            let client = try VPSConnection.shared.makeClient()
            let proxyResp = try await client.fetchICal(url: urlString)
            return Data(proxyResp.ical.utf8)
        }

        throw directError ?? URLError(.cannotLoadFromNetwork)
    }

    // MARK: AI Natural-Language Supervision Manager

    /// Calls `POST /v1/schedule/apply-natural` to preview Add / Reschedule / Swap / Delete operations.
    func proposeSupervisionChanges(
        instruction: String,
        courses: [Course]
    ) async throws -> VPSScheduleApplyNaturalResponse {
        let client = try VPSConnection.shared.makeClient()
        let activeCourses = courses
            .filter { !$0.archived }
            .map { VPSScheduleCourseRef(course: $0) }
        let supervisions = events
            .filter { $0.kind == .supervision }
            .map { VPSSupervisionWireEvent(event: $0) }
        return try await client.applyNaturalSchedule(
            instruction: instruction,
            now: Date(),
            timezone: TimeZone.current.identifier,
            courses: activeCourses,
            existingSupervisions: supervisions
        )
    }

    /// Applies confirmed AI supervision operations, persists `schedule.json`, and syncs to Google Calendar feed.
    @discardableResult
    func applySupervisionChanges(
        _ operations: [VPSScheduleOperation],
        courses: [Course]
    ) async -> (added: Int, updated: Int, deleted: Int) {
        let result = ScheduleAIApplier.apply(operations: operations, to: events, courses: courses)
        events = result.events
        await persist()
        if result.added > 0 || result.updated > 0 || result.deleted > 0 {
            scheduleSupervisionsSyncInBackground()
        }
        return (result.added, result.updated, result.deleted)
    }

    // MARK: Auto-Sync Supervisions to Google Calendar (Instant Push + .ics Feed Fallback)

    /// Automatically pushes supervisions to `POST /v1/calendar/gcal-sync` (instant ~1s push, silent no-op if
    /// unconfigured or offline) AND `PUT /v1/calendar/supervisions` (`.ics` fallback) in the background.
    func scheduleSupervisionsSyncInBackground() {
        guard VPSConnection.shared.isConfigured else { return }
        backgroundSyncTask?.cancel()
        backgroundSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.syncSupervisionsNow()
            _ = await self.pushSupervisionsToGoogleCalendar(silent: true)
        }
    }

    /// Queries `GET /v1/calendar/gcal-status` to check whether instant Google Calendar push is enabled on the VPS.
    func refreshGoogleCalendarStatus() async {
        guard VPSConnection.shared.isConfigured else {
            gcalStatus = nil
            return
        }
        guard !isCheckingGCalStatus else { return }
        isCheckingGCalStatus = true
        defer { isCheckingGCalStatus = false }

        do {
            let client = try VPSConnection.shared.makeClient()
            gcalStatus = try await client.googleCalendarStatus()
        } catch {
            // Silently ignore if offline or talking to an older server without /gcal-status.
            AppLog.shared.info("Google Calendar status check skipped: \(VPSError.from(error).userMessage)")
        }
    }

    /// Calls `POST /v1/calendar/gcal-sync` to immediately reconcile supervisions into Google Calendar (~1s).
    /// When `silent == true` (background fire-and-forget), unconfigured/offline responses are silent no-ops.
    @discardableResult
    func pushSupervisionsToGoogleCalendar(silent: Bool = false) async -> VPSGoogleCalendarSyncResponse? {
        guard VPSConnection.shared.isConfigured else { return nil }
        isPushingGCal = true
        if !silent { gcalSyncError = nil }
        defer { isPushingGCal = false }

        do {
            let client = try VPSConnection.shared.makeClient()
            let wire = events
                .filter { $0.kind == .supervision }
                .map { VPSSupervisionWireEvent(event: $0) }
            let resp = try await client.syncGoogleCalendarSupervisions(wire)
            if resp.configured && resp.ok {
                lastGCalSyncSummary = resp.deltaSummary
                lastGCalSyncAt = resp.syncedAt ?? Date()
                gcalSyncError = nil
                if gcalStatus == nil || gcalStatus?.configured == false {
                    gcalStatus = VPSGoogleCalendarStatus(
                        configured: true,
                        mode: resp.mode,
                        calendarName: gcalStatus?.calendarName
                    )
                }
            } else if !resp.configured {
                gcalStatus = VPSGoogleCalendarStatus(configured: false, mode: resp.mode, calendarName: nil)
                if !silent {
                    gcalSyncError = resp.error ?? "Instant Google Calendar sync isn't configured on the server yet — using .ics feed."
                }
            } else if !silent {
                gcalSyncError = resp.error ?? "Google Calendar sync didn't complete."
            }
            return resp
        } catch {
            if !silent {
                let msg = VPSError.from(error).userMessage
                gcalSyncError = msg
                AppLog.shared.error("Instant Google Calendar push failed: \(msg)")
            }
            return nil
        }
    }

    @discardableResult
    func syncSupervisionsNow() async -> URL? {
        guard VPSConnection.shared.isConfigured else { return nil }
        isSyncingSupervisions = true
        supervisionsSyncError = nil
        defer { isSyncingSupervisions = false }

        do {
            let client = try VPSConnection.shared.makeClient()
            let wire = events
                .filter { $0.kind == .supervision }
                .map { VPSSupervisionWireEvent(event: $0) }
            let resp = try await client.syncSupervisions(wire)
            lastSupervisionsSyncAt = resp.updatedAt ?? Date()
            if let base = VPSConnection.shared.baseURL,
               let url = resp.fullFeedURL(baseURL: base) {
                cachedSupervisionsFeedURL = url
                return url
            }
            return cachedSupervisionsFeedURL
        } catch {
            let msg = VPSError.from(error).userMessage
            supervisionsSyncError = msg
            AppLog.shared.error("Supervisions Google Calendar sync failed: \(msg)")
            return nil
        }
    }

    /// Fetches `/v1/calendar/supervisions-feed-info` (and syncs current supervisions if needed) to return the copyable feed URL.
    func fetchSupervisionsFeedURL() async throws -> URL {
        let client = try VPSConnection.shared.makeClient()
        guard let baseURL = VPSConnection.shared.baseURL else {
            throw VPSError.notConfigured
        }
        let info = try await client.supervisionsFeedInfo()
        if let updated = info.updatedAt {
            lastSupervisionsSyncAt = updated
        }
        let localSupos = events.filter { $0.kind == .supervision }
        if info.eventCount == 0 && !localSupos.isEmpty {
            _ = await syncSupervisionsNow()
        }
        guard let fullURL = info.fullFeedURL(baseURL: baseURL) else {
            throw VPSError.badResponse("Missing supervisions feed URL.")
        }
        cachedSupervisionsFeedURL = fullURL
        return fullURL
    }

    // MARK: .ics File Import

    /// Reads an `.ics` file picked by the user, parses its lectures, auto-matches courses,
    /// and idempotently merges them into the schedule without touching manual events.
    @discardableResult
    func importICS(from url: URL, courses: [Course]) async -> ICSImportSummary? {
        lastError = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let data: Data
        do {
            data = try await Self.readCoordinatedExternalFile(at: url)
        } catch {
            AppLog.shared.error("Reading .ics file failed: \(error.localizedDescription)")
            lastError = "Couldn't read “\(url.lastPathComponent)”: \(error.localizedDescription)"
            return nil
        }

        let parsed = await Task.detached(priority: .userInitiated) {
            ICSParser.parse(data: data, courses: courses)
        }.value
        guard !parsed.isEmpty else {
            lastError = "No calendar events were found in “\(url.lastPathComponent)”."
            return nil
        }

        let merged = ICSParser.mergeImported(parsed, into: events)
        events = merged.events
        lastImportSummary = merged.summary
        await persist()
        AppLog.shared.info("ICS import: \(merged.summary.headline)")
        return merged.summary
    }

    private nonisolated static func readCoordinatedExternalFile(at url: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            var coordinationError: NSError?
            var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
                result = Result { try Data(contentsOf: readURL) }
            }
            if let coordinationError { throw coordinationError }
            return try result.get()
        }.value
    }

    // MARK: Queries & Study Plan

    func events(on day: CalendarDate, calendar: Calendar = .current) -> [ScheduleEvent] {
        events.filter { $0.occursOn(day, calendar: calendar) }
    }

    func events(inWeekStarting monday: CalendarDate, calendar: Calendar = .current) -> [ScheduleEvent] {
        let weekStart = monday.date(in: calendar)
        guard let weekEnd = calendar.date(byAdding: .day, value: 7, to: weekStart) else { return [] }
        return events.filter { $0.start < weekEnd && $0.end > weekStart }
    }

    var importedLectureCount: Int {
        events.filter { $0.isImported && $0.kind == .lecture }.count
    }

    var supervisionCount: Int {
        events.filter { $0.kind == .supervision }.count
    }

    func studyPlan(library: LibraryStore, cardStore: CardStore, now: Date = Date(), calendar: Calendar = .current) -> StudyPlan {
        let sheets: [PlannerSheetSnapshot] = library.allDocuments.compactMap { doc in
            guard doc.kind == .exampleSheet else { return nil }
            let info = doc.sheet
            return PlannerSheetSnapshot(
                id: doc.id,
                courseID: doc.courseID,
                title: doc.title,
                totalQuestions: info?.questions.count ?? 0,
                doneQuestions: info?.doneCount ?? 0,
                stuckQuestions: info?.stuckCount ?? 0,
                supervisionDate: info?.supervisionDate,
                handInDate: info?.handInDate
            )
        }
        return StudyPlanner.build(
            events: events,
            courses: library.manifest.courses,
            sheets: sheets,
            cards: cardStore.cards,
            cardStates: cardStore.states,
            fsrs: cardStore.fsrs,
            now: now,
            calendar: calendar
        )
    }

    func deleteRequest(for event: ScheduleEvent, onDeleted: (@MainActor () -> Void)? = nil) -> DeleteRequest {
        let message: String
        switch event.kind {
        case .lecture:
            message = event.isImported
                ? "This removes this lecture from your planner. Refreshing your .ical feed can bring it back."
                : "This removes this lecture from your planner."
        case .supervision:
            message = "This removes this supervision from your planner. Your example sheets and notes stay untouched."
        case .exam:
            message = "This removes this exam date from your planner. Your flashcards and notes stay untouched."
        case .studyBlock:
            message = "This removes this planned study block from your planner."
        }
        return DeleteRequest(name: event.title, message: message) { [weak self] in
            await self?.delete(event)
            onDeleted?()
        }
    }
}
