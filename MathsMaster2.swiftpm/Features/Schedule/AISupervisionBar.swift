import SwiftUI

/// Natural-language AI supervision manager (`POST /v1/schedule/apply-natural`) with built-in
/// voice dictation (`TextEntryField` mic button), live preview of Add / Reschedule / Update / Delete
/// changes, and 1-tap Apply + Google Calendar sync.
struct AISupervisionBar: View {
    @Environment(LibraryStore.self) private var library
    @Environment(ScheduleStore.self) private var scheduleStore

    var compact: Bool = false

    @State private var instruction = ""
    @State private var isLoading = false
    @State private var history = SupervisionChatHistory()
    @State private var loadedHistory = false
    @State private var showHistory = false
    @State private var confirmingClear = false
    @State private var errorMessage: String?
    @State private var appliedBanner: String?

    private var vpsConfigured: Bool { VPSConnection.shared.isConfigured }

    private var storage: SupervisionChatStorage? {
        library.fileStore.map { SupervisionChatStorage(store: $0) }
    }

    private var pendingTurn: SupervisionChatTurn? {
        history.turns.last(where: { $0.status == .pending })
    }

    private var pastTurns: [SupervisionChatTurn] {
        history.turns.filter { $0.status != .pending }.reversed()
    }

    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Label("Ask Antigravity to add / move supervisions", systemImage: "sparkles")
                        .font(compact ? .subheadline.weight(.semibold) : .headline)
                        .foregroundStyle(Theme.accent)
                    Spacer()
                    if !pastTurns.isEmpty {
                        Button {
                            withAnimation(.snappy) { showHistory.toggle() }
                        } label: {
                            Label("History (\(pastTurns.count))", systemImage: showHistory ? "chevron.up" : "clock.arrow.circlepath")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    if !history.turns.isEmpty {
                        Menu {
                            Button(role: .destructive) {
                                confirmingClear = true
                            } label: {
                                Label("Clear chat history", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                        }
                        .accessibilityLabel("Supervision chat options")
                    }
                    if !vpsConfigured {
                        Text("Server not configured")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.ink2)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Theme.surface2, in: Capsule())
                    }
                }

                HStack(alignment: .top, spacing: 10) {
                    TextEntryField(
                        "e.g. Move Probability supo to Thu 4pm and add Linear Algebra supo Mon 2pm",
                        text: $instruction,
                        voiceContextHint: "Cambridge mathematics supervision schedule: add, move, reschedule, swap, or delete supervisions",
                        onSubmit: { Task { await submit() } }
                    )
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Theme.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Button {
                        Task { await submit() }
                    } label: {
                        if isLoading {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 22, height: 22)
                        } else {
                            Label("Ask", systemImage: "arrow.up.circle.fill")
                                .labelStyle(.iconOnly)
                                .font(.title2)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isLoading || !vpsConfigured || instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Preview AI supervision changes")
                }

                if !vpsConfigured {
                    Text("Connect your MathsMaster server in Settings to schedule supervisions with text or voice.")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                }

                if let errorMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.again)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(Theme.again)
                        Spacer()
                        Button { self.errorMessage = nil } label: {
                            Image(systemName: "xmark").font(.caption).foregroundStyle(Theme.ink2)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if let appliedBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Theme.good)
                        Text(appliedBanner)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.good)
                        Spacer()
                        Button { self.appliedBanner = nil } label: {
                            Image(systemName: "xmark").font(.caption).foregroundStyle(Theme.ink2)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if let pending = pendingTurn {
                    proposalPreview(pending)
                }

                if showHistory && !pastTurns.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(pastTurns.prefix(12)) { turn in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(turn.instruction)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Theme.ink)
                                        .lineLimit(2)
                                    Spacer()
                                    Text(turn.status == .applied ? "Applied" : "Dismissed")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(turn.status == .applied ? Theme.good : Theme.ink2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background((turn.status == .applied ? Theme.good.opacity(0.14) : Theme.surface2), in: Capsule())
                                }
                                if let detail = turn.appliedSummary ?? (turn.response.summary.isEmpty ? nil : turn.response.summary) {
                                    Text(detail)
                                        .font(.caption2)
                                        .foregroundStyle(Theme.ink2)
                                        .lineLimit(2)
                                }
                            }
                            .padding(8)
                            .background(Theme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
            }
        }
        .task {
            guard !loadedHistory else { return }
            if let storage {
                history = await storage.load()
            }
            loadedHistory = true
        }
        .confirmationDialog("Clear Supervision Chat history?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear Chat", role: .destructive) {
                Task { await clearHistory() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears your supervision assistant history. Your scheduled events remain untouched.")
        }
    }

    private func proposalPreview(_ turn: SupervisionChatTurn) -> some View {
        let response = turn.response
        let previews = ScheduleAIApplier.preview(operations: response.operations, existing: scheduleStore.events)

        return VStack(alignment: .leading, spacing: 10) {
            Divider()

            Text("“\(turn.instruction)”")
                .font(.caption)
                .foregroundStyle(Theme.ink2)

            if !response.summary.isEmpty {
                Text(response.summary)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.ink)
            }

            if previews.isEmpty {
                Text("No supervision changes were proposed. Try specifying a course, day, and time.")
                    .font(.caption)
                    .foregroundStyle(Theme.ink2)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(previews) { item in
                        previewRow(item)
                    }
                }
            }

            HStack(spacing: 10) {
                if !response.operations.isEmpty {
                    Button {
                        Task { await applyProposal(turn) }
                    } label: {
                        Label("Apply \(response.operations.count) change\(response.operations.count == 1 ? "" : "s")", systemImage: "checkmark")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Button("Dismiss") {
                    Task { await dismissProposal(turn) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func previewRow(_ item: ScheduleChangePreviewItem) -> some View {
        let tint: Color = {
            switch item.kind {
            case .add: return Theme.good
            case .reschedule, .update: return Theme.easy
            case .delete: return Theme.again
            }
        }()
        let icon: String = {
            switch item.kind {
            case .add: return "plus.circle.fill"
            case .reschedule: return "arrow.left.arrow.right.circle.fill"
            case .update: return "pencil.circle.fill"
            case .delete: return "trash.circle.fill"
            }
        }()

        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .font(.body)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.kind.rawValue.uppercased())
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(tint.opacity(0.14), in: Capsule())
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                }

                if let oldStart = item.oldStart, let newStart = item.newStart, item.kind == .reschedule {
                    Text("\(formatShort(oldStart)) → \(formatShort(newStart))")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                } else if let newStart = item.newStart {
                    let endPart = item.newEnd.map { "–\($0.formatted(.dateTime.hour().minute()))" } ?? ""
                    Text(formatShort(newStart) + endPart)
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                } else if let oldStart = item.oldStart {
                    Text("Was \(formatShort(oldStart))")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                }

                if let loc = item.location {
                    Text(loc)
                        .font(.caption2)
                        .foregroundStyle(Theme.ink2)
                }

                if item.kind != .delete, let handIn = item.handInDeadline {
                    Label(HandInPlanning.label(for: handIn), systemImage: "tray.and.arrow.up.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.hard)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func submit() async {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, vpsConfigured, !isLoading else { return }
        isLoading = true
        errorMessage = nil
        appliedBanner = nil
        defer { isLoading = false }

        do {
            let response = try await scheduleStore.proposeSupervisionChanges(
                instruction: trimmed,
                courses: library.manifest.courses
            )
            // Supersede any earlier unapplied pending turn so only the newest proposal is active.
            for idx in history.turns.indices where history.turns[idx].status == .pending {
                history.turns[idx].status = .dismissed
            }
            history.turns.append(SupervisionChatTurn(instruction: trimmed, response: response, status: .pending))
            await storage?.save(history)
            instruction = ""
        } catch {
            errorMessage = VPSError.from(error).userMessage
        }
    }

    private func applyProposal(_ turn: SupervisionChatTurn) async {
        let counts = await scheduleStore.applySupervisionChanges(
            turn.response.operations,
            courses: library.manifest.courses
        )
        var parts: [String] = []
        if counts.added > 0 { parts.append("\(counts.added) added") }
        if counts.updated > 0 { parts.append("\(counts.updated) updated") }
        if counts.deleted > 0 { parts.append("\(counts.deleted) removed") }
        let summary = parts.isEmpty ? "No changes applied" : parts.joined(separator: " · ")
        if let idx = history.turns.firstIndex(where: { $0.id == turn.id }) {
            history.turns[idx].status = .applied
            history.turns[idx].appliedSummary = summary
            await storage?.save(history)
        }
        if vpsConfigured {
            let syncLabel = scheduleStore.gcalStatus?.configured == true
                ? "Pushing to Google Calendar"
                : "Syncing to Google Calendar"
            appliedBanner = "\(summary) · \(syncLabel)"
        } else {
            appliedBanner = summary
        }
    }

    private func dismissProposal(_ turn: SupervisionChatTurn) async {
        if let idx = history.turns.firstIndex(where: { $0.id == turn.id }) {
            history.turns[idx].status = .dismissed
            await storage?.save(history)
        }
    }

    private func clearHistory() async {
        appliedBanner = nil
        errorMessage = nil
        showHistory = false
        if let storage {
            history = await storage.clear(existing: history)
        } else {
            history = history.cleared()
        }
    }

    private func formatShort(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
    }
}
