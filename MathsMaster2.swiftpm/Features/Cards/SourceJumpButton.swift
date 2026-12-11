import SwiftUI

/// Reusable 1-tap **"Open in notes (p. N)"** button for bi-directional Jump to Source Proof (#3).
/// Resolves the 1-based page number from `LibraryStore` (cached synchronously, or loaded once on appear)
/// and pushes `AppRoute.documentPage(doc, pageID: anchor.pageID, pageIndex: nil)`.
struct SourceJumpButton: View {
    let anchor: Anchor
    var compact: Bool = false
    /// Optional action run just before navigating (e.g. dismissing a full-screen sheet like `CardThreadView`).
    var beforeNavigate: (() -> Void)? = nil

    @Environment(LibraryStore.self) private var library
    @Environment(\.openRoute) private var openRoute
    @State private var resolvedPageNumber: Int?

    private var document: DocumentSummary? {
        library.document(anchor.documentID)
    }

    private var displayPageNumber: Int? {
        resolvedPageNumber ?? library.cachedSourcePageNumber(for: anchor)
    }

    private var labelText: String {
        if let n = displayPageNumber {
            return "Open in notes (p. \(n))"
        }
        return "Open in notes"
    }

    var body: some View {
        if let doc = document {
            Button {
                beforeNavigate?()
                openRoute(.documentPage(doc, pageID: anchor.pageID, pageIndex: nil))
            } label: {
                if compact {
                    Label(labelText, systemImage: "doc.text.magnifyingglass")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .foregroundStyle(Theme.accent)
                        .background(Theme.accentSoft, in: Capsule())
                } else {
                    Label(labelText, systemImage: "doc.text.magnifyingglass")
                }
            }
            .buttonStyle(.plain)
            .task(id: anchor) {
                resolvedPageNumber = await library.resolveSourcePageNumber(for: anchor)
            }
        }
    }
}
