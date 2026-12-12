import Foundation

/// Dependency-free RFC 5545 `.ics` parser tuned for Cambridge `timetable.cam.ac.uk` lecture exports.
enum ICSParser {
    /// Maximum occurrences expanded from a single recurring VEVENT to guard against unbounded rules.
    static let maxOccurrencesPerRule = 400
    /// Default expansion horizon (weeks) when an RRULE has neither `COUNT` nor `UNTIL`.
    static let defaultUnboundedWeeks = 52
    /// Upper bound for one event's length (a garbled DTEND/DURATION must not produce year-10000 calendar dates).
    static let maxEventDuration: TimeInterval = 366 * 86_400

    private struct RawProperty {
        var name: String
        var params: [String: String]
        var value: String
    }

    private struct RawEvent {
        var uid: String?
        var summary: String?
        var location: String?
        var description: String?
        var dtStart: RawProperty?
        var dtEnd: RawProperty?
        var duration: String?
        var rrule: String?
        var exdates: [RawProperty] = []
        var recurrenceID: RawProperty?
        var status: String?
    }

    private struct ParsedDate {
        var date: Date
        var timeZone: TimeZone
        var isAllDay: Bool
    }

    // MARK: Public API

    /// Parses an `.ics` text payload into `ScheduleEvent` values (default kind `.lecture`),
    /// auto-matching event summaries to `courses`.
    static func parse(
        _ content: String,
        courses: [Course] = [],
        defaultTimeZone: TimeZone = TimeZone(identifier: "Europe/London") ?? .current
    ) -> [ScheduleEvent] {
        let lines = unfoldLines(content)
        let rawEvents = extractEvents(from: lines)

        var bySourceUID: [String: ScheduleEvent] = [:]
        var orderedKeys: [String] = []
        var overrideEvents: [RawEvent] = []

        for raw in rawEvents {
            if raw.recurrenceID != nil {
                overrideEvents.append(raw)
                continue
            }
            if raw.status?.uppercased() == "CANCELLED" {
                continue
            }
            let expanded = expandEvent(raw, courses: courses, defaultTimeZone: defaultTimeZone)
            for event in expanded {
                let key = event.sourceICSUID ?? event.id.uuidString
                if bySourceUID[key] == nil { orderedKeys.append(key) }
                bySourceUID[key] = event
            }
        }

        // Apply RECURRENCE-ID overrides (or cancellations of single occurrences).
        for raw in overrideEvents {
            guard let uid = raw.uid, let recProp = raw.recurrenceID,
                  let recDate = parseDate(recProp, defaultTimeZone: defaultTimeZone) else { continue }
            let key = occurrenceUID(baseUID: uid, start: recDate.date)
            if raw.status?.uppercased() == "CANCELLED" {
                bySourceUID.removeValue(forKey: key)
                continue
            }
            if var replacement = expandSingle(raw, sourceICSUID: key, courses: courses, defaultTimeZone: defaultTimeZone) {
                if let existing = bySourceUID[key] {
                    replacement.id = existing.id
                } else {
                    orderedKeys.append(key)
                }
                bySourceUID[key] = replacement
            }
        }

        let result = orderedKeys.compactMap { bySourceUID[$0] }
        return ScheduleMerge.sortEvents(result)
    }

    /// Parses raw `.ics` file bytes (UTF-8, falling back to ISO-Latin-1).
    static func parse(
        data: Data,
        courses: [Course] = [],
        defaultTimeZone: TimeZone = TimeZone(identifier: "Europe/London") ?? .current
    ) -> [ScheduleEvent] {
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        return parse(text, courses: courses, defaultTimeZone: defaultTimeZone)
    }

