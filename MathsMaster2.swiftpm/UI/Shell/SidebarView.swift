import SwiftUI

struct SidebarView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(InboxStore.self) private var inbox
    @Environment(DeleteActions.self) private var actions
    @Binding var selection: SidebarItem?
    /// What the "Add courses" sheet opens with (nil = closed).
    @State private var addRequest: AddRequest?
    @State private var expanded: Set<String> = []
    @State private var didSetExpanded = false
    @State private var pickedStartYear: Int?

    private struct AddRequest: Identifiable {
        let id = UUID()
        var startYear: Int
    }

    /// The academic year shown: the picked one, else the one containing today.
    private var startYear: Int {
        pickedStartYear ?? SidebarLayout.currentStartYear(in: library.manifest, today: library.today)
    }

    var body: some View {
        let year = SidebarLayout.year(in: library.manifest, startYear: startYear)
        List(selection: $selection) {
            Section {
                Label("Today", systemImage: "sun.max").tag(SidebarItem.today)
                Label("Cards", systemImage: "rectangle.on.rectangle.angled").tag(SidebarItem.cards)
                Label("Search", systemImage: "magnifyingglass").tag(SidebarItem.search)
                Label("Inbox", systemImage: "tray").tag(SidebarItem.inbox)
                    .badge(inbox.pendingCardCount)
            }

            Section {
                Picker(selection: Binding(get: { startYear }, set: { pickedStartYear = $0 })) {
                    ForEach(SidebarLayout.startYears(in: library.manifest), id: \.self) { y in
                        Text(SidebarLayout.yearLabel(startYear: y, in: library.manifest)).tag(y)
                    }
                } label: {
                    Label("Academic year", systemImage: "calendar")
                }
                .pickerStyle(.menu)
            }

            // The selected year's part with all three terms, whether or not any course exists yet.
            ForEach(year.sections) { section in
                Section(isExpanded: expandedBinding(section.expandKey)) {
                    ForEach(section.courses) { course in
                        CourseRow(course: course)
                            .longPressDelete(actions.request(for: course))
                            .tag(SidebarItem.course(course.id))
                    }
                    if section.courses.isEmpty {
                        Button {
                            addRequest = AddRequest(startYear: section.startYear)
                        } label: {
                            Label("Add courses", systemImage: "plus.circle")
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                } header: {
                    Text(section.header)
                }
            }

            if !year.otherCourses.isEmpty {
                Section("Other courses in this year") {
                    ForEach(year.otherCourses) { course in
                        CourseRow(course: course)
                            .longPressDelete(actions.request(for: course))
                            .tag(SidebarItem.course(course.id))
                    }
                }
            }

            Section("Library") {
                Label("All documents", systemImage: "doc.on.doc").tag(SidebarItem.allDocuments)
                Label("Notebooks", systemImage: "book.closed").tag(SidebarItem.notebooks)
                Label("Example sheets", systemImage: "list.number").tag(SidebarItem.exampleSheets)
            }

            Section {
                Label("Settings", systemImage: "gearshape").tag(SidebarItem.settings)
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("MathsMaster")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    addRequest = AddRequest(startYear: startYear)
                } label: {
                    Label("Add courses", systemImage: "plus")
                }
            }
        }
        .sheet(item: $addRequest) { request in
            AddCoursesSheet(startYear: request.startYear)
        }
        .onAppear {
            if !didSetExpanded {
                // The current term open, plus any term that already has courses.
                expanded = Set(year.sections.filter { $0.term == library.currentTerm || !$0.courses.isEmpty }.map(\.expandKey))
                didSetExpanded = true
            }
        }
    }

    private func expandedBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(id) },
            set: { isOn in
                if isOn { expanded.insert(id) } else { expanded.remove(id) }
            }
        )
    }
}

struct CourseRow: View {
    let course: Course

    var body: some View {
        Label {
            Text(course.name)
        } icon: {
            Circle()
                .fill(course.colour.color)
                .frame(width: 11, height: 11)
        }
    }
}
