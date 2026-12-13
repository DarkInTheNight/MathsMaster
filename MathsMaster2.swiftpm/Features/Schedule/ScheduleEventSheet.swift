import SwiftUI

/// Create or edit a supervision, exam, study block, or lecture.
/// Uses `TextEntryField` for every text input so typing works reliably in Swift Playgrounds 4.7.
struct ScheduleEventSheet: View {
    @Environment(LibraryStore.self) private var library
    @Environment(ScheduleStore.self) private var scheduleStore
    @Environment(\.dismiss) private var dismiss

    let existingEvent: ScheduleEvent?

    @State private var kind: ScheduleEventKind
    @State private var title: String
    @State private var courseID: UUID?
    @State private var start: Date
    @State private var end: Date
    @State private var location: String
    @State private var notes: String
    @State private var linkedSheetName: String
    @State private var hasUserEditedTitle: Bool
    @State private var pendingDelete: DeleteRequest?
    @State private var saving = false
    @State private var hasHandIn: Bool
    @State private var handIn: Date
    @State private var handInEdited = false

    init(
        existing: ScheduleEvent? = nil,
        defaultKind: ScheduleEventKind = .supervision,
        defaultCourseID: UUID? = nil,
        defaultSheetName: String? = nil,
        defaultStart: Date? = nil
    ) {
        self.existingEvent = existing
        let resolvedKind = existing?.kind ?? defaultKind
        let resolvedStart = existing?.start ?? defaultStart ?? Self.nextWholeHour(for: resolvedKind)
        let resolvedEnd = existing?.end ?? resolvedStart.addingTimeInterval(resolvedKind.defaultDuration)
        _kind = State(initialValue: resolvedKind)
        _title = State(initialValue: existing?.title ?? "")
        _courseID = State(initialValue: existing?.courseID ?? defaultCourseID)
        _start = State(initialValue: resolvedStart)
        _end = State(initialValue: resolvedEnd)
        _location = State(initialValue: existing?.location ?? "")
        _notes = State(initialValue: existing?.notes ?? "")
        _linkedSheetName = State(initialValue: existing?.linkedSheetName ?? defaultSheetName ?? "")
        _hasUserEditedTitle = State(initialValue: existing != nil)
        _hasHandIn = State(initialValue: existing?.handInDeadline != nil)
        _handIn = State(initialValue: existing?.handInDeadline ?? ScheduleEvent.defaultHandIn(forSupervisionStart: resolvedStart))
    }

    private var activeCourses: [Course] {
        library.manifest.courses
            .filter { !$0.archived }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var selectedCourse: Course? {
        courseID.flatMap { library.manifest.course($0) }
    }

    private var courseExampleSheets: [DocumentSummary] {
        guard let course = selectedCourse else { return [] }
        return library.documents(in: course, kind: .exampleSheet)
    }

    private var sheetTitle: String {
        if existingEvent != nil {
            return "Edit \(kind.displayName)"
        }
        switch kind {
        case .supervision: return "Add Supervision"
        case .exam: return "Add Exam"
        case .studyBlock: return "Plan Sheet Work"
        case .lecture: return "Add Lecture"
        }
    }

    private var resolvedTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return suggestedTitle(for: kind, course: selectedCourse, sheet: linkedSheetName)
    }

