import Foundation
import Observation

/// Manages `schedule.json` at the root of the library folder: imported `.ics` lectures,
/// supervisions, exams, and planned study blocks.
///
/// iCloud safety: never overwrites an existing or evicted (`.schedule.json.icloud`) file
/// that failed to read; merges any iCloud conflict copies before trashing them.
@MainActor
@Observable
final class ScheduleStore {
    private(set) var events: [ScheduleEvent] = []
    private(set) var loaded = false
    var lastError: String?
    var lastImportSummary: ICSImportSummary?

    @ObservationIgnored private weak var library: LibraryStore?
    @ObservationIgnored private var unreadableSchedule = false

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
    }

    func update(_ event: ScheduleEvent) async {
        if let index = events.firstIndex(where: { $0.id == event.id }) {
            events[index] = event
        } else {
            events.append(event)
        }
        events = ScheduleMerge.sortEvents(events)
        await persist()
    }

    func delete(_ event: ScheduleEvent) async {
        events.removeAll { $0.id == event.id }
        await persist()
    }

    func deleteImportedLectures() async {
        events.removeAll { $0.isImported && $0.kind == .lecture }
        await persist()
    }

    // MARK: .ics Import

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

        let parsed = ICSParser.parse(data: data, courses: courses)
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
                ? "This removes this lecture from your planner. Re-importing the .ics file can bring it back."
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
