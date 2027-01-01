import SwiftUI

struct SidebarView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(InboxStore.self) private var inbox
    @Environment(CoachingStore.self) private var coaching
    @Environment(DeleteActions.self) private var actions
    @Binding var selection: SidebarItem?
    @Binding var pickedStartYear: Int?
    var onSelect: () -> Void = {}
    /// What the "Add courses" sheet opens with (nil = closed).
    @State private var addRequest: AddRequest?
    /// Hoisted out of `ForEach` rows so a single `.alert` handles course deletion.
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
        let currentStart = library.currentStartYear
        let year = SidebarLayout.year(
            in: library.manifest,
            startYear: startYear,
            prioritizingTerm: startYear == currentStart ? library.currentTerm : nil
        )
        ScrollViewReader { proxy in
            // Plain, non-lazy ScrollView + VStack instead of List(selection:): eliminates UIKit
            // UICollectionView sidebar cell recycling/realization bugs in Swift Playgrounds 4.7 /
            // iPadOS 26 that left Lent & Easter course rows blank and unclickable on device.
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    navRow("Today", systemImage: "sun.max", item: .today)
                    navRow("Planner", systemImage: "calendar", item: .planner)
                    navRow("Cards", systemImage: "rectangle.on.rectangle.angled", item: .cards)
                    navRow("Past Papers", systemImage: "graduationcap", item: .pastPapers)
                    navRow("Coaching", systemImage: "brain.head.profile", item: .coaching, badge: coaching.unresolvedCount)
                    navRow("Search", systemImage: "magnifyingglass", item: .search)
                    navRow("Inbox", systemImage: "tray", item: .inbox, badge: inbox.pendingCardCount)

                    yearPicker
                        .padding(.top, 10)
                        .padding(.bottom, 4)

                    ForEach(year.sections) { section in
                        sectionHeader(section.header)
                        if section.courses.isEmpty {
                            addCoursesRow(startYear: section.startYear)
                        } else {
                            ForEach(section.courses) { course in
                                courseRow(course)
                            }
                        }
                    }

                    if !year.otherCourses.isEmpty {
                        sectionHeader("Other courses in this year")
                        ForEach(year.otherCourses) { course in
                            courseRow(course)
                        }
                    }

                    sectionHeader("Library")
                    navRow("All documents", systemImage: "doc.on.doc", item: .allDocuments)
                    navRow("Notebooks", systemImage: "book.closed", item: .notebooks)
                    navRow("Example sheets", systemImage: "list.number", item: .exampleSheets)

                    Divider()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)

                    navRow("Settings", systemImage: "gearshape", item: .settings)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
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

    private func select(_ item: SidebarItem) {
        selection = item
        onSelect()
    }

    private var yearPicker: some View {
        let label = SidebarLayout.yearLabel(startYear: startYear, in: library.manifest)
        return Menu {
            ForEach(SidebarLayout.orderedStartYears(in: library.manifest, today: library.today), id: \.self) { y in
                Button {
                    pickedStartYear = y
                } label: {
                    if y == startYear {
                        Label(SidebarLayout.yearLabel(startYear: y, in: library.manifest), systemImage: "checkmark")
                    } else {
                        Text(SidebarLayout.yearLabel(startYear: y, in: library.manifest))
                    }
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "calendar")
                    .font(.body)
                    .foregroundStyle(Theme.accent)
                    .frame(width: 24, alignment: .center)
                Text(label)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Academic year")
        .accessibilityValue(label)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color.secondary)
            .padding(.horizontal, 10)
            .padding(.top, 14)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func navRow(_ title: String, systemImage: String, item: SidebarItem, badge: Int = 0) -> some View {
        let isSelected = selection == item
        return Button {
            select(item)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.body)
                    .foregroundStyle(Theme.accent)
                    .frame(width: 24, alignment: .center)
                Text(title)
                    .font(.body)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? Theme.accent : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if badge > 0 {
                    Text("\(badge)")
                        .font(.footnote.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            .background(
                isSelected ? Theme.accent.opacity(0.16) : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func addCoursesRow(startYear: Int) -> some View {
        Button {
            addRequest = AddRequest(startYear: startYear)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "plus.circle")
                    .font(.body)
                    .foregroundStyle(Theme.ink2)
                    .frame(width: 24, alignment: .center)
                Text("Add courses")
                    .font(.body)
                    .foregroundStyle(Theme.ink2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func courseRow(_ course: Course) -> some View {
        let item = SidebarItem.course(course.id)
        let isSelected = selection == item
        return Button {
            select(item)
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(course.colour.color)
                    .frame(width: 11, height: 11)
                    .frame(width: 24, alignment: .center)
                Text(course.name)
                    .font(.body)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .foregroundStyle(Color.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            .background(
                isSelected ? Theme.accent.opacity(0.16) : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contextMenu {
            Button(role: .destructive) {
                askDelete(actions.request(for: course))
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .id(course.id)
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
                .foregroundStyle(Color.primary)
        } icon: {
            Circle()
                .fill(course.colour.color)
                .frame(width: 11, height: 11)
        }
    }
}
