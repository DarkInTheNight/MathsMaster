import SwiftUI

extension TriposGrade {
    var tint: Color {
        switch self {
        case .alpha: return Theme.good
        case .beta: return Theme.easy
        case .partial: return Theme.hard
        case .stuck: return Theme.again
        }
    }
}

/// Quick metadata editor for a past paper: Year, Paper (e.g. "Paper 2") and Section ("Section I" / "Section II").
/// Uses `TextEntryField` everywhere so typing works reliably in Swift Playgrounds 4.7.
struct PastPaperMetaSheet: View {
    let model: EditorModel
    @Environment(\.dismiss) private var dismiss

    @State private var yearText = ""
    @State private var paperText = ""
    @State private var sectionText = ""
    @State private var seeded = false

    private let paperPresets = ["Paper 1", "Paper 2", "Paper 3", "Paper 4"]
    private let sectionPresets = ["Section I", "Section II"]

    private var parsedYear: Int? {
        let trimmed = yearText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let y = Int(trimmed), (1950...2099).contains(y) else { return nil }
        return y
    }

    private var yearInvalid: Bool {
        let trimmed = yearText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && parsedYear == nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Panel {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Exam year").font(.headline)
                            TextEntryField("e.g. 2024", text: $yearText, kind: .number)
                                .padding(10)
                                .background(Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            if yearInvalid {
                                Text("Enter a 4-digit exam year (1950–2099), or leave blank.")
                                    .font(.caption)
                                    .foregroundStyle(Theme.again)
                            }
                        }
                    }

                    Panel {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Paper").font(.headline)
                            TextEntryField("e.g. Paper 2", text: $paperText, kind: .name)
                                .padding(10)
                                .background(Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(paperPresets, id: \.self) { preset in
                                        presetChip(preset, selected: paperText == preset) {
                                            paperText = paperText == preset ? "" : preset
                                        }
                                    }
                                }
                            }
                        }
                    }

                    Panel {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Section (optional)").font(.headline)
                            TextEntryField("e.g. Section II", text: $sectionText, kind: .name)
                                .padding(10)
                                .background(Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            HStack(spacing: 8) {
                                ForEach(sectionPresets, id: \.self) { preset in
                                    presetChip(preset, selected: sectionText == preset) {
                                        sectionText = sectionText == preset ? "" : preset
                                    }
                                }
                                if !sectionText.isEmpty {
                                    Button("Clear") { sectionText = "" }
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Theme.ink2)
                                }
                            }
                        }
                    }

                    summaryPanel
                }
                .padding(20)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.background)
            .navigationTitle("Past paper details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(yearInvalid)
                }
            }
            .onAppear {
                guard !seeded else { return }
                seeded = true
                let meta = model.pastPaperMeta
                yearText = meta.year.map(String.init) ?? ""
                paperText = meta.paper ?? ""
                sectionText = meta.section ?? ""
            }
        }
        .presentationSizing(.form)
    }

    @ViewBuilder
    private var summaryPanel: some View {
        let meta = model.pastPaperMeta
        let total = meta.totalElapsedSeconds
        let gradedCount = meta.gradeByQuestion.count
        if total > 0 || gradedCount > 0 {
            Panel {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Revision summary").font(.headline)
                    HStack(spacing: 16) {
                        if let duration = PastPaperMeta.formatCompactDuration(total) {
                            Label(duration + " practised", systemImage: "timer")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                        }
                        if let summary = meta.gradeSummary {
                            Label(summary, systemImage: "checkmark.seal")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                }
            }
        }
    }

    private func presetChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .foregroundStyle(selected ? Color.white : Theme.ink)
                .background(selected ? Theme.accent : Theme.surface2, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func save() {
        model.updatePastPaperMeta(year: parsedYear, paper: paperText, section: sectionText)
        dismiss()
    }
}
