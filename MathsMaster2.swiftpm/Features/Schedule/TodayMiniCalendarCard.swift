import SwiftUI

/// Interactive daily Cambridge Maths mini-calendar placed at the top of `TodayView`:
/// - Compact Monday–Sunday week strip with color-coded day dots (lectures, supervisions, exams, sheets)
/// - 1-tap toggle to expand into a full month grid
/// - Tapping any day shows that day's Lectures & Supervisions, Due Flashcards, Example-Sheet Focus,
///   a 1-tap jump to the full Planner, and an inline AI supervision assistant.
struct TodayMiniCalendarCard: View {
    @Environment(LibraryStore.self) private var library
    @Environment(CardStore.self) private var cardStore
    @Environment(ScheduleStore.self) private var scheduleStore
    @Environment(\.openRoute) private var openRoute

    @Binding var selection: SidebarItem?

    private struct QuickEventRequest: Identifiable {
        let id = UUID()
        var existing: ScheduleEvent? = nil
        var defaultKind: ScheduleEventKind = .supervision
        var defaultStart: Date? = nil
    }

    @State private var selectedDay: CalendarDate = CalendarDate(Date())
    @State private var visibleAnchor: CalendarDate = CalendarDate(Date())
    @State private var expandedToMonth = false
    @State private var showAISupoBar = false
    @State private var eventSheetRequest: QuickEventRequest?

