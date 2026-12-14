import SwiftUI
import UIKit

/// Identifies the question opened in `SocraticHintSheet`.
struct SocraticHintTarget: Identifiable, Hashable {
    let questionNumber: Int
    var id: Int { questionNumber }
}

/// Progressive 3-level Socratic Multi-Method Hint sheet for Example Sheets & Past Papers.
/// Automatically snapshots the student's current handwritten working from the PencilKit canvas
/// so the AI inspects and guides *their* method first, rendering hints with offline `RichMathView`.
struct SocraticHintSheet: View {
    let model: EditorModel
    let questionNumber: Int

    @Environment(\.dismiss) private var dismiss

    private struct HintEntry: Identifiable {
        let id = UUID()
        let level: SocraticHintLevel
        let studentMessage: String?
        let includedWorking: Bool
        let hint: String
        let modelName: String?
        let referencedCachedSolution: Bool
        var proposedCards: [VPSProposedCard] = []
    }

    @State private var workingData: Data?
    @State private var workingMediaType: String = "image/png"
    @State private var workingPreview: UIImage?
    @State private var workingStrokeCount = 0
    @State private var workingPageCount = 0
    @State private var includeWorking = true

    @State private var selectedLevel: SocraticHintLevel = .gentleNudge
    @State private var entries: [HintEntry] = []
    @State private var studentMessage = ""
    @State private var isLoading = false
    @State private var loadingLevel: SocraticHintLevel?
    @State private var errorMessage: String?

    private var questionTitle: String {
        if let q = model.questions.first(where: { $0.number == questionNumber }) {
            return q.displayTitle
        }
        return "Q\(questionNumber)"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    workingSnapshotPanel
                    levelButtonsPanel

                    if let errorMessage {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Theme.hard)
                                .padding(.top, 2)
                            Text(errorMessage)
                                .font(.callout)
                                .foregroundStyle(Theme.ink)
                            Spacer()
                        }
                        .padding(14)
                        .background(Theme.hard.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    if isLoading {
                        Panel {
                            HStack(spacing: 12) {
                                ProgressView()
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Preparing \((loadingLevel ?? selectedLevel).title)…")
                                        .font(.headline)
                                    Text(includeWorking && workingData != nil
                                         ? "Inspecting your handwritten working first — guiding your method without spoiling the solution."
                                         : "Formulating a Socratic nudge without revealing the solution.")
                                        .font(.caption)
                                        .foregroundStyle(Theme.ink2)
                                }
                            }
                        }
                    }

