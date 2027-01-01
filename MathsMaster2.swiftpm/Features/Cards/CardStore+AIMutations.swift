import Foundation

// v0.34: `CardStore` bridge for the unified `AIMutationEngine` (Per-Card Chat + Deck Chat).
// Executes any `AIMutationBatch` atomically, persists affected decks/goals/review logs,
// records `lastAICreatedCardIDs` and increments `mutationGeneration` for live `ReviewSessionView` sync,
// and supports 1-tap `undoAIMutations(_:)` restoring 100% of prior state.

extension CardStore {

    /// Builds a live `AIMutationContext` from `CardStore` + `LibraryStore`.
    func makeAIMutationContext(
        library: LibraryStore?,
        defaultCourseID: UUID? = nil,
        now: Date = Date()
    ) -> AIMutationContext {
        let courses: [AIMutationCourseInfo] = library?.manifest.courses.map {
            AIMutationCourseInfo(id: $0.id, name: $0.name, examDate: $0.examDate)
        } ?? []

        var configs: [UUID: CourseMasteryConfig] = [:]
        var courseIDs = Set(cards.map(\.courseID))
        for c in courses { courseIDs.insert(c.id) }
        if let defaultCourseID { courseIDs.insert(defaultCourseID) }
        for cid in courseIDs {
            configs[cid] = masteryConfig(for: cid)
        }

        var docs: [AIMutationDocumentInfo] = []
        if let library {
            for course in library.manifest.courses {
                let courseDocs = library.documentsByCourse[course.id] ?? []
                let courseFolder = library.courseFolderURL(course)
                for doc in courseDocs {
                    let relPath: String
                    if let courseFolder, doc.fileURL.path.hasPrefix(courseFolder.path + "/") {
                        relPath = String(doc.fileURL.path.dropFirst(courseFolder.path.count + 1))
                    } else {
                        relPath = doc.title
                    }
                    docs.append(AIMutationDocumentInfo(
                        id: doc.id,
                        courseID: course.id,
                        title: doc.title,
                        relativePath: relPath,
                        pageIDs: library.pageIDsByDocument[doc.id] ?? []
                    ))
                }
            }
        }

        return AIMutationContext(
            cards: cards,
            masteryStates: masteryStates,
            masteryConfigs: configs,
            buriedCardIDs: buriedTodayIDs(at: now),
            courses: courses,
            documents: docs,
            settings: currentSettings(),
            defaultCourseID: defaultCourseID,
            now: now
        )
    }

    /// Describes every mutation in `batch` against live `CardStore` state (`Before → After`).
    func describeAIMutations(
        _ batch: AIMutationBatch,
        library: LibraryStore?,
        defaultCourseID: UUID? = nil,
        now: Date = Date()
    ) -> AIMutationReport {
        let ctx = makeAIMutationContext(library: library, defaultCourseID: defaultCourseID, now: now)
        return AIMutationEngine.describe(batch, context: ctx)
    }

    /// Applies an approved `AIMutationBatch` atomically and returns the undo snapshot + execution summary.
    @discardableResult
    func applyAIMutations(
        _ batch: AIMutationBatch,
        library: LibraryStore?,
        defaultCourseID: UUID? = nil,
        now: Date = Date()
    ) async -> AIMutationExecutionResult {
        let ctx = makeAIMutationContext(library: library, defaultCourseID: defaultCourseID, now: now)
        let result = AIMutationEngine.execute(batch, context: ctx)

        if !result.cardIDsToUnbury.isEmpty {
            unbury(result.cardIDsToUnbury)
        }
        for courseID in result.courseIDsToUnbury {
            unburyAll(in: courseID)
        }

        if !result.createdCardIDs.isEmpty {
            recordAICreatedCardIDs(result.createdCardIDs)
        }

        if !result.updatedCards.isEmpty {
            await saveMany(result.updatedCards)
        }

        for (courseID, cfg) in result.updatedMasteryConfigs {
            await updateCourseMasteryConfig(courseID, now: now) { current in
                current = cfg
            }
        }

        if let settings = result.updatedSettings {
            await updateGlobalExamGoal(
                defaultTargetPasses: settings.defaultTargetPasses,
                examTargetDate: settings.examTargetDate,
                now: now
            )
        }

        for entry in result.appendedReviewEntries {
            let card = cards.first(where: { $0.id == entry.card })
            await appendReviewEntry(entry, cardForIncremental: card)
        }

        bumpMutationGeneration(createdCardIDs: result.createdCardIDs)
        return result
    }

    /// Atomically reverses every card, order, pool, trash, deck config, global setting, and review-log change
    /// recorded in `snapshot`, then increments `mutationGeneration`.
    func undoAIMutations(_ snapshot: AIMutationUndoSnapshot, now: Date = Date()) async {
        guard !snapshot.isEmpty else { return }
        let plan = AIMutationEngine.undo(snapshot, now: now)

        if !plan.cardIDsToPurge.isEmpty {
            let purgeSet = Set(plan.cardIDsToPurge)
            let toPurge = cards.filter { purgeSet.contains($0.id) }
            if !toPurge.isEmpty {
                await purge(toPurge)
            }
        }

        if !plan.cardsToRestore.isEmpty {
            await saveMany(plan.cardsToRestore)
        }

        for (courseID, priorCfg) in plan.masteryConfigsToRestore {
            await updateCourseMasteryConfig(courseID, now: now) { current in
                current = priorCfg ?? CourseMasteryConfig()
            }
        }

        if let priorSettings = plan.settingsToRestore {
            await updateGlobalExamGoal(
                defaultTargetPasses: priorSettings.defaultTargetPasses,
                examTargetDate: priorSettings.examTargetDate,
                now: now
            )
        }

        if !plan.undoReviewEntries.isEmpty {
            await ensureReviewsLoaded()
            for entry in plan.undoReviewEntries {
                await appendReviewEntry(entry, cardForIncremental: nil)
            }
        }

        bumpMutationGeneration(createdCardIDs: [])
    }
}
