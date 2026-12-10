import SwiftUI

struct SidebarView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(InboxStore.self) private var inbox
    @Environment(DeleteActions.self) private var actions
    @Binding var selection: SidebarItem?
    @Binding var pickedStartYear: Int?
    /// What the "Add courses" sheet opens with (nil = closed).
    @State private var addRequest: AddRequest?
    /// Hoisted out of `ForEach` rows so no `List` cell hosts its own `.alert` modifier.
    @State private var pendingDelete: DeleteRequest?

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
        ScrollViewReader { proxy in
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

                // Standard sections (never `Section(isExpanded:)`): every term stays open across
                // year switches and avoids UIKit sidebar outline-disclosure blank-row glitches.
                ForEach(year.sections) { section in
                    Section(section.header) {
                        if section.courses.isEmpty {
                            Button {
                                addRequest = AddRequest(startYear: section.startYear)
                            } label: {
                                Label("Add courses", systemImage: "plus.circle")
                                    .foregroundStyle(Theme.ink2)
                            }
                        } else {
                            ForEach(section.courses) { course in
                                courseRow(course)
                            }
                        }
                    }
                }

                if !year.otherCourses.isEmpty {
                    Section("Other courses in this year") {
                        ForEach(year.otherCourses) { course in
                            courseRow(course)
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
            .deleteConfirmation($pendingDelete)
            .task(id: selection) {
                // CI screenshots only: ensure the selected bottom Lent/Easter course is scrolled into view.
                let screen = ProcessInfo.processInfo.environment["MM_SMOKE_SCREEN"] ?? ""
                guard screen.hasPrefix("sidebar-"), case .course(let id)? = selection else { return }
                try? await Task.sleep(for: .milliseconds(500))
                proxy.scrollTo(id, anchor: .bottom)
            }
        }
    }

    private func courseRow(_ course: Course) -> some View {
        CourseRow(course: course)
            .contextMenu {
                Button(role: .destructive) {
                    askDelete(actions.request(for: course))
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
            .tag(SidebarItem.course(course.id))
    }

    /// Waits for the context menu to close first so UIKit doesn't drop the confirmation alert.
    private func askDelete(_ request: DeleteRequest) {
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            pendingDelete = request
        }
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
