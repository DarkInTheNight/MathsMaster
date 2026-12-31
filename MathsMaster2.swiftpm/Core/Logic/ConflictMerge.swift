import Foundation

/// Pure conflict-merging logic for `library.json`, `document.json`, and `cards.json` (B3).
/// Designed so concurrent edits across iPad / SideStore / iCloud Drive never lose courses, pages, or cards.
enum ConflictMerge {

    // MARK: library.json

    /// Merges two versions of `library.json` by `updatedAt` (falling back to file mtime / `createdAt`) and UUID,
    /// preserving all courses and academic years from both sides unless explicitly excluded (e.g. local delete).
    static func merge(
        _ a: LibraryManifest,
        _ b: LibraryManifest,
        aModified: Date? = nil,
        bModified: Date? = nil,
        excludingCourseIDs: Set<UUID> = []
    ) -> LibraryManifest {
        let aTime = a.updatedAt ?? aModified ?? a.createdAt
        let bTime = b.updatedAt ?? bModified ?? b.createdAt
        let aIsNewer = aTime >= bTime
        let newer = aIsNewer ? a : b
        let older = aIsNewer ? b : a
        let newerTime = aIsNewer ? aTime : bTime
        let olderTime = aIsNewer ? bTime : aTime

        // 1. Merge academic years by UUID, deduplicating identical startYears so courses stay linked.
        var mergedYears: [AcademicYear] = []
        var yearByID: [UUID: AcademicYear] = [:]
        var yearIDByStartYear: [Int: UUID] = [:]
        var yearRemap: [UUID: UUID] = [:]

        for year in newer.years {
            yearByID[year.id] = year
            mergedYears.append(year)
            if let sy = year.startYear { yearIDByStartYear[sy] = year.id }
        }
        for year in older.years {
            if yearByID[year.id] != nil { continue }
            if let sy = year.startYear, let canonicalID = yearIDByStartYear[sy] {
                yearRemap[year.id] = canonicalID
                continue
            }
            yearByID[year.id] = year
            mergedYears.append(year)
            if let sy = year.startYear { yearIDByStartYear[sy] = year.id }
        }
        mergedYears.sort { ($0.firstDay ?? .distantPast) < ($1.firstDay ?? .distantPast) }

        // 2. Merge courses by UUID (newest `course.updatedAt ?? manifestTime` wins on collision),
        //    preserving courses that exist on only one side.
        var courseByID: [UUID: (course: Course, stamp: Date)] = [:]
        var courseOrder: [UUID] = []

        func ingest(_ courses: [Course], manifestStamp: Date) {
            for var course in courses {
                if excludingCourseIDs.contains(course.id) { continue }
                if let mappedYear = yearRemap[course.yearID] {
                    course.yearID = mappedYear
                }
                let stamp = course.updatedAt ?? manifestStamp
                if let existing = courseByID[course.id] {
                    if stamp > existing.stamp {
                        courseByID[course.id] = (course, stamp)
                    }
                } else {
                    courseByID[course.id] = (course, stamp)
                    courseOrder.append(course.id)
                }
            }
        }

        // Preserve `newer` order first, then fold in `older` so tie-breaks favour `newer`.
        ingest(newer.courses, manifestStamp: newerTime)
        ingest(older.courses, manifestStamp: olderTime)

        // 3. Merge `yearParts` dictionary (newer wins on overlapping keys, non-overlapping keys preserved).
        var mergedParts = older.yearParts ?? [:]
        if let newerParts = newer.yearParts {
            for (k, v) in newerParts { mergedParts[k] = v }
        }

        let combinedCatalogue: Int? = {
            switch (a.catalogueVersion, b.catalogueVersion) {
            case let (x?, y?): return max(x, y)
            case let (x?, nil): return x
            case let (nil, y?): return y
            case (nil, nil): return nil
            }
        }()

        let latestStamp: Date? = {
            if a.updatedAt == nil && b.updatedAt == nil && aModified == nil && bModified == nil {
                return nil
            }
            return max(aTime, bTime)
        }()

        return LibraryManifest(
            schemaVersion: max(a.schemaVersion, b.schemaVersion),
            libraryID: a.libraryID,
            name: newer.name,
            years: mergedYears,
            courses: courseOrder.compactMap { courseByID[$0]?.course },
            createdAt: min(a.createdAt, b.createdAt),
            yearParts: mergedParts.isEmpty ? nil : mergedParts,
            catalogueVersion: combinedCatalogue,
            updatedAt: latestStamp
        )
    }

