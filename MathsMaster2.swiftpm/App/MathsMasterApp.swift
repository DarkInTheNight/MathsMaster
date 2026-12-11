import SwiftUI

@main
struct MathsMasterApp: App {
    @State private var library: LibraryStore
    @State private var cardStore: CardStore
    @State private var inbox: InboxStore
    @State private var scheduleStore: ScheduleStore
    @State private var triposBank: TriposBankStore
    @State private var coachingStore: CoachingStore
    @State private var deleteActions: DeleteActions

    init() {
        let library = LibraryStore(), cardStore = CardStore(), inbox = InboxStore(), scheduleStore = ScheduleStore(), triposBank = TriposBankStore(), coachingStore = CoachingStore()
        _library = State(initialValue: library)
        _cardStore = State(initialValue: cardStore)
        _inbox = State(initialValue: inbox)
        _scheduleStore = State(initialValue: scheduleStore)
        _triposBank = State(initialValue: triposBank)
        _coachingStore = State(initialValue: coachingStore)
        _deleteActions = State(initialValue: DeleteActions(library: library, cards: cardStore, inbox: inbox))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .modifier(BackupAutoRunner())
                .environment(library)
                .environment(cardStore)
                .environment(inbox)
                .environment(scheduleStore)
                .environment(triposBank)
                .environment(coachingStore)
                .environment(deleteActions)
                .task { await library.start() }
        }
    }
}

/// Chooses between first-run, loading, error and the main split view.
struct RootView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(DeleteActions.self) private var deleteActions

    var body: some View {
        Group {
            switch library.phase {
            case .starting, .loading:
                ProgressView("Opening your library…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.background)
            case .needsFolder:
                WelcomeView()
            case .ready:
                MainSplitView()
            case .failed(let message):
                LibraryErrorView(message: message)
            }
        }
        .tint(Theme.accent)
        .alert("Couldn't delete", isPresented: Binding(get: { deleteActions.failure != nil }, set: { if !$0 { deleteActions.failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteActions.failure ?? "")
        }
    }
}

struct LibraryErrorView: View {
    @Environment(LibraryStore.self) private var library
    let message: String

    var body: some View {
        ContentUnavailableView {
            Label("Couldn't open the library", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try again") { Task { await library.start() } }
            Button("Choose a different folder") { library.forgetFolder() }
        }
        .background(Theme.background)
    }
}
