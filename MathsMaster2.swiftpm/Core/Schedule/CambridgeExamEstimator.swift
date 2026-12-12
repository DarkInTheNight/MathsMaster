import Foundation

/// Generates estimated Cambridge Mathematical Tripos exam dates (Papers 1–4 in early June)
/// clearly marked `isEstimated = true` so the student can track countdowns before the official
/// Cambridge exam timetable is published, then tap any exam to adjust the exact date/time.
enum CambridgeExamEstimator {
    /// Generates Papers 1–4 for the chosen Tripos part and exam calendar year (e.g. `.partIB`, `2027`).
    /// Standard Cambridge Maths Tripos papers run 09:00–12:00 `Europe/London` on consecutive
    /// early-June weekdays (skipping Saturday and Sunday).
    static func estimatedExams(
        part: TriposPart,
        examYear: Int,
        timeZone: TimeZone = TimeZone(identifier: "Europe/London") ?? .current
    ) -> [ScheduleEvent] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone

        // Typical Cambridge Mathematical Tripos early-June start day:
        // Part IB / Part II normally begin on the first weekday of June (or Tue/Mon of Easter Week 6);
        // Part IA normally sits in the first week of June as well (starting June 1 or next weekday).
        let baseStartDay: Int
        switch part {
        case .partIA: baseStartDay = 3
        case .partIB: baseStartDay = 1
        case .partII: baseStartDay = 1
        }

        guard var cursor = cal.date(from: DateComponents(year: examYear, month: 6, day: baseStartDay, hour: 9, minute: 0, second: 0)) else {
            return []
        }

        var exams: [ScheduleEvent] = []
        for paper in 1...4 {
            // Advance past Saturday (7) or Sunday (1).
            while true {
                let weekday = cal.component(.weekday, from: cursor)
                if weekday != 1 && weekday != 7 { break }
                guard let next = cal.date(byAdding: .day, value: 1, to: cursor) else { break }
                cursor = next
            }

            let start = cursor
            let end = start.addingTimeInterval(3 * 60 * 60)
            let uid = "estimated-tripos-\(part.rawValue)-\(examYear)-paper-\(paper)"
            let event = ScheduleEvent(
                kind: .exam,
                title: "\(part.displayName) \(examYear) · Paper \(paper)",
                courseID: nil,
                start: start,
                end: end,
                location: "Cambridge Exam Hall (TBC)",
                notes: "Estimated — tap to edit once the official Cambridge Tripos timetable is published.",
                linkedSheetName: nil,
                sourceICSUID: uid,
                isEstimated: true
            )
            exams.append(event)

            if let next = cal.date(byAdding: .day, value: 1, to: cursor) {
                cursor = next
            }
        }
        return exams
    }

    /// Idempotently merges generated estimated exams into `existing` without duplicating
    /// any paper that already exists (by `sourceICSUID` or matching title).
    static func mergeEstimated(
        _ generated: [ScheduleEvent],
        into existing: [ScheduleEvent]
    ) -> (events: [ScheduleEvent], addedCount: Int) {
        let existingUIDs = Set(existing.compactMap(\.sourceICSUID))
        let existingTitles = Set(existing.filter { $0.kind == .exam }.map { $0.title.lowercased() })

        var result = existing
        var added = 0
        for exam in generated {
            if let uid = exam.sourceICSUID, existingUIDs.contains(uid) { continue }
            if existingTitles.contains(exam.title.lowercased()) { continue }
            result.append(exam)
            added += 1
        }
        return (ScheduleMerge.sortEvents(result), added)
    }

    /// Infers the most relevant upcoming Cambridge Tripos exam year (June of `now`'s year if before July,
    /// otherwise June of the following year).
    static func defaultExamYear(relativeTo now: Date = Date(), calendar: Calendar = .current) -> Int {
        let comps = calendar.dateComponents([.year, .month], from: now)
        let year = comps.year ?? 2027
        let month = comps.month ?? 1
        return month >= 7 ? year + 1 : year
    }
}
