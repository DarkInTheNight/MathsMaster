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
    /// The supervision's linked hand-in deadline after this change (nil when it has none).
    var handInDeadline: Date? = nil
}

/// Pure Foundation applier for `POST /v1/schedule/apply-natural` operations.
/// Supports adding, rescheduling/updating, swapping (as paired updates), and deleting supervisions
/// cleanly without ever touching imported lectures or exams.
///
/// Written in deliberately plain style (explicit types, one step per statement, no nested `??` / `flatMap`
/// chains or closure-initialised lets): the earlier chained version coincided with silent "Build Failed"
/// results in Swift Playgrounds 4.7 on iPad while Xcode CI compiled it fine.
enum ScheduleAIApplier {
    private static let defaultSupervisionDuration: TimeInterval = 3600

    /// Produces a user-friendly preview list for `operations` against `existing` events.
    static func preview(
        operations: [VPSScheduleOperation],
        existing: [ScheduleEvent]
    ) -> [ScheduleChangePreviewItem] {
        var byID: [String: ScheduleEvent] = [:]
        for event in existing {
            byID[event.id.uuidString.lowercased()] = event
        }

        var items: [ScheduleChangePreviewItem] = []
        var index = 0
        for op in operations {
            var existingMatch: ScheduleEvent?
            if let rawID = op.eventId {
                existingMatch = byID[rawID.lowercased()]
            }
            let itemID: String = "op-" + String(index) + "-" + op.id
            index += 1

            switch op.op {
            case .add:
                let newEnd: Date? = resolveEnd(start: op.start, end: op.end)
                let title: String = nonEmpty(op.title) ?? "Supervision"
                items.append(ScheduleChangePreviewItem(
                    id: itemID,
                    kind: .add,
                    title: title,
                    oldStart: nil,
                    newStart: op.start,
                    newEnd: newEnd,
                    location: nonEmpty(op.location),
                    notes: nonEmpty(op.notes),
                    handInDeadline: op.handInDeadline
                ))

            case .update:
                var newStart: Date? = op.start
                if newStart == nil { newStart = existingMatch?.start }
                var endCandidate: Date? = op.end
                if endCandidate == nil { endCandidate = existingMatch?.end }
                let newEnd: Date? = resolveEnd(start: newStart, end: endCandidate)

                var moved = false
                if let old = existingMatch?.start, let next = newStart {
                    moved = abs(old.timeIntervalSince(next)) >= 60
                }
                var title: String = "Supervision"
                if let t = nonEmpty(op.title) {
                    title = t
                } else if let t = existingMatch?.title {
                    title = t
                }
                var location: String? = nonEmpty(op.location)
                if location == nil { location = existingMatch?.location }
                var notes: String? = nonEmpty(op.notes)
                if notes == nil { notes = existingMatch?.notes }
                var handIn: Date? = op.handInDeadline
                if handIn == nil { handIn = existingMatch?.handInDeadline }

                items.append(ScheduleChangePreviewItem(
                    id: itemID,
                    kind: moved ? .reschedule : .update,
                    title: title,
                    oldStart: existingMatch?.start,
                    newStart: newStart,
                    newEnd: newEnd,
                    location: location,
                    notes: notes,
                    handInDeadline: handIn
                ))

            case .delete:
                var title: String = "Supervision"
                if let t = nonEmpty(op.title) {
                    title = t
                } else if let t = existingMatch?.title {
                    title = t
                }
                items.append(ScheduleChangePreviewItem(
                    id: itemID,
                    kind: .delete,
                    title: title,
                    oldStart: existingMatch?.start,
                    newStart: nil,
                    newEnd: nil,
                    location: existingMatch?.location,
                    notes: nil
                ))
            }
        }
        return items
    }

    /// Applies `operations` to `existing` events and returns the sorted updated schedule + change counts.
    static func apply(
        operations: [VPSScheduleOperation],
        to existing: [ScheduleEvent],
        courses: [Course]
    ) -> (events: [ScheduleEvent], added: Int, updated: Int, deleted: Int) {
        var list: [ScheduleEvent] = existing
        var added = 0
        var updated = 0
        var deleted = 0

        for op in operations {
            switch op.op {
            case .add:
                guard let start = op.start else { continue }
                list.append(makeSupervision(from: op, start: start, courses: courses))
                added += 1

            case .update:
                guard let targetIdx = findTargetIndex(eventId: op.eventId, in: list) else {
                    // The server returned an update without a matching existing ID: add it if it has a start.
                    if let start = op.start {
                        list.append(makeSupervision(from: op, start: start, courses: courses))
                        added += 1
                    }
                    continue
                }
                list[targetIdx] = updatedEvent(list[targetIdx], with: op, courses: courses)
                updated += 1

            case .delete:
                guard let targetIdx = findTargetIndex(eventId: op.eventId, in: list) else { continue }
                // Safety: only delete supervisions via the AI supo manager.
                if list[targetIdx].kind != .supervision { continue }
                list.remove(at: targetIdx)
                deleted += 1
            }
        }

        let sorted: [ScheduleEvent] = ScheduleMerge.sortEvents(list)
        return (sorted, added, updated, deleted)
    }

    // MARK: - Steps

    private static func makeSupervision(from op: VPSScheduleOperation, start: Date, courses: [Course]) -> ScheduleEvent {
        var end: Date = start.addingTimeInterval(defaultSupervisionDuration)
        if let resolved = resolveEnd(start: start, end: op.end) {
            end = resolved
        }
        let courseID: UUID? = resolveCourseID(rawCourseID: op.courseId, title: op.title, courses: courses)

        var title: String = "Supervision"
        if let given = nonEmpty(op.title) {
            title = given
        } else if let id = courseID {
            for course in courses where course.id == id {
                title = course.name + " Supervision"
                break
            }
        }

        return ScheduleEvent(
            kind: .supervision,
            title: title,
            courseID: courseID,
            start: start,
            end: end,
            location: op.location,
            notes: op.notes,
            handInDeadline: op.handInDeadline
        )
    }

    private static func updatedEvent(_ event: ScheduleEvent, with op: VPSScheduleOperation, courses: [Course]) -> ScheduleEvent {
        var current: ScheduleEvent = event
        let oldDuration: TimeInterval = max(30 * 60, current.duration)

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
        if let handIn = op.handInDeadline, current.kind == .supervision {
            current.handInDeadline = handIn
        }
        return current
    }

    private static func findTargetIndex(eventId: String?, in events: [ScheduleEvent]) -> Int? {
        guard let raw = nonEmpty(eventId) else { return nil }
        let wanted: String = raw.lowercased()
        for (index, event) in events.enumerated() {
            if event.id.uuidString.lowercased() == wanted { return index }
        }
        return nil
    }

    private static func resolveEnd(start: Date?, end: Date?) -> Date? {
        guard let start = start else { return end }
        if let end = end, end > start { return end }
        return start.addingTimeInterval(defaultSupervisionDuration)
    }

    private static func resolveCourseID(rawCourseID: String?, title: String?, courses: [Course]) -> UUID? {
        if let raw = nonEmpty(rawCourseID) {
            if let uuid = UUID(uuidString: raw) {
                for course in courses where course.id == uuid {
                    return uuid
                }
            }
            for course in courses where course.name.caseInsensitiveCompare(raw) == .orderedSame {
                return course.id
            }
        }
        if let title = nonEmpty(title), let matched = ICSParser.matchCourse(title: title, courses: courses) {
            return matched.id
        }
        return nil
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text = text else { return nil }
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        return trimmed
    }
}