    // MARK: document.json

    /// Merges two versions of `document.json` by `updatedAt` and UUID, never losing pages, bookmarks,
    /// tags, question statuses/regions, or past-paper practice timers/grades.
    static func merge(
        _ a: DocumentManifest,
        _ b: DocumentManifest,
        excludingPageIDs: Set<UUID> = []
    ) -> DocumentManifest {
        let aIsNewer = a.updatedAt >= b.updatedAt
        let newer = aIsNewer ? a : b
        let older = aIsNewer ? b : a
        let sameDocumentID = a.id == b.id

        let mergedPages = mergePages(
            newer: newer.pages,
            older: older.pages,
            deduplicatePDFBySource: !sameDocumentID,
            excludingPageIDs: excludingPageIDs
        )

        // Merge bookmarks by UUID (newer wins on collision).
        var bookmarksByID: [UUID: Bookmark] = [:]
        var bookmarkOrder: [UUID] = []
        for bm in newer.bookmarks + older.bookmarks {
            if bookmarksByID[bm.id] == nil {
                bookmarksByID[bm.id] = bm
                bookmarkOrder.append(bm.id)
            }
        }

        // Ordered union of tags.
        var seenTags = Set<String>()
        let mergedTags = (newer.tags + older.tags).filter { seenTags.insert($0).inserted }

        let mergedSheet = mergeSheetInfo(
            newer: newer.sheet,
            older: older.sheet,
            deduplicatePDFBySource: !sameDocumentID,
            excludingPageIDs: excludingPageIDs
        )
        let mergedPastPaper = mergePastPaperMeta(newer: newer.pastPaperMeta, older: older.pastPaperMeta)
        let mergedSupoMeta = mergeSupoMeta(newer: newer.supoMeta, older: older.supoMeta)
        let mergedOutline: [DocumentOutlineEntry]? = {
            if let n = newer.outline, !n.isEmpty { return n }
            if let o = older.outline, !o.isEmpty { return o }
            return newer.outline ?? older.outline
        }()

        return DocumentManifest(
            schemaVersion: max(a.schemaVersion, b.schemaVersion),
            id: a.id,
            kind: newer.kind,
            title: newer.title,
            sourcePDF: newer.sourcePDF ?? older.sourcePDF,
            pages: mergedPages,
            bookmarks: bookmarkOrder.compactMap { bookmarksByID[$0] },
            tags: mergedTags,
            lastPosition: newer.lastPosition ?? older.lastPosition,
            sheet: mergedSheet,
            pastPaperMeta: mergedPastPaper,
            supoMeta: mergedSupoMeta,
            outline: mergedOutline,
            createdAt: min(a.createdAt, b.createdAt),
            updatedAt: max(a.updatedAt, b.updatedAt)
        )
    }

    private struct PDFPageKey: Hashable {
        var path: String
        var pageIndex: Int
    }

    private static func mergePages(
        newer: [Page],
        older: [Page],
        deduplicatePDFBySource: Bool,
        excludingPageIDs: Set<UUID>
    ) -> [Page] {
        var result: [Page] = []
        var seenIDs = Set<UUID>()
        var seenPDFPages = Set<PDFPageKey>()

        for page in newer where !excludingPageIDs.contains(page.id) {
            if seenIDs.insert(page.id).inserted {
                result.append(page)
                if case .pdf(let path, let idx) = page.background {
                    seenPDFPages.insert(PDFPageKey(path: path, pageIndex: idx))
                }
            }
        }
        for page in older where !excludingPageIDs.contains(page.id) {
            guard !seenIDs.contains(page.id) else { continue }
            if deduplicatePDFBySource, case .pdf(let path, let idx) = page.background,
               seenPDFPages.contains(PDFPageKey(path: path, pageIndex: idx)) {
                continue
            }
            seenIDs.insert(page.id)
            result.append(page)
            if case .pdf(let path, let idx) = page.background {
                seenPDFPages.insert(PDFPageKey(path: path, pageIndex: idx))
            }
        }
        return result
    }

