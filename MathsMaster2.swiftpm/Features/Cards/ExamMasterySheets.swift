import SwiftUI

/// Compact 1-tap bootstrap sheet for promoting an existing course deck (e.g. Methods) into Phase 2 Active (v0.34 §5.3).
struct BootstrapDeckSheet: View {
    let course: Course
    var onBootstrapped: (() -> Void)? = nil

    @Environment(CardStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var preset: BootstrapPreset = .activeToMainPausedToFullCourse
    @State private var targetPasses: Int = 3
    @State private var targetDate: Date = Date()
    @State private var startPass: Int = 1
    @State private var seeded = false
    @State private var isSaving = false

    private var liveCards: [Card] {
        store.cards(in: course.id)
    }

    private var previewCounts: (main: Int, fullCourseOnly: Int) {
        var main = 0
        var full = 0
        for card in liveCards {
            switch preset {
            case .activeToMainPausedToFullCourse:
                if card.isFullCourseOnly { full += 1 } else { main += 1 }
            case .starredOnlyToMain:
                if card.starred { main += 1 } else { full += 1 }
            case .allToMainPool:
                main += 1
            }
        }
        return (main, full)
    }

    private var estimatedDailyPace: Int {
        let counts = previewCounts
        guard counts.main > 0 else { return 0 }
        let today = StudyDay.day(of: Date())
        let target = CalendarDate(targetDate)
        let days = today.days(to: target) + 1
        let remainingPasses = max(1, targetPasses - startPass + 1)
        let totalClearances = counts.main * remainingPasses
        if days >= 1 {
            return (totalClearances + days - 1) / days
        }
        return min(counts.main, max(15, (counts.main + 4) / 5))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(BootstrapPreset.allCases, id: \.self) { option in
                        Button {
                            preset = option
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: preset == option ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(preset == option ? Theme.accent : Theme.ink2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.displayName)
                                        .font(.body.weight(preset == option ? .semibold : .regular))
                                        .foregroundStyle(Theme.ink)
                                    Text(presetSubtitle(option))
                                        .font(.caption)
                                        .foregroundStyle(Theme.ink2)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Pool assignment")
                } footer: {
                    let counts = previewCounts
                    Text("\(counts.main) card\(counts.main == 1 ? "" : "s") → Main Pool · \(counts.fullCourseOnly) → Full-course only. You can change any card later or ask Antigravity.")
                }

                Section("Exam Mastery Goal") {
                    Stepper(value: $targetPasses, in: 1...10) {
                        HStack {
                            Text("Target passes")
                            Spacer()
                            Text("\(targetPasses)×").foregroundStyle(Theme.ink2).monospacedDigit()
                        }
                    }
                    .onChange(of: targetPasses) { _, newValue in
                        if startPass > newValue { startPass = newValue }
                    }

                    DatePicker("Target readiness date", selection: $targetDate, displayedComponents: .date)

                    if targetPasses >= 2 {
                        Picker("Start at", selection: $startPass) {
                            Text("Pass 1").tag(1)
                            Text("Pass 2").tag(2)
                        }
                        .pickerStyle(.segmented)
                    }
                }

                Section {
                    HStack {
                        Label("Estimated daily pace", systemImage: "gauge.with.dots.needle.33percent")
                        Spacer()
                        Text(estimatedDailyPace == 0 ? "0 / day" : "~\(estimatedDailyPace) cards / day")
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(Theme.accent)
                    }
                } footer: {
                    Text("You can also customise pools or pass goals anytime in Deck Chat with Antigravity.")
                }
            }
            .navigationTitle("1-Tap Bootstrap · \(course.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await confirmBootstrap() }
                    } label: {
                        if isSaving {
                            ProgressView()
                        } else {
                            Text("Start Phase 2")
                        }
                    }
                    .disabled(isSaving || liveCards.isEmpty)
                }
            }
            .onAppear {
                guard !seeded else { return }
                seeded = true
                let summary = store.courseMasterySummary(for: course.id)
                let config = store.masteryConfig(for: course.id)
                targetPasses = config.targetPasses ?? store.defaultTargetPasses
                targetDate = summary.targetDate.date()
                startPass = min(max(1, config.currentPass), targetPasses)
            }
        }
        .presentationSizing(.form)
    }

    private func presetSubtitle(_ option: BootstrapPreset) -> String {
        switch option {
        case .activeToMainPausedToFullCourse:
            return "Keeps your current active deck in Main Pool and puts paused cards in Full-course only."
        case .starredOnlyToMain:
            return "Focuses daily passes strictly on starred (★) cards; others stay available in Full Course."
        case .allToMainPool:
            return "Includes every live card in daily passes."
        }
    }

    private func confirmBootstrap() async {
        isSaving = true
        defer { isSaving = false }
        await store.bootstrapCourse(
            course.id,
            preset: preset,
            targetPasses: targetPasses,
            targetDate: CalendarDate(targetDate),
            startPass: startPass
        )
        dismiss()
        onBootstrapped?()
    }
}

