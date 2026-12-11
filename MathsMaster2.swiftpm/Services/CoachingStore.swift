import Foundation
import Observation

/// Persistent AI Coaching profile store (`<libraryRoot>/AI/coaching-profile.json` via `FileStore`).
///
/// Tracks recurring mathematical weaknesses discovered automatically during `check_attempt`
/// and blind practice evaluations, and updates status (`.active` → `.improving` → `.resolved`)
/// as the student conquers targeted blind practice questions.
@MainActor
@Observable
final class CoachingStore {
    private(set) var profile = CoachingProfile()
    private(set) var loaded = false
    @ObservationIgnored private weak var library: LibraryStore?
    /// If an existing/evicted `coaching-profile.json` failed to read, refuse to overwrite it on disk.
    @ObservationIgnored private var unreadable = false

    // MARK: Derived counts & queries

    var weaknesses: [WeaknessItem] { profile.weaknesses }
    var activeCount: Int { profile.activeCount }
    var improvingCount: Int { profile.improvingCount }
    var resolvedCount: Int { profile.resolvedCount }
    /// Total unresolved weaknesses (`.active` + `.improving`) shown in sidebar/course badges.
    var unresolvedCount: Int { activeCount + improvingCount }

    func weaknesses(for courseID: UUID? = nil, status: WeaknessStatus? = nil) -> [WeaknessItem] {
        profile.weaknesses(for: courseID, status: status)
    }

    func targetableWeaknesses(for courseID: UUID) -> [WeaknessItem] {
        profile.targetableWeaknesses(for: courseID)
    }

    func recentSnippets(for courseID: UUID) -> [String] {
        profile.recentSnippets(for: courseID)
    }

    func weakness(id: String) -> WeaknessItem? {
        profile.weaknesses.first { $0.id == id }
    }

    // MARK: Loading & Persistence

    func load(from library: LibraryStore) async {
        self.library = library
        unreadable = false
        guard let store = library.fileStore else { return }
        let url = store.url(LibraryLayout.coachingProfileFile)
        let exists = await store.existsOrEvicted(url)
        let hasConflicts = await store.hasConflictCopies(for: url)
        if exists || hasConflicts {
            do {
                let resolved = try await store.readCoachingProfile()
                profile = resolved.value
                if resolved.mergedConflictCount > 0 {
                    AppLog.shared.info("Merged \(resolved.mergedConflictCount) iCloud conflict copy(ies) into AI/coaching-profile.json")
                }
            } catch {
                AppLog.shared.error("Couldn't read AI/coaching-profile.json (refusing to overwrite): \(error.localizedDescription)")
                unreadable = true
                return
            }
        } else {
            profile = CoachingProfile()
        }
        loaded = true
    }

    private func save() async {
        guard !unreadable, let store = library?.fileStore else { return }
        do {
            try await store.ensureDirectory(store.url(LibraryLayout.aiDir))
            let resolved = try await store.writeCoachingProfile(profile)
            profile = resolved.value
            if resolved.mergedConflictCount > 0 {
                AppLog.shared.info("Merged \(resolved.mergedConflictCount) iCloud conflict copy(ies) while saving AI/coaching-profile.json")
            }
        } catch {
            AppLog.shared.error("Saving AI/coaching-profile.json failed: \(error.localizedDescription)")
        }
    }

    // MARK: Automatic & Interactive Updates

    /// Automatically records weaknesses returned by `check_attempt` (or thread replies), deduplicating
    /// within the course and persisting immediately to `AI/coaching-profile.json`.
    @discardableResult
    func recordDetectedWeaknesses(_ detected: [VPSDetectedWeakness], courseID: UUID, at now: Date = Date()) async -> [WeaknessItem] {
        guard !detected.isEmpty else { return [] }
        let affected = profile.recordDetectedWeaknesses(detected, courseID: courseID, at: now)
        if !affected.isEmpty {
            await save()
            AppLog.shared.info("CoachingStore recorded \(affected.count) weakness(es) for course \(courseID.uuidString)")
        }
        return affected
    }

    /// Records the outcome of a blind practice evaluation (`POST /v1/coaching/evaluate-practice`),
    /// marking conquered weaknesses `.resolved` and logging any newly observed weaknesses.
    func recordBlindPracticeEvaluation(
        courseID: UUID,
        practiceId: String?,
        questionMarkdown: String,
        targetWeaknessIds: [String],
        evaluation: VPSEvaluatePracticeResponse,
        at now: Date = Date()
    ) async {
        profile.recordBlindPracticeEvaluation(
            courseID: courseID,
            practiceId: practiceId,
            questionMarkdown: questionMarkdown,
            targetWeaknessIds: targetWeaknessIds,
            evaluation: evaluation,
            at: now
        )
        await save()
    }

    /// Updates a weakness's status manually (e.g. from the My Mistakes tab).
    func setStatus(_ status: WeaknessStatus, for id: String) async {
        profile.setStatus(status, for: id)
        await save()
    }

    /// Deletes a weakness from the profile.
    func removeWeakness(id: String) async {
        profile.removeWeakness(id: id)
        await save()
    }

    /// Optional manual entry for students who want to seed a weakness to practise before running attempt checks.
    func addWeakness(courseID: UUID, category: String, concept: String, summary: String) async {
        let item = VPSDetectedWeakness(category: category, concept: concept, summary: summary)
        await recordDetectedWeaknesses([item], courseID: courseID)
    }
}
