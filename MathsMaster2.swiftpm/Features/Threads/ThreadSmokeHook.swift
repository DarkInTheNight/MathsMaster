import SwiftUI

/// Realistic Cambridge Probability sample card & chat content used only by CI launch-smoke screenshots
/// (`MM_SMOKE_SCREEN=math-card` and `MM_SMOKE_SCREEN=math-chat`). Never triggered on a real device.
enum SmokeMathSamples {
    static func probabilityCard(courseID: UUID) -> Card {
        let front = #"<b>Inclusion–Exclusion Formula:</b> State and prove the formula for \(\mathbb{P}\!\left(\bigcup_{i=1}^{n} A_i\right)\) for events \(A_1, \dots, A_n\) in a probability space \((\Omega, \mathcal{F}, \mathbb{P})\)."#
        let back = """
        <b>1. Statement:</b> For any events \\(A_1, \\dots, A_n \\in \\mathcal{F}\\),
        \\[
        \\mathbb{P}\\!\\left(\\bigcup_{i=1}^{n} A_i\\right) = \\sum_{k=1}^{n} (-1)^{k-1} \\sum_{1 \\le i_1 < \\dots < i_k \\le n} \\mathbb{P}(A_{i_1} \\cap \\dots \\cap A_{i_k}).
        \\]
        <br><b>2. Venn Diagram (\\(n = 2\\)):</b>
        <svg viewBox="0 0 280 120" width="260" height="112" xmlns="http://www.w3.org/2000/svg">
          <rect x="4" y="4" width="272" height="112" rx="10" fill="none" stroke="currentColor" stroke-opacity="0.35" stroke-width="1.5"/>
          <circle cx="110" cy="62" r="42" fill="#1F7F74" fill-opacity="0.14" stroke="#1F7F74" stroke-width="2"/>
          <circle cx="170" cy="62" r="42" fill="#E8930C" fill-opacity="0.14" stroke="#E8930C" stroke-width="2"/>
          <text x="82" y="66" font-size="15" font-weight="600" fill="currentColor">A</text>
          <text x="184" y="66" font-size="15" font-weight="600" fill="currentColor">B</text>
          <text x="128" y="66" font-size="12" fill="currentColor">A∩B</text>
          <text x="252" y="22" font-size="13" fill="currentColor">Ω</text>
        </svg>
        <b>3. Proof (Indicator Functions):</b> Let \\(I_A = \\mathbf{1}_A\\) be the indicator of \\(A\\). Using \\(I_{\\bigcup A_i} = 1 - \\prod_{i=1}^{n}(1 - I_{A_i})\\):
        \\[
        \\begin{aligned}
        \\mathbf{1}_{\\bigcup_{i=1}^n A_i} &= 1 - \\prod_{i=1}^{n}(1 - \\mathbf{1}_{A_i}) \\\\
        &= \\sum_{k=1}^{n} (-1)^{k-1} \\sum_{1 \\le i_1 < \\dots < i_k \\le n} \\mathbf{1}_{A_{i_1} \\cap \\dots \\cap A_{i_k}}.
        \\end{aligned}
        \\]
        Taking expectations \\(\\mathbb{E}[\\mathbf{1}_E] = \\mathbb{P}(E)\\) by linearity yields the formula. \\(\\blacksquare\\)
        <br><br><b>4. Derangements Example:</b> The probability that a uniform random permutation of \\(\\{1,\\dots,n\\}\\) has no fixed points is
        \\[
        \\mathbb{P}(D_n) = 1 - \\sum_{k=1}^{n} \\frac{(-1)^{k-1}}{k!} = \\sum_{k=0}^{n} \\frac{(-1)^k}{k!} \\xrightarrow{n \\to \\infty} e^{-1}.
        \\]
        """
        var card = Card.new(courseID: courseID, front: front, back: back)
        card.label = .theorem
        card.lecture = 3
        card.tags = ["inclusion-exclusion", "indicators"]
        return card
    }
}