    /// Idempotently merges newly imported `.ics` events into `existing` by `sourceICSUID`.
    /// Manual events (`sourceICSUID == nil`) and imported events with other UIDs are untouched.
    static func mergeImported(
        _ imported: [ScheduleEvent],
        into existing: [ScheduleEvent]
    ) -> (events: [ScheduleEvent], summary: ICSImportSummary) {
        var result = existing
        var indexByUID: [String: Int] = [:]
        for (idx, event) in result.enumerated() {
            if let uid = event.sourceICSUID {
                indexByUID[uid] = idx
            }
        }

        var added = 0
        var updated = 0
        var matchedCourseIDs = Set<UUID>()
        var unmatchedSeen = Set<String>()
        var unmatchedTitles: [String] = []

        for event in imported {
            let finalCourseID: UUID?
            if let uid = event.sourceICSUID, let idx = indexByUID[uid] {
                var merged = event
                merged.id = result[idx].id
                // Preserve user-written notes if the imported event has none.
                if merged.notes == nil, let oldNotes = result[idx].notes {
                    merged.notes = oldNotes
                }
                // Preserve manual course override if re-import could not match a course.
                if merged.courseID == nil, let oldCourse = result[idx].courseID {
                    merged.courseID = oldCourse
                }
                finalCourseID = merged.courseID
                result[idx] = merged
                updated += 1
            } else {
                if let uid = event.sourceICSUID {
                    indexByUID[uid] = result.count
                }
                finalCourseID = event.courseID
                result.append(event)
                added += 1
            }

            if let courseID = finalCourseID {
                matchedCourseIDs.insert(courseID)
            } else if unmatchedSeen.insert(event.title).inserted {
                unmatchedTitles.append(event.title)
            }
        }

        let summary = ICSImportSummary(
            importedCount: imported.count,
            addedCount: added,
            updatedCount: updated,
            matchedCourseIDs: matchedCourseIDs,
            unmatchedTitles: unmatchedTitles
        )
        return (ScheduleMerge.sortEvents(result), summary)
    }

    // MARK: Cambridge Course Matching

    /// Matches an imported lecture summary to an existing `Course` (case-insensitive, word-boundary
    /// phrase & token matching, preferring active courses and longest specific match).
    static func matchCourse(title: String, courses: [Course]) -> Course? {
        let normTitle = normaliseForMatching(title)
        guard !normTitle.isEmpty, !courses.isEmpty else { return nil }
        let titleTokens = significantTokens(from: normTitle)

        var bestCourse: Course?
        var bestScore = 0

        for course in courses {
            let candidates = candidateNames(for: course)
            var courseScore = 0
            for candidate in candidates {
                let normCourse = normaliseForMatching(candidate)
                guard !normCourse.isEmpty else { continue }

                var score = 0
                if normTitle == normCourse {
                    score = 1000 + normCourse.count
                } else if containsWholePhrase(normCourse, in: normTitle) {
                    // Longer phrase wins: "complex methods" beats "methods"; "analysis ii" never collides with "analysis i".
                    score = 500 + normCourse.count * 4
                } else if containsWholePhrase(normTitle, in: normCourse) && titleTokens.count >= 2 {
                    score = 300 + normTitle.count * 2
                } else {
                    let courseTokens = significantTokens(from: normCourse)
                    if !courseTokens.isEmpty {
                        let shared = courseTokens.intersection(titleTokens)
                        if shared.count == courseTokens.count {
                            // Every significant word of the course appears in the title.
                            score = 400 + shared.count * 15
                        } else if courseTokens.count >= 2 && shared.count >= 2 {
                            let coverage = Double(shared.count) / Double(courseTokens.count)
                            if coverage >= 0.75 {
                                score = 200 + Int(coverage * 100) + shared.count * 10
                            }
                        }
                    }
                }

                if score > courseScore { courseScore = score }
            }

            guard courseScore > 0 else { continue }
            // Prefer non-archived courses over archived ones on equal/close matches.
            let adjusted = course.archived ? courseScore - 50 : courseScore
            if adjusted > bestScore {
                bestScore = adjusted
                bestCourse = course
            }
        }

        return bestCourse
    }

    private static func candidateNames(for course: Course) -> [String] {
        var names = [course.name]
        if let template = CourseTemplate.template(named: course.name) {
            if template.name != course.name { names.append(template.name) }
            names.append(contentsOf: template.renamedFrom)
        }
        // Strip parenthetical qualifiers like "Numerical Analysis (Part II)" as an additional candidate.
        if let open = course.name.firstIndex(of: "(") {
            let stripped = course.name[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty { names.append(stripped) }
        }
        return names
    }

    private static func normaliseForMatching(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_GB"))
        let replacedAmpersand = folded.replacingOccurrences(of: "&", with: " and ")
        var scalars: [UnicodeScalar] = []
        var lastWasSpace = true
        for scalar in replacedAmpersand.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                scalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace {
                scalars.append(" ")
                lastWasSpace = true
            }
        }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }

