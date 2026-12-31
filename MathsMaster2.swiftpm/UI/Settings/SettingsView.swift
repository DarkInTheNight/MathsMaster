import SwiftUI

struct SettingsView: View {
    @Environment(LibraryStore.self) private var library
    @State private var confirmForget = false
    @State private var showingDiagnostics = false
    @State private var showingAnkiImport = false

    private struct TermYear { var startYear: Int; var title: String; var terms: [Term]; var estimated: Bool }

    /// The library's own years plus any built-in years it doesn't have, oldest first.
    private var termYears: [TermYear] {
        var byStart: [Int: TermYear] = [:]
        for (y, terms) in CambridgeCalendar.knownTerms {
            byStart[y] = TermYear(startYear: y, title: AcademicYear.label(startYear: y), terms: terms,
                                  estimated: CambridgeCalendar.estimatedStartYears.contains(y))
        }
        for year in library.manifest.years {
            guard let y = year.startYear else { continue }
            byStart[y] = TermYear(startYear: y, title: year.name, terms: year.terms,
                                  estimated: CambridgeCalendar.estimatedStartYears.contains(y))
        }
        return byStart.values.sorted { $0.startYear < $1.startYear }
    }

    var body: some View {
        Form {
            Section("Library") {
                LabeledContent("Folder", value: library.rootURL?.lastPathComponent ?? "—")
                LabeledContent("Courses", value: "\(library.manifest.courses.filter { !$0.archived }.count)")
                LabeledContent("Documents", value: "\(library.allDocuments.count)")
                NavigationLink { RecentlyDeletedView() } label: {
                    Label("Recently Deleted", systemImage: "trash")
                }
                Button {
                    showingAnkiImport = true
                } label: {
                    Label("Import from Anki…", systemImage: "square.and.arrow.down")
                }
                Button("Rescan library") {
                    Task { await library.rescanAll() }
                }
                Button("Use a different folder…", role: .destructive) {
                    confirmForget = true
                }
            }

            Section {
                ForEach(library.manifest.mappedStartYears, id: \.self) { y in
                    Picker(AcademicYear.label(startYear: y), selection: Binding(
                        get: { library.manifest.part(forStartYear: y) ?? .partIB },
                        set: { p in Task { await library.setPart(p, forStartYear: y) } }
                    )) {
                        ForEach(TriposPart.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                }
            } header: {
                Text("Which part are you doing in each year?")
            } footer: {
                Text("Each year is one part and each part is taken once: choosing a part for one year swaps it with the year that had it. The sidebar shows the selected year's part. Courses you've already added stay in their year.")
            }

            ForEach(termYears, id: \.startYear) { entry in
                Section {
                    ForEach(entry.terms, id: \.name) { term in
                        LabeledContent(term.name.displayName, value: "\(format(term.start)) – \(format(term.end))")
                    }
                } header: {
                    Text(entry.title)
                } footer: {
                    Text(entry.estimated
                        ? "Estimated Full Term dates (not yet confirmed). Week numbers count from the first Thursday of Full Term."
                        : "Full Term dates. Week numbers on Today count from the first Thursday of Full Term.")
                }
            }

            FlashcardSettingsSection()

            TypingSettingsSection()

            ServerSettingsSection()

            Section("This copy of the app") {
                LabeledContent("Install ID", value: String(InstallIdentity.id.prefix(8)))
                LabeledContent("Bundle", value: Bundle.main.bundleIdentifier ?? "—")
                LabeledContent("Version", value: appVersion)
                Button("Diagnostics") { showingDiagnostics = true }
            }
        }
        .navigationTitle("Settings")
        .confirmationDialog("Use a different library folder?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Choose another folder", role: .destructive) { library.forgetFolder() }
        } message: {
            Text("Nothing is deleted. The app just forgets this folder until you pick one again.")
        }
        .sheet(isPresented: $showingDiagnostics) {
            NavigationStack { DiagnosticsView() }
        }
        .sheet(isPresented: $showingAnkiImport) {
            AnkiImportView()
        }
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    private func format(_ date: CalendarDate) -> String {
        date.date().formatted(.dateTime.day().month(.abbreviated).year())
    }
}

/// Settings › Flashcards: Two-Phase Exam Mastery defaults & legacy FSRS settings (saved to settings.json).
struct FlashcardSettingsSection: View {
    @Environment(CardStore.self) private var cardStore
    @State private var defaultTargetPasses: Int = 3
    @State private var examTargetDate: Date = Date()
    @State private var newPerDay: Int = 15
    @State private var retentionPercent: Double = 90
    @State private var synced = false

    var body: some View {
        Section {
            Stepper(value: $defaultTargetPasses, in: 1...10) {
                HStack {
                    Text("Default target passes")
                    Spacer()
                    Text("\(defaultTargetPasses)×").foregroundStyle(Theme.ink2).monospacedDigit()
                }
            }
            .onChange(of: defaultTargetPasses) { _, value in
                guard synced else { return }
                Task { await cardStore.updateGlobalExamGoal(defaultTargetPasses: value, examTargetDate: CalendarDate(examTargetDate)) }
            }

            DatePicker("Default exam target date", selection: $examTargetDate, displayedComponents: .date)
                .onChange(of: examTargetDate) { _, value in
                    guard synced else { return }
                    Task { await cardStore.updateGlobalExamGoal(defaultTargetPasses: defaultTargetPasses, examTargetDate: CalendarDate(value)) }
                }

            Stepper(value: $newPerDay, in: 0...100, step: 1) {
                HStack {
                    Text("New cards per day (legacy FSRS)")
                    Spacer()
                    Text("\(newPerDay)").foregroundStyle(Theme.ink2).monospacedDigit()
                }
            }
            .onChange(of: newPerDay) { _, value in
                guard synced else { return }
                Task { await cardStore.updateSettings(newCardsPerDay: value, desiredRetention: retentionPercent / 100.0) }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Desired retention")
                    Spacer()
                    Text("\(Int(retentionPercent.rounded()))%").foregroundStyle(Theme.ink2).monospacedDigit()
                }
                Slider(value: $retentionPercent, in: 80...97, step: 1) { editing in
                    if !editing && synced {
                        Task { await cardStore.updateSettings(newCardsPerDay: newPerDay, desiredRetention: retentionPercent / 100.0) }
                    }
                }
            }
        } header: {
            Text("Flashcards & Exam Mastery")
        } footer: {
            Text("Saved to settings.json in your library. Courses inherit the default passes and target date unless customised per deck.")
        }
        .onAppear {
            defaultTargetPasses = cardStore.defaultTargetPasses
            let today = StudyDay.day(of: Date())
            examTargetDate = (cardStore.examTargetDate ?? ExamMastery.defaultTargetDate(for: today)).date()
            newPerDay = cardStore.newPerDay
            retentionPercent = min(max((cardStore.desiredRetention * 100).rounded(), 80), 97)
            synced = true
        }
        .onChange(of: cardStore.defaultTargetPasses) { _, value in
            if defaultTargetPasses != value { defaultTargetPasses = value }
        }
        .onChange(of: cardStore.examTargetDate) { _, value in
            if let value {
                let d = value.date()
                if CalendarDate(examTargetDate) != value { examTargetDate = d }
            }
        }
        .onChange(of: cardStore.newPerDay) { _, value in
            if newPerDay != value { newPerDay = value }
        }
        .onChange(of: cardStore.desiredRetention) { _, value in
            let pct = min(max((value * 100).rounded(), 80), 97)
            if abs(retentionPercent - pct) >= 1 { retentionPercent = pct }
        }
    }
}

/// Settings › Typing: system keyboard vs the in-app keyboard (UI/Components/TextEntryField.swift).
struct TypingSettingsSection: View {
    var body: some View {
        @Bindable var entry = TextEntryController.shared
        Section {
            Picker("Keyboard", selection: $entry.mode) {
                ForEach(TextEntryMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if entry.mode == .automatic && entry.inAppPreferred {
                Button("Try the system keyboard again") {
                    entry.inAppPreferred = false
                    entry.userChoseSystem = false
                }
            }
        } header: {
            Text("Typing")
        } footer: {
            Text("When the app runs inside Swift Playgrounds, iPadOS may not show its keyboard (a known Playgrounds bug). Automatic then switches to the app's own keyboard and remembers it. Every text field also has a keyboard button to switch by hand.")
        }
    }
}

/// The in-app log (there's no Xcode console on the iPad). Also written to Logs/ in the library.
struct DiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    private let log = AppLog.shared

    var body: some View {
        List {
            Section {
                NavigationLink {
                    KeyboardTestView()
                } label: {
                    Label("Keyboard test", systemImage: "keyboard")
                }
            }
            Section("Log") {
                if log.lines.isEmpty {
                    Text("No log lines yet")
                        .foregroundStyle(Theme.ink2)
                } else {
                    ForEach(log.lines.reversed()) { line in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(line.message)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(line.level == .error ? Theme.again : Theme.ink)
                            Text(line.date.formatted(date: .omitted, time: .standard))
                                .font(.caption2)
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                }
            }
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
            ToolbarItem(placement: .primaryAction) {
                ShareLink(item: log.text) {
                    Label("Share log", systemImage: "square.and.arrow.up")
                }
            }
        }
    }
}
