import SwiftUI

/// Settings › Server (Claude / VPS) and › Backup. Text goes through `TextEntryField` so the in-app keyboard works.
struct ServerSettingsSection: View {
    @Environment(LibraryStore.self) private var library
    @State private var connection = VPSConnection.shared
    @State private var backup = BackupController.shared
    @State private var newToken = ""
    @State private var editingToken = false
    @State private var tokenError: String?

    var body: some View {
        Section {
            TextEntryField("Server address, e.g. https://mm.example.com", text: $connection.urlText, kind: .code,
                           onSubmit: { connection.saveURL() })
            if connection.hasToken && !editingToken {
                LabeledContent("Token", value: "Saved in the Keychain")
                Button("Replace token") { editingToken = true }
                Button("Remove token", role: .destructive) { connection.removeToken() }
            } else {
                TextEntryField("Paste the token (mm_…)", text: $newToken, kind: .code, onSubmit: saveToken)
                Button("Save token", action: saveToken)
                    .disabled(newToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if editingToken { Button("Cancel") { editingToken = false; newToken = "" } }
            }
            if let tokenError { Text(tokenError).font(.footnote).foregroundStyle(Theme.again) }

            Button {
                Task { await connection.test() }
            } label: {
                HStack {
                    Text("Test connection")
                    if connection.testState == .testing { ProgressView() }
                }
            }
            .disabled(connection.urlText.trimmingCharacters(in: .whitespaces).isEmpty || !connection.hasToken || connection.testState == .testing)
            statusRows
        } header: {
            Text("Server (Claude)")
        } footer: {
            Text("Your own server runs Claude for cards, explanations and checking attempts, and keeps a copy of your library. The token is stored in the Keychain on this device only. Without a server everything else in the app works as usual.")
        }

        Section {
            Button {
                backup.backUpNow(library: library)
            } label: {
                HStack {
                    Text("Back up to server now")
                    if backup.isRunning { ProgressView() }
                }
            }
            .disabled(backup.isRunning || !connection.isConfigured)
            if backup.isRunning {
                if let p = backup.progress { Text(progressText(p)).font(.footnote).foregroundStyle(Theme.ink2) }
                Button("Stop", role: .cancel) { backup.cancel() }
            }
            LabeledContent("Last backup", value: backup.lastSuccessText)
            if let summary = backup.lastSummary { Text(summary).font(.footnote).foregroundStyle(Theme.ink2) }
            if let error = backup.lastError { Text(error).font(.footnote).foregroundStyle(Theme.again) }
            Toggle("Back up automatically while the app is open", isOn: $backup.autoEnabled)
        } header: {
            Text("Backup")
        } footer: {
            Text("Copies changed files in your library folder to the server (PDFs, ink, notes, cards). Unchanged files are skipped. It checks every 15 minutes while the app is open, and never deletes anything on the server.")
        }
    }

    @ViewBuilder
    private var statusRows: some View {
        switch connection.testState {
        case .idle, .testing:
            if !connection.isConfigured { Label("Not connected", systemImage: "icloud.slash").foregroundStyle(Theme.ink2) }
        case .failed(let error):
            Label("Not connected", systemImage: "icloud.slash").foregroundStyle(Theme.again)
            Text(error.userMessage).font(.footnote).foregroundStyle(Theme.ink2)
        case .connected(let status):
            Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.good)
            LabeledContent("Server version", value: status.version)
            if let name = status.device?.name { LabeledContent("This device is", value: name) }
            LabeledContent("Claude", value: claudeText(status))
            LabeledContent("Library on server", value: status.library == true ? "Yes" : "Not yet (back up first)")
            LabeledContent("Card guidelines on server", value: status.guidelines == true ? "Yes" : "Not yet (AI/card-guidelines.md)")
            if let mirror = status.mirror {
                LabeledContent("Mirror", value: "\(mirror.files ?? 0) files")
            }
            if let jobs = status.jobs { LabeledContent("Claude jobs", value: "\(jobs.running ?? 0) running, \(jobs.queued ?? 0) queued") }
        }
    }

    private func claudeText(_ status: VPSStatus) -> String {
        guard let claude = status.claude else { return "Unknown" }
        if claude.available == true { return "Signed in" + (claude.model.map { " · \($0)" } ?? "") }
        return "Not signed in or not installed"
    }

    private func progressText(_ p: BackupProgress) -> String {
        switch p.phase {
        case .scanning: return "Looking for changes…"
        case .comparing: return "Comparing \(p.done)/\(p.total)"
        case .uploading: return "Uploading \(p.done + 1)/\(p.total): \((p.currentPath ?? "").split(separator: "/").last.map(String.init) ?? "")"
        case .done: return "Done"
        }
    }

    private func saveToken() {
        do {
            try connection.saveToken(newToken)
            newToken = ""
            editingToken = false
            tokenError = nil
        } catch {
            tokenError = "Couldn't save the token: \(error.localizedDescription)"
        }
    }
}

/// Backs up automatically while the app is in the foreground: shortly after launch, then every few minutes.
struct BackupAutoRunner: ViewModifier {
    @Environment(LibraryStore.self) private var library
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.task(id: scenePhase) {
            guard scenePhase == .active else { return }
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled {
                BackupController.shared.runIfDue(library: library)
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }
}