/// Compact Exam Mastery goal sheet for either global defaults (`course == nil`) or a single course deck (v0.34 §5.3).
struct ExamGoalSheet: View {
    var course: Course? = nil

    @Environment(CardStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var targetPasses: Int = 3
    @State private var targetDate: Date = Date()
    @State private var currentPass: Int = 1
    @State private var seeded = false
    @State private var isSaving = false
    @State private var confirmReset = false

    private var isGlobal: Bool { course == nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper(value: $targetPasses, in: 1...10) {
                        HStack {
                            Text(isGlobal ? "Default target passes" : "Target passes")
                            Spacer()
                            Text("\(targetPasses)×").foregroundStyle(Theme.ink2).monospacedDigit()
                        }
                    }

                    DatePicker(
                        isGlobal ? "Default readiness target" : "Target readiness date",
                        selection: $targetDate,
                        displayedComponents: .date
                    )

                    if let course {
                        let config = store.masteryConfig(for: course.id)
                        if config.isInitialised {
                            Stepper(value: $currentPass, in: 1...max(10, targetPasses + 2)) {
                                HStack {
                                    Text("Current pass")
                                    Spacer()
                                    Text("Pass \(currentPass)").foregroundStyle(Theme.ink2).monospacedDigit()
                                }
                            }
                        }
                    }
                } header: {
                    Text(isGlobal ? "Global Exam Mastery defaults" : "\(course?.name ?? "Course") Exam Mastery")
                } footer: {
                    if isGlobal {
                        Text("Courses without a custom override inherit these defaults. Saved to settings.json.")
                    } else {
                        Text("Daily pace automatically adjusts across the remaining days without overdue avalanches.")
                    }
                }

                if let course, store.masteryConfig(for: course.id).isInitialised {
                    Section {
                        Button("Reset pass progress to Pass 1", role: .destructive) {
                            confirmReset = true
                        }
                    } footer: {
                        Text("Starts a fresh pass cycle from Pass 1 while keeping your Main Pool and Full-course only tiers.")
                    }
                }
            }
            .navigationTitle(isGlobal ? "Exam Mastery Defaults" : "\(course?.name ?? "Course") Goal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await save() }
                    }
                    .disabled(isSaving)
                }
            }
            .confirmationDialog("Reset pass progress for \(course?.name ?? "this course")?", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Reset to Pass 1", role: .destructive) {
                    Task { await resetPasses() }
                }
            } message: {
                Text("This clears pass completion checkmarks for this course and starts Pass 1 again. Your cards and pool tiers are kept.")
            }
            .onAppear {
                guard !seeded else { return }
                seeded = true
                let today = StudyDay.day(of: Date())
                if let course {
                    let summary = store.courseMasterySummary(for: course.id)
                    let config = store.masteryConfig(for: course.id)
                    targetPasses = config.targetPasses ?? store.defaultTargetPasses
                    targetDate = summary.targetDate.date()
                    currentPass = summary.currentPass
                } else {
                    targetPasses = store.defaultTargetPasses
                    let defaultDate = store.examTargetDate ?? ExamMastery.defaultTargetDate(for: today)
                    targetDate = defaultDate.date()
                }
            }
        }
        .presentationSizing(.form)
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        let chosenDate = CalendarDate(targetDate)
        if let course {
            await store.updateCourseGoal(
                course.id,
                targetPasses: targetPasses,
                targetDate: chosenDate,
                currentPass: store.masteryConfig(for: course.id).isInitialised ? currentPass : nil
            )
        } else {
            await store.updateGlobalExamGoal(defaultTargetPasses: targetPasses, examTargetDate: chosenDate)
        }
        dismiss()
    }

    private func resetPasses() async {
        guard let course else { return }
        isSaving = true
        defer { isSaving = false }
        await store.updateCourseGoal(
            course.id,
            targetPasses: targetPasses,
            targetDate: CalendarDate(targetDate),
            currentPass: 1,
            resetPasses: true
        )
        dismiss()
    }
}
