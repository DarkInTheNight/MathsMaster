import SwiftUI

/// Why Claude can't be used right now (server not set up, offline, Claude signed out, nothing backed up yet), or a quiet
/// "ready" line. Shared by the Inbox and the "Make cards with Claude" sheet.
struct AIReadinessBanner: View {
    let readiness: AIReadiness
    var onRetry: (() -> Void)?

    var body: some View {
        switch readiness {
        case .unknown:
            EmptyView()
        case .checking:
            HStack(spacing: 10) { ProgressView(); Text("Checking the server…").foregroundStyle(Theme.ink2) }
        case .ready(let model):
            Label("Connected · Antigravity ready" + (model.map { " (\($0))" } ?? ""), systemImage: "checkmark.circle.fill")
                .foregroundStyle(Theme.good)
                .font(.callout)
        default:
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon).foregroundStyle(Theme.hard).font(.title3)
                VStack(alignment: .leading, spacing: 6) {
                    Text(headline).font(.headline)
                    Text(readiness.message ?? "").foregroundStyle(Theme.ink2).fixedSize(horizontal: false, vertical: true)
                    if let onRetry { Button("Check again", action: onRetry).buttonStyle(.bordered).controlSize(.small) }
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(Theme.hard.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private var headline: String {
        switch readiness {
        case .notConfigured: return "Server not connected"
        case .offline: return "Can't reach the server"
        case .unauthorized: return "Server token not accepted"
        case .claudeSignedOut: return "Antigravity isn't signed in"
        case .needsBackup: return "Back up first"
        default: return "Something went wrong"
        }
    }

    private var icon: String {
        switch readiness {
        case .notConfigured, .offline: return "wifi.slash"
        case .claudeSignedOut, .unauthorized: return "person.crop.circle.badge.exclamationmark"
        case .needsBackup: return "icloud.and.arrow.up"
        default: return "exclamationmark.triangle"
        }
    }
}

/// A card-generation job that is waiting, failed or was cancelled, with its live status line.
struct PendingJobRow: View {
    @Environment(InboxStore.self) private var inbox
    let item: PendingJob

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            switch item.state {
            case .waiting: ProgressView().padding(.top, 2)
            case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.again).font(.title3)
            case .cancelled: Image(systemName: "stop.circle").foregroundStyle(Theme.ink2).font(.title3)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.headline)
                if item.state == .waiting, let scan = item.scan {
                    if let fraction = scan.fraction { ProgressView(value: fraction) }
                    if let line = scan.line { Text(line).font(.callout.weight(.medium)) }
                    if let note = scan.note {
                        Text(note).font(.caption).foregroundStyle(Theme.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text(detail).font(.callout).foregroundStyle(item.state == .failed ? Theme.again : Theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if item.state == .waiting {
                Button("Stop") { Task { await inbox.cancel(item) } }.buttonStyle(.bordered).controlSize(.small)
            } else {
                VStack(spacing: 6) {
                    Button("Try again") { Task { await inbox.retry(item) } }.buttonStyle(.borderedProminent).controlSize(.small)
                    Button("Dismiss") { Task { await inbox.dismiss(item) } }.buttonStyle(.bordered).controlSize(.small)
                }
            }
        }
    }

    private var detail: String {
        switch item.state {
        case .waiting: return item.statusLine ?? "Sent to Antigravity. This can take a few minutes; you can leave the app."
        case .failed: return item.errorMessage ?? "The job failed."
        case .cancelled: return "Stopped. Tap “Try again” to carry on."
        }
    }
}
