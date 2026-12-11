import SwiftUI

/// Settings › Recently Deleted: everything the app deleted, with Restore and Delete Permanently.
/// Files (courses, notebooks, PDFs, Inbox batches) sit in the library's `.trash` folder; cards are tombstones in their
/// deck for 60 days. Nothing here is erased until you empty it.
struct RecentlyDeletedView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(CardStore.self) private var cardStore
    @Environment(InboxStore.self) private var inbox

    @State private var records: [TrashRecord] = []
    @State private var loaded = false
    @State private var message: String?
    @State private var confirmEmpty = false
    /// Hoisted out of `ForEach` rows so no `List` cell hosts its own `.alert` modifier.
    @State private var pendingDelete: DeleteRequest?

    private var deletedCards: [Card] { cardStore.recentlyDeletedCards }

    var body: some View {
        Group {
            List {
                if let message {
                    Section { Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.again) }
                }
                if !records.isEmpty {
                    Section {
                        ForEach(records) { record in itemRow(record) }
                    } header: {
                        Text("Courses, documents and Inbox batches")
                    } footer: {
                        Text("Kept in the “.trash” folder of your library until you delete them for good.")
                    }
                }
                ForEach(cardGroups, id: \.course) { group in
                    Section {
                        ForEach(group.cards) { card in cardRow(card) }
                    } header: {
                        HStack {
                            Text("Cards · \(group.name)")
                            Spacer()
                            Button("Restore all") { Task { await cardStore.restore(group.cards) } }
                                .textCase(nil)
                        }
                    } footer: {
                        Text("Deleted cards are kept for 60 days. Their review history is kept too.")
                    }
                }
            }
            .overlay {
                if loaded && records.isEmpty && deletedCards.isEmpty {
                    ContentUnavailableView("Nothing deleted", systemImage: "trash",
                                           description: Text("Long-press anything and choose Delete. It lands here first, so you can get it back."))
                }
            }
            .deleteConfirmation($pendingDelete)
        }
        .navigationTitle("Recently Deleted")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Empty…", role: .destructive) { confirmEmpty = true }
                    .disabled(records.isEmpty && deletedCards.isEmpty)
            }
        }
        .alert("Delete everything here for good?", isPresented: $confirmEmpty) {
            Button("Delete Permanently", role: .destructive) { Task { await emptyAll() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently erases \(records.count) item\(records.count == 1 ? "" : "s") and \(deletedCards.count) card\(deletedCards.count == 1 ? "" : "s"). It can't be undone.")
        }
        .task { await reload() }
        .refreshable { await reload() }
    }

    // MARK: Rows

    private func itemRow(_ record: TrashRecord) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol(record.kind)).font(.title3).foregroundStyle(Theme.ink2).frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(record.title).font(.headline)
                if !record.detail.isEmpty { Text(record.detail).font(.subheadline).foregroundStyle(Theme.ink2) }
                Text("Deleted \(record.deletedAt.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(Theme.ink2)
            }
            Spacer()
            Button("Restore") { Task { await restore(record) } }.buttonStyle(.bordered)
        }
        .contextMenu {
            Button { Task { await restore(record) } } label: { Label("Restore", systemImage: "arrow.uturn.backward") }
            Button(role: .destructive) {
                askDelete(permanentRequest(title: record.title, action: { await purge(record) }))
            } label: {
                Label("Delete Permanently", systemImage: "trash")
            }
        }
        .swipeActions {
            Button { Task { await restore(record) } } label: { Label("Restore", systemImage: "arrow.uturn.backward") }.tint(Theme.accent)
        }
    }

    private func cardRow(_ card: Card) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(CardText.plainPreview(card.front)).font(.headline).lineLimit(2)
                if let days = CardTrash.daysLeft(card) {
                    Text("\(days) day\(days == 1 ? "" : "s") left").font(.caption).foregroundStyle(Theme.ink2)
                }
            }
            Spacer()
            Button("Restore") { Task { await cardStore.restore(card) } }.buttonStyle(.bordered)
        }
        .contextMenu {
            Button { Task { await cardStore.restore(card) } } label: { Label("Restore", systemImage: "arrow.uturn.backward") }
            Button(role: .destructive) {
                askDelete(permanentRequest(title: CardText.plainPreview(card.front), action: { await cardStore.purge([card]) }))
            } label: {
                Label("Delete Permanently", systemImage: "trash")
            }
        }
    }

    private func askDelete(_ request: DeleteRequest) {
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            pendingDelete = request
        }
    }

    private struct CardGroup { var course: UUID; var name: String; var cards: [Card] }

    private var cardGroups: [CardGroup] {
        Dictionary(grouping: deletedCards, by: \.courseID)
            .map { id, cards in CardGroup(course: id, name: library.manifest.course(id)?.name ?? "Unknown course", cards: cards) }
            .sorted { $0.name < $1.name }
    }

    private func symbol(_ kind: TrashKind) -> String {
        switch kind {
        case .course: return "books.vertical"
        case .document: return "doc.richtext"
        case .inboxJob: return "tray"
        case .conflictCopy: return "doc.on.doc"
        }
    }

    private func permanentRequest(title: String, action: @escaping @MainActor () async -> Void) -> DeleteRequest {
        DeleteRequest(name: title.isEmpty ? "this card" : String(title.prefix(60)),
                      message: "This erases it for good. It can't be undone.",
                      confirmLabel: "Delete Permanently", perform: action)
    }

    // MARK: Actions

    private func reload() async {
        records = await library.recentlyDeleted()
        loaded = true
    }

    private func restore(_ record: TrashRecord) async {
        message = await library.restore(record)
        if message == nil {
            await cardStore.load(from: library)
            await inbox.reload()
        }
        await reload()
    }

    private func purge(_ record: TrashRecord) async {
        await library.purge(record)
        await reload()
    }

    private func emptyAll() async {
        await library.purgeAllRecentlyDeleted()
        await cardStore.purge(deletedCards)
        await reload()
    }
}