    private var canSave: Bool {
        !saving && !resolvedTitle.isEmpty && end >= start
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if existingEvent?.isEstimated == true {
                        HStack(spacing: 10) {
                            Image(systemName: "sparkles.rectangle.stack")
                                .foregroundStyle(Theme.hard)
                            Text("Estimated Cambridge Tripos date. Adjust the date, time, or venue below and tap Save to confirm it.")
                                .font(.footnote)
                                .foregroundStyle(Theme.ink2)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.hard.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    if existingEvent?.isImported == true {
                        HStack(spacing: 10) {
                            Image(systemName: "calendar.badge.checkmark")
                                .foregroundStyle(Theme.accent)
                            Text("Imported from an .ics lecture timetable. Re-importing updates time and room while keeping your notes.")
                                .font(.footnote)
                                .foregroundStyle(Theme.ink2)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.accentSoft.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    // Kind & Course
                    Panel {
                        VStack(alignment: .leading, spacing: 14) {
                            if existingEvent?.isImported != true {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Type").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink2)
                                    Picker("Type", selection: $kind) {
                                        ForEach(ScheduleEventKind.allCases, id: \.self) { k in
                                            Text(k.displayName).tag(k)
                                        }
                                    }
                                    .pickerStyle(.segmented)
                                }
                            }

                            HStack {
                                Text("Course").font(.headline)
                                Spacer()
                                Picker("Course", selection: $courseID) {
                                    Text("None").tag(UUID?.none)
                                    ForEach(activeCourses) { course in
                                        Text(course.name).tag(UUID?.some(course.id))
                                    }
                                }
                                .pickerStyle(.menu)
                            }

                            Divider()

                            VStack(alignment: .leading, spacing: 6) {
                                Text("Title").font(.headline)
                                TextEntryField(
                                    suggestedTitle(for: kind, course: selectedCourse, sheet: linkedSheetName),
                                    text: $title,
                                    kind: .name,
                                    onBeginEditing: { hasUserEditedTitle = true }
                                )
                            }
                        }
                    }

                    // Example sheet link (for supervisions & study blocks)
                    if kind == .supervision || kind == .studyBlock {
                        Panel {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Label("Example sheet", systemImage: "list.number").font(.headline)
                                    Spacer()
                                    if !courseExampleSheets.isEmpty {
                                        Menu {
                                            Button("None") { linkedSheetName = "" }
                                            ForEach(courseExampleSheets) { sheet in
                                                Button(sheet.title) {
                                                    linkedSheetName = sheet.title
                                                    updateAutoTitleIfNeeded()
                                                }
                                            }
                                        } label: {
                                            Label("Pick sheet", systemImage: "chevron.up.chevron.down")
                                                .font(.subheadline.weight(.medium))
                                        }
                                    }
                                }
                                TextEntryField("e.g. Example Sheet 2 (optional)", text: $linkedSheetName, kind: .name)
                                Text("Linking a sheet lets the Study Planner calculate how many questions/day to finish before your supervision.")
                                    .font(.caption)
                                    .foregroundStyle(Theme.ink2)
                            }
                        }
                    }

                    // Date & Time
                    Panel {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Date & time").font(.headline)
                            DatePicker("Starts", selection: $start, displayedComponents: [.date, .hourAndMinute])
                            Divider()
                            DatePicker("Ends", selection: $end, in: start..., displayedComponents: [.date, .hourAndMinute])
                        }
                    }

                    // Linked hand-in deadline (supervisions only)
                    if kind == .supervision {
                        Panel {
                            VStack(alignment: .leading, spacing: 12) {
                                Toggle(isOn: $hasHandIn.animation(.snappy)) {
                                    Label("Hand-in deadline", systemImage: "tray.and.arrow.up.fill")
                                        .font(.headline)
                                }
                                .tint(Theme.hard)
                                if hasHandIn {
                                    DatePicker(
                                        "Hand-in due",
                                        selection: Binding(get: { handIn }, set: { handIn = $0; handInEdited = true }),
                                        displayedComponents: [.date, .hourAndMinute]
                                    )
                                }
                                Text("The work is due in before the supervision. The hand-in shows on the calendar, the planner and Today, linked to this supervision.")
                                    .font(.caption)
                                    .foregroundStyle(Theme.ink2)
                            }
                        }
                    }

                    // Location & Notes
                    Panel {
                        VStack(alignment: .leading, spacing: 14) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Location (optional)").font(.headline)
                                TextEntryField(locationPlaceholder, text: $location, kind: .name)
                            }
                            Divider()
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Notes (optional)").font(.headline)
                                TextEntryField("Topics to cover, supervisor notes, past paper focus…", text: $notes, kind: .plain, multiline: true, minHeight: 80)
                            }
                        }
                    }

                    if let existingEvent {
                        Button(role: .destructive) {
                            pendingDelete = scheduleStore.deleteRequest(for: existingEvent) {
                                dismiss()
                            }
                        } label: {
                            Label("Delete \(existingEvent.kind.displayName)", systemImage: "trash")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.again)
                    }
                }
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.background)
            .navigationTitle(sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existingEvent == nil ? "Add" : "Save") {
                        Task { await save() }
                    }
                    .disabled(!canSave)
                }
            }
            .onChange(of: start) { oldStart, newStart in
                let delta = max(30 * 60, end.timeIntervalSince(oldStart))
                end = newStart.addingTimeInterval(delta)
                // Until the student picks their own hand-in time, keep the default (17:00, 2 days before) in step.
                if !handInEdited, existingEvent?.handInDeadline == nil {
                    handIn = ScheduleEvent.defaultHandIn(forSupervisionStart: newStart)
                }
            }
            .onChange(of: kind) { _, newKind in
                if existingEvent == nil {
                    end = start.addingTimeInterval(newKind.defaultDuration)
                    updateAutoTitleIfNeeded()
                }
            }
            .onChange(of: courseID) { _, _ in
                updateAutoTitleIfNeeded()
            }
            .deleteConfirmation($pendingDelete)
            .onAppear {
                if existingEvent == nil && title.isEmpty {
                    updateAutoTitleIfNeeded()
                }
            }
        }
        .presentationSizing(.form)
    }

    private var locationPlaceholder: String {
        switch kind {
        case .lecture: return "e.g. MR2, Centre for Mathematical Sciences"
        case .supervision: return "e.g. College room, CMS"
        case .exam: return "e.g. Exam Hall, Corn Exchange"
        case .studyBlock: return "e.g. Library, desk"
        }
    }

    private func updateAutoTitleIfNeeded() {
        guard !hasUserEditedTitle else { return }
        if selectedCourse != nil || !linkedSheetName.isEmpty {
            title = suggestedTitle(for: kind, course: selectedCourse, sheet: linkedSheetName)
        }
    }

    private func suggestedTitle(for kind: ScheduleEventKind, course: Course?, sheet: String) -> String {
        let trimmedSheet = sheet.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .supervision:
            if let course { return "\(course.name) Supervision" }
            return "Supervision"
        case .exam:
            if let course { return "\(course.name) Exam" }
            return "Tripos Exam"
        case .studyBlock:
            if !trimmedSheet.isEmpty, let course { return "\(course.name) · \(trimmedSheet)" }
            if !trimmedSheet.isEmpty { return trimmedSheet }
            if let course { return "\(course.name) Sheet Work" }
            return "Example Sheet Work"
        case .lecture:
            if let course { return "\(course.name) Lecture" }
            return "Lecture"
        }
    }

    private func save() async {
        saving = true
        let finalTitle = resolvedTitle
        let event = ScheduleEvent(
            id: existingEvent?.id ?? UUID(),
            kind: kind,
            title: finalTitle,
            courseID: courseID,
            start: start,
            end: end,
            location: location,
            notes: notes,
            linkedSheetName: (kind == .supervision || kind == .studyBlock) ? linkedSheetName : nil,
            sourceICSUID: existingEvent?.sourceICSUID,
            isEstimated: false,
            handInDeadline: (kind == .supervision && hasHandIn) ? handIn : nil
        )
        if existingEvent != nil {
            await scheduleStore.update(event)
        } else {
            await scheduleStore.add(event)
        }
        dismiss()
    }

    private static func nextWholeHour(for kind: ScheduleEventKind) -> Date {
        let cal = Calendar.current
        let now = Date()
        if kind == .exam {
            // Default new exams to 09:00 tomorrow (standard Cambridge morning Tripos paper).
            let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now)) ?? now
            return cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
        }
        var comps = cal.dateComponents([.year, .month, .day, .hour], from: now)
        comps.hour = (comps.hour ?? 9) + 1
        comps.minute = 0
        comps.second = 0
        return cal.date(from: comps) ?? now.addingTimeInterval(3600)
    }
}