    private static func mergeSheetInfo(
        newer: ExampleSheetInfo?,
        older: ExampleSheetInfo?,
        deduplicatePDFBySource: Bool,
        excludingPageIDs: Set<UUID>
    ) -> ExampleSheetInfo? {
        switch (newer, older) {
        case (nil, nil): return nil
        case let (n?, nil): return n
        case let (nil, o?): return o
        case let (n?, o?):
            let mergedQuestions = mergeQuestions(newer: n.questions, older: o.questions)
            let mergedPrintPages = mergePages(
                newer: n.printPages,
                older: o.printPages,
                deduplicatePDFBySource: deduplicatePDFBySource,
                excludingPageIDs: excludingPageIDs
            )
            let mergedLayout = pickLayout(newer: n.layout, older: o.layout)
            return ExampleSheetInfo(
                questions: mergedQuestions,
                supervisionDate: n.supervisionDate ?? o.supervisionDate,
                handInDate: n.handInDate ?? o.handInDate,
                format: n.format ?? o.format,
                layout: mergedLayout,
                printPages: mergedPrintPages,
                lastQuestion: n.lastQuestion ?? o.lastQuestion
            )
        }
    }

    private static func mergeQuestions(newer: [SheetQuestion], older: [SheetQuestion]) -> [SheetQuestion] {
        var byNumber: [Int: SheetQuestion] = [:]
        var order: [Int] = []
        for q in newer {
            byNumber[q.number] = q
            order.append(q.number)
        }
        for q in older {
            if var existing = byNumber[q.number] {
                if existing.status == .notStarted && q.status != .notStarted {
                    existing.status = q.status
                }
                if existing.regions.isEmpty && !q.regions.isEmpty {
                    existing.regions = q.regions
                }
                if existing.label == nil {
                    existing.label = q.label
                }
                byNumber[q.number] = existing
            } else {
                byNumber[q.number] = q
                order.append(q.number)
            }
        }
        return order.compactMap { byNumber[$0] }
    }

    private static func pickLayout(newer: SheetLayout?, older: SheetLayout?) -> SheetLayout? {
        guard let n = newer else { return older }
        guard let o = older else { return n }
        if o.edited && !n.edited { return o }
        if n.edited { return n }
        if n.resolvedBands.isEmpty && !o.resolvedBands.isEmpty { return o }
        return n
    }

    private static func mergePastPaperMeta(newer: PastPaperMeta?, older: PastPaperMeta?) -> PastPaperMeta? {
        switch (newer, older) {
        case (nil, nil): return nil
        case let (n?, nil): return n
        case let (nil, o?): return o
        case let (n?, o?):
            var elapsed = o.elapsedSecondsByQuestion
            for (q, secs) in n.elapsedSecondsByQuestion {
                elapsed[q] = max(elapsed[q] ?? 0, secs)
            }
            var grades = o.gradeByQuestion
            for (q, grade) in n.gradeByQuestion {
                grades[q] = grade
            }
            return PastPaperMeta(
                year: n.year ?? o.year,
                paper: n.paper ?? o.paper,
                section: n.section ?? o.section,
                elapsedSecondsByQuestion: elapsed,
                gradeByQuestion: grades
            )
        }
    }

    private static func mergeSupoMeta(newer: SupoDocumentMeta?, older: SupoDocumentMeta?) -> SupoDocumentMeta? {
        switch (newer, older) {
        case (nil, nil): return nil
        case let (n?, nil): return n
        case let (nil, o?): return o
        case let (n?, o?):
            let stage: MarkedWorkStage? = {
                if n.markedStage == .markedAndCorrected || o.markedStage == .markedAndCorrected {
                    return .markedAndCorrected
                }
                return n.markedStage ?? o.markedStage
            }()
            return SupoDocumentMeta(
                role: n.role,
                parentSheetID: n.parentSheetID ?? o.parentSheetID,
                supoKey: n.supoKey ?? o.supoKey,
                supoTitle: n.supoTitle ?? o.supoTitle,
                sheetNumber: n.sheetNumber ?? o.sheetNumber,
                markedStage: stage
            )
        }
    }

    // MARK: cards.json

    /// Merges two versions of `cards.json` via `DeckMerge.merge`, optionally excluding explicitly purged card IDs.
    static func merge(
        _ a: DeckFile,
        _ b: DeckFile,
        excludingCardIDs: Set<UUID> = []
    ) -> DeckFile {
        var merged = DeckMerge.merge(a, b)
        if !excludingCardIDs.isEmpty {
            merged.cards.removeAll { excludingCardIDs.contains($0.id) }
        }
        return merged
    }
}
