import SwiftUI

/// A request to open a card's thread (from review, the card browser, …).
struct ThreadRequest: Identifiable, Hashable {
    let id = UUID()
    let cardID: UUID
    /// Question to put in the composer, e.g. `ThreadPrompts.explain`.
    var prefill: String?
}

/// A card's conversation with Claude (design plan §5.3): the card on one side (tap a line to ask about it), the thread
/// on the other, with replies streaming in and proposed edits as Apply / Keep talking blocks.
struct CardThreadView: View {
    let request: ThreadRequest
    /// Tests and the CI screenshot supply a mock server here; the app uses the saved server settings.
    var clientProvider: (@MainActor () throws -> VPSClient)?

    @Environment(CardStore.self) private var cards
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var session: CardThreadSession?
    @State private var showCard = true
    @State private var scrollTick = 0

    var body: some View {
        NavigationStack {
            Group {
                if let session { content(session) } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .background(Theme.background)
            .navigationTitle("Talk to Claude")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { showCard.toggle() } label: { Label(showCard ? "Hide the card" : "Show the card", systemImage: "rectangle.on.rectangle") }
                        Button(role: .destructive) { Task { await session?.forgetClaudeSession() } } label: {
                            Label("Start a fresh Claude session", systemImage: "arrow.counterclockwise")
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
        }
        .task {
            guard session == nil else { return }
            let s = CardThreadSession(cardID: request.cardID, cardStore: cards, library: library,
                                      clientProvider: clientProvider ?? { try VPSConnection.shared.makeClient() })
            session = s
            await s.open(prefill: request.prefill)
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
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(card.label.displayName).font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Theme.accentSoft, in: Capsule()).foregroundStyle(Theme.accent)
                Spacer()
                Label("Tap a line to ask about it", systemImage: "hand.tap").font(.caption).foregroundStyle(Theme.ink2)
            }
            .padding(.horizontal, 16).padding(.top, 10)
            SelectableCard(html: "<div><b>\(card.front)</b></div><hr>\(card.back)", mediaFolder: media) { line in
                session.quote = line
            }
        }
        .background(Theme.surface)
    }

    // MARK: Thread

    private func threadPane(_ session: CardThreadSession, media: URL?) -> some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        AvailabilityBanner(session: session)
                        if session.state.messages.isEmpty && !session.isBusy { emptyState(session) }
                        ForEach(session.state.messages) { message in
                            ThreadBubble(message: message, session: session, mediaFolder: media, onKeepTalking: { scrollTick += 1 })
                        }
                        if session.state.unanswered != nil, !session.isBusy, session.failure == nil, session.availability.canSend {
                            unansweredNote(session)
                        }
                        ThreadLiveView(session: session, mediaFolder: media)
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(16)
                }
                .onChange(of: session.state.messages.count) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
                .onChange(of: session.streamingReply?.text) { _, _ in proxy.scrollTo("bottom") }
                .onChange(of: scrollTick) { _, _ in withAnimation { proxy.scrollTo("bottom") } }
            }
            Divider()
            ThreadComposer(session: session)
        }
    }

    private func emptyState(_ session: CardThreadSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Ask anything about this card").font(.headline)
            Text("Tap a line of the card to quote it, type, or write with the Pencil. Claude has your whole course open, and can suggest changes to the card for you to apply.")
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
            Label("Claude hasn't answered your last message.", systemImage: "clock").font(.footnote)
            Button("Try again") { session.retry() }.buttonStyle(.bordered)
        }
    }
}

/// The card with tappable lines; scrolls inside its pane.
private struct SelectableCard: View {
    let html: String
    var mediaFolder: URL?
    var onSelect: (String) -> Void
    @State private var height: CGFloat = 80

    var body: some View {
        ScrollView {
            RichHTMLView(html: html, mediaFolder: mediaFolder, fontSize: 20, selectable: true,
                         onHeight: { h in if abs(h - height) > 1 { height = h } }, onSelect: onSelect)
                .frame(height: height)
                .padding(.horizontal, 16).padding(.vertical, 8)
        }
    }
}
