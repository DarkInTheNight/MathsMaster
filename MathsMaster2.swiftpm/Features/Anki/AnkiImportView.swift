import SwiftUI
import UniformTypeIdentifiers

/// Cards › Import from Anki. Pick a package, the VPS converts it, choose a course for each Anki deck, import.
struct AnkiImportView: View {
    var preferredCourseID: UUID? = nil

    @Environment(LibraryStore.self) private var library
    @Environment(CardStore.self) private var cards
    @Environment(\.dismiss) private var dismiss
    @State private var controller = AnkiImportController()
    @State private var connection = VPSConnection.shared
    @State private var picking = false

    private static let packageTypes: [UTType] = {
        var types: [UTType] = []
        for ext in ["apkg", "colpkg"] { if let t = UTType(filenameExtension: ext) { types.append(t) } }
        return types + [.zip, .data]   // .data keeps files with an unregistered type pickable
    }()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    serverPanel
                    switch controller.phase {
                    case .idle: idlePanel
                    case .uploading(let name, let sent, let total): uploadingPanel(name: name, sent: sent, total: total)
                    case .converting(let name, let line): busyPanel(title: "Converting “\(name)”", detail: line, fraction: nil, allowCancel: true)
                    case .choosing: choosePanel
                    case .importing(let p): busyPanel(title: "Importing", detail: p.stage, fraction: p.fraction, allowCancel: false)
                    case .done(let summary): DonePanel(summary: summary, courses: library.manifest.courses)
                    case .failed(let message): failedPanel(message)
                    }
                }
                .padding(24)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.background)
            .navigationTitle("Import from Anki")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isDone ? "Done" : "Close") {
                        if controller.isBusy { controller.cancel() }
                        dismiss()
                    }
                }
            }
        }
        .task { await controller.checkServer(connection: connection) }
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.packageTypes) { result in
            switch result {
            case .success(let url): controller.start(picked: url, connection: connection)
            case .failure(let error): controller.fail(error.localizedDescription)
            }
        }
        .interactiveDismissDisabled(controller.isBusy)
    }

    private var isDone: Bool { if case .done = controller.phase { return true } else { return false } }

    // MARK: Panels

    @ViewBuilder private var serverPanel: some View {
        switch controller.serverCheck {
        case .unknown, .checking:
            Panel { HStack { ProgressView(); Text("Checking the server…").foregroundStyle(Theme.ink2) } }
        case .notConfigured:
            Panel {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Server not connected", systemImage: "wifi.slash").font(.headline)
                    Text("Importing goes through your VPS, which unpacks the Anki file and keeps the review history. Add the server address and token in Settings › Server first.")
                        .foregroundStyle(Theme.ink2)
                    Button("Check again") { Task { await controller.checkServer(connection: connection) } }.buttonStyle(.bordered)
                }
            }
        case .failed(let message):
            Panel {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Can't reach the server", systemImage: "exclamationmark.triangle").font(.headline).foregroundStyle(Theme.again)
                    Text(message).foregroundStyle(Theme.ink2)
                    Button("Try again") { Task { await controller.checkServer(connection: connection) } }.buttonStyle(.bordered)
                }
            }
        case .ready(let version, let claude):
            Label(claude ? "Server connected (v\(version))" : "Server connected (v\(version)). Antigravity isn't signed in there, but importing doesn't need it.",
                  systemImage: "checkmark.circle")
                .font(.footnote).foregroundStyle(Theme.ink2)
        }
    }

    private var serverReady: Bool {
        if case .ready = controller.serverCheck { return true } else { return false }
    }

    private var idlePanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                Text("Bring in an Anki deck").font(.title3.bold())
                Text("Pick an .apkg or .colpkg exported from Anki (include scheduling information). Your cards, images and full review history come across, and FSRS carries on where Anki left off. Importing the same file again never duplicates cards.")
                    .foregroundStyle(Theme.ink2)
                Button { picking = true } label: { Label("Choose Anki file…", systemImage: "doc.badge.plus") }
                    .buttonStyle(.borderedProminent)
                    .disabled(!serverReady || library.fileStore == nil)
            }
        }
    }

    private func uploadingPanel(name: String, sent: Int64, total: Int64) -> some View {
        let detail: String
        if total <= 0 {
            detail = "Preparing the file…"
        } else if sent > 0 && sent < total {
            detail = "\(byteText(sent)) of \(byteText(total))"
        } else {
            detail = byteText(total)
        }
        let fraction: Double? = (total > 0 && sent > 0) ? min(1, Double(sent) / Double(total)) : nil
        return busyPanel(title: "Uploading “\(name)”", detail: detail, fraction: fraction, allowCancel: true)
    }

    private func busyPanel(title: String, detail: String, fraction: Double?, allowCancel: Bool) -> some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.title3.bold())
                if let fraction { ProgressView(value: fraction) } else { ProgressView() }
                Text(detail).foregroundStyle(Theme.ink2)
                if allowCancel {
                    Button("Cancel", role: .cancel) { controller.cancel() }.buttonStyle(.bordered)
                }
            }
        }
    }

    private func failedPanel(_ message: String) -> some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                Label("Import didn't finish", systemImage: "xmark.octagon").font(.headline).foregroundStyle(Theme.again)
                Text(message).foregroundStyle(Theme.ink2)
                Button("Start again") { controller.reset(); Task { await controller.checkServer(connection: connection) } }.buttonStyle(.bordered)
            }
        }
    }

    private var choosePanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let result = controller.result {
                Text("“\(controller.filename)”: \(result.cards.count) cards, \(result.reviews.count) past reviews, \(result.media.count) images")
                    .font(.headline)
                if result.decks.isEmpty {
                    Panel {
                        Text("This Anki package doesn't contain any cards to import.")
                            .foregroundStyle(Theme.ink2)
                    }
                } else {
                    Text("Choose where each Anki deck goes. A course keeps one deck of cards.").foregroundStyle(Theme.ink2)
                    ForEach(result.decks) { deck in
                        DeckChoiceRow(deck: deck, courses: library.manifest.courses.filter { !$0.archived },
                                      choice: Binding(get: { controller.choices[deck.id] ?? .init(destination: .skip, newName: deck.shortName) },
                                                      set: { controller.choices[deck.id] = $0 }))
                    }
                }
                HStack {
                    if !result.decks.isEmpty {
                        Button("Import") { controller.runImport(library: library, cards: cards) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!hasAnyDestination)
                    }
                    Button("Choose another file", role: .cancel) { controller.reset(); picking = true }.buttonStyle(.bordered)
                }
            }
        }
        .onAppear { controller.prepareChoices(courses: library.manifest.courses, preferredCourseID: preferredCourseID) }
    }

    private var hasAnyDestination: Bool {
        controller.choices.values.contains { $0.destination != .skip }
    }

    private func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct DeckChoiceRow: View {
    let deck: AnkiImportResult.Deck
    let courses: [Course]
    @Binding var choice: AnkiImportController.Choice

    private var tag: Binding<String> {
        Binding(
            get: {
                switch choice.destination {
                case .existing(let id): return "course:\(id.uuidString)"
                case .new: return "new"
                case .skip: return "skip"
                }
            },
            set: { value in
                if value == "new" { choice.destination = .new(name: choice.newName) }
                else if value == "skip" { choice.destination = .skip }
                else if let id = UUID(uuidString: String(value.dropFirst("course:".count))) { choice.destination = .existing(id) }
            })
    }

    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                Text(deck.name).font(.headline)
                Text("\(deck.cardCount) cards · \(deck.reviewCount) reviews").font(.footnote).foregroundStyle(Theme.ink2)
                Picker("Goes to", selection: tag) {
                    ForEach(courses) { course in Text(course.name).tag("course:\(course.id.uuidString)") }
                    Text("A new course…").tag("new")
                    Text("Don't import").tag("skip")
                }
                .pickerStyle(.menu)
                if case .new = choice.destination {
                    TextEntryField("Name of the new course", text: $choice.newName, kind: .name)
                }
            }
        }
    }
}

