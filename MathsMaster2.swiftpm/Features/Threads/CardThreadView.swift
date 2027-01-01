import SwiftUI

/// A request to open a card's thread (from review, the card browser, …).
struct ThreadRequest: Identifiable, Hashable {
    let id = UUID()
    let cardID: UUID
    /// Question to put in the composer, e.g. `ThreadPrompts.explain`.
    var prefill: String?
    /// The cropped scratchpad PNG for *Check my work*: sent into the thread as soon as it opens (intent `check_attempt`).
    var attempt: Data?
}

/// A card's conversation with Claude (design plan §5.3): the card on one side (tap a line to ask about it), the thread
/// on the other, with replies streaming in and proposed edits as Apply / Keep talking blocks.
struct CardThreadView: View {
    let request: ThreadRequest
    /// Tests and the CI screenshot supply a mock server here; the app uses the saved server settings.
    var clientProvider: (@MainActor () throws -> VPSClient)?

    @Environment(CardStore.self) private var cards
    @Environment(LibraryStore.self) private var library
    @Environment(CoachingStore.self) private var coaching
    @Environment(\.dismiss) private var dismiss
    @State private var session: CardThreadSession?
    @State private var showCard = true
    @State private var scrollTick = 0
    @State private var pendingConfirmation: CardProposal?
    @State private var pendingBatchConfirmMessageID: String?
    @State private var applyRefusedMessage: String?
    @State private var confirmingClearChat = false
    @AppStorage(FlashcardWeaknessPolicy.majorOnlyKey) private var logMajorOnly = true

