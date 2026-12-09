import SwiftUI

/// Pick courses from the year's part list (IA, IB or II), or add a custom one, into a chosen academic year.
struct AddCoursesSheet: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []
    @State private var customName = ""
    @State private var customTerm: TermName = .michaelmas
    @State private var saving = false
    @State private var startYear: Int

    /// `startYear`: the academic year the sidebar is showing, so courses land where the owner is looking.
    /// The Tripos part follows from the year (Settings › "Which part are you doing in each year?").
    init(startYear: Int? = nil) {
        _startYear = State(initialValue: startYear ?? CambridgeCalendar.knownTerms.keys.min() ?? 2025)
    }

    private var part: TriposPart { SidebarLayout.resolvedPart(startYear: startYear, in: library.manifest) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Academic year", selection: $startYear) {
                        ForEach(SidebarLayout.startYears(in: library.manifest), id: \.self) { y in
                            let estimated = CambridgeCalendar.estimatedStartYears.contains(y)
                            Text(SidebarLayout.yearLabel(startYear: y, in: library.manifest) + (estimated ? " (dates estimated)" : "")).tag(y)
                        }
                    }
                } footer: {
                    Text("Titles, terms and lecture counts follow the Faculty's \(CourseTemplate.catalogueYear) Schedules. Each year is one part; change that in Settings.")
                }
                ForEach(TermName.allCases.filter { t in CourseTemplate.catalogue(for: part).contains { $0.term == t } }, id: \.self) { term in
                    Section("\(term.displayName) · \(part.displayName)") {
                        ForEach(CourseTemplate.catalogue(for: part).filter { $0.term == term }) { template in
                            let exists = library.manifest.courses.contains { template.matches(courseName: $0.name) && !$0.archived }
                            Toggle(isOn: binding(for: template.name, exists: exists)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(template.name)
                                    if let lectures = template.lectures {
                                        Text("\(lectures) lectures").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .disabled(exists)
                        }
                    }
                }
                Section {
                    TextEntryField("Course name", text: $customName, kind: .name)
                    Picker("Term", selection: $customTerm) {
                        ForEach(TermName.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                } header: {
                    Text("Another course")
                } footer: {
                    Text("Each course gets its own folder in your library, with Lecture notes, Example sheets and Notebooks inside.")
                }
            }
            .onChange(of: startYear) { _, _ in selected = [] }
            .navigationTitle("Add courses")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        saving = true
                        Task {
                            await add()
                            dismiss()
                        }
                    }
                    .disabled(saving || (selected.isEmpty && trimmedName.isEmpty))
                }
            }
        }
    }

    private var trimmedName: String { customName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func binding(for name: String, exists: Bool) -> Binding<Bool> {
        Binding(
            get: { exists || selected.contains(name) },
            set: { isOn in
                if isOn { selected.insert(name) } else { selected.remove(name) }
            }
        )
    }

    private func add() async {
        let templates = CourseTemplate.catalogue(for: part).filter { selected.contains($0.name) }
        if !templates.isEmpty {
            await library.addCourses(from: templates, startYear: startYear)
        }
        if !trimmedName.isEmpty {
            await library.addCourse(name: trimmedName, term: customTerm, startYear: startYear, part: part)
        }
    }
}