                    if !entries.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(entries) { entry in
                                hintCard(entry)
                            }
                        }
                    }

                    followUpPanel
                    solutionsCacheHintFooter
                }
                .padding(22)
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.background)
            .navigationTitle("Socratic Hint · \(questionTitle)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        captureCanvas()
                    } label: {
                        Label("Re-capture working", systemImage: "camera.viewfinder")
                    }
                    .disabled(isLoading)
                }
            }
            .onAppear {
                captureCanvas()
            }
        }
    }

    // MARK: Working Snapshot

    private var workingSnapshotPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: workingData != nil ? "pencil.and.outline" : "scribble")
                        .font(.title3)
                        .foregroundStyle(workingData != nil ? Theme.accent : Theme.ink2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(workingData != nil ? "Your handwritten working captured" : "No canvas working yet")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                        Text(workingData != nil
                             ? "\(workingStrokeCount) strokes across \(workingPageCount) page\(workingPageCount == 1 ? "" : "s") — the AI checks your own approach first."
                             : "Jot down your partial ideas on the canvas to get guidance tailored to your method, or ask for a gentle nudge now.")
                            .font(.caption)
                            .foregroundStyle(Theme.ink2)
                    }
                    Spacer()
                    if workingData != nil {
                        Toggle("Attach", isOn: $includeWorking)
                            .labelsHidden()
                    }
                }

                if includeWorking, let preview = workingPreview {
                    Image(uiImage: preview)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 150)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Theme.line, lineWidth: 1)
                        )
                }
            }
        }
    }

    // MARK: Progressive 3-Level Buttons

    private var levelButtonsPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                Text("Choose hint depth")
                    .font(.headline)
                Text("Start gentle — escalate only if you're still stuck. Multiple proof methods are respected.")
                    .font(.caption)
                    .foregroundStyle(Theme.ink2)

                HStack(spacing: 10) {
                    ForEach(SocraticHintLevel.allCases) { level in
                        let hasRequested = entries.contains { $0.level == level }
                        let isCurrent = selectedLevel == level
                        Button {
                            selectedLevel = level
                            Task { await requestHint(level: level, message: nil) }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Image(systemName: hasRequested ? "checkmark.circle.fill" : level.symbol)
                                        .font(.subheadline.weight(.semibold))
                                    Text(level.shortTitle)
                                        .font(.subheadline.weight(.bold))
                                }
                                Text(levelLabel(level))
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .foregroundStyle(isCurrent ? Color.white : Theme.ink)
                            .background(
                                isCurrent ? Theme.accent : Theme.surface2,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isLoading)
                    }
                }
            }
        }
    }

    private func levelLabel(_ level: SocraticHintLevel) -> String {
        switch level {
        case .gentleNudge: return "Gentle nudge"
        case .deeperClue: return "Deeper clue"
        case .nextMilestone: return "Next milestone"
        }
    }

    // MARK: Hint Result Card

    private func hintCard(_ entry: HintEntry) -> some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Label(entry.level.title, systemImage: entry.level.symbol)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Theme.accent)

                    Spacer()

                    if entry.includedWorking {
                        Text("Saw your working")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .foregroundStyle(Theme.good)
                            .background(Theme.good.opacity(0.14), in: Capsule())
                    }
                    if entry.referencedCachedSolution {
                        Text("Cached fast check")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .foregroundStyle(Theme.easy)
                            .background(Theme.easy.opacity(0.14), in: Capsule())
                    }
                }

                if let msg = entry.studentMessage, !msg.isEmpty {
                    Text("You asked: “\(msg)”")
                        .font(.caption.italic())
                        .foregroundStyle(Theme.ink2)
                }

                RichMathView(
                    content: entry.hint,
                    mode: .markdown,
                    style: .chat,
                    fontSize: 16,
                    minHeight: 28
                )

                if !entry.proposedCards.isEmpty {
                    ProposedCardsPanel(proposals: entry.proposedCards, defaultCourseID: model.course?.id,
                                       sourceTag: "\(model.manifest.title) \(questionTitle)")
                }
            }
        }
    }

    // MARK: Optional Follow-Up via TextEntryField

    private var followUpPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                Text("Optional follow-up or what you've tried")
                    .font(.subheadline.weight(.semibold))
                TextEntryField(
                    "e.g. I tried induction on n, stuck on the inductive step…",
                    text: $studentMessage,
                    kind: .plain,
                    multiline: true,
                    minHeight: 56
                )
                .padding(10)
                .background(Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                HStack {
                    Spacer()
                    Button {
                        let msg = studentMessage.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task {
                            await requestHint(level: selectedLevel, message: msg.isEmpty ? nil : msg)
                        }
                    } label: {
                        Label("Ask for \(selectedLevel.shortTitle) with note", systemImage: "paperplane.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isLoading || studentMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    // MARK: Solutions Cache Footer

    @ViewBuilder
    private var solutionsCacheHintFooter: some View {
        if VPSConnection.shared.isConfigured {
            switch model.solutionsStatus {
            case .missing:
                HStack(spacing: 10) {
                    Image(systemName: "bolt.circle")
                        .foregroundStyle(Theme.accent)
                    Text("Prepare solutions in the background once to make future hints & theory cards faster.")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                    Spacer()
                    Button("Prepare") {
                        model.prepareSolutionsInBackground()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(12)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            case .preparing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Preparing background solutions for this \(model.isPastPaper ? "paper" : "sheet")…")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                }
                .padding(10)
            case .ready(let count):
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(Theme.good)
                        .font(.caption)
                    Text("Background solutions cached (\(count) question\(count == 1 ? "" : "s")) — hints run on the fast check path.")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                }
                .padding(.horizontal, 4)
            case .unknown, .failed:
                EmptyView()
            }
        }
    }

    // MARK: Actions

    private func captureCanvas() {
        if let snap = model.captureCurrentWorkingPNG() {
            workingData = snap.data
            workingMediaType = snap.mediaType
            workingPreview = UIImage(data: snap.data)
            workingStrokeCount = snap.strokeCount
            workingPageCount = snap.pageCount
        } else {
            workingData = nil
            workingPreview = nil
            workingStrokeCount = 0
            workingPageCount = 0
        }
    }

    private func requestHint(level: SocraticHintLevel, message: String?) async {
        guard VPSConnection.shared.isConfigured,
              let client = try? VPSConnection.shared.makeClient() else {
            errorMessage = "Configure your VPS server in Settings to use Socratic Hints."
            return
        }

        isLoading = true
        loadingLevel = level
        errorMessage = nil
        defer {
            isLoading = false
            loadingLevel = nil
        }

        let payload = await model.theoryRequestPayload(forQuestion: questionNumber)
        let attachedWorking = includeWorking ? workingData : nil

        do {
            let response = try await client.requestSocraticHint(
                filename: model.document.fileURL.lastPathComponent,
                questionNumber: questionNumber,
                hintLevel: level.rawValue,
                questionPages: payload.pages,
                attemptImage: attachedWorking,
                attemptMediaType: attachedWorking != nil ? workingMediaType : nil,
                questionText: payload.extractedText,
                studentMessage: message,
                sheetHash: model.sheetHash,
                courseId: model.course?.id.uuidString,
                timeout: 45
            )
            let entry = HintEntry(
                level: level,
                studentMessage: message,
                includedWorking: attachedWorking != nil,
                hint: response.hint.isEmpty ? "No hint was returned — try adding a short note about where you're stuck." : response.hint,
                modelName: response.model,
                referencedCachedSolution: response.referencedCachedSolution ?? false,
                proposedCards: response.proposedCards ?? []
            )
            entries.append(entry)
            if message != nil {
                studentMessage = ""
            }
        } catch {
            errorMessage = "Couldn't get a hint right now: \(error.localizedDescription)"
            AppLog.shared.info("Socratic hint failed for Q\(questionNumber): \(error.localizedDescription)")
        }
    }
}
