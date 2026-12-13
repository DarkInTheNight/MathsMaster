import SwiftUI

/// "Make cards with Claude": choose what to read, send the job to the VPS, follow it, and see where the cards land.
/// Claude always gets the whole course; the choices only say what to make cards from.
struct GenerateCardsSheet: View {
    @Environment(LibraryStore.self) private var library
    @Environment(InboxStore.self) private var inbox
    @Environment(\.dismiss) private var dismiss

    let course: Course
    @State private var scope: Scope
    @State private var lectures = ""
    @State private var chosen: Set<String>
    @State private var instructions = ""
    @State private var submitting = false
    @State private var submittedID: String?

    enum Scope: Hashable { case whole, lectures, documents }

    init(course: Course, preselectedDocumentPath: String? = nil, initialInstructions: String = "") {
        self.course = course
        _scope = State(initialValue: preselectedDocumentPath == nil ? .whole : .documents)
        _chosen = State(initialValue: preselectedDocumentPath.map { [$0] } ?? [])
        _instructions = State(initialValue: initialInstructions)
    }

    private struct Choice: Identifiable {
        var path: String
        var title: String
        var kind: DocumentKind
        var id: String { path }
    }

    private var documents: [Choice] {
        DocumentKind.allCases.flatMap { kind in
            library.documents(in: course, kind: kind).map {
                Choice(path: "\(LibraryLayout.Shelf(kind: kind).rawValue)/\($0.fileURL.lastPathComponent)", title: $0.title, kind: kind)
            }
        }
    }

    private var lectureText: String? { scope == .lectures ? InboxLogic.normaliseLectures(lectures) : nil }
    private var lecturesInvalid: Bool { scope == .lectures && lectureText == nil }
    private var documentsInvalid: Bool { scope == .documents && chosen.isEmpty }

    private var options: InboxJobOptions {
        InboxJobOptions(lectures: lectureText,
                        documents: scope == .documents ? documents.map { $0.path }.filter { chosen.contains($0) } : nil,
                        instructions: instructions)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let id = submittedID { progress(for: id) } else { form }
                }
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
            }
            .background(Theme.background)
            .navigationTitle("Make cards with Antigravity")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(submittedID == nil ? "Cancel" : "Close") { dismiss() } }
            }
        }
        .task { await inbox.refreshReadiness() }
    }

    // MARK: Form

    private var form: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Antigravity reads the whole course (notes, example sheets and your existing cards) with your card guidelines, then proposes cards. They arrive in the Inbox for you to accept, edit or reject.")
                .foregroundStyle(Theme.ink2)
            AIReadinessBanner(readiness: inbox.readiness) { Task { await inbox.refreshReadiness() } }

            Panel {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Make cards from").font(.headline)
                    Picker("Scope", selection: $scope) {
                        Text("Whole course").tag(Scope.whole)
                        Text("Lectures").tag(Scope.lectures)
                        Text("Documents").tag(Scope.documents)
                    }
                    .pickerStyle(.segmented)
                    switch scope {
                    case .whole:
                        Text("Everything in \(course.name).").foregroundStyle(Theme.ink2)
                    case .lectures:
                        TextEntryField("e.g. 13-16", text: $lectures, kind: .plain)
                        Text(lecturesInvalid ? "Use a number or range, like 14 or 13-16 (or 1-4,7)." : "Lecture numbers, like 13-16.")
                            .font(.caption).foregroundStyle(lecturesInvalid ? Theme.again : Theme.ink2)
                    case .documents:
                        documentPicker
                    }
                }
            }

            Panel {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Extra instructions (optional)").font(.headline)
                    TextEntryField("e.g. focus on the proofs", text: $instructions, multiline: true, minHeight: 70)
                }
            }

            if let message = inbox.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.again).font(.callout)
            }

            if submitting { submitProgress }

            Button {
                Task { await send() }
            } label: {
                HStack {
                    if submitting { ProgressView().tint(.white) }
                    Text(submitting ? "Backing up and sending…" : "Send to Antigravity")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(submitting || lecturesInvalid || documentsInvalid || !canTry)
        }
    }

    /// While sending: the upload of the notes (a big scanned PDF takes a while) and then the hand-over to Claude.
    @ViewBuilder
    private var submitProgress: some View {
        let backup = BackupController.shared
        VStack(alignment: .leading, spacing: 6) {
            if backup.isRunning, let p = backup.progress {
                if let fraction = p.fileFraction { ProgressView(value: fraction) }
                Text(p.text).font(.callout.weight(.medium))
                Text("Uploading your latest notes so Antigravity can read them. A large scanned PDF can take a few minutes over Tailscale; keep the app open.")
                    .font(.caption).foregroundStyle(Theme.ink2)
            } else {
                Text(backup.isRunning ? "Backing up your library…" : "Sending the request to Antigravity…").font(.callout.weight(.medium))
            }
        }
    }

    /// Only a definite "can't" blocks the button; if the check is still running or failed, the send itself reports the reason.
    private var canTry: Bool {
        switch inbox.readiness {
        case .notConfigured, .unauthorized, .claudeSignedOut: return false
        default: return true
        }
    }

    @ViewBuilder
    private var documentPicker: some View {
        if documents.isEmpty {
            Text("This course has no documents yet.").foregroundStyle(Theme.ink2)
        } else {
            ForEach(documents) { item in
                Button {
                    if chosen.contains(item.path) { chosen.remove(item.path) } else { chosen.insert(item.path) }
                } label: {
                    HStack {
                        Image(systemName: chosen.contains(item.path) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(chosen.contains(item.path) ? Theme.accent : Theme.ink2)
                        VStack(alignment: .leading) {
                            Text(item.title).foregroundStyle(Theme.ink)
                            Text(item.kind.displayName).font(.caption).foregroundStyle(Theme.ink2)
                        }
                        Spacer()
                    }
                }
                .buttonStyle(.plain)
            }
            if documentsInvalid { Text("Choose at least one document.").font(.caption).foregroundStyle(Theme.again) }
        }
    }

    private func send() async {
        submitting = true
        defer { submitting = false }
        if let item = await inbox.submit(course: course, options: options) { submittedID = item.id }
    }

    // MARK: Progress

    @ViewBuilder
    private func progress(for id: String) -> some View {
        if let item = inbox.pending.first(where: { $0.id == id }) {
            Panel { PendingJobRow(item: item) }
            Text("You can close this and keep using the app. Antigravity keeps working on the server, and the result appears in the Inbox, even if you quit and reopen the app.")
                .foregroundStyle(Theme.ink2)
        } else if let job = inbox.jobs.first(where: { $0.id == id }) {
            Panel {
                VStack(alignment: .leading, spacing: 8) {
                    Label("\(job.cards.count) cards are in your Inbox", systemImage: "tray.full").font(.headline)
                    if !job.report.summary.isEmpty { Text(job.report.summary).foregroundStyle(Theme.ink2) }
                }
            }
            Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
        } else {
            Panel { Text("The job is no longer listed.").foregroundStyle(Theme.ink2) }
        }
    }
}
