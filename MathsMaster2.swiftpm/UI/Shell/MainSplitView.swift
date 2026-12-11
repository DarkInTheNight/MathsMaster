import SwiftUI

enum SidebarItem: Hashable {
    case today, planner, cards, coaching, search, inbox
    case course(UUID)
    case allDocuments, notebooks, exampleSheets, pastPapers
    case settings
}

/// Two columns: sidebar → detail. Documents and reviews push full screen (design plan §2.2).
struct MainSplitView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(CardStore.self) private var cardStore
    @Environment(InboxStore.self) private var inbox
    @Environment(ScheduleStore.self) private var scheduleStore
    @Environment(TriposBankStore.self) private var triposBank
    @Environment(CoachingStore.self) private var coachingStore
    @State private var selection: SidebarItem? = .today
    @State private var pickedStartYear: Int?
    @State private var path: [AppRoute] = []
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .detail

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $preferredCompactColumn) {
            SidebarView(selection: $selection, pickedStartYear: $pickedStartYear) {
                preferredCompactColumn = .detail
            }
            .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 340)
        } detail: {
            NavigationStack(path: $path) {
                detailRoot
                    .navigationDestination(for: AppRoute.self) { route in
                        RouteDestination(route: route)
                    }
            }
        }
        .onChange(of: selection) {
            path = []
        }
        // A deleted course's page has nothing left to show: go to Today.
        .onChange(of: library.manifest.courses.count) {
            if case .course(let id)? = selection, library.manifest.course(id) == nil { selection = .today }
        }
        .onChange(of: path) {
            withAnimation(.snappy) {
                columnVisibility = path.isEmpty ? .automatic : .detailOnly
            }
        }
        .environment(\.openRoute, OpenRouteAction { route in path.append(route) })
        .task {
            await cardStore.load(from: library)
            await inbox.load(library: library, cardStore: cardStore)
            await scheduleStore.load(from: library)
            await triposBank.load(from: library)
            await coachingStore.load(from: library)
            await applySmokeScreen()
        }
        .modifier(ThreadSmokeHook())
    }

    /// CI screenshots only: `MM_SMOKE_SCREEN` (today | sidebar-ib | sidebar-ia | course | typing | notebook | sheet | sheetprint | sheetchoose | review | cards | inbox | thread | anki | settings)
    /// jumps to a screen after launch. The variable is never set on a real device, so this is inert.
    private func applySmokeScreen() async {
        guard let screen = ProcessInfo.processInfo.environment["MM_SMOKE_SCREEN"], !screen.isEmpty else { return }
        let course = library.manifest.courses.first
        switch screen {
        case "sidebar-ib":
            pickedStartYear = 2026
            if let last = SidebarLayout.year(in: library.manifest, startYear: 2026).sections.last?.courses.last {
                selection = .course(last.id)
            }
            try? await Task.sleep(for: .milliseconds(400))
            columnVisibility = .all
        case "sidebar-ia":
            pickedStartYear = 2025
            if let last = SidebarLayout.year(in: library.manifest, startYear: 2025).sections.last?.courses.last {
                selection = .course(last.id)
            }
            try? await Task.sleep(for: .milliseconds(400))
            columnVisibility = .all
        case "course", "typing": if let course { selection = .course(course.id) }
        case "planner": selection = .planner
        case "pastpapers": selection = .pastPapers
        case "cards", "anki": selection = .cards
        case "coaching": selection = .coaching
        case "search": selection = .search
        case "inbox": selection = .inbox
        case "settings": selection = .settings
        case "review":
            try? await Task.sleep(for: .milliseconds(400))
            path = [.review(.all)]
        case "math-card":
            if let prob = library.manifest.courses.first(where: { $0.name == "Probability" }) ?? course {
                let sample = SmokeMathSamples.probabilityCard(courseID: prob.id)
                await cardStore.save(sample)
                try? await Task.sleep(for: .milliseconds(400))
                path = [.review(.course(prob.id))]
            }
        case "notebook":
            if let course {
                selection = .course(course.id)
                try? await Task.sleep(for: .milliseconds(400))
                if let doc = await library.createNotebook(in: course, title: "Sample notebook") { path = [.document(doc)] }
            }
        case "sheet", "sheetprint":
            if let course {
                selection = .course(course.id)
                try? await Task.sleep(for: .milliseconds(400))
                if let doc = await library.seedSmokeSheet(in: course, format: screen == "sheet" ? .perQuestion : .print) {
                    path = [.document(doc)]
                }
            }
        case "sheetchoose":
            if let course {
                selection = .course(course.id)
                try? await Task.sleep(for: .milliseconds(400))
                if let doc = await library.seedSmokeSheet(in: course, format: nil) { path = [.document(doc)] }
            }
        default: break
        }
    }

    @ViewBuilder
    private var detailRoot: some View {
        switch selection ?? .today {
        case .today:
            TodayView(selection: $selection)
        case .planner:
            PlannerView(selection: $selection)
        case .cards:
            CardsHomeView()
        case .coaching:
            CoachingView()
        case .search:
            UnifiedSearchView()
        case .inbox:
            InboxView()
        case .course(let id):
            if let course = library.manifest.course(id) {
                CoursePageView(course: course)
            } else {
                PlaceholderScreen(title: "Course not found", systemImage: "questionmark.folder", message: "It may have been removed.")
            }
        case .allDocuments:
            DocumentListView(title: "All documents", kind: nil)
        case .notebooks:
            DocumentListView(title: "Notebooks", kind: .notebook)
        case .exampleSheets:
            DocumentListView(title: "Example sheets", kind: .exampleSheet)
        case .pastPapers:
            TriposPastPapersView()
        case .settings:
            SettingsView()
        }
    }
}

struct PlaceholderScreen: View {
    let title: String
    let systemImage: String
    let message: String

    var body: some View {
        ContentUnavailableView(title, systemImage: systemImage, description: Text(message))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            .navigationTitle(title)
    }
}
