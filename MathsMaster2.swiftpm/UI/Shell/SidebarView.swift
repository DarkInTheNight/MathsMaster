import SwiftUI

struct SidebarView: View {
    @Environment(LibraryStore.self) private var library
    @Binding var selection: SidebarItem?
    /// What the "Add courses" sheet opens with (nil = closed).
    @State private var addRequest: AddRequest?
    @State private var expanded: Set<String> = []
    @State private var didSetExpanded = false
    @State private var pickedStartYear: Int?

    private struct AddRequest: Identifiable {
        let id = UUID()
        var startYear: Int
        var part: TriposPart
    }

    /// The academic year shown: the picked one, else the year containing today (or the latest with courses).
    private var startYear: Int {
        if let picked = pickedStartYear { return picked }
        return SidebarLayout.defaultStartYear(in: library.manifest, today: library.today)
    }

    var body: some View {
        let groups = SidebarLayout.partGroups(in: library.manifest, startYear: startYear)
        List(selection: $selection) {
            Section {
                Label("Today", systemImage: "sun.max").tag(SidebarItem.today)
                Label("Cards", systemImage: "rectangle.on.rectangle.angled").tag(SidebarItem.cards)
                Label("Search", systemImage: "magnifyingglass").tag(SidebarItem.search)
                Label("Inbox", systemImage: "tray").tag(SidebarItem.inbox)
            }

            Section {
                Picker(selection: Binding(get: { startYear }, set: { pickedStartYear = $0 })) {
                    ForEach(SidebarLayout.startYears(in: library.manifest), id: \.self) { y in
                        Text(AcademicYear.label(startYear: y)).tag(y)
                    }
                } label: {
                    Label("Academic year", systemImage: "calendar")
                }
                .pickerStyle(.menu)
            }

            // Part IA and Part IB, each with all three terms, whether or not any course exists yet.
            ForEach(groups) { group in
                ForEach(group.sections) { section in
                    Section(isExpanded: expandedBinding(section.expandKey)) {
                        ForEach(section.courses) { course in
                            CourseRow(course: course)
                                .tag(SidebarItem.course(course.id))
                        }
                        if section.courses.isEmpty {
                            Button {
                                addRequest = AddRequest(startYear: section.startYear, part: section.part)
                            } label: {
                                Label("Add courses", systemImage: "plus.circle")
                                    .foregroundStyle(Theme.ink2)
                            }
                        }
                    } header: {
                        Text(section.header)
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
                    addRequest = AddRequest(startYear: startYear, part: .partIB)
                } label: {
                    Label("Add courses", systemImage: "plus")
                }
            }
        }
        .sheet(item: $addRequest) { request in
            AddCoursesSheet(startYear: request.startYear, part: request.part)
        }
        .onAppear {
            if !didSetExpanded {
                // Current term of both parts open; the rest collapsed until opened.
                expanded = Set(groups.flatMap(\.sections).filter { $0.term == library.currentTerm || !$0.courses.isEmpty }.map(\.expandKey))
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