/// CI screenshots only: with `MM_SMOKE_SCREEN=thread` or `MM_SMOKE_SCREEN=math-chat` (never set on a device)
/// opens a card's thread against an in-memory mock server with realistic math + Markdown messages.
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
        let screen = ProcessInfo.processInfo.environment["MM_SMOKE_SCREEN"]
        guard screen == "thread" || screen == "math-chat" else { return }
        // Wait for initial CardStore.load(from:) to finish so it never overwrites the seeded smoke card.
        var waited = 0
        while !cards.loaded && waited < 50 {
            try? await Task.sleep(for: .milliseconds(100))
            waited += 1
        }
        try? await Task.sleep(for: .milliseconds(300))
        guard let store = library.fileStore else { return }

        let targetCourse: Course?
        if screen == "math-chat" {
            targetCourse = library.manifest.courses.first(where: { $0.name == "Probability" }) ?? library.manifest.courses.first
        } else {
            targetCourse = library.manifest.courses.first
        }
        guard let course = targetCourse, let folder = library.courseFolderURL(course) else { return }

        let server = MockVPSServer()
        server.seed(path: "library.json", data: Data("{}".utf8))
        server.seed(path: "AI/card-guidelines.md", data: Data("guidelines".utf8))
        mock = VPSClient(configuration: VPSConfiguration(baseURL: URL(string: "https://mock.example.test")!, token: server.token),
                         transport: MockVPSTransport(server: server))

        let card: Card
        let messages: [ThreadMessage]
        let now = Date()

        if screen == "math-chat" {
            card = SmokeMathSamples.probabilityCard(courseID: course.id)
            await cards.save(card)
            messages = [
                ThreadMessage(
                    id: "u-prob-1",
                    role: .user,
                    text: #"Why do the alternating signs \((-1)^{k-1}\) count an outcome \(\omega\) belonging to exactly \(m \ge 1\) events precisely once?"#,
                    at: now.addingTimeInterval(-90),
                    intent: "chat",
                    quote: #"\[\mathbb{P}\!\left(\bigcup_{i=1}^{n} A_i\right) = \sum_{k=1}^{n} (-1)^{k-1} \sum_{1 \le i_1 < \dots < i_k \le n} \mathbb{P}(A_{i_1} \cap \dots \cap A_{i_k})\]"#
                ),
                ThreadMessage(
                    id: "run_prob-a",
                    role: .assistant,
                    text: """
                    ### Counting by exact multiplicity \\(m\\)

                    Fix an outcome \\(\\omega \\in \\Omega\\) that lies in **exactly \\(m \\ge 1\\)** of the sets \\(A_1, \\dots, A_n\\).

                    - For each \\(k \\in \\{1, \\dots, m\\}\\), there are \\(\\binom{m}{k}\\) intersections \\(A_{i_1} \\cap \\dots \\cap A_{i_k}\\) that contain \\(\\omega\\).
                    - Every such intersection contributes \\((-1)^{k-1}\\) to the right-hand side.

                    By the **binomial theorem** applied to \\((1 - 1)^m = 0\\):

                    \\[
                    \\begin{aligned}
                    \\sum_{k=1}^{m} (-1)^{k-1} \\binom{m}{k}
                    &= 1 - \\sum_{k=0}^{m} (-1)^k \\binom{m}{k} \\\\
                    &= 1 - (1 - 1)^m = 1.
                    \\end{aligned}
                    \\]

                    | Multiplicity \\(m\\) | Terms \\(\\sum (-1)^{k-1}\\binom{m}{k}\\) | Total weight |
                    | :---: | --- | :---: |
                    | \\(m = 1\\) | \\(1\\) | \\(1\\) |
                    | \\(m = 2\\) | \\(2 - 1\\) | \\(1\\) |
                    | \\(m = 3\\) | \\(3 - 3 + 1\\) | \\(1\\) |

                    > **Takeaway:** When \\(m = 0\\), every term is \\(0\\); when \\(m \\ge 1\\), the alternating binomial sum collapses to \\(1\\), matching \\(\\mathbf{1}_{\\bigcup A_i}(\\omega)\\) pointwise.
                    """,
                    at: now.addingTimeInterval(-30),
                    runId: "run_prob"
                ),
            ]
        } else {
            var ch = Card.new(courseID: course.id, front: "Statement of the Cayley–Hamilton theorem",
                              back: "Let \\(A\\) be an \\(n\\times n\\) matrix with characteristic polynomial \\(\\chi_A\\).<br>Then \\[\\chi_A(A)=0.\\]")
            ch.label = .theorem
            await cards.save(ch)
            card = ch

            let proposal = CardProposal(id: "run_1-p1", action: .edit, cardId: card.id.uuidString, front: nil,
                                        back: card.back + "<br><b>Intuition:</b> every matrix satisfies its own characteristic equation.",
                                        summary: "Adds one line of intuition; nothing you wrote changes.",
                                        reason: "Adds one line of intuition; nothing you wrote changes.",
                                        original: .init(front: card.front, back: card.back))
            let newCardProp = CardProposal(id: "run_1-p2", action: .create, cardId: nil,
                                           front: "<b>Minimal Polynomial:</b> Define the minimal polynomial \\(m_A\\) of a square matrix \\(A\\) and state its relation to \\(\\chi_A\\).",
                                           back: "<b>1. Definition:</b> The unique monic polynomial \\(m_A\\) of least degree with \\(m_A(A) = 0\\).<br><b>2. Relation:</b> \\(m_A \\mid \\chi_A\\) and both share the same roots (eigenvalues).",
                                           kind: "Definition",
                                           tags: ["linear-algebra", "polynomials"],
                                           reason: "Companion card capturing the minimal polynomial which pairs directly with Cayley–Hamilton.")
            messages = [
                ThreadMessage(id: "u-1", role: .user, text: "Why is this true for non-diagonalisable matrices?", at: now.addingTimeInterval(-60),
                              intent: "chat", quote: "Then \\[\\chi_A(A)=0.\\]"),
                ThreadMessage(id: "run_1-a", role: .assistant,
                              text: "For diagonalisable \\(A\\) it is immediate: \\(\\chi_A(A)\\) acts as \\(\\chi_A(\\lambda_i)=0\\) on each eigenvector.\n\nThe general case follows because **diagonalisable matrices are dense** over \\(\\mathbb{C}\\) and both sides are polynomial in the entries of \\(A\\).",
                              at: now.addingTimeInterval(-30), runId: "run_1", proposals: [proposal, newCardProp]),
            ]
        }

        let storage = CardThreadStorage(store: store, courseFolder: folder, installID: InstallIdentity.id)
        for m in messages { await storage.append(.message(m), cardID: card.id.uuidString) }
        request = ThreadRequest(cardID: card.id)
    }
}
