import Foundation

/// Human-readable preview of one AI-proposed supervision change before the student taps Apply.
struct ScheduleChangePreviewItem: Identifiable, Hashable, Sendable {
    enum ChangeKind: String, Hashable, Sendable {
        case add = "Add"
        case reschedule = "Reschedule"
        case update = "Update"
        case delete = "Delete"
    }

    var id: String
    var kind: ChangeKind
    var title: String
    var oldStart: Date?
    var newStart: Date?
    var newEnd: Date?
    var location: String?
    var notes: String?
}

/// Pure Foundation applier for `POST /v1/schedule/apply-natural` operations.
/// Supports adding, rescheduling/updating, swapping (as paired updates), and deleting supervisions
/// cleanly without ever touching imported lectures or exams.
enum ScheduleAIApplier {
    /// Produces a user-friendly preview list for `operations` against `existing` events.
    static func preview(
        operations: [VPSScheduleOperation],
        existing: [ScheduleEvent]
    ) -> [ScheduleChangePreviewItem] {
        let byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id.uuidString.lowercased(), $0) })
        return operations.enumerated().map { idx, op in
            let existingMatch = op.eventId.flatMap { byID[$0.lowercased()] }
            switch op.op {
            case .add:
                let start = op.start
                let end = resolveEnd(start: start, end: op.end)
                return ScheduleChangePreviewItem(
                    id: "op-\(idx)-\(op.id)",
                    kind: .add,
                    title: nonEmpty(op.title) ?? "Supervision",
                    oldStart: nil,
                    newStart: start,
                    newEnd: end,
                    location: nonEmpty(op.location),
                    notes: nonEmpty(op.notes)
                )
            case .update:
                let newStart = op.start ?? existingMatch?.start
                let newEnd = resolveEnd(start: newStart, end: op.end ?? existingMatch?.end)
                let movedTime: Bool = {
                    guard let old = existingMatch?.start, let next = newStart else { return false }
                    return abs(old.timeIntervalSince(next)) >= 60
                }()
                return ScheduleChangePreviewItem(
                    id: "op-\(idx)-\(op.id)",
                    kind: movedTime ? .reschedule : .update,
                    title: nonEmpty(op.title) ?? existingMatch?.title ?? "Supervision",
                    oldStart: existingMatch?.start,
                    newStart: newStart,
                    newEnd: newEnd,
                    location: nonEmpty(op.location) ?? existingMatch?.location,
                    notes: nonEmpty(op.notes) ?? existingMatch?.notes
                )
            case .delete:
                return ScheduleChangePreviewItem(
                    id: "op-\(idx)-\(op.id)",
                    kind: .delete,
                    title: nonEmpty(op.title) ?? existingMatch?.title ?? "Supervision",
                    oldStart: existingMatch?.start,
                    newStart: nil,
                    newEnd: nil,
                    location: existingMatch?.location,
                    notes: nil
                )
            }
        }
    }

    /// Applies `operations` to `existing` events and returns the sorted updated schedule + change counts.
    static func apply(
        operations: [VPSScheduleOperation],
        to existing: [ScheduleEvent],
        courses: [Course]
    ) -> (events: [ScheduleEvent], added: Int, updated: Int, deleted: Int) {
        var list = existing
        var added = 0
        var updated = 0
        var deleted = 0

        for op in operations {
            switch op.op {
            case .add:
                guard let start = op.start else { continue }
                let end = resolveEnd(start: start, end: op.end) ?? start.addingTimeInterval(ScheduleEventKind.supervision.defaultDuration)
                let resolvedCourseID = resolveCourseID(rawCourseID: op.courseId, title: op.title, courses: courses)
                let title = nonEmpty(op.title) ?? resolvedCourseID.flatMap { id in
                    courses.first(where: { $0.id == id }).map { "\($0.name) Supervision" }
                } ?? "Supervision"

                let event = ScheduleEvent(
                    kind: .supervision,
                    title: title,
                    courseID: resolvedCourseID,
                    start: start,
                    end: end,
                    location: op.location,
                    notes: op.notes
                )
                list.append(event)
                added += 1

            case .update:
                guard let targetIdx = findTargetIndex(eventId: op.eventId, in: list) else {
                    // If the server returned an update without a matching existing ID but with a valid start, add it gracefully.
                    if let start = op.start {
                        let end = resolveEnd(start: start, end: op.end) ?? start.addingTimeInterval(ScheduleEventKind.supervision.defaultDuration)
                        let resolvedCourseID = resolveCourseID(rawCourseID: op.courseId, title: op.title, courses: courses)
                        list.append(ScheduleEvent(
                            kind: .supervision,
                            title: nonEmpty(op.title) ?? "Supervision",
                            courseID: resolvedCourseID,
                            start: start,
                            end: end,
                            location: op.location,
                            notes: op.notes
                        ))
                        added += 1
                    }
                    continue
                }
                var current = list[targetIdx]
                let oldDuration = max(30 * 60, current.duration)
                if let newTitle = nonEmpty(op.title) {
                    current.title = newTitle
                }
                if let resolvedCourse = resolveCourseID(rawCourseID: op.courseId, title: nil, courses: courses) {
                    current.courseID = resolvedCourse
                }
                if let newStart = op.start {
                    current.start = newStart
                    if let newEnd = op.end, newEnd > newStart {
                        current.end = newEnd
                    } else {
                        current.end = newStart.addingTimeInterval(oldDuration)
                    }
                } else if let newEnd = op.end, newEnd > current.start {
                    current.end = newEnd
                }
                if let loc = nonEmpty(op.location) {
                    current.location = loc
                }
                if let notes = nonEmpty(op.notes) {
                    current.notes = notes
                }
                list[targetIdx] = current
                updated += 1

            case .delete:
                guard let targetIdx = findTargetIndex(eventId: op.eventId, in: list) else { continue }
                // Safety: only delete supervisions via AI supo manager.
                guard list[targetIdx].kind == .supervision else { continue }
                list.remove(at: targetIdx)
                deleted += 1
            }
        }

        return (ScheduleMerge.sortEvents(list), added, updated, deleted)
    }

    private static func findTargetIndex(eventId: String?, in events: [ScheduleEvent]) -> Int? {
        guard let raw = nonEmpty(eventId)?.lowercased() else { return nil }
        return events.firstIndex { $0.id.uuidString.lowercased() == raw }
    }

    private static func resolveEnd(start: Date?, end: Date?) -> Date? {
        guard let start else { return end }
        if let end, end > start { return end }
        return start.addingTimeInterval(ScheduleEventKind.supervision.defaultDuration)
    }

    private static func resolveCourseID(rawCourseID: String?, title: String?, courses: [Course]) -> UUID? {
        if let raw = nonEmpty(rawCourseID) {
            if let uuid = UUID(uuidString: raw), courses.contains(where: { $0.id == uuid }) {
                return uuid
            }
            if let byName = courses.first(where: { $0.name.caseInsensitiveCompare(raw) == .orderedSame }) {
                return byName.id
            }
        }
        if let title = nonEmpty(title), let matched = ICSParser.matchCourse(title: title, courses: courses) {
            return matched.id
        }
        return nil
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