    var body: some View {
        NavigationStack {
            Group {
                if let session { content(session) } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .background(Theme.background)
            .navigationTitle("Talk to Antigravity")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { showCard.toggle() } label: { Label(showCard ? "Hide the card" : "Show the card", systemImage: "rectangle.on.rectangle") }
                        Button { Task { await session?.forgetClaudeSession() } } label: {
                            Label("Start a fresh Antigravity session", systemImage: "arrow.counterclockwise")
                        }
                        Divider()
                        Button(role: .destructive) {
                            confirmingClearChat = true
                        } label: {
                            Label("Clear chat history", systemImage: "trash")
                        }
                        .disabled(session?.state.messages.isEmpty ?? true)
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .confirmationDialog("Clear chat history for this card?", isPresented: $confirmingClearChat, titleVisibility: .visible) {
                Button("Clear Chat", role: .destructive) {
                    Task { await session?.clearHistory() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This clears your saved conversation for this card and starts a fresh Antigravity session. The card itself stays untouched.")
            }
        }
        .task {
            guard session == nil else { return }
            let s = CardThreadSession(cardID: request.cardID, cardStore: cards, library: library,
                                      coachingStore: coaching,
                                      clientProvider: clientProvider ?? { try VPSConnection.shared.makeClient() })
            session = s
            await s.open(prefill: request.prefill)
            if let attempt = request.attempt { s.checkMyWork(png: attempt) }
        }
        .onDisappear { session?.stopListening() }
    }

    @ViewBuilder
    private func content(_ session: CardThreadSession) -> some View {
        if let card = session.card {
            GeometryReader { geo in
                let wide = geo.size.width > 900
                let media = cards.mediaFolder(for: card.courseID)
                if wide {
                    HStack(spacing: 0) {
                        cardPane(card, session: session, media: media).frame(width: geo.size.width * 0.42)
                        Divider()
                        threadPane(session, media: media)
                    }
                } else {
                    VStack(spacing: 0) {
                        if showCard {
                            cardPane(card, session: session, media: media).frame(height: geo.size.height * 0.32)
                            Divider()
                        }
                        threadPane(session, media: media)
                    }
                }
            }
        } else {
            ContentUnavailableView("Card not found", systemImage: "rectangle.on.rectangle.slash", description: Text("It may have been deleted."))
        }
    }

    // MARK: Card

    private func cardPane(_ card: Card, session: CardThreadSession, media: URL?) -> some View {
        let cfg = cards.masteryConfig(for: card.courseID)
        let tier = card.effectivePoolTier(courseIsInitialised: cfg.isInitialised)
        let ms = cards.masteryState(of: card)
        let spotDue = ms.effectiveSpotDue(for: card, lastReview: cards.state(of: card).lastReview)
        return VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if let order = card.courseOrder {
                        Text("#\(order)")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Theme.surface2, in: Capsule())
                            .foregroundStyle(Theme.ink)
                    }
                    Text(card.label.displayName)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Theme.accentSoft, in: Capsule())
                        .foregroundStyle(Theme.accent)
                    if let lec = card.lecture {
                        Text("L\(lec)")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Theme.surface2, in: Capsule())
                            .foregroundStyle(Theme.ink2)
                    }
                    if card.starred {
                        Text("★")
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Theme.hard.opacity(0.18), in: Capsule())
                            .foregroundStyle(Theme.hard)
                    }
                    Text(poolPillLabel(tier))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(tier == .mainPool ? Theme.good.opacity(0.14) : Theme.surface2, in: Capsule())
                        .foregroundStyle(tier == .mainPool ? Theme.good : Theme.ink2)
                    if let spotDue {
                        Text("Spot \(spotDue.description)")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Theme.hard.opacity(0.15), in: Capsule())
                            .foregroundStyle(Theme.hard)
                    } else if ms.clearedThroughPass >= max(1, cfg.currentPass) {
                        Text("Pass \(cfg.currentPass) ✓")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Theme.good.opacity(0.14), in: Capsule())
                            .foregroundStyle(Theme.good)
                    }
                    if let anchor = card.source {
                        SourceJumpButton(anchor: anchor, compact: true, beforeNavigate: { dismiss() })
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 10)
            HStack {
                Label("Tap a line to ask about it", systemImage: "hand.tap").font(.caption).foregroundStyle(Theme.ink2)
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, 4)
            SelectableCard(html: "<div><b>\(card.front)</b></div><hr>\(card.back)", mediaFolder: media) { line in
                session.quote = line
            }
        }
        .background(Theme.surface)
    }

    private func poolPillLabel(_ tier: CardPoolTier) -> String {
        switch tier {
        case .uninitialised: return "Needs Init"
        case .mainPool: return "Main Pool"
        case .fullCourseOnly: return "Full-Course Only"
        }
    }

    // MARK: Thread

    private func threadPane(_ session: CardThreadSession, media: URL?) -> some View {
        let payload = transcriptPayload(for: session)
        let isEmpty = session.state.messages.isEmpty && !session.isBusy
        return VStack(spacing: 0) {
            if session.availability.isProblem {
                AvailabilityBanner(session: session)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
            }
            ZStack(alignment: .topLeading) {
                ThreadTranscriptWebView(
                    payload: payload,
                    mediaFolder: media,
                    attachmentsFolder: session.attachmentsFolder,
                    onAction: { action in handleTranscriptAction(action, session: session) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if isEmpty {
                    ScrollView {
                        emptyState(session)
                            .padding(16)
                    }
                    .background(Theme.background)
                }
            }
            if let failure = session.failure {
                FailureBanner(error: failure, retry: { session.retry() })
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            } else if session.state.unanswered != nil, !session.isBusy, session.availability.canSend {
                unansweredNote(session)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            }
            if !session.pendingWeaknesses.isEmpty {
                weaknessChips(session)
            }
            if let refused = applyRefusedMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.again)
                    Text(refused).font(.footnote).foregroundStyle(Theme.again)
                    Spacer()
                    Button("OK") { applyRefusedMessage = nil }.buttonStyle(.borderless).font(.footnote)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
            Divider()
            ThreadComposer(session: session)
        }
        .confirmationDialog(
            "Apply a change that has format warnings?",
            isPresented: Binding(
                get: { pendingConfirmation != nil || pendingBatchConfirmMessageID != nil },
                set: { if !$0 { pendingConfirmation = nil; pendingBatchConfirmMessageID = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let proposal = pendingConfirmation {
                Button("Apply anyway") {
                    pendingConfirmation = nil
                    Task {
                        let ok = await session.apply(proposal, confirmed: true)
                        if !ok { applyRefusedMessage = "That change couldn't be applied." }
                    }
                }
                Button("Keep talking", role: .cancel) {
                    pendingConfirmation = nil
                    scrollTick += 1
                }
            } else if let mid = pendingBatchConfirmMessageID {
                Button("Apply all anyway") {
                    pendingBatchConfirmMessageID = nil
                    Task {
                        let ok = await session.applyAll(inMessageID: mid, confirmed: true)
                        if !ok { applyRefusedMessage = "Those changes couldn't be applied." }
                    }
                }
                Button("Keep talking", role: .cancel) {
                    pendingBatchConfirmMessageID = nil
                    scrollTick += 1
                }
            }
        } message: {
            Text("The proposed text has MathJax/HTML format warnings that could affect rendering. You can still Undo with 1 tap.")
        }
    }

    /// One compact chip per mistake Claude spotted: 1-tap *Not a big deal (Ignore)*, or *Log it* to track it.
    private func weaknessChips(_ session: CardThreadSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(session.pendingWeaknesses, id: \.self) { weakness in
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(Theme.hard)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(weakness.concept).font(.footnote.weight(.semibold)).lineLimit(1)
                        Text(weakness.summary).font(.caption).foregroundStyle(Theme.ink2).lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Button { Task { await session.logWeakness(weakness) } } label: { Label("Log it", systemImage: "plus.circle") }
                        .buttonStyle(.bordered).controlSize(.small)
                    Button { session.ignoreWeakness(weakness) } label: { Text("Not a big deal (Ignore)") }
                        .buttonStyle(.bordered).controlSize(.small).tint(Theme.ink2)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Theme.hard.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            Toggle("Only log major mistakes", isOn: $logMajorOnly)
                .font(.caption).tint(Theme.accent)
        }
        .padding(.horizontal, 16).padding(.bottom, 8)
    }

    private func transcriptPayload(for session: CardThreadSession) -> ThreadTranscriptHTML.Payload {
        let live: ThreadTranscriptHTML.LiveState
        switch session.phase {
        case .idle, .failed:
            live = .init(kind: .idle)
        case .sending:
            live = .init(kind: .sending)
        case .streaming(let reply):
            live = .init(kind: .streaming, text: reply.text, status: reply.status)
        }
        return ThreadTranscriptHTML.buildPayload(
            messages: session.state.messages,
            decisions: session.state.decisions,
            currentCard: session.card,
            live: live,
            scrollRequest: scrollTick,
            mutationContext: session.mutationContext()
        )
    }

    private func handleTranscriptAction(_ action: ThreadTranscriptWebView.Action, session: CardThreadSession) {
        applyRefusedMessage = nil
        switch action {
        case .apply(let id):
            guard let proposal = session.proposal(id: id) else { return }
            let report = session.report(for: proposal)
            if report.needsLintConfirmation {
                pendingConfirmation = proposal
            } else {
                Task {
                    let ok = await session.apply(proposal, confirmed: false)
                    if !ok { applyRefusedMessage = "That change couldn't be applied." }
                }
            }
        case .applyAll(let messageId):
            guard let msg = session.message(id: messageId) else { return }
            let undecided = msg.proposals.filter { session.decision(for: $0) == nil }
            let batch = AIMutationEngine.normalize(proposals: undecided, defaultCardID: session.cardID, defaultCourseID: session.card?.courseID, threadID: session.threadID)
            let rep = AIMutationEngine.describe(batch, context: session.mutationContext())
            if rep.hasLintProblems {
                pendingBatchConfirmMessageID = messageId
            } else {
                Task {
                    let ok = await session.applyAll(inMessageID: messageId, confirmed: false)
                    if !ok { applyRefusedMessage = "Those changes couldn't be applied." }
                }
            }
        case .addCard(let id):
            guard let proposal = session.proposal(id: id) else { return }
            let report = session.report(for: proposal)
            if report.needsLintConfirmation {
                pendingConfirmation = proposal
            } else {
                Task { await session.addAsNewCard(proposal) }
            }
        case .dismiss(let id):
            guard let proposal = session.proposal(id: id) else { return }
            Task { await session.dismiss(proposal) }
        case .undoApplied(let id):
            guard let proposal = session.proposal(id: id) else { return }
            Task { await session.undoApplied(proposal) }
        case .undoAdded(let id):
            guard let proposal = session.proposal(id: id) else { return }
            Task { await session.undoAddedCard(proposal) }
        case .keepTalking:
            scrollTick += 1
        }
    }

    private func emptyState(_ session: CardThreadSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Ask anything about this card").font(.headline)
            Text("Tap a line of the card to quote it, type, or write with the Pencil. Antigravity has your whole course open, and can suggest edits or companion cards for you to apply.")
                .font(.subheadline).foregroundStyle(Theme.ink2)
            HStack {
                Button { session.draft = ThreadPrompts.explain } label: { Label("Explain this card", systemImage: "lightbulb") }.buttonStyle(.bordered)
                Button { session.draft = "Is anything on this card wrong, missing or unclear?" } label: { Label("Check the card", systemImage: "checklist") }.buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 8)
    }

    private func unansweredNote(_ session: CardThreadSession) -> some View {
        HStack {
            Label("Antigravity hasn't answered your last message.", systemImage: "clock").font(.footnote)
            Spacer()
            Button("Try again") { session.retry() }.buttonStyle(.bordered)
        }
    }
}

/// The card with tappable lines; scrolls inside its pane in a single WKWebView.
private struct SelectableCard: View {
    let html: String
    var mediaFolder: URL?
    var onSelect: (String) -> Void

    var body: some View {
        RichMathWebView(
            content: html,
            mode: .cardHTML,
            style: .card,
            autoHeight: false,
            bottomPadding: 20,
            mediaFolder: mediaFolder,
            fontSize: 18,
            selectable: true,
            onSelect: onSelect
        )
    }
}
