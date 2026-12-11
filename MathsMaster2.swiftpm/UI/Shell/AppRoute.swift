import SwiftUI

/// Full-screen destinations pushed over the split view (design plan §2.2).
/// Pushing any route hides the sidebar; popping restores it.
///
/// Seams:
/// - `.document` → `DocumentEditorView` (workstream B owns Features/Editor)
/// - `.review` / `.cardBrowser` → `ReviewSessionView` / `CardBrowserView` (workstream C owns Features/Review, Features/Cards)
/// Context passed when opening a Cambridge Tripos Bank paper or question in `DocumentEditorView`.
struct TriposEditorContext: Hashable, Sendable {
    var paperID: String
    var questionID: String?
    /// 0-based page index in the paper PDF to jump to (`TriposQuestion.pageStartZeroBased`).
    var initialPageIndex: Int = 0
    /// True when launched via "Sit Full Mock (3h)" — enables 3-hour countdown/elapsed timer & finish action.
    var isFullMock: Bool = false
    /// Total duration of a full Cambridge Tripos mock exam in seconds (3 hours = 10,800 s).
    var mockDurationSeconds: Int = 3 * 3600
}

enum AppRoute: Hashable {
    case document(DocumentSummary)
    case documentQuestion(DocumentSummary, Int)
    case triposPaper(DocumentSummary, initialQuestion: Int?, context: TriposEditorContext)
    case documentPage(DocumentSummary, pageID: UUID?, pageIndex: Int?)
    case review(ReviewScope)
    case study(ReviewSessionRequest)
    case cardBrowser(courseID: UUID?)
    case coaching(courseID: UUID?)
}

struct RouteDestination: View {
    let route: AppRoute

    var body: some View {
        switch route {
        case .document(let document):
            DocumentEditorView(document: document)
        case .documentQuestion(let document, let question):
            DocumentEditorView(document: document, initialQuestion: question)
        case .triposPaper(let document, let question, let context):
            DocumentEditorView(document: document, initialQuestion: question, triposContext: context)
        case .documentPage(let document, let pageID, let pageIndex):
            DocumentEditorView(document: document, initialPageID: pageID, initialPageIndex: pageIndex)
        case .review(let scope):
            ReviewSessionView(request: .scheduled(scope))
        case .study(let request):
            ReviewSessionView(request: request)
        case .cardBrowser(let courseID):
            CardBrowserView(courseID: courseID)
        case .coaching(let courseID):
            CoachingView(initialCourseID: courseID)
        }
    }
}

/// Lets any view push a route: `@Environment(\.openRoute) var openRoute; openRoute(.review(.all))`.
struct OpenRouteAction {
    let handler: (AppRoute) -> Void
    func callAsFunction(_ route: AppRoute) { handler(route) }
}

private struct OpenRouteKey: EnvironmentKey {
    static let defaultValue = OpenRouteAction { _ in }
}

extension EnvironmentValues {
    var openRoute: OpenRouteAction {
        get { self[OpenRouteKey.self] }
        set { self[OpenRouteKey.self] = newValue }
    }
}
