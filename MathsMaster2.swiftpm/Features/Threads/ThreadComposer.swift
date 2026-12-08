import SwiftUI
import PencilKit

/// Where you ask Claude: type (TextEntryField, so the in-app keyboard is always there), or write with the Pencil
/// and send the ink as an image or have it read into text first.
struct ThreadComposer: View {
    @Bindable var session: CardThreadSession
    @State private var ink = PKDrawing()
    @State private var showInk = false
    @State private var undoTrigger = 0

    private var canSend: Bool {
        !session.isBusy && session.availability.canSend
            && (!session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !ink.strokes.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let quote = session.quote { QuoteChip(text: quote, onClear: { session.quote = nil }) }
            if showInk { inkPad }
            HStack(alignment: .bottom, spacing: 10) {
                Button { withAnimation(.snappy) { showInk.toggle() } } label: {
                    Image(systemName: showInk ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle").font(.title2)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(showInk ? "Hide the writing pad" : "Write with the Pencil")
                TextEntryField("Ask Claude about this card…", text: $session.draft, multiline: true, minHeight: 56,
                               snippets: [("\\( \\)", "\\(\\)"), ("\\[ \\]", "\\[\\]")])
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    // The system text box is greedy; the in-app keyboard (part of the field) needs its full height.
                    .frame(maxHeight: TextEntryController.shared.activeInAppField == nil ? 150 : .infinity)
                    .fixedSize(horizontal: false, vertical: TextEntryController.shared.activeInAppField == nil)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                Button { send() } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 34)) }
                    .buttonStyle(.borderless)
                    .disabled(!canSend)
                    .accessibilityLabel("Send")
            }
        }
        .padding(12)
        .background(.bar)
    }

    private var inkPad: some View {
        VStack(alignment: .leading, spacing: 8) {
            InkNoteCanvas(drawing: $ink, undoTrigger: undoTrigger)
                .frame(height: 170)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.line))
                .overlay(alignment: .topLeading) {
                    if ink.strokes.isEmpty {
                        Text("Write your question with the Pencil").font(.footnote).foregroundStyle(.gray).padding(10).allowsHitTesting(false)
                    }
                }
            HStack(spacing: 10) {
                Button { undoTrigger += 1 } label: { Image(systemName: "arrow.uturn.backward") }.buttonStyle(.bordered)
                Button { ink = PKDrawing() } label: { Image(systemName: "trash") }.buttonStyle(.bordered)
                Spacer()
                if session.transcribing { ProgressView() }
                Button { Task { await transcribe() } } label: { Label("Read into text", systemImage: "text.viewfinder") }
                    .buttonStyle(.bordered)
                    .disabled(ink.strokes.isEmpty || session.transcribing || !session.availability.canSend)
            }
            if let error = session.transcribeError { Text(error).font(.footnote).foregroundStyle(Theme.again) }
            Text("Send it as it is (Claude reads the image), or read it into text first to check and edit it.")
                .font(.caption).foregroundStyle(Theme.ink2)
        }
    }

    private func send() {
        let png = ink.strokes.isEmpty ? nil : AttemptImage.png(from: ink)
        session.send(ink: png)
        ink = PKDrawing()
        showInk = false
    }

    private func transcribe() async {
        guard let png = AttemptImage.png(from: ink) else { return }
        if let text = await session.transcribe(ink: png) {
            session.draft = session.draft.isEmpty ? text : session.draft + "\n" + text
            ink = PKDrawing()
            showInk = false
        }
    }
}
