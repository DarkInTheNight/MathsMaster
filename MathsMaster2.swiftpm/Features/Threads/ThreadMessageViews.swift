import SwiftUI

/// One message of the conversation.
struct ThreadBubble: View {
    let message: ThreadMessage
    let session: CardThreadSession
    var mediaFolder: URL?
    var onKeepTalking: () -> Void

    var body: some View {
        switch message.role {
        case .user: userBubble
        case .assistant: assistantBubble
        }
    }

    private var userBubble: some View {
        HStack {
            Spacer(minLength: 60)
            VStack(alignment: .leading, spacing: 8) {
                if let quote = message.quote, !quote.isEmpty { QuoteChip(text: quote) }
                ForEach(message.attachments, id: \.self) { name in
                    InkThumbnail(session: session, name: name)
                }
                if !message.text.isEmpty {
                    if RichMathHTML.containsRichContent(message.text) {
                        RichMathView(
                            content: message.text,
                            mode: .markdown,
                            style: .chat,
                            mediaFolder: mediaFolder,
                            fontSize: 16,
                            minHeight: 22
                        )
                        .frame(maxWidth: 460)
                    } else {
                        Text(message.text).font(.body).textSelection(.enabled)
                    }
                }
                if message.intent == "explain" {
                    Label("Explain", systemImage: "lightbulb").font(.caption).foregroundStyle(Theme.accent)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var assistantBubble: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "sparkles").foregroundStyle(Theme.accent).padding(.top, 3)
                RichMathView(
                    content: message.text,
                    mode: .markdown,
                    style: .chat,
                    mediaFolder: mediaFolder,
                    fontSize: 16,
                    minHeight: 24
                )
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.line.opacity(0.7), lineWidth: 1))
            .padding(.trailing, 28)
            ForEach(message.lint, id: \.self) { problem in
                Label("Format: \(problem)", systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(Theme.hard)
            }
            ForEach(message.proposals) { proposal in
                ProposalView(proposal: proposal, session: session, mediaFolder: mediaFolder, onKeepTalking: onKeepTalking)
                    .padding(.trailing, 16)
            }
        }
    }
}

/// The line of the card a question is about.
struct QuoteChip: View {
    let text: String
    var onClear: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "text.quote").foregroundStyle(Theme.accent).padding(.top, 2)
            if RichMathHTML.containsRichContent(text) {
                RichMathView(
                    content: text,
                    mode: .markdown,
                    style: .compact,
                    fontSize: 14,
                    minHeight: 20
                )
                .frame(maxWidth: onClear == nil ? 420 : .infinity)
            } else {
                Text(text).font(.footnote).lineLimit(3).foregroundStyle(Theme.ink2)
            }
            if let onClear {
                Spacer(minLength: 0)
                Button { onClear() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).foregroundStyle(Theme.ink2).accessibilityLabel("Remove the quoted line")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Theme.surface2.opacity(0.85), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// A Pencil note saved with the thread.
struct InkThumbnail: View {
    let session: CardThreadSession
    let name: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 140)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Label("Handwriting", systemImage: "pencil.tip").font(.footnote).foregroundStyle(Theme.ink2)
            }
        }
        .task { image = await session.attachmentImage(name) }
    }
}

/// What's happening while Claude answers: the live reply, the status line, or why it failed.
struct ThreadLiveView: View {
    let session: CardThreadSession
    var mediaFolder: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch session.phase {
            case .sending:
                HStack(spacing: 8) { ProgressView(); Text("Sending to Antigravity…").font(.subheadline).foregroundStyle(Theme.ink2) }
            case .streaming(let reply):
                VStack(alignment: .leading, spacing: 8) {
                    if !reply.text.isEmpty {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "sparkles").foregroundStyle(Theme.accent).padding(.top, 3)
                            RichMathView(
                                content: reply.text,
                                mode: .markdown,
                                style: .chat,
                                mediaFolder: mediaFolder,
                                fontSize: 16,
                                isStreaming: true,
                                minHeight: 24
                            )
                        }
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.line.opacity(0.7), lineWidth: 1))
                        .padding(.trailing, 28)
                    }
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(reply.status ?? (reply.text.isEmpty ? "Antigravity is thinking…" : "Antigravity is writing…"))
                            .font(.subheadline).foregroundStyle(Theme.ink2)
                    }
                }
            case .failed(let error):
                FailureBanner(error: error, retry: { session.retry() })
            case .idle:
                EmptyView()
            }
        }
    }
}

struct FailureBanner: View {
    let error: VPSError
    var retry: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: error == .offline ? "wifi.slash" : "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.again)
            Text(error.userMessage).font(.footnote)
            if let retry, error != .notConfigured, error.code != "unauthorized", error.code != "claude_auth" {
                Button { retry() } label: { Label("Try again", systemImage: "arrow.clockwise") }.buttonStyle(.bordered)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.again.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var title: String {
        switch error {
        case .offline: return "No reply: not connected"
        case .timeout: return "No reply: the server is slow"
        case .server(_, let code, _) where code == "thread_busy": return "Antigravity is busy"
        case .server(_, let code, _) where code == "claude_auth": return "Antigravity isn't signed in"
        case .server(_, let code, _) where code == "claude_limit": return "Usage limit reached"
        default: return "Antigravity couldn't answer"
        }
    }
}

/// Banner above the conversation when Claude can't be used right now.
struct AvailabilityBanner: View {
    let session: CardThreadSession

    var body: some View {
        let a = session.availability
        if a.isProblem {
            VStack(alignment: .leading, spacing: 8) {
                Label(a.title, systemImage: icon(a)).font(.subheadline.weight(.semibold))
                Text(a.message).font(.footnote)
                HStack {
                    if case .needsBackup = a {
                        Button { session.backUpNow() } label: { Label("Back up now", systemImage: "arrow.up.circle") }.buttonStyle(.borderedProminent)
                    }
                    Button { Task { await session.checkAvailability() } } label: { Label("Check again", systemImage: "arrow.clockwise") }.buttonStyle(.bordered)
                    if a.needsSettings { Text("Settings › Server").font(.footnote).foregroundStyle(Theme.ink2) }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.hard.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func icon(_ a: AIAvailability) -> String {
        switch a {
        case .offline: return "wifi.slash"
        case .notConfigured, .unauthorized: return "server.rack"
        case .claudeSignedOut: return "person.crop.circle.badge.exclamationmark"
        case .needsBackup: return "icloud.and.arrow.up"
        default: return "exclamationmark.triangle"
        }
    }
}
