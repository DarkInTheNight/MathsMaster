import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Calendar & Tripos Planner: imported `.ics` lectures, supervisions, exams, and study blocks.
struct PlannerView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(CardStore.self) private var cardStore
    @Environment(ScheduleStore.self) private var scheduleStore
    @Environment(\.openRoute) private var openRoute

    @Binding var selection: SidebarItem?

    enum PlannerTab: String, CaseIterable, Hashable {
        case agenda = "Upcoming"
        case week = "Week Grid"
        case examsAndSupos = "Exams & Supos"
    }

    private struct EditorSheetRequest: Identifiable {
        let id = UUID()
        var existing: ScheduleEvent? = nil
        var defaultKind: ScheduleEventKind = .supervision
        var defaultCourseID: UUID? = nil
        var defaultSheetName: String? = nil
        var defaultStart: Date? = nil
    }

    @State private var tab: PlannerTab = .agenda
    @State private var weekStart: CalendarDate = StudyPlanner.startOfWeek(containing: CalendarDate(Date()))
    @State private var showPastAgenda = false
    @State private var sortExamsByPriority = false
    @State private var pickingICS = false
    @State private var editorRequest: EditorSheetRequest?
    @State private var pendingDelete: DeleteRequest?
    @State private var showingICalPanel = false
    @State private var newICalURL = ""
    @State private var estimatedExamsNotice: String?
    @State private var copyingFeedURL = false
    @State private var copiedFeedURL = false
    @State private var feedError: String?

    private static let icsTypes: [UTType] = {
        var types: [UTType] = []
        if let ics = UTType(filenameExtension: "ics") { types.append(ics) }
        types.append(.calendarEvent)
        types.append(.data)
        return types
    }()

    var body: some View {
        let plan = scheduleStore.studyPlan(library: library, cardStore: cardStore)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerBar
                quickActionBar
                bannersSection
                if showingICalPanel || !scheduleStore.icalURLs.isEmpty {
                    icalSubscriptionPanel
                }
                AISupervisionBar()

                Picker("View", selection: $tab) {
                    ForEach(PlannerTab.allCases, id: \.self) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 480)

                switch tab {
                case .agenda:
                    agendaSection(plan: plan)
                case .week:
                    weekGridSection
                case .examsAndSupos:
                    examsAndSuposSection(plan: plan)
                }
            }
            .padding(24)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.background)
        .navigationTitle("Planner")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if !scheduleStore.icalURLs.isEmpty {
                    Button {
                        Task { _ = await scheduleStore.refreshICalFeeds(courses: library.manifest.courses) }
                    } label: {
                        if scheduleStore.isRefreshingICal {
                            ProgressView()
                        } else {
                            Label("Refresh Lectures", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(scheduleStore.isRefreshingICal)
                }

                Button {
                    withAnimation(.snappy) { showingICalPanel.toggle() }
                } label: {
                    Label("Subscribe .ical", systemImage: "link.badge.plus")
                }

                Menu {
                    Button {
                        pickingICS = true
                    } label: {
                        Label("Import .ics File", systemImage: "square.and.arrow.down")
                    }
                    Divider()
                    Button {
                        editorRequest = EditorSheetRequest(defaultKind: .supervision)
                    } label: {
                        Label("Add Supervision", systemImage: ScheduleEventKind.supervision.systemImage)
                    }
                    Button {
                        editorRequest = EditorSheetRequest(defaultKind: .exam)
                    } label: {
                        Label("Add Exam", systemImage: ScheduleEventKind.exam.systemImage)
                    }
                    Button {
                        editorRequest = EditorSheetRequest(defaultKind: .studyBlock)
                    } label: {
                        Label("Plan Sheet Work", systemImage: ScheduleEventKind.studyBlock.systemImage)
                    }
                    Button {
                        editorRequest = EditorSheetRequest(defaultKind: .lecture)
                    } label: {
                        Label("Add Lecture", systemImage: ScheduleEventKind.lecture.systemImage)
                    }
                    if scheduleStore.importedLectureCount > 0 {
                        Divider()
                        Button(role: .destructive) {
                            let count = scheduleStore.importedLectureCount
                            pendingDelete = DeleteRequest(
                                name: "\(count) imported lectures",
                                message: "This removes all .ics imported lectures from your planner. Your supervisions, exams, and study blocks stay.",
                                confirmLabel: "Remove lectures"
                            ) {
                                await scheduleStore.deleteImportedLectures()
                            }
                        } label: {
                            Label("Remove imported lectures", systemImage: "trash")
                        }
                    }
                } label: {
                    Label("Add", systemImage: "plus")
                }
            }
        }
        .fileImporter(isPresented: $pickingICS, allowedContentTypes: Self.icsTypes) { result in
            switch result {
            case .success(let url):
                Task {
                    _ = await scheduleStore.importICS(from: url, courses: library.manifest.courses)
                }
            case .failure(let error):
                scheduleStore.lastError = "Couldn't open the .ics file: \(error.localizedDescription)"
            }
        }
        .sheet(item: $editorRequest) { req in
            ScheduleEventSheet(
                existing: req.existing,
                defaultKind: req.defaultKind,
                defaultCourseID: req.defaultCourseID,
                defaultSheetName: req.defaultSheetName,
                defaultStart: req.defaultStart
            )
        }
        .deleteConfirmation($pendingDelete)
    }

    // MARK: Header & Quick Actions

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Planner").font(.largeTitle.bold())
            Text(headerSubtitle).font(.title3).foregroundStyle(Theme.ink2)
        }
    }

    private var headerSubtitle: String {
        let dateText = Date().formatted(.dateTime.weekday(.wide).day().month(.wide))
        if let position = library.termPosition {
            return "\(dateText) · \(position.label)"
        }
        return dateText
    }

    private var quickActionBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                if !scheduleStore.icalURLs.isEmpty {
                    Button {
                        Task { _ = await scheduleStore.refreshICalFeeds(courses: library.manifest.courses) }
                    } label: {
                        Label(
                            scheduleStore.isRefreshingICal ? "Refreshing…" : "Refresh Lectures",
                            systemImage: "arrow.clockwise"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(scheduleStore.isRefreshingICal)
                } else {
                    Button {
                        withAnimation(.snappy) { showingICalPanel = true }
                    } label: {
                        Label("Subscribe to .ical URL", systemImage: "link.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button {
                    editorRequest = EditorSheetRequest(defaultKind: .supervision)
                } label: {
                    Label("Add Supervision", systemImage: "person.2")
                }
                .buttonStyle(.bordered)

                Button {
                    Task { await addEstimatedExams(part: library.currentPart, year: library.currentStartYear + 1) }
                } label: {
                    Label("Add estimated \(library.currentPart.displayName) \(String(library.currentStartYear + 1)) exams", systemImage: "graduationcap")
                }
                .buttonStyle(.bordered)

                Button {
                    editorRequest = EditorSheetRequest(defaultKind: .exam)
                } label: {
                    Label("Add Exam", systemImage: "doc.text.magnifyingglass")
                }
                .buttonStyle(.bordered)

                Button {
                    editorRequest = EditorSheetRequest(defaultKind: .studyBlock)
                } label: {
                    Label("Plan Sheet Work", systemImage: "pencil.and.outline")
                }
                .buttonStyle(.bordered)

                Button {
                    pickingICS = true
                } label: {
                    Label("Import .ics File", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var icalSubscriptionPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("Live .ical Calendar Feeds", systemImage: "calendar.badge.clock")
                        .font(.headline)
                        .foregroundStyle(Theme.accent)
                    Spacer()
                    if !scheduleStore.icalURLs.isEmpty {
                        Button {
                            Task { _ = await scheduleStore.refreshICalFeeds(courses: library.manifest.courses) }
                        } label: {
                            if scheduleStore.isRefreshingICal {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.mini)
                                    Text("Refreshing…")
                                }
                            } else {
                                Label("Refresh Lectures", systemImage: "arrow.clockwise")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(scheduleStore.isRefreshingICal)
                    }
                    if showingICalPanel {
                        Button {
                            withAnimation(.snappy) { showingICalPanel = false }
                        } label: {
                            Image(systemName: "chevron.up")
                                .foregroundStyle(Theme.ink2)
                                .padding(4)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Collapse .ical panel")
                    }
                }

                if !scheduleStore.icalURLs.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(scheduleStore.icalURLs, id: \.self) { urlStr in
                            HStack(spacing: 8) {
                                Image(systemName: "link")
                                    .font(.caption)
                                    .foregroundStyle(Theme.accent)
                                Text(redactedFeedLabel(urlStr))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                                Spacer()
                                Button(role: .destructive) {
                                    Task { await scheduleStore.removeICalURL(urlStr) }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(Theme.ink2)
                                .accessibilityLabel("Remove calendar subscription")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Theme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }

                if showingICalPanel || scheduleStore.icalURLs.isEmpty {
                    HStack(alignment: .top, spacing: 10) {
                        TextEntryField(
                            "Paste Cambridge timetable .ical URL (https://…)",
                            text: $newICalURL,
                            kind: .code,
                            showMic: false,
                            onSubmit: { Task { await subscribeNewICalURL() } }
                        )
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        Button {
                            Task { await subscribeNewICalURL() }
                        } label: {
                            Label("Subscribe", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(scheduleStore.isRefreshingICal || newICalURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Text("Paste your timetable.cam.ac.uk .ical subscription link. Saved privately in your iCloud library’s schedule.json — never uploaded to git.")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                } else {
                    Button {
                        withAnimation(.snappy) { showingICalPanel = true }
                    } label: {
                        Label("Add another .ical URL", systemImage: "plus.circle")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    @ViewBuilder
    private var bannersSection: some View {
        if let summary = scheduleStore.lastImportSummary {
            Panel {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.good)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(summary.headline).font(.headline)
                        if !summary.detail.isEmpty {
                            Text(summary.detail).font(.subheadline).foregroundStyle(Theme.ink2)
                        }
                        if !summary.unmatchedTitles.isEmpty {
                            let sample = summary.unmatchedTitles.prefix(3).joined(separator: ", ")
                            Text("Not linked to a course: \(sample)\(summary.unmatchedTitles.count > 3 ? "…" : "")")
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                    Spacer()
                    Button {
                        scheduleStore.lastImportSummary = nil
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundStyle(Theme.ink2)
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss import summary")
                }
            }
        }

        if let notice = estimatedExamsNotice {
            Panel {
                HStack(spacing: 12) {
                    Image(systemName: "graduationcap.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.accent)
                    Text(notice).font(.subheadline)
                    Spacer()
                    Button {
                        estimatedExamsNotice = nil
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundStyle(Theme.ink2)
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        if let error = scheduleStore.lastError {
            Panel {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.again)
                    Text(error).font(.subheadline)
                    Spacer()
                    Button {
                        scheduleStore.lastError = nil
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundStyle(Theme.ink2)
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: Tab 1 — Upcoming / Agenda

    @ViewBuilder
    private func agendaSection(plan: StudyPlan) -> some View {
        if scheduleStore.events.isEmpty {
            emptyStatePanel
        } else {
            // Study plan highlights right at the top of Upcoming
            if !plan.upcomingSupervisions.isEmpty || !plan.prioritizedExamFocus.isEmpty || !plan.upcomingHandIns.isEmpty {
                studyFocusStrip(plan: plan)
            }

            let calendar = Calendar.current
            let startOfToday = calendar.startOfDay(for: Date())
            let filteredEvents = scheduleStore.events.filter { event in
                showPastAgenda || event.end >= startOfToday
            }

            HStack {
                Text(showPastAgenda ? "All scheduled events" : "Upcoming schedule")
                    .font(.title2.bold())
                Spacer()
                Button(showPastAgenda ? "Hide past" : "Show past") {
                    showPastAgenda.toggle()
                }
                .font(.subheadline.weight(.medium))
                .buttonStyle(.bordered)
            }

            if filteredEvents.isEmpty {
                Panel {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No upcoming events scheduled.")
                            .font(.headline)
                        Text("Import your Cambridge lecture .ics timetable or add a supervision, exam, or study block above.")
                            .foregroundStyle(Theme.ink2)
                    }
                }
            } else {
                let grouped = HandInPlanning.agenda(
                    events: filteredEvents,
                    includePast: showPastAgenda,
                    startOfToday: startOfToday,
                    calendar: calendar
                )
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(grouped, id: \.day) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            daySectionHeader(group.day, calendar: calendar)
                            Panel {
                                VStack(alignment: .leading, spacing: 12) {
                                    ForEach(Array(group.entries.enumerated()), id: \.element.id) { index, entry in
                                        if index > 0 { Divider() }
                                        agendaRow(entry)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func studyFocusStrip(plan: StudyPlan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Study plan focus").font(.title2.bold())
            Panel {
                VStack(alignment: .leading, spacing: 12) {
                    if let nextHandIn = plan.upcomingHandIns.first {
                        HandInDueRow(supervision: nextHandIn.event, compact: true) {
                            editorRequest = EditorSheetRequest(existing: nextHandIn.event)
                        }
                        HStack(spacing: 8) {
                            HandInBadge(deadline: nextHandIn.deadline)
                            if nextHandIn.remainingQuestions > 0 {
                                Text("\(nextHandIn.remainingQuestions) question\(nextHandIn.remainingQuestions == 1 ? "" : "s") to go")
                                    .font(.caption)
                                    .foregroundStyle(Theme.ink2)
                            }
                        }
                        Divider()
                    }
                    if let nextSupo = plan.upcomingSupervisions.first {
                        HStack(spacing: 12) {
                            Image(systemName: "person.2.fill")
                                .foregroundStyle(courseColor(for: nextSupo.event.courseID))
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(nextSupo.targetSummary).font(.headline)
                                Text(countdownLabel(days: nextSupo.daysUntil) + " · " + timeRangeText(nextSupo.event))
                                    .font(.caption)
                                    .foregroundStyle(Theme.ink2)
                            }
                            Spacer()
                            Button("Plan work") {
                                editorRequest = EditorSheetRequest(
                                    defaultKind: .studyBlock,
                                    defaultCourseID: nextSupo.event.courseID,
                                    defaultSheetName: nextSupo.linkedSheet?.title ?? nextSupo.event.linkedSheetName
                                )
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    if plan.upcomingSupervisions.first != nil && plan.prioritizedExamFocus.first != nil {
                        Divider()
                    }

                    if let topExam = plan.prioritizedExamFocus.first {
                        HStack(spacing: 12) {
                            Image(systemName: "flag.fill")
                                .foregroundStyle(courseColor(for: topExam.event.courseID))
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(topExam.displaySubject) exam in \(countdownLabel(days: topExam.daysUntil).lowercased())")
                                    .font(.headline)
                                Text(topExam.focusSuggestion)
                                    .font(.caption)
                                    .foregroundStyle(Theme.ink2)
                            }
                            Spacer()
                            if let course = topExam.course, topExam.totalCards > 0 {
                                Button("Review") {
                                    openRoute(.review(.course(course.id)))
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            } else {
                                Button("Exams & Supos") {
                                    tab = .examsAndSupos
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func agendaRow(_ entry: AgendaEntry) -> some View {
        switch entry {
        case .event(let event):
            eventRow(event)
        case .handIn(let supervision):
            HandInDueRow(supervision: supervision) {
                editorRequest = EditorSheetRequest(existing: supervision)
            }
            .contextMenu {
                Button {
                    editorRequest = EditorSheetRequest(existing: supervision)
                } label: {
                    Label("Open supervision", systemImage: "person.2")
                }
            }
        }
    }

    private func eventRow(_ event: ScheduleEvent) -> some View {
        let course = event.courseID.flatMap { library.manifest.course($0) }
        let color = course?.colour.color ?? kindAccent(event.kind)

        return Button {
            editorRequest = EditorSheetRequest(existing: event)
        } label: {
            HStack(alignment: .center, spacing: 14) {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(color)
                    .frame(width: 5, height: 46)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(event.title)
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        kindBadge(event.kind, color: color)
                        if event.isEstimated {
                            estimatedBadge
                        }
                    }

                    HStack(spacing: 10) {
                        Label(timeRangeText(event), systemImage: "clock")
                        if let loc = event.location {
                            Label(loc, systemImage: "mappin.and.ellipse")
                                .lineLimit(1)
                        }
                        if let sheet = event.linkedSheetName {
                            Label(sheet, systemImage: "list.number")
                                .lineLimit(1)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(Theme.ink2)

                    if let handIn = event.handInDeadline, event.kind == .supervision {
                        HandInBadge(deadline: handIn)
                    }

                    if let course {
                        Text(course.name)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(color)
                    }
                }

                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.ink2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                editorRequest = EditorSheetRequest(existing: event)
            } label: {
                Label("Edit", systemImage: "pencil")
            }
            if let course {
                Button {
                    selection = .course(course.id)
                } label: {
                    Label("Open \(course.name)", systemImage: "folder")
                }
            }
            Divider()
            Button(role: .destructive) {
                askDelete(scheduleStore.deleteRequest(for: event))
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private var emptyStatePanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                Label("Your Tripos Planner is ready", systemImage: "calendar")
                    .font(.title3.bold())
                Text("Subscribe to your Cambridge lecture .ical URL (from timetable.cam.ac.uk), add supervisions with AI or voice, or seed estimated Tripos exam dates.")
                    .foregroundStyle(Theme.ink2)
                HStack(spacing: 12) {
                    Button {
                        withAnimation(.snappy) { showingICalPanel = true }
                    } label: {
                        Label("Subscribe to .ical URL", systemImage: "link.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        Task { await addEstimatedExams(part: library.currentPart, year: library.currentStartYear + 1) }
                    } label: {
                        Label("Add estimated \(library.currentPart.displayName) \(String(library.currentStartYear + 1)) exams", systemImage: "graduationcap")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        pickingICS = true
                    } label: {
                        Label("Import .ics File", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: Tab 2 — Week Grid

    private var weekGridSection: some View {
        let calendar = Calendar.current
        let days = (0..<7).map { weekStart.adding(days: $0, calendar: calendar) }
        let weekEvents = scheduleStore.events(inWeekStarting: weekStart, calendar: calendar)
        let termLabel = CambridgeCalendar.position(
            of: weekStart.adding(days: 3, calendar: calendar),
            in: CambridgeCalendar.allTerms(libraryYears: library.manifest.years),
            calendar: calendar
        )

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Button {
                    weekStart = weekStart.adding(days: -7, calendar: calendar)
                } label: {
                    Image(systemName: "chevron.left")
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Previous week")

                VStack(alignment: .leading, spacing: 2) {
                    Text(weekRangeTitle(start: weekStart, end: days[6], calendar: calendar))
                        .font(.headline)
                    if let termLabel, termLabel.inFullTerm {
                        Text(termLabel.label)
                            .font(.caption)
                            .foregroundStyle(Theme.accent)
                    }
                }

                Spacer()

                Button("Today") {
                    weekStart = StudyPlanner.startOfWeek(containing: CalendarDate(Date(), calendar: calendar), calendar: calendar)
                }
                .buttonStyle(.bordered)

                Button {
                    weekStart = weekStart.adding(days: 7, calendar: calendar)
                } label: {
                    Image(systemName: "chevron.right")
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Next week")
            }

            Panel {
                WeekTimetableGrid(
                    days: days,
                    events: weekEvents,
                    courses: library.manifest.courses,
                    onTapEvent: { event in
                        editorRequest = EditorSheetRequest(existing: event)
                    }
                )
            }
        }
    }

    // MARK: Tab 3 — Exams & Supos

    @ViewBuilder
    private func examsAndSuposSection(plan: StudyPlan) -> some View {
        let calendar = Calendar.current
        let today = CalendarDate(Date(), calendar: calendar)

        // 1. Supervisions
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Upcoming Supervisions").font(.title2.bold())
                Spacer()
                Button {
                    editorRequest = EditorSheetRequest(defaultKind: .supervision)
                } label: {
                    Label("Add Supervision", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            let laterSupos = scheduleStore.events.filter {
                $0.kind == .supervision && today.days(to: $0.startDay(in: calendar), calendar: calendar) > StudyPlanner.supervisionHorizonDays
            }

            if plan.upcomingSupervisions.isEmpty && laterSupos.isEmpty {
                Panel {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No upcoming supervisions").font(.headline)
                        Text("Add your supervision dates and link example sheets to see daily question targets.")
                            .foregroundStyle(Theme.ink2)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(plan.upcomingSupervisions) { item in
                        supervisionPlanCard(item)
                    }
                    if !laterSupos.isEmpty {
                        Text("Later supervisions").font(.headline).foregroundStyle(Theme.ink2).padding(.top, 4)
                        Panel {
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(Array(laterSupos.enumerated()), id: \.element.id) { idx, event in
                                    if idx > 0 { Divider() }
                                    eventRow(event)
                                }
                            }
                        }
                    }
                }
            }
        }

        // 1b. Sync Supervisions to Google Calendar
        googleCalendarSyncCard

        // 2. Exams
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Exam Countdowns").font(.title2.bold())
                Spacer()
                if plan.examCountdowns.count > 1 {
                    Picker("Sort", selection: $sortExamsByPriority) {
                        Text("Soonest").tag(false)
                        Text("Priority").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 190)
                }
                Menu {
                    ForEach(library.orderedParts, id: \.self) { part in
                        let startYear = library.manifest.startYear(for: part) ?? library.currentStartYear
                        let examYear = startYear + 1
                        Button("\(part.displayName) \(String(examYear)) (Papers 1–4)") {
                            Task { await addEstimatedExams(part: part, year: examYear) }
                        }
                    }
                } label: {
                    Label("Estimated Tripos", systemImage: "graduationcap")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    editorRequest = EditorSheetRequest(defaultKind: .exam)
                } label: {
                    Label("Add Exam", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            let displayedExams: [ExamCountdownItem] = sortExamsByPriority
                ? (plan.prioritizedExamFocus + plan.examCountdowns.filter { $0.daysUntil > StudyPlanner.examFocusHorizonDays })
                : plan.examCountdowns

            if displayedExams.isEmpty {
                Panel {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("No exams added yet").font(.headline)
                        Text("Add your Tripos exam dates — or seed estimated Papers 1–4 in early June and tap any paper to adjust once Cambridge publishes exact dates.")
                            .foregroundStyle(Theme.ink2)
                        HStack(spacing: 10) {
                            let defaultPart = library.currentPart
                            let defaultExamYear = library.currentStartYear + 1
                            Button {
                                Task { await addEstimatedExams(part: defaultPart, year: defaultExamYear) }
                            } label: {
                                Label("Add estimated \(defaultPart.displayName) \(String(defaultExamYear)) exams", systemImage: "graduationcap")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Menu("Other Part") {
                                ForEach(library.orderedParts.filter { $0 != defaultPart }, id: \.self) { part in
                                    let examYear = (library.manifest.startYear(for: part) ?? library.currentStartYear) + 1
                                    Button("\(part.displayName) \(String(examYear))") {
                                        Task { await addEstimatedExams(part: part, year: examYear) }
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(displayedExams) { item in
                        examCountdownCard(item)
                    }
                }
            }
        }
    }

    private func supervisionPlanCard(_ item: SupervisionPlanItem) -> some View {
        let color = item.course?.colour.color ?? Theme.accent

        return Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    countdownBadge(days: item.daysUntil, color: color)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(item.event.title).font(.headline)
                            if item.event.isEstimated {
                                estimatedBadge
                            }
                        }
                        HStack(spacing: 8) {
                            Text(item.event.start.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()))
                            if let loc = item.event.location {
                                Text("· \(loc)")
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink2)
                    }
                    Spacer()
                    Button {
                        editorRequest = EditorSheetRequest(existing: item.event)
                    } label: {
                        Image(systemName: "pencil")
                            .padding(8)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Edit supervision")
                }

                if let handIn = item.event.handInDeadline {
                    HandInBadge(
                        deadline: handIn,
                        isDone: (item.linkedSheet?.totalQuestions ?? 0) > 0 && item.remainingQuestions == 0
                    )
                }

                Text(item.targetSummary)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                if let sheet = item.linkedSheet, sheet.totalQuestions > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(sheet.title).font(.caption.weight(.semibold))
                            Spacer()
                            Text("\(sheet.doneQuestions)/\(sheet.totalQuestions) done" + (sheet.stuckQuestions > 0 ? " · \(sheet.stuckQuestions) stuck" : ""))
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                        }
                        ProgressView(value: Double(sheet.doneQuestions), total: Double(max(1, sheet.totalQuestions)))
                            .tint(color)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        editorRequest = EditorSheetRequest(
                            defaultKind: .studyBlock,
                            defaultCourseID: item.event.courseID,
                            defaultSheetName: item.linkedSheet?.title ?? item.event.linkedSheetName
                        )
                    } label: {
                        Label("Plan sheet work", systemImage: "calendar.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    if let course = item.course {
                        Button {
                            selection = .course(course.id)
                        } label: {
                            Label("Open course", systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Spacer()

                    Button(role: .destructive) {
                        pendingDelete = scheduleStore.deleteRequest(for: item.event)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(Theme.again)
                    .accessibilityLabel("Delete supervision")
                }
            }
        }
    }

    private func examCountdownCard(_ item: ExamCountdownItem) -> some View {
        let color = item.course?.colour.color ?? Theme.again
        let masteryPct = Int((item.masteryFraction * 100).rounded())

        return Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    countdownBadge(days: item.daysUntil, color: color)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(item.event.title).font(.headline)
                            if item.event.isEstimated {
                                estimatedBadge
                            }
                        }
                        HStack(spacing: 8) {
                            Text(item.event.start.formatted(.dateTime.weekday(.abbreviated).day().month(.wide).hour().minute()))
                            if let loc = item.event.location {
                                Text("· \(loc)")
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink2)
                    }
                    Spacer()
                    Button {
                        editorRequest = EditorSheetRequest(existing: item.event)
                    } label: {
                        Image(systemName: "pencil")
                            .padding(8)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Edit exam")
                }

                Text(item.focusSuggestion)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.ink)

                if item.totalCards > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Flashcard mastery: \(masteryPct)%")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text("\(item.dueCards) due · \(item.matureCards)/\(item.totalCards) mature")
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                        }
                        ProgressView(value: item.masteryFraction)
                            .tint(color)
                    }
                }

                HStack(spacing: 10) {
                    if let course = item.course, item.totalCards > 0 {
                        Button {
                            openRoute(.review(.course(course.id)))
                        } label: {
                            Label(item.dueCards > 0 ? "Review \(item.dueCards) due" : "Practice cards", systemImage: "rectangle.on.rectangle.angled")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    if let course = item.course {
                        Button {
                            selection = .course(course.id)
                        } label: {
                            Label("Open course", systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Spacer()

                    Button(role: .destructive) {
                        pendingDelete = scheduleStore.deleteRequest(for: item.event)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(Theme.again)
                    .accessibilityLabel("Delete exam")
                }
            }
        }
    }

    // MARK: Formatting & Helpers

    private func countdownBadge(days: Int, color: Color) -> some View {
        VStack(spacing: 1) {
            Text(days == 0 ? "0" : "\(days)")
                .font(.title3.bold())
                .monospacedDigit()
            Text(days == 1 ? "day" : "days")
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(color)
        .frame(width: 54, height: 52)
        .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func kindBadge(_ kind: ScheduleEventKind, color: Color) -> some View {
        Label(kind.displayName, systemImage: kind.systemImage)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func daySectionHeader(_ day: CalendarDate, calendar: Calendar) -> some View {
        let today = CalendarDate(Date(), calendar: calendar)
        let delta = today.days(to: day, calendar: calendar)
        let prefix: String
        if delta == 0 { prefix = "Today · " }
        else if delta == 1 { prefix = "Tomorrow · " }
        else if delta == -1 { prefix = "Yesterday · " }
        else { prefix = "" }
        let formatted = day.date(in: calendar).formatted(.dateTime.weekday(.wide).day().month(.wide))
        return Text(prefix + formatted)
            .font(.headline)
            .foregroundStyle(delta == 0 ? Theme.accent : Theme.ink2)
    }

    private func weekRangeTitle(start: CalendarDate, end: CalendarDate, calendar: Calendar) -> String {
        let startStr = start.date(in: calendar).formatted(.dateTime.day().month(.abbreviated))
        let endStr = end.date(in: calendar).formatted(.dateTime.day().month(.abbreviated).year())
        return "\(startStr) – \(endStr)"
    }

    private func timeRangeText(_ event: ScheduleEvent) -> String {
        let startText = event.start.formatted(.dateTime.hour().minute())
        let endText = event.end.formatted(.dateTime.hour().minute())
        return "\(startText)–\(endText)"
    }

    private func countdownLabel(days: Int) -> String {
        switch days {
        case 0: return "Today"
        case 1: return "Tomorrow"
        default: return "In \(days) days"
        }
    }

    private func courseColor(for courseID: UUID?) -> Color {
        courseID.flatMap { library.manifest.course($0)?.colour.color } ?? Theme.accent
    }

    private func kindAccent(_ kind: ScheduleEventKind) -> Color {
        switch kind {
        case .lecture: return Theme.accent
        case .supervision: return Theme.easy
        case .exam: return Theme.again
        case .studyBlock: return Theme.good
        }
    }

    private var estimatedBadge: some View {
        Text("Estimated — tap to edit")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Theme.hard)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Theme.hard.opacity(0.14), in: Capsule())
    }

    private var googleCalendarSyncCard: some View {
        let configured = VPSConnection.shared.isConfigured
        let gcalReady = scheduleStore.gcalStatus?.configured == true

        return Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: gcalReady ? "bolt.circle.fill" : "arrow.triangle.2.circlepath.circle.fill")
                        .font(.title2)
                        .foregroundStyle(gcalReady ? Theme.good : Theme.easy)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("Sync Supervisions to Google Calendar")
                                .font(.headline)
                            if configured {
                                if gcalReady {
                                    Text("Instant Google Calendar Sync (1s push)")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Theme.good)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Theme.good.opacity(0.14), in: Capsule())
                                } else {
                                    Text("Not set up yet — using .ics feed")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Theme.ink2)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Theme.surface2, in: Capsule())
                                }
                            }
                        }
                        Text(googleSyncSubtitle(configured: configured, gcalReady: gcalReady))
                            .font(.caption)
                            .foregroundStyle(Theme.ink2)
                    }
                    Spacer()
                }

                // Primary instant push action + live delta summary
                HStack(spacing: 10) {
                    Button {
                        Task {
                            _ = await scheduleStore.syncSupervisionsNow()
                            _ = await scheduleStore.pushSupervisionsToGoogleCalendar(silent: false)
                        }
                    } label: {
                        if scheduleStore.isPushingGCal || scheduleStore.isSyncingSupervisions {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("Syncing…")
                            }
                        } else {
                            Label("Sync to Google Calendar now", systemImage: gcalReady ? "bolt.fill" : "arrow.clockwise")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(gcalReady ? Theme.good : Theme.accent)
                    .controlSize(.small)
                    .disabled(!configured || scheduleStore.isPushingGCal || scheduleStore.isSyncingSupervisions)

                    Button {
                        Task { await copyGoogleCalendarFeedURL() }
                    } label: {
                        if copyingFeedURL {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("Fetching URL…")
                            }
                        } else if copiedFeedURL {
                            Label("Copied .ics URL", systemImage: "checkmark")
                        } else {
                            Label("Copy .ics Feed URL", systemImage: "doc.on.doc")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!configured || copyingFeedURL)
                }

                if let delta = scheduleStore.lastGCalSyncSummary {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.good)
                        Text(delta)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.good)
                        if let at = scheduleStore.lastGCalSyncAt {
                            Text("· \(at.formatted(.relative(presentation: .named)))")
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                }

                if let err = feedError ?? scheduleStore.gcalSyncError ?? scheduleStore.supervisionsSyncError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(Theme.again)
                }

                // .ics subscription fallback instructions
                VStack(alignment: .leading, spacing: 4) {
                    Text(gcalReady ? "Fallback .ics feed (optional):" : "Subscribe via .ics feed:")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                    Text("1. Open Google Calendar on the web")
                    Text("2. Click Other calendars (+) → From URL")
                    Text("3. Paste the feed URL and click Add calendar")
                }
                .font(.caption)
                .foregroundStyle(Theme.ink2)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .task {
            await scheduleStore.refreshGoogleCalendarStatus()
        }
    }

    private func googleSyncSubtitle(configured: Bool, gcalReady: Bool) -> String {
        guard configured else {
            return "Connect your MathsMaster server in Settings to enable instant Google Calendar sync."
        }
        let count = scheduleStore.supervisionCount
        let countLabel = "\(count) supervision\(count == 1 ? "" : "s")"
        if gcalReady {
            let calName = scheduleStore.gcalStatus?.calendarName.map { " → \($0)" } ?? ""
            if let synced = scheduleStore.lastGCalSyncAt {
                return "\(countLabel)\(calName) · Last pushed \(synced.formatted(.relative(presentation: .named)))"
            }
            return "\(countLabel)\(calName) · Auto-pushes in ~1 s whenever you add, move, or delete a supervision."
        }
        if let synced = scheduleStore.lastSupervisionsSyncAt {
            let when = synced.formatted(.relative(presentation: .named))
            return "\(countLabel) · .ics feed updated \(when)"
        }
        return "\(countLabel) auto-update the .ics feed whenever you add or edit one."
    }

    private func copyGoogleCalendarFeedURL() async {
        copyingFeedURL = true
        feedError = nil
        defer { copyingFeedURL = false }
        do {
            let url = try await scheduleStore.fetchSupervisionsFeedURL()
            UIPasteboard.general.string = url.absoluteString
            copiedFeedURL = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                copiedFeedURL = false
            }
        } catch {
            feedError = VPSError.from(error).userMessage
        }
    }

    private func subscribeNewICalURL() async {
        let raw = newICalURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        if await scheduleStore.addICalURL(raw, courses: library.manifest.courses) != nil {
            newICalURL = ""
            showingICalPanel = false
        }
    }

    private func addEstimatedExams(part: TriposPart, year: Int) async {
        let added = await scheduleStore.addEstimatedTriposExams(part: part, examYear: year)
        if added > 0 {
            estimatedExamsNotice = "Added \(added) estimated \(part.displayName) \(year) exam paper\(added == 1 ? "" : "s") in early June. Tap any exam to edit exact dates."
        } else {
            estimatedExamsNotice = "Estimated \(part.displayName) \(year) exams are already in your planner."
        }
    }

    private func redactedFeedLabel(_ raw: String) -> String {
        guard let url = URL(string: raw), let host = url.host else { return raw }
        let pathParts = url.pathComponents.filter { $0 != "/" }
        if let last = pathParts.last, pathParts.count >= 2 {
            return "\(host)/…/\(last)"
        }
        return host
    }

    private func askDelete(_ request: DeleteRequest) {
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            pendingDelete = request
        }
    }
}

// MARK: - Week Timetable Grid

private struct WeekTimetableGrid: View {
    let days: [CalendarDate]
    let events: [ScheduleEvent]
    let courses: [Course]
    let onTapEvent: (ScheduleEvent) -> Void

    private let startHour = 8
    private let endHour = 20
    private let hourHeight: CGFloat = 56
    private let gutterWidth: CGFloat = 48

    private var courseByID: [UUID: Course] {
        Dictionary(courses.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private var gridHeight: CGFloat {
        CGFloat(endHour - startHour) * hourHeight
    }

    var body: some View {
        let calendar = Calendar.current
        let today = CalendarDate(Date(), calendar: calendar)
        let earlyOrLateByDay: [CalendarDate: [ScheduleEvent]] = Dictionary(safePairs: days.map { day in
            let dayEvents = events.filter { $0.occursOn(day, calendar: calendar) }
            let outside = dayEvents.filter { !fitsInGrid($0, on: day, calendar: calendar) }
            return (day, outside)
        })
        let hasOutsideEvents = earlyOrLateByDay.values.contains { !$0.isEmpty }

        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 8) {
                // Day header row
                HStack(spacing: 6) {
                    Color.clear.frame(width: gutterWidth, height: 1)
                    ForEach(days, id: \.self) { day in
                        let isToday = day == today
                        VStack(spacing: 2) {
                            Text(day.date(in: calendar).formatted(.dateTime.weekday(.abbreviated)))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isToday ? Theme.accent : Theme.ink2)
                            Text("\(day.day)")
                                .font(.callout.weight(isToday ? .bold : .medium))
                                .foregroundStyle(isToday ? Color.white : Theme.ink)
                                .frame(width: 28, height: 28)
                                .background(isToday ? Theme.accent : Color.clear, in: Circle())
                        }
                        .frame(minWidth: 118, maxWidth: .infinity)
                    }
                }

                if hasOutsideEvents {
                    HStack(alignment: .top, spacing: 6) {
                        Text("Other")
                            .font(.caption2)
                            .foregroundStyle(Theme.ink2)
                            .frame(width: gutterWidth, alignment: .trailing)
                        ForEach(days, id: \.self) { day in
                            VStack(spacing: 4) {
                                ForEach(earlyOrLateByDay[day] ?? []) { event in
                                    let color = colorFor(event)
                                    Button { onTapEvent(event) } label: {
                                        Text(event.title)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(color)
                                            .lineLimit(1)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 3)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .frame(minWidth: 118, maxWidth: .infinity)
                        }
                    }
                }

                Divider()

                // Timed grid (08:00 – 20:00)
                HStack(alignment: .top, spacing: 6) {
                    // Hour gutter
                    ZStack(alignment: .topTrailing) {
                        Color.clear.frame(width: gutterWidth, height: gridHeight)
                        ForEach(startHour..<endHour, id: \.self) { hour in
                            Text(String(format: "%02d:00", hour))
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(Theme.ink2)
                                .offset(y: CGFloat(hour - startHour) * hourHeight - 6)
                        }
                    }
                    .frame(width: gutterWidth, height: gridHeight)

                    // 7 day columns
                    ForEach(days, id: \.self) { day in
                        let dayEvents = events
                            .filter { $0.occursOn(day, calendar: calendar) && fitsInGrid($0, on: day, calendar: calendar) }
                        let placements = layoutOverlaps(dayEvents, on: day, calendar: calendar)
                        ZStack(alignment: .topLeading) {
                            // Hourly grid lines
                            VStack(spacing: 0) {
                                ForEach(startHour..<endHour, id: \.self) { _ in
                                    VStack(spacing: 0) {
                                        Divider().opacity(0.5)
                                        Spacer()
                                    }
                                    .frame(height: hourHeight)
                                }
                            }
                            .background(day == today ? Theme.accent.opacity(0.03) : Color.clear)

                            // Positioned event blocks
                            GeometryReader { geo in
                                ForEach(placements) { placed in
                                    let colWidth = geo.size.width / CGFloat(max(1, placed.columnCount))
                                    let xOffset = CGFloat(placed.column) * colWidth
                                    let color = colorFor(placed.event)
                                    Button {
                                        onTapEvent(placed.event)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(placed.event.title)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(Theme.ink)
                                                .lineLimit(placed.height < 42 ? 1 : 2)
                                            if placed.height >= 40 {
                                                Text(placed.event.location ?? placed.event.start.formatted(.dateTime.hour().minute()))
                                                    .font(.caption2)
                                                    .foregroundStyle(Theme.ink2)
                                                    .lineLimit(1)
                                            }
                                        }
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 4)
                                        .frame(width: max(20, colWidth - 3), height: max(22, placed.height - 2), alignment: .topLeading)
                                        .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        .overlay(alignment: .leading) {
                                            RoundedRectangle(cornerRadius: 2)
                                                .fill(color)
                                                .frame(width: 3)
                                                .padding(.vertical, 3)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .offset(x: xOffset + 1, y: placed.yOffset + 1)
                                }
                            }
                        }
                        .frame(minWidth: 118, maxWidth: .infinity)
                        .frame(height: gridHeight)
                        .clipped()
                    }
                }
            }
            .frame(minWidth: 880)
        }
    }

    private struct PlacedEvent: Identifiable {
        var id: UUID { event.id }
        var event: ScheduleEvent
        var yOffset: CGFloat
        var height: CGFloat
        var column: Int
        var columnCount: Int
    }

    private func fitsInGrid(_ event: ScheduleEvent, on day: CalendarDate, calendar: Calendar) -> Bool {
        let dayStart = day.date(in: calendar)
        guard let windowStart = calendar.date(byAdding: .hour, value: startHour, to: dayStart),
              let windowEnd = calendar.date(byAdding: .hour, value: endHour, to: dayStart) else { return false }
        return event.start < windowEnd && event.end > windowStart
    }

    private func layoutOverlaps(_ dayEvents: [ScheduleEvent], on day: CalendarDate, calendar: Calendar) -> [PlacedEvent] {
        let dayStart = day.date(in: calendar)
        guard let windowStart = calendar.date(byAdding: .hour, value: startHour, to: dayStart),
              let windowEnd = calendar.date(byAdding: .hour, value: endHour, to: dayStart) else { return [] }

        let sorted = ScheduleMerge.sortEvents(dayEvents)
        struct RawSlot {
            var event: ScheduleEvent
            var startY: CGFloat
            var endY: CGFloat
            var column: Int
        }

        var slots: [RawSlot] = []
        var columnEndTimes: [Date] = []

        for event in sorted {
            let clampedStart = max(event.start, windowStart)
            let clampedEnd = min(max(event.end, clampedStart.addingTimeInterval(30 * 60)), windowEnd)
            let startHours = clampedStart.timeIntervalSince(windowStart) / 3600.0
            let endHours = clampedEnd.timeIntervalSince(windowStart) / 3600.0
            let startY = CGFloat(startHours) * hourHeight
            let endY = max(startY + 24, CGFloat(endHours) * hourHeight)

            var assigned = 0
            var found = false
            for idx in columnEndTimes.indices {
                if columnEndTimes[idx] <= clampedStart {
                    assigned = idx
                    columnEndTimes[idx] = clampedEnd
                    found = true
                    break
                }
            }
            if !found {
                assigned = columnEndTimes.count
                columnEndTimes.append(clampedEnd)
            }
            slots.append(RawSlot(event: event, startY: startY, endY: endY, column: assigned))
        }

        // Compute max overlapping column count per slot for clean horizontal sharing.
        return slots.map { slot in
            let overlapping = slots.filter { $0.startY < slot.endY && $0.endY > slot.startY }
            let maxCol = (overlapping.map(\.column).max() ?? 0) + 1
            return PlacedEvent(
                event: slot.event,
                yOffset: slot.startY,
                height: slot.endY - slot.startY,
                column: slot.column,
                columnCount: maxCol
            )
        }
    }

    private func colorFor(_ event: ScheduleEvent) -> Color {
        if let cid = event.courseID, let course = courseByID[cid] {
            return course.colour.color
        }
        switch event.kind {
        case .lecture: return Theme.accent
        case .supervision: return Theme.easy
        case .exam: return Theme.again
        case .studyBlock: return Theme.good
        }
    }
}
