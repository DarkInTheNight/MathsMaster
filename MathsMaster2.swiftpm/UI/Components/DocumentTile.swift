import SwiftUI

/// A document on a shelf. Real page thumbnails arrive with the editor (workstream B);
/// until then this draws a page-shaped placeholder.
struct DocumentTile: View {
    let document: DocumentSummary
    let colour: Color
    /// v0.25: shows the "Main" badge (the course's Main Notes).
    var isMain = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Theme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Theme.line)
                    )
                    .overlay {
                        Image(systemName: symbol)
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(Theme.ink2.opacity(0.6))
                    }
                Rectangle()
                    .fill(colour)
                    .frame(height: 4)
                    .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 6, bottomTrailingRadius: 6))
            }
            .aspectRatio(0.72, contentMode: .fit)
            .shadow(color: .black.opacity(0.06), radius: 5, y: 2)
            .overlay(alignment: .topLeading) {
                if isMain {
                    Label("Main", systemImage: "star.fill")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .foregroundStyle(.white)
                        .background(Theme.accent, in: Capsule())
                        .padding(6)
                }
            }

            Text(document.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .lineLimit(2)
            Text(meta)
                .font(.caption)
                .foregroundStyle(Theme.ink2)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
    }

    private var symbol: String {
        switch document.kind {
        case .lectureNotes: return "doc.richtext"
        case .exampleSheet: return "list.number"
        case .pastPaper: return "graduationcap"
        case .notebook: return "pencil.and.scribble"
        case .courseDocument:
            switch document.supoMeta?.role {
            case .markedWork: return "checkmark.seal"
            case .supoNotes: return "note.text"
            case .sheetAttachment: return "paperclip"
            case .courseHandout, nil: return "doc.text"
            }
        }
    }

    private var meta: String {
        if document.kind == .pastPaper {
            var parts: [String] = []
            if let badge = document.pastPaperMeta?.badgeText { parts.append(badge) }
            if let summary = PastPaperRevision.progressSummary(sheet: document.sheet, meta: document.pastPaperMeta) {
                parts.append(summary)
            }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
        }
        var parts = ["\(document.pageCount) page\(document.pageCount == 1 ? "" : "s")"]
        if let sheet = document.sheet {
            if !sheet.questions.isEmpty {
                parts = ["\(sheet.questions.count) questions"]
                if sheet.doneCount > 0 { parts.append("\(sheet.doneCount) done") }
            }
            if let date = sheet.supervisionDate {
                parts.append("supervision \(date.date().formatted(.dateTime.day().month(.abbreviated)))")
            }
            if sheet.stuckCount > 0 { parts.append("\(sheet.stuckCount) stuck") }
        }
        return parts.joined(separator: " · ")
    }
}

/// A titled horizontal group of document tiles.
struct DocumentGrid: View {
    @Environment(DeleteActions.self) private var actions
    let documents: [DocumentSummary]
    let colourFor: (DocumentSummary) -> Color
    /// Adds "Make cards with Claude" to each tile's context menu.
    var makeCards: ((DocumentSummary) -> Void)?
    /// v0.25 unified Notes section: which document is the Main Notes, and the 1-tap "Set as Main Notes" action.
    var mainID: UUID? = nil
    var setMain: ((DocumentSummary) -> Void)? = nil

    private let columns = [GridItem(.adaptive(minimum: 130, maximum: 170), spacing: 20, alignment: .top)]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
            ForEach(documents) { document in
                NavigationLink(value: AppRoute.document(document)) {
                    DocumentTile(document: document, colour: colourFor(document), isMain: document.id == mainID)
                }
                .buttonStyle(.plain)
                .longPressDelete(actions.request(for: document)) {
                    if let setMain, document.id != mainID {
                        Button { setMain(document) } label: { Label("Set as Main Notes", systemImage: "star") }
                    }
                    if let makeCards, document.kind != .notebook {
                        Button { makeCards(document) } label: { Label("Make cards with Antigravity", systemImage: "sparkles") }
                    }
                }
            }
        }
    }
}
