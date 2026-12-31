import Foundation

/// Lightweight, Foundation-only descriptor of a document for `SupoGrouping` (used by `ExampleSheetsHubSection`,
/// `DocumentEditorView`'s Supo Hub Switcher, and `MathsMasterCoreTests`).
struct SupoDocDescriptor: Identifiable, Hashable, Sendable {
    var id: UUID
    var kind: DocumentKind
    var title: String
    var supoMeta: SupoDocumentMeta?
}

/// Logical grouping of an Example Sheet (or standalone supervision such as "Revision Supo" or a pre-sheet
/// submission like "Example Sheet 2") together with its companion documents.
struct SupoGroupBlueprint: Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var supoKey: String?
    var sheetNumber: Int?
    var primarySheetID: UUID?
    var markedWorkID: UUID?
    var supoNotesIDs: [UUID]
    var attachmentIDs: [UUID]

    /// All document IDs in logical switcher order: Primary Sheet → Marked & Corrected → Supo Notes → Attachments.
    var allDocumentIDs: [UUID] {
        var ids: [UUID] = []
        if let primarySheetID { ids.append(primarySheetID) }
        if let markedWorkID { ids.append(markedWorkID) }
        ids.append(contentsOf: supoNotesIDs)
        ids.append(contentsOf: attachmentIDs)
        return ids
    }

    var isStandalone: Bool { primarySheetID == nil }
}

/// Pure Foundation logic for uniting `.exampleSheet` documents and supervision companion `.courseDocument`s
/// into ordered `SupoGroupBlueprint`s and trimming redundant prefixes on attachment labels.
enum SupoGrouping {