    private static func containsWholePhrase(_ phrase: String, in text: String) -> Bool {
        let paddedText = " " + text + " "
        let paddedPhrase = " " + phrase + " "
        return paddedText.contains(paddedPhrase)
    }

    private static let stopWords: Set<String> = [
        "and", "of", "the", "in", "for", "to", "a", "an", "on",
        "part", "ia", "ib", "ii", "iii", "maths", "mathematics",
        "lecture", "lectures", "course", "michaelmas", "lent", "easter", "term",
    ]

    private static func significantTokens(from normalised: String) -> Set<String> {
        let raw = normalised.split(separator: " ").map(String.init)
        let filtered = raw.filter { !stopWords.contains($0) }
        return Set(filtered.isEmpty ? raw : filtered)
    }

    // MARK: RFC 5545 Line Unfolding & Parsing

    /// Unfolds RFC 5545 folded lines (`CRLF` or `LF` followed by a single space or tab).
    static func unfoldLines(_ content: String) -> [String] {
        // Strip UTF-8 BOM if present and normalise line endings to `\n`.
        var text = content
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var unfolded: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), !unfolded.isEmpty {
                unfolded[unfolded.count - 1].append(String(line.dropFirst()))
            } else if !line.isEmpty {
                unfolded.append(line)
            }
        }
        return unfolded
    }

    private static func parseProperty(_ line: String) -> RawProperty? {
        // Split at the first `:` that is outside double quotes.
        var inQuotes = false
        var colonIndex: String.Index?
        for idx in line.indices {
            let ch = line[idx]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == ":" && !inQuotes {
                colonIndex = idx
                break
            }
        }
        guard let colon = colonIndex else { return nil }
        let left = String(line[..<colon])
        let value = String(line[line.index(after: colon)...])

        let segments = splitUnquoted(left, separator: ";")
        guard let rawName = segments.first?.trimmingCharacters(in: .whitespaces), !rawName.isEmpty else {
            return nil
        }
        var params: [String: String] = [:]
        for param in segments.dropFirst() {
            if let eq = param.firstIndex(of: "=") {
                let key = param[..<eq].trimmingCharacters(in: .whitespaces).uppercased()
                var val = param[param.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                    val = String(val.dropFirst().dropLast())
                }
                params[key] = val
            }
        }
        return RawProperty(name: rawName.uppercased(), params: params, value: value)
    }

    private static func splitUnquoted(_ string: String, separator: Character) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        for ch in string {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if ch == separator && !inQuotes {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        parts.append(current)
        return parts
    }

    private static func unescapeText(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        var i = value.startIndex
        while i < value.endIndex {
            let ch = value[i]
            if ch == "\\", value.index(after: i) < value.endIndex {
                let next = value.index(after: i)
                let escaped = value[next]
                switch escaped {
                case "n", "N": out.append("\n")
                case ",": out.append(",")
                case ";": out.append(";")
                case "\\": out.append("\\")
                default:
                    out.append(escaped)
                }
                i = value.index(after: next)
            } else {
                out.append(ch)
                i = value.index(after: i)
            }
        }
        return out
    }

    private static func extractEvents(from lines: [String]) -> [RawEvent] {
        var events: [RawEvent] = []
        var stack: [String] = []
        var current: RawEvent?

        for line in lines {
            guard let prop = parseProperty(line) else { continue }
            if prop.name == "BEGIN" {
                let component = prop.value.trimmingCharacters(in: .whitespaces).uppercased()
                stack.append(component)
                if component == "VEVENT" && stack.filter({ $0 == "VEVENT" }).count == 1 {
                    current = RawEvent()
                }
                continue
            }
            if prop.name == "END" {
                let component = prop.value.trimmingCharacters(in: .whitespaces).uppercased()
                if component == "VEVENT", let finished = current, stack.last == "VEVENT" {
                    events.append(finished)
                    current = nil
                }
                if !stack.isEmpty { stack.removeLast() }
                continue
            }

            // Only read properties directly belonging to the VEVENT (skip nested VALARM etc.).
            guard stack.last == "VEVENT", current != nil else { continue }
            switch prop.name {
            case "UID":
                current?.uid = prop.value.trimmingCharacters(in: .whitespacesAndNewlines)
            case "SUMMARY":
                current?.summary = unescapeText(prop.value).trimmingCharacters(in: .whitespacesAndNewlines)
            case "LOCATION":
                current?.location = unescapeText(prop.value).trimmingCharacters(in: .whitespacesAndNewlines)
            case "DESCRIPTION":
                current?.description = unescapeText(prop.value).trimmingCharacters(in: .whitespacesAndNewlines)
            case "DTSTART":
                current?.dtStart = prop
            case "DTEND":
                current?.dtEnd = prop
            case "DURATION":
                current?.duration = prop.value.trimmingCharacters(in: .whitespacesAndNewlines)
            case "RRULE":
                current?.rrule = prop.value.trimmingCharacters(in: .whitespacesAndNewlines)
            case "EXDATE":
                current?.exdates.append(prop)
            case "RECURRENCE-ID":
                current?.recurrenceID = prop
            case "STATUS":
                current?.status = prop.value.trimmingCharacters(in: .whitespacesAndNewlines)
            default:
                break
            }
        }
        return events
    }

    // MARK: Date, TimeZone & Duration Parsing

    private static func resolveTimeZone(_ tzid: String?, fallback: TimeZone) -> TimeZone {
        guard let raw = tzid?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return fallback
        }
        if let tz = TimeZone(identifier: raw) { return tz }
        // Handle common Windows / Outlook TZID aliases.
        switch raw.lowercased() {
        case "gmt standard time", "europe/london", "uk", "britain", "gb":
            return TimeZone(identifier: "Europe/London") ?? fallback
        case "utc", "gmt", "etc/utc", "etc/gmt":
            return TimeZone(secondsFromGMT: 0) ?? fallback
        default:
            return fallback
        }
    }

    private static func parseDate(_ prop: RawProperty, defaultTimeZone: TimeZone) -> ParsedDate? {
        let tz = resolveTimeZone(prop.params["TZID"], fallback: defaultTimeZone)
        let isDateOnly = prop.params["VALUE"]?.uppercased() == "DATE"
        return parseDateValue(prop.value, timeZone: tz, forceAllDay: isDateOnly)
    }

    private static func parseDateValue(_ raw: String, timeZone: TimeZone, forceAllDay: Bool = false) -> ParsedDate? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        // Basic DATE: YYYYMMDD (8 digits)
        if forceAllDay || (value.count == 8 && value.allSatisfy(\.isNumber)) {
            guard value.count >= 8,
                  let year = Int(value.prefix(4)),
                  let month = Int(value.dropFirst(4).prefix(2)),
                  let day = Int(value.dropFirst(6).prefix(2)) else { return nil }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = timeZone
            var comps = DateComponents()
            comps.year = year; comps.month = month; comps.day = day
            comps.hour = 0; comps.minute = 0; comps.second = 0
            guard let date = cal.date(from: comps) else { return nil }
            return ParsedDate(date: date, timeZone: timeZone, isAllDay: true)
        }

        // Basic DATE-TIME: YYYYMMDDTHHMMSS[Z]
        let isUTC = value.hasSuffix("Z") || value.hasSuffix("z")
        let core = isUTC ? String(value.dropLast()) : value
        guard core.count >= 15 else { return nil }
        let chars = Array(core)
        guard chars[8] == "T" || chars[8] == "t" else { return nil }
        guard let year = Int(String(chars[0..<4])),
              let month = Int(String(chars[4..<6])),
              let day = Int(String(chars[6..<8])),
              let hour = Int(String(chars[9..<11])),
              let minute = Int(String(chars[11..<13])),
              let second = Int(String(chars[13..<15])) else { return nil }

        let effectiveTZ = isUTC ? (TimeZone(secondsFromGMT: 0) ?? timeZone) : timeZone
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = effectiveTZ
        var comps = DateComponents()
        comps.year = year; comps.month = month; comps.day = day
        comps.hour = hour; comps.minute = minute; comps.second = second
        guard let date = cal.date(from: comps) else { return nil }
        return ParsedDate(date: date, timeZone: effectiveTZ, isAllDay: false)
    }

    private static func parseDuration(_ raw: String) -> TimeInterval? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !s.isEmpty else { return nil }
        var idx = s.startIndex
        var sign: Double = 1
        if s[idx] == "-" { sign = -1; idx = s.index(after: idx) }
        else if s[idx] == "+" { idx = s.index(after: idx) }
        guard idx < s.endIndex, s[idx] == "P" else { return nil }
        idx = s.index(after: idx)

        var total: TimeInterval = 0
        var inTime = false
        var numberBuffer = ""
        var parsedAny = false

        while idx < s.endIndex {
            let ch = s[idx]
            if ch == "T" {
                inTime = true
            } else if ch.isNumber {
                numberBuffer.append(ch)
            } else if let n = Double(numberBuffer) {
                parsedAny = true
                switch ch {
                case "W": total += n * 7 * 86_400
                case "D": total += n * 86_400
                case "H": total += n * 3600
                case "M": total += inTime ? n * 60 : n * 30 * 86_400
                case "S": total += n
                default: break
                }
                numberBuffer = ""
            }
            idx = s.index(after: idx)
        }
        return parsedAny ? total * sign : nil
    }

    // MARK: Event Expansion & RRULE

    private static func expandEvent(
        _ raw: RawEvent,
        courses: [Course],
        defaultTimeZone: TimeZone
    ) -> [ScheduleEvent] {
        guard let startProp = raw.dtStart,
              let startParsed = parseDate(startProp, defaultTimeZone: defaultTimeZone) else { return [] }

        let duration = resolveDuration(raw: raw, startParsed: startParsed, defaultTimeZone: defaultTimeZone)
        let title = (raw.summary?.isEmpty == false ? raw.summary! : "Lecture")
        let matchedCourseID = matchCourse(title: title, courses: courses)?.id
        let baseUID = raw.uid ?? syntheticUID(title: title, start: startParsed.date)

        guard let rruleText = raw.rrule, !rruleText.isEmpty else {
            let end = startParsed.date.addingTimeInterval(duration)
            return [ScheduleEvent(
                kind: .lecture,
                title: title,
                courseID: matchedCourseID,
                start: startParsed.date,
                end: end,
                location: raw.location,
                notes: raw.description,
                sourceICSUID: baseUID
            )]
        }

        let excluded = parseExdates(raw.exdates, defaultTimeZone: defaultTimeZone)
        let occurrenceStarts = expandRRule(
            rruleText,
            dtStart: startParsed,
            exdates: excluded,
            defaultTimeZone: defaultTimeZone
        )

        return occurrenceStarts.map { occStart in
            let occEnd = occStart.addingTimeInterval(duration)
            let occUID = occurrenceUID(baseUID: baseUID, start: occStart)
            return ScheduleEvent(
                kind: .lecture,
                title: title,
                courseID: matchedCourseID,
                start: occStart,
                end: occEnd,
                location: raw.location,
                notes: raw.description,
                sourceICSUID: occUID
            )
        }
    }

    private static func expandSingle(
        _ raw: RawEvent,
        sourceICSUID: String,
        courses: [Course],
        defaultTimeZone: TimeZone
    ) -> ScheduleEvent? {
        guard let startProp = raw.dtStart,
              let startParsed = parseDate(startProp, defaultTimeZone: defaultTimeZone) else { return nil }
        let duration = resolveDuration(raw: raw, startParsed: startParsed, defaultTimeZone: defaultTimeZone)
        let title = (raw.summary?.isEmpty == false ? raw.summary! : "Lecture")
        let matchedCourseID = matchCourse(title: title, courses: courses)?.id
        return ScheduleEvent(
            kind: .lecture,
            title: title,
            courseID: matchedCourseID,
            start: startParsed.date,
            end: startParsed.date.addingTimeInterval(duration),
            location: raw.location,
            notes: raw.description,
            sourceICSUID: sourceICSUID
        )
    }

    private static func resolveDuration(raw: RawEvent, startParsed: ParsedDate, defaultTimeZone: TimeZone) -> TimeInterval {
        if let endProp = raw.dtEnd, let endParsed = parseDate(endProp, defaultTimeZone: defaultTimeZone) {
            let delta = endParsed.date.timeIntervalSince(startParsed.date)
            if delta > 0 { return min(delta, maxEventDuration) }
        }
        if let durStr = raw.duration, let dur = parseDuration(durStr), dur > 0 {
            return min(dur, maxEventDuration)
        }
        return startParsed.isAllDay ? 86_400 : 3600
    }

    private static func parseExdates(_ props: [RawProperty], defaultTimeZone: TimeZone) -> [ParsedDate] {
        var result: [ParsedDate] = []
        for prop in props {
            let tz = resolveTimeZone(prop.params["TZID"], fallback: defaultTimeZone)
            let forceAllDay = prop.params["VALUE"]?.uppercased() == "DATE"
            for piece in prop.value.split(separator: ",") {
                if let parsed = parseDateValue(String(piece), timeZone: tz, forceAllDay: forceAllDay) {
                    result.append(parsed)
                }
            }
        }
        return result
    }

    private static func isExcluded(_ candidate: Date, exdates: [ParsedDate], calendar: Calendar) -> Bool {
        for ex in exdates {
            if ex.isAllDay {
                if calendar.isDate(candidate, inSameDayAs: ex.date) { return true }
            } else if abs(candidate.timeIntervalSince(ex.date)) < 60 {
                return true
            }
        }
        return false
    }

    private static func expandRRule(
        _ rrule: String,
        dtStart: ParsedDate,
        exdates: [ParsedDate],
        defaultTimeZone: TimeZone
    ) -> [Date] {
        var parts: [String: String] = [:]
        for item in rrule.split(separator: ";") {
            let kv = item.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                parts[String(kv[0]).trimmingCharacters(in: .whitespaces).uppercased()] =
                    String(kv[1]).trimmingCharacters(in: .whitespaces).uppercased()
            }
        }

        guard let freq = parts["FREQ"] else { return [dtStart.date] }
        // Clamped: a hostile/garbled INTERVAL (e.g. 9223372036854775807) would overflow the arithmetic below and trap.
        let interval = min(max(1, parts["INTERVAL"].flatMap(Int.init) ?? 1), 104)
        let countLimit = parts["COUNT"].flatMap(Int.init).map { min(max($0, 0), maxOccurrencesPerRule) }
        let untilDate: Date? = parts["UNTIL"].flatMap { rawUntil in
            guard let parsed = parseDateValue(rawUntil, timeZone: dtStart.timeZone) else { return nil }
            if parsed.isAllDay {
                return parsed.date.addingTimeInterval(86_400 - 1)
            }
            return parsed.date
        }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = dtStart.timeZone
        let wkst = weekdayNumber(from: parts["WKST"]) ?? 2 // Monday (RFC 5545 default)
        cal.firstWeekday = wkst

        let startTimeComponents = cal.dateComponents([.hour, .minute, .second], from: dtStart.date)
        let effectiveUntil: Date? = {
            if let untilDate { return untilDate }
            if countLimit != nil { return nil }
            return cal.date(byAdding: .weekOfYear, value: defaultUnboundedWeeks, to: dtStart.date)
        }()

        var results: [Date] = []

        switch freq {
        case "WEEKLY":
            let byDayWeekdays: [Int]
            if let byDayRaw = parts["BYDAY"] {
                let parsedDays = byDayRaw.split(separator: ",").compactMap { weekdayNumber(from: String($0)) }
                byDayWeekdays = parsedDays.isEmpty ? [cal.component(.weekday, from: dtStart.date)] : parsedDays
            } else {
                byDayWeekdays = [cal.component(.weekday, from: dtStart.date)]
            }

            // Compute offsets (0...6) from the week-start day for each BYDAY entry, sorted chronologically within the week.
            let sortedOffsets = Set(byDayWeekdays.map { ($0 - wkst + 7) % 7 }).sorted()

            // Start of the week containing dtStart (at local midnight in dtStart.timeZone).
            let startOfStartDay = cal.startOfDay(for: dtStart.date)
            let dtStartWeekday = cal.component(.weekday, from: startOfStartDay)
            let dtStartOffset = (dtStartWeekday - wkst + 7) % 7
            guard let baseWeekStart = cal.date(byAdding: .day, value: -dtStartOffset, to: startOfStartDay) else {
                return [dtStart.date]
            }

            var weekIndex = 0
            var totalGenerated = 0
            let maxWeeks = maxOccurrencesPerRule * interval + 2

            outer: while weekIndex < maxWeeks {
                guard let weekStart = cal.date(byAdding: .day, value: weekIndex * 7 * interval, to: baseWeekStart) else {
                    break
                }
                for dayOffset in sortedOffsets {
                    guard let dayMidnight = cal.date(byAdding: .day, value: dayOffset, to: weekStart) else { continue }
                    var comps = cal.dateComponents([.year, .month, .day], from: dayMidnight)
                    comps.hour = startTimeComponents.hour
                    comps.minute = startTimeComponents.minute
                    comps.second = startTimeComponents.second
                    guard let candidate = cal.date(from: comps) else { continue }

                    if candidate < dtStart.date { continue }
                    if let limit = effectiveUntil, candidate > limit { break outer }

                    // RFC 5545: COUNT counts generated instances before EXDATE removal.
                    totalGenerated += 1
                    if !isExcluded(candidate, exdates: exdates, calendar: cal) {
                        results.append(candidate)
                    }
                    if let countLimit, totalGenerated >= countLimit { break outer }
                    if results.count >= maxOccurrencesPerRule { break outer }
                }
                weekIndex += 1
            }

        case "DAILY":
            var dayIndex = 0
            var totalGenerated = 0
            while dayIndex < maxOccurrencesPerRule * interval + 2 {
                guard let dayMidnight = cal.date(byAdding: .day, value: dayIndex * interval, to: cal.startOfDay(for: dtStart.date)) else {
                    break
                }
                var comps = cal.dateComponents([.year, .month, .day], from: dayMidnight)
                comps.hour = startTimeComponents.hour
                comps.minute = startTimeComponents.minute
                comps.second = startTimeComponents.second
                guard let candidate = cal.date(from: comps) else { break }

                if let limit = effectiveUntil, candidate > limit { break }
                totalGenerated += 1
                if !isExcluded(candidate, exdates: exdates, calendar: cal) {
                    results.append(candidate)
                }
                if let countLimit, totalGenerated >= countLimit { break }
                if results.count >= maxOccurrencesPerRule { break }
                dayIndex += 1
            }

        default:
            if !isExcluded(dtStart.date, exdates: exdates, calendar: cal) {
                results.append(dtStart.date)
            }
        }

        return results
    }

    /// Maps RFC 5545 weekday tokens (`SU`, `MO`, `TU`, `WE`, `TH`, `FR`, `SA`, optionally prefixed like `1MO`)
    /// to Gregorian `Calendar` weekday integers (1 = Sunday ... 7 = Saturday).
    private static func weekdayNumber(from token: String?) -> Int? {
        guard let token else { return nil }
        let letters = String(token.uppercased().filter(\.isLetter))
        switch letters {
        case "SU": return 1
        case "MO": return 2
        case "TU": return 3
        case "WE": return 4
        case "TH": return 5
        case "FR": return 6
        case "SA": return 7
        default: return nil
        }
    }

    private static func occurrenceUID(baseUID: String, start: Date) -> String {
        "\(baseUID)#\(utcStamp(start))"
    }

    private static func syntheticUID(title: String, start: Date) -> String {
        "ics:\(normaliseForMatching(title))#\(utcStamp(start))"
    }

    private static func utcStamp(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02dT%02d%02d%02dZ",
            c.year ?? 1970, c.month ?? 1, c.day ?? 1,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }
}
