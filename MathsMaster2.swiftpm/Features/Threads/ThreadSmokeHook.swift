import SwiftUI

/// CI screenshots only: with `MM_SMOKE_SCREEN=thread` (never set on a device) opens a card's thread against an in-memory
/// mock server, with a saved conversation that shows an additions-only proposal and a refused rewrite.
struct ThreadSmokeHook: ViewModifier {
    @Environment(CardStore.self) private var cards
    @Environment(LibraryStore.self) private var library
    @State private var request: ThreadRequest?
    @State private var mock: VPSClient?

    func body(content: Content) -> some View {
        content
            .task { await setUp() }
            .fullScreenCover(item: $request) { request in
                CardThreadView(request: request, clientProvider: { [mock] in
                    if let mock { return mock }
                    throw VPSError.notConfigured
                })
            }
    }

    private func setUp() async {
        guard ProcessInfo.processInfo.environment["MM_SMOKE_SCREEN"] == "thread" else { return }
        try? await Task.sleep(for: .milliseconds(800))
        guard let course = library.manifest.courses.first, let store = library.fileStore, let folder = library.courseFolderURL(course) else { return }
        let server = MockVPSServer()
        server.seed(path: "library.json", data: Data("{}".utf8))
        server.seed(path: "AI/card-guidelines.md", data: Data("guidelines".utf8))
        mock = VPSClient(configuration: VPSConfiguration(baseURL: URL(string: "https://mock.example.test")!, token: server.token),
                         transport: MockVPSTransport(server: server))

        var card = Card.new(courseID: course.id, front: "Statement of the Cayley–Hamilton theorem",
                            back: "Let \\(A\\) be an \\(n\\times n\\) matrix with characteristic polynomial \\(\\chi_A\\).<br>Then \\[\\chi_A(A)=0.\\]")
        card.label = .theorem
        await cards.save(card)

        let now = Date()
        let proposal = CardProposal(id: "run_1-p1", cardId: card.id.uuidString, front: nil,
                                    back: card.back + "<br><b>Intuition:</b> every matrix satisfies its own characteristic equation.",
                                    summary: "Adds one line of intuition; nothing you wrote changes.",
                                    original: .init(front: card.front, back: card.back))
        let rewrite = CardProposal(id: "run_1-p2", cardId: card.id.uuidString, front: "State the Cayley–Hamilton theorem", back: nil,
                                   summary: "Shorter front.", original: .init(front: card.front, back: card.back))
        let messages: [ThreadMessage] = [
            ThreadMessage(id: "u-1", role: .user, text: "Why is this true for non-diagonalisable matrices?", at: now.addingTimeInterval(-60),
                          intent: "chat", quote: "Then \\[\\chi_A(A)=0.\\]"),
            ThreadMessage(id: "run_1-a", role: .assistant,
                          text: "For diagonalisable \\(A\\) it is immediate: \\(\\chi_A(A)\\) acts as \\(\\chi_A(\\lambda_i)=0\\) on each eigenvector.<br>The general case follows because diagonalisable matrices are dense and both sides are polynomial in the entries of \\(A\\).",
                          at: now.addingTimeInterval(-30), runId: "run_1", proposals: [proposal, rewrite]),
        ]
        let storage = CardThreadStorage(store: store, courseFolder: folder, installID: InstallIdentity.id)
        for m in messages { await storage.append(.message(m), cardID: card.id.uuidString) }
        request = ThreadRequest(cardID: card.id)
    }
}