    /// Builds sorted supervision groups from a course's documents.
    /// Course-level handouts (`.courseHandout` or `.courseDocument` with `supoMeta == nil`) are excluded
    /// because they live in the course-level `Other documents & handouts` shelf.
    static func buildGroups(from docs: [SupoDocDescriptor]) -> [SupoGroupBlueprint] {
        let sheets = docs.filter { $0.kind == .exampleSheet }
        let companions = docs.filter { doc in
            guard doc.kind == .courseDocument, let meta = doc.supoMeta else { return false }
            return meta.role != .courseHandout
        }

        struct Bucket {
            var id: String
            var title: String
            var supoKey: String?
            var sheetNumber: Int?
            var primarySheetID: UUID?
            var markedWorks: [SupoDocDescriptor] = []
            var supoNotes: [SupoDocDescriptor] = []
            var attachments: [SupoDocDescriptor] = []
        }

        var buckets: [Bucket] = []
        var bucketIndexBySheetID: [UUID: Int] = [:]
        var bucketIndexByKey: [String: Int] = [:]

        for sheet in sheets.sorted(by: { $0.title.localizedStandardCompare($1.title) == .orderedAscending }) {
            let inferred = SupoDocumentMeta.inferSupoKey(from: sheet.title)
            let idx = buckets.count
            buckets.append(Bucket(
                id: "sheet:\(sheet.id.uuidString)",
                title: sheet.title,
                supoKey: inferred?.key,
                sheetNumber: inferred?.number,
                primarySheetID: sheet.id
            ))
            bucketIndexBySheetID[sheet.id] = idx
            if let key = inferred?.key, bucketIndexByKey[key] == nil {
                bucketIndexByKey[key] = idx
            }
        }

        for companion in companions.sorted(by: { $0.title.localizedStandardCompare($1.title) == .orderedAscending }) {
            guard let meta = companion.supoMeta else { continue }
            let inferred = SupoDocumentMeta.inferSupoKey(from: companion.title)
            let effectiveKey = meta.supoKey?.lowercased() ?? inferred?.key
            let effectiveTitle = meta.supoTitle ?? inferred?.title ?? companion.title
            let effectiveNumber = meta.sheetNumber ?? inferred?.number

            let targetIndex: Int
            if let parentID = meta.parentSheetID, let idx = bucketIndexBySheetID[parentID] {
                targetIndex = idx
            } else if let key = effectiveKey, let idx = bucketIndexByKey[key] {
                targetIndex = idx
            } else {
                let standaloneKey = effectiveKey ?? "standalone-\(companion.id.uuidString)"
                let idx = buckets.count
                buckets.append(Bucket(
                    id: "key:\(standaloneKey)",
                    title: effectiveTitle,
                    supoKey: effectiveKey,
                    sheetNumber: effectiveNumber,
                    primarySheetID: nil
                ))
                if let key = effectiveKey {
                    bucketIndexByKey[key] = idx
                }
                targetIndex = idx
            }

            switch meta.role {
            case .markedWork:
                buckets[targetIndex].markedWorks.append(companion)
            case .supoNotes:
                buckets[targetIndex].supoNotes.append(companion)
            case .sheetAttachment:
                buckets[targetIndex].attachments.append(companion)
            case .courseHandout:
                break
            }
        }

        let blueprints: [SupoGroupBlueprint] = buckets.map { bucket in
            // Prefer `.markedAndCorrected` over `.unmarkedSubmission` as the primary marked slot;
            // any extra markedWork docs are surfaced as attachments so nothing is ever hidden.
            let sortedMarked = bucket.markedWorks.sorted { lhs, rhs in
                let lMarked = (lhs.supoMeta?.markedStage ?? .markedAndCorrected) == .markedAndCorrected
                let rMarked = (rhs.supoMeta?.markedStage ?? .markedAndCorrected) == .markedAndCorrected
                if lMarked != rMarked { return lMarked }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
            let primaryMarkedID = sortedMarked.first?.id
            let extraMarkedIDs = sortedMarked.dropFirst().map(\.id)
            let notesIDs = bucket.supoNotes
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                .map(\.id)
            let attachIDs = bucket.attachments
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                .map(\.id) + extraMarkedIDs

            return SupoGroupBlueprint(
                id: bucket.id,
                title: bucket.title,
                supoKey: bucket.supoKey,
                sheetNumber: bucket.sheetNumber,
                primarySheetID: bucket.primarySheetID,
                markedWorkID: primaryMarkedID,
                supoNotesIDs: notesIDs,
                attachmentIDs: attachIDs
            )
        }

        return blueprints.sorted { lhs, rhs in
            let lNum = lhs.sheetNumber ?? 50
            let rNum = rhs.sheetNumber ?? 50
            if lNum != rNum { return lNum < rNum }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    /// Generates a canonical `supoKey` slug for a custom supervision group title
    /// (e.g. `"Revision Supo"` → `"revision"`, `"Example Sheet 2"` → `"es2"`, `"Easter Mock"` → `"easter-mock"`).
    static func slugifySupoKey(from title: String) -> String {
        if let inferred = SupoDocumentMeta.inferSupoKey(from: title)?.key {
            return inferred
        }
        let lowered = title.lowercased()
        let parts = lowered.split { !$0.isLetter && !$0.isNumber }
        let joined = parts.joined(separator: "-")
        return joined.isEmpty ? "supo" : joined
    }

    /// Trims redundant course / example-sheet prefixes from attachment titles for compact inline pills.
    /// Example: `"V+M ES2 Ashton Notes"` inside group `"V+M ES2"` → `"Ashton Notes"`.
    static func trimmedAttachmentLabel(title: String, groupTitle: String, courseName: String) -> String {
        let original = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else { return original }
        var working = original

        // 1. Strip exact leading group title if present (case-insensitive).
        let cleanGroup = groupTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanGroup.isEmpty,
           working.lowercased().hasPrefix(cleanGroup.lowercased()) {
            let after = String(working.dropFirst(cleanGroup.count))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—:·")))
            if !after.isEmpty {
                return after
            }
        }

        // 2. Strip leading "<course/abbrev> ES<n>" or "<course/abbrev> Example Sheet <n>" or "Revision Supo" prefix.
        let prefixPatterns = [
            #"^(?:[A-Za-z0-9+&.\s]{1,28}\s+)?(?:es\s*\d+|example\s*sheet\s*\d+|sheet\s*\d+)\s*[-–—:·]*\s*"#,
            #"^(?:[A-Za-z0-9+&.\s]{1,28}\s+)?revision\s*supo\s*[-–—:·]*\s*"#,
        ]
        for pattern in prefixPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: working, options: [], range: NSRange(location: 0, length: (working as NSString).length)),
               match.range.location == 0, match.range.length > 0 {
                let candidate = (working as NSString).substring(from: match.range.length)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    working = candidate
                    break
                }
            }
        }

        // 3. Strip leading course name if still present.
        let cleanCourse = courseName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanCourse.isEmpty,
           working.lowercased().hasPrefix(cleanCourse.lowercased()) {
            let candidate = String(working.dropFirst(cleanCourse.count))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—:·")))
            if !candidate.isEmpty {
                working = candidate
            }
        }

        return working.isEmpty ? original : working
    }
}
