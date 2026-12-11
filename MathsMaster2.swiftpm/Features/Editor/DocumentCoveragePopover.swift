import SwiftUI

/// Lecture Card-Coverage Gutter popover (#3): shows which pages of a Lecture PDF have linked
/// flashcards and their FSRS health (Solid / Fading / Lapsed / Uncarded), letting you 1-tap
/// jump to any page or immediately launch a Free Study session on that page's cards.
struct DocumentCoveragePopover: View {
    let model: EditorModel
    let entries: [PageCardCoverage]
    let summary: DocumentCoverageSummary
    let onJumpToPage: (Int) -> Void
    let onStudyCards: ([Card], Int) -> Void

    @State private var cardedOnly = true

    private var displayedEntries: [PageCardCoverage] {
        cardedOnly ? entries.filter { $0.cardCount > 0 } : entries
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                summaryHeader
                Divider()
                if displayedEntries.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "rectangle.on.rectangle.angled")
                            .font(.largeTitle)
                            .foregroundStyle(Theme.ink2)
                        Text(summary.totalCards == 0
                             ? "No flashcards linked to this PDF yet"
                             : "No carded pages match this filter")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        Text(summary.totalCards == 0
                             ? "Cards generated from these lecture notes automatically link back to their exact source page."
                             : "Switch to All Pages to inspect uncarded pages.")
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink2)
                            .multilineTextAlignment(.center)
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(displayedEntries) { entry in
                            pageRow(entry)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Card Coverage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Picker("Filter", selection: $cardedOnly) {
                        Text("Carded (\(summary.cardedPageCount))").tag(true)
                        Text("All (\(summary.totalPageCount))").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }
            }
        }
        .frame(minWidth: 360, idealWidth: 420, minHeight: 380, idealHeight: 520)
    }

    private var summaryHeader: some View {
        HStack(spacing: 12) {
            healthBadge("Solid", count: summary.solidPages, tint: Theme.good)
            healthBadge("Fading", count: summary.fadingPages, tint: Theme.hard)
            healthBadge("Lapsed", count: summary.lapsedPages, tint: Theme.again)
            healthBadge("Uncarded", count: summary.uncardedPages, tint: Theme.ink2)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Theme.surface2.opacity(0.6))
    }

    private func healthBadge(_ label: String, count: Int, tint: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(tint).frame(width: 8, height: 8)
            Text("\(count) \(label)")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(Theme.ink)
        }
    }

    private func pageRow(_ entry: PageCardCoverage) -> some View {
        let tint = healthTint(entry.health)
        let isCurrent = entry.pageIndex == model.currentPageIndex

        return HStack(spacing: 12) {
            Button {
                onJumpToPage(entry.pageIndex)
            } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(tint)
                        .frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("Page \(entry.pageNumber)")
                                .font(.subheadline.weight(isCurrent ? .bold : .semibold))
                                .foregroundStyle(isCurrent ? Theme.accent : Theme.ink)
                            if isCurrent {
                                Text("Current")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Theme.accentSoft, in: Capsule())
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                        if let first = entry.cards.first {
                            Text(CardText.plainPreview(first.front, limit: 64))
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                                .lineLimit(1)
                        } else {
                            Text("Uncarded")
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if entry.cardCount > 0 {
                Button {
                    onStudyCards(entry.cards, entry.pageNumber)
                } label: {
                    Text("\(entry.cardCount) card\(entry.cardCount == 1 ? "" : "s")")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .foregroundStyle(tint)
                        .background(tint.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Study \(entry.cardCount) cards on page \(entry.pageNumber)")
            }
        }
        .padding(.vertical, 3)
    }

    static func healthTint(_ health: PageCardHealth) -> Color {
        switch health {
        case .solid: return Theme.good
        case .fading: return Theme.hard
        case .lapsed: return Theme.again
        case .uncarded: return Theme.ink2.opacity(0.45)
        }
    }

    private func healthTint(_ health: PageCardHealth) -> Color {
        Self.healthTint(health)
    }
}
