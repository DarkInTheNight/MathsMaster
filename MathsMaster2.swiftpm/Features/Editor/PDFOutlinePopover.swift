import SwiftUI

/// PDF Lecture Outline / Table of Contents drawer (#7).
/// Reads embedded `PDFOutline` locally first (instant!), falling back to `POST /v1/docs/extract-outline`
/// and caching the extracted headings in `DocumentManifest.outline` so it's a one-time extraction.
struct PDFOutlinePopover: View {
    @Bindable var model: EditorModel
    let onSelectPage: (Int) -> Void

    var body: some View {
        NavigationStack {
            Group {
                if model.isLoadingOutline && model.outlineEntries.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Extracting lecture outline…")
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink2)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.outlineEntries.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "list.bullet.indent")
                            .font(.largeTitle)
                            .foregroundStyle(Theme.ink2)
                        Text("No outline headings found")
                            .font(.headline)
                        Text(model.outlineError ?? "This PDF has no embedded bookmarks or Lecture / Chapter / Section headings.")
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink2)
                            .multilineTextAlignment(.center)
                        Button {
                            Task { await model.loadOutline(forceRefresh: true) }
                        } label: {
                            Label("Extract from server", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.isLoadingOutline)
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    let activeIndex = activeEntryIndex()
                    List {
                        ForEach(Array(model.outlineEntries.enumerated()), id: \.offset) { idx, entry in
                            let isActive = activeIndex == idx
                            Button {
                                onSelectPage(entry.page)
                            } label: {
                                HStack(spacing: 10) {
                                    Text(entry.title)
                                        .font(entry.level == 0 ? .subheadline.weight(.semibold) : .subheadline)
                                        .foregroundStyle(isActive ? Theme.accent : Theme.ink)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                        .padding(.leading, CGFloat(min(entry.level, 3)) * 16)
                                    Spacer(minLength: 8)
                                    Text("p. \(entry.page + 1)")
                                        .font(.caption.weight(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(isActive ? Theme.accent : Theme.ink2)
                                }
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(isActive ? Theme.accentSoft.opacity(0.45) : Color.clear)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Outline")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if model.isLoadingOutline {
                        ProgressView().controlSize(.small)
                    } else {
                        Button {
                            Task { await model.loadOutline(forceRefresh: true) }
                        } label: {
                            Label("Refresh outline", systemImage: "arrow.clockwise")
                        }
                    }
                }
            }
        }
        .frame(minWidth: 340, idealWidth: 400, minHeight: 360, idealHeight: 520)
        .task {
            await model.loadOutline(forceRefresh: false)
        }
    }

    /// Highlights the heading most closely preceding (or matching) the current PDF page.
    private func activeEntryIndex() -> Int? {
        let currentPDFPage = model.currentPDFPageIndex ?? model.currentPageIndex
        var best: Int?
        for (idx, entry) in model.outlineEntries.enumerated() {
            if entry.page <= currentPDFPage {
                best = idx
            }
        }
        return best
    }
}