private struct DonePanel: View {
    let summary: AnkiImportSummary
    let courses: [Course]

    private var headline: String {
        if summary.cardsAdded > 0 && summary.reviewsAdded > 0 {
            return "Imported \(summary.cardsAdded) cards with \(summary.reviewsAdded) reviews"
        }
        if summary.cardsAdded > 0 {
            return "Imported \(summary.cardsAdded) cards"
        }
        if summary.reviewsAdded > 0 {
            return "Added \(summary.reviewsAdded) new reviews"
        }
        return "Already up to date"
    }

    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                Label(headline, systemImage: "checkmark.seal").font(.title3.bold()).foregroundStyle(Theme.good)
                row("Cards added", summary.cardsAdded)
                if summary.cardsAlreadyThere > 0 { row("Already in your library", summary.cardsAlreadyThere) }
                if summary.cardsDeletedLocally > 0 { row("Skipped (you deleted them earlier)", summary.cardsDeletedLocally) }
                if summary.cardsSkipped > 0 { row("Skipped (decks you left out, unreadable)", summary.cardsSkipped) }
                Divider()
                row("Reviews added", summary.reviewsAdded)
                if summary.reviewsAlreadyThere > 0 { row("Reviews already stored", summary.reviewsAlreadyThere) }
                if summary.reviewsSkipped > 0 { row("Reviews skipped", summary.reviewsSkipped) }
                Divider()
                row("Images stored", summary.mediaStored)
                if summary.mediaFailed > 0 { row("Images that couldn't be fetched", summary.mediaFailed) }
                if summary.cardsWithoutHistory > 0 {
                    Text("\(summary.cardsWithoutHistory) cards were scheduled in Anki but the file has no review history for them, so they start as new.")
                        .font(.footnote).foregroundStyle(Theme.ink2)
                }
                let perCourse = summary.cardsPerCourse.compactMap { id, n in courses.first { $0.id == id }.map { ($0.name, n) } }.sorted { $0.0 < $1.0 }
                if !perCourse.isEmpty {
                    Divider()
                    ForEach(perCourse, id: \.0) { name, n in row(name, n) }
                }
            }
        }
    }

    private func row(_ title: String, _ value: Int) -> some View {
        HStack { Text(title); Spacer(); Text(value.formatted()).monospacedDigit().foregroundStyle(Theme.ink2) }
    }
}