    private let weekdayHeaders = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 7)

    var body: some View {
        let calendar = Calendar.current
        let today = CalendarDate(Date(), calendar: calendar)
        let visibleDays = expandedToMonth
            ? MiniCalendarLogic.monthGridDays(containing: visibleAnchor, calendar: calendar)
            : MiniCalendarLogic.weekDays(containing: visibleAnchor, calendar: calendar)
        let sheetDeadlines = allSheetDeadlines
        let markers = MiniCalendarLogic.markers(
            for: visibleDays,
            events: scheduleStore.events,
            sheetDeadlines: sheetDeadlines,
            calendar: calendar
        )
        let termPos = CambridgeCalendar.position(
            of: selectedDay,
            in: CambridgeCalendar.allTerms(libraryYears: library.manifest.years),
            calendar: calendar
        )
        let dayEvents = scheduleStore.events(on: selectedDay, calendar: calendar)
        let plan = scheduleStore.studyPlan(library: library, cardStore: cardStore, calendar: calendar)

        VStack(alignment: .leading, spacing: 14) {
            Panel {
                VStack(alignment: .leading, spacing: 14) {
                    // Calendar header & controls
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(monthTitle(for: visibleAnchor, calendar: calendar))
                                .font(.headline)
                                .foregroundStyle(Theme.ink)
                            if let termPos {
                                Text(termPos.label)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Theme.accent)
                            }
                        }

                        Spacer()

                        if selectedDay != today || visibleAnchor != today {
                            Button("Today") {
                                withAnimation(.snappy) {
                                    selectedDay = today
                                    visibleAnchor = today
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        HStack(spacing: 4) {
                            Button {
                                stepCalendar(forward: false, calendar: calendar)
                            } label: {
                                Image(systemName: "chevron.left")
                                    .frame(width: 28, height: 28)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityLabel(expandedToMonth ? "Previous month" : "Previous week")

                            Button {
                                stepCalendar(forward: true, calendar: calendar)
                            } label: {
                                Image(systemName: "chevron.right")
                                    .frame(width: 28, height: 28)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityLabel(expandedToMonth ? "Next month" : "Next week")
                        }

                        Button {
                            withAnimation(.snappy) {
                                expandedToMonth.toggle()
                                visibleAnchor = selectedDay
                            }
                        } label: {
                            Label(expandedToMonth ? "Week" : "Month", systemImage: expandedToMonth ? "chevron.up" : "chevron.down")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    // Weekday headers
                    LazyVGrid(columns: gridColumns, spacing: 4) {
                        ForEach(weekdayHeaders, id: \.self) { label in
                            Text(label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Theme.ink2)
                                .frame(maxWidth: .infinity)
                        }
                    }

                    // Day cells (compact 7-day strip or full month grid)
                    LazyVGrid(columns: gridColumns, spacing: 6) {
                        ForEach(visibleDays, id: \.self) { day in
                            dayCell(
                                day: day,
                                isToday: day == today,
                                isSelected: day == selectedDay,
                                inActiveMonth: !expandedToMonth || (day.month == visibleAnchor.month && day.year == visibleAnchor.year),
                                marker: markers[day] ?? MiniCalendarDayMarker()
                            )
                        }
                    }

                    // Dot legend
                    HStack(spacing: 14) {
                        legendDot(color: Theme.accent, label: "Lectures")
                        legendDot(color: Theme.easy, label: "Supervisions")
                        legendDot(color: Theme.again, label: "Exams")
                        legendDot(color: Theme.good, label: "Sheets")
                        HStack(spacing: 4) {
                            Image(systemName: "tray.and.arrow.up.fill").font(.system(size: 8)).foregroundStyle(Theme.hard)
                            Text("Hand-ins")
                        }
                        Spacer()
                    }
                    .font(.caption2)
                    .foregroundStyle(Theme.ink2)

                    Divider()

                    // Selected-day detail header + actions
                    HStack(alignment: .center, spacing: 8) {
                        Text(selectedDayHeading(selectedDay, today: today, calendar: calendar))
                            .font(.headline)
                            .foregroundStyle(selectedDay == today ? Theme.accent : Theme.ink)
                        Spacer()
                        Button {
                            withAnimation(.snappy) { showAISupoBar.toggle() }
                        } label: {
                            Label("AI Supo", systemImage: "sparkles")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(showAISupoBar ? Theme.accent : nil)
                        .controlSize(.small)

                        Button {
                            let defaultStart = defaultStartDate(for: selectedDay, calendar: calendar)
                            eventSheetRequest = QuickEventRequest(defaultKind: .supervision, defaultStart: defaultStart)
                        } label: {
                            Image(systemName: "plus")
                                .font(.caption.weight(.bold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Add event on selected day")

                        Button {
                            selection = .planner
                        } label: {
                            Label("Planner", systemImage: "calendar")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    // Hand-ins due on the selected day, linked to their supervision
                    let dayHandIns = scheduleStore.events.filter { $0.kind == .supervision && $0.handInOccursOn(selectedDay, calendar: calendar) }
                    if !dayHandIns.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(dayHandIns) { supervision in
                                HandInDueRow(supervision: supervision, compact: true) {
                                    eventSheetRequest = QuickEventRequest(existing: supervision)
                                }
                            }
                        }
                    }

                    // Selected day's Lectures, Supervisions & Exams
                    if dayEvents.isEmpty && dayHandIns.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "sun.max")
                                .foregroundStyle(Theme.ink2)
                            Text(selectedDay == today
                                 ? "No lectures or supervisions scheduled today."
                                 : "No lectures or supervisions on this day.")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                        }
                        .padding(.vertical, 4)
                    } else if !dayEvents.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(dayEvents) { event in
                                dayEventRow(event)
                            }
                        }
                    }

                    // Due Flashcards + Example-Sheet Focus strip for the selected day
                    dayFocusGrid(selectedDay: selectedDay, today: today, plan: plan, calendar: calendar)
                }
            }

            if showAISupoBar {
                AISupervisionBar(compact: true)
            }
        }
        .sheet(item: $eventSheetRequest) { req in
            ScheduleEventSheet(
                existing: req.existing,
                defaultKind: req.defaultKind,
                defaultStart: req.defaultStart
            )
        }
    }

    // MARK: Day Cell & Legend

    private func dayCell(
        day: CalendarDate,
        isToday: Bool,
        isSelected: Bool,
        inActiveMonth: Bool,
        marker: MiniCalendarDayMarker
    ) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.18)) {
                selectedDay = day
                if expandedToMonth && day.month != visibleAnchor.month {
                    visibleAnchor = day
                }
            }
        } label: {
            VStack(spacing: 4) {
                Text("\(day.day)")
                    .font(.callout.weight(isSelected || isToday ? .bold : .medium))
                    .monospacedDigit()
                    .foregroundStyle(
                        isSelected
                            ? Color.white
                            : (isToday ? Theme.accent : (inActiveMonth ? Theme.ink : Theme.ink2.opacity(0.45)))
                    )
                    .frame(width: 32, height: 32)
                    .background {
                        if isSelected {
                            Circle().fill(Theme.accent)
                        } else if isToday {
                            Circle().fill(Theme.accentSoft)
                        }
                    }

                HStack(spacing: 3) {
                    if marker.hasLecture { Circle().fill(Theme.accent).frame(width: 5, height: 5) }
                    if marker.hasSupervision { Circle().fill(Theme.easy).frame(width: 5, height: 5) }
                    if marker.hasExam { Circle().fill(Theme.again).frame(width: 5, height: 5) }
                    if marker.hasStudyBlockOrSheet { Circle().fill(Theme.good).frame(width: 5, height: 5) }
                    if marker.hasHandIn {
                        Image(systemName: "tray.and.arrow.up.fill").font(.system(size: 6)).foregroundStyle(Theme.hard)
                    }
                }
                .frame(height: 6)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
        }
    }

    // MARK: Selected-Day Rows & Focus Tiles

    private func dayEventRow(_ event: ScheduleEvent) -> some View {
        let course = event.courseID.flatMap { library.manifest.course($0) }
        let tint = course?.colour.color ?? kindAccent(event.kind)

        return Button {
            eventSheetRequest = QuickEventRequest(existing: event)
        } label: {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 2.5)
                    .fill(tint)
                    .frame(width: 4, height: 36)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(event.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        Text(event.kind.displayName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(tint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(tint.opacity(0.12), in: Capsule())
                        if event.isEstimated {
                            Text("Estimated — tap to edit")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Theme.hard)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Theme.hard.opacity(0.14), in: Capsule())
                        }
                    }

                    HStack(spacing: 8) {
                        Text("\(event.start.formatted(.dateTime.hour().minute()))–\(event.end.formatted(.dateTime.hour().minute()))")
                            .monospacedDigit()
                        if let loc = event.location {
                            Text("· \(loc)").lineLimit(1)
                        }
                        if let sheet = event.linkedSheetName {
                            Text("· \(sheet)").lineLimit(1)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(Theme.ink2)

                    if let handIn = event.handInDeadline, event.kind == .supervision {
                        HandInBadge(deadline: handIn)
                    }
                }

                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.ink2.opacity(0.6))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Theme.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func dayFocusGrid(
        selectedDay: CalendarDate,
        today: CalendarDate,
        plan: StudyPlan,
        calendar: Calendar
    ) -> some View {
        let isToday = selectedDay == today
        let todayMastery = ExamMastery.todayCounts(from: cardStore.allCoursesMasterySummaries())
        let futureSpotCount = isToday
            ? todayMastery.total
            : cardStore.scheduledSpotRepeatCount(on: selectedDay, calendar: calendar)
        let matchingSheets = sheets(on: selectedDay)
        let fallbackSupo = plan.upcomingSupervisions.first

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                dueCardsTile(isToday: isToday, todayMastery: todayMastery, futureSpotCount: futureSpotCount)
                sheetFocusTile(matchingSheets: matchingSheets, fallbackSupo: fallbackSupo)
            }
            VStack(spacing: 10) {
                dueCardsTile(isToday: isToday, todayMastery: todayMastery, futureSpotCount: futureSpotCount)
                sheetFocusTile(matchingSheets: matchingSheets, fallbackSupo: fallbackSupo)
            }
        }
    }

    private func dueCardsTile(isToday: Bool, todayMastery: TodayMasteryCounts, futureSpotCount: Int) -> some View {
        let todaySummaryText: String = {
            if todayMastery.total > 0 {
                if todayMastery.spotRepeatsDue > 0 && todayMastery.dailyPassQuota > 0 {
                    return "\(todayMastery.total) to study (\(todayMastery.dailyPassQuota) pass · \(todayMastery.spotRepeatsDue) spot-repeat)"
                } else if todayMastery.spotRepeatsDue > 0 {
                    return "\(todayMastery.total) to study (\(todayMastery.spotRepeatsDue) spot-repeat\(todayMastery.spotRepeatsDue == 1 ? "" : "s"))"
                } else {
                    return "\(todayMastery.total) to study (daily pass)"
                }
            } else if todayMastery.activeCourseCount > 0 {
                return "All caught up for today"
            } else if todayMastery.uninitialisedCourseCount > 0 {
                return "No active decks initialised yet"
            } else {
                return "All caught up for today"
            }
        }()

        return HStack(spacing: 10) {
            Image(systemName: "rectangle.on.rectangle.angled")
                .font(.title3)
                .foregroundStyle(Theme.accent)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(isToday ? "Today's Flashcards" : "Scheduled Spot-Repeats")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.ink2)
                if isToday {
                    Text(todaySummaryText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(2)
                } else {
                    Text(futureSpotCount > 0 ? "\(futureSpotCount) spot-repeat\(futureSpotCount == 1 ? "" : "s") scheduled" : "No spot-repeats scheduled yet")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            if isToday && todayMastery.total > 0 {
                Button("Study") {
                    openRoute(.review(.all))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func sheetFocusTile(
        matchingSheets: [DocumentSummary],
        fallbackSupo: SupervisionPlanItem?
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "list.number")
                .font(.title3)
                .foregroundStyle(Theme.good)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text("Example-Sheet Focus")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.ink2)
                if let first = matchingSheets.first {
                    let courseName = library.course(of: first)?.name
                    let title = [courseName, first.title].compactMap { $0 }.joined(separator: " · ")
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(2)
                } else if let supo = fallbackSupo {
                    Text(supo.targetSummary)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(2)
                } else {
                    Text("No sheet deadlines yet — link a sheet in Planner")
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink2)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            if let first = matchingSheets.first {
                Button("Open") {
                    openRoute(.document(first))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else if let course = fallbackSupo?.course {
                Button("Course") {
                    selection = .course(course.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: Helpers

    private var allSheetDeadlines: [CalendarDate] {
        library.allDocuments.flatMap { doc -> [CalendarDate] in
            guard doc.kind == .exampleSheet, let sheet = doc.sheet else { return [] }
            return [sheet.supervisionDate, sheet.handInDate].compactMap { $0 }
        }
    }

    private func sheets(on day: CalendarDate) -> [DocumentSummary] {
        library.allDocuments.filter { doc in
            guard doc.kind == .exampleSheet, let sheet = doc.sheet else { return false }
            return sheet.supervisionDate == day || sheet.handInDate == day
        }
    }

    private func stepCalendar(forward: Bool, calendar: Calendar) {
        withAnimation(.snappy) {
            if expandedToMonth {
                let firstOfMonth = CalendarDate(year: visibleAnchor.year, month: visibleAnchor.month, day: 1).date(in: calendar)
                if let shifted = calendar.date(byAdding: .month, value: forward ? 1 : -1, to: firstOfMonth) {
                    visibleAnchor = CalendarDate(shifted, calendar: calendar)
                }
            } else {
                visibleAnchor = visibleAnchor.adding(days: forward ? 7 : -7, calendar: calendar)
                selectedDay = selectedDay.adding(days: forward ? 7 : -7, calendar: calendar)
            }
        }
    }

    private func monthTitle(for day: CalendarDate, calendar: Calendar) -> String {
        day.date(in: calendar).formatted(.dateTime.month(.wide).year())
    }

    private func selectedDayHeading(_ day: CalendarDate, today: CalendarDate, calendar: Calendar) -> String {
        let delta = today.days(to: day, calendar: calendar)
        let prefix: String
        switch delta {
        case 0: prefix = "Today · "
        case 1: prefix = "Tomorrow · "
        case -1: prefix = "Yesterday · "
        default: prefix = ""
        }
        return prefix + day.date(in: calendar).formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
    }

    private func defaultStartDate(for day: CalendarDate, calendar: Calendar) -> Date {
        let midnight = day.date(in: calendar)
        return calendar.date(bySettingHour: 14, minute: 0, second: 0, of: midnight) ?? midnight
    }

    private func kindAccent(_ kind: ScheduleEventKind) -> Color {
        switch kind {
        case .lecture: return Theme.accent
        case .supervision: return Theme.easy
        case .exam: return Theme.again
        case .studyBlock: return Theme.good
        }
    }
}
