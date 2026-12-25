import SwiftUI
import UIKit
import GameController

// The one text-entry component of the app (see Core/Logic/TextEntry.swift for why).
// Every place you type (notebook titles, course names, search, card editor, hand-in name)
// is a `TextEntryField`, so keyboard behaviour is fixed in one place.

/// Watches the system keyboard and remembers the user's typing preference.
@MainActor @Observable
final class TextEntryController {
    static let shared = TextEntryController()

    private static let modeKey = "textEntry.mode"
    private static let preferredKey = "textEntry.inAppPreferred"

    /// Settings › Typing.
    var mode: TextEntryMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey) }
    }
    /// Remembered across launches: the system keyboard failed before (or the user chose the in-app one).
    var inAppPreferred: Bool {
        didSet { UserDefaults.standard.set(inAppPreferred, forKey: Self.preferredKey) }
    }
    /// The user switched back to the system keyboard this session: don't switch away by ourselves.
    var userChoseSystem = false
    /// The field currently using the in-app keyboard (only one at a time).
    var activeInAppField: UUID?
    /// Height of the system on-screen keyboard currently covering the screen (0 if none).
    private(set) var softwareKeyboardHeight: Double = 0
    private(set) var hardwareKeyboard = GCKeyboard.coalesced != nil
    /// Recent keyboard events, for Settings › Keyboard test.
    private(set) var events: [String] = []

    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        let defaults = UserDefaults.standard
        mode = TextEntryMode(rawValue: defaults.string(forKey: Self.modeKey) ?? "") ?? .automatic
        inAppPreferred = defaults.bool(forKey: Self.preferredKey)
        let center = NotificationCenter.default
        let frameNames: [Notification.Name] = [
            UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification,
        ]
        for name in frameNames {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
                let label = note.name.rawValue
                Task { @MainActor in TextEntryController.shared.keyboardFrame(frame, event: label) }
            })
        }
        observers.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in TextEntryController.shared.keyboardFrame(.zero, event: "keyboardWillHide") }
        })
        observers.append(center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { _ in
            Task { @MainActor in TextEntryController.shared.setHardwareKeyboard(true) }
        })
        observers.append(center.addObserver(forName: .GCKeyboardDidDisconnect, object: nil, queue: .main) { _ in
            Task { @MainActor in TextEntryController.shared.setHardwareKeyboard(false) }
        })
    }

    private func keyboardFrame(_ frame: CGRect, event: String) {
        let screenHeight = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen.bounds.height }.first ?? 0
        softwareKeyboardHeight = TextEntryPolicy.visibleHeight(
            frameMinY: frame.minY, frameHeight: frame.height, screenHeight: screenHeight)
        log("\(event.replacingOccurrences(of: "UIKeyboard", with: "")) height \(Int(softwareKeyboardHeight))")
    }

    private func setHardwareKeyboard(_ connected: Bool) {
        hardwareKeyboard = connected
        log(connected ? "hardware keyboard connected" : "hardware keyboard disconnected")
    }

    func log(_ text: String) {
        events.insert("\(Date().formatted(date: .omitted, time: .standard)) \(text)", at: 0)
        if events.count > 40 { events.removeLast(events.count - 40) }
        AppLog.shared.info("typing: \(text)")
    }

    var startsInApp: Bool { TextEntryPolicy.startsInApp(mode: mode, inAppPreferred: inAppPreferred) }

    /// A system field waited `seconds` for the keyboard: should it switch to the in-app keyboard?
    func shouldFallBack(afterFocusFor seconds: Double) -> Bool {
        TextEntryPolicy.shouldFallBack(mode: mode, secondsSinceFocus: seconds,
                                       softwareKeyboardHeight: softwareKeyboardHeight,
                                       hardwareKeyboard: hardwareKeyboard, userChoseSystem: userChoseSystem)
    }
}

/// A text field that always lets you type: the system keyboard when it works, otherwise (or on
/// request, with the keyboard button) a built-in keyboard drawn by the app itself.
struct TextEntryField: View {
    enum Kind { case name, plain, number, code }

    let placeholder: String
    @Binding var text: String
    var kind: Kind = .plain
    var multiline = false
    var minHeight: CGFloat = 0
    /// Focus (or open the in-app keyboard) when the field appears, e.g. in a "name it" sheet.
    var autoFocus = false
    /// Extra keys shown above the in-app keyboard (card editor snippets).
    var snippets: [(String, String)] = []
    /// Show the 1-tap voice dictation microphone button when VPS is configured.
    var showMic = true
    /// Optional context hint sent to `POST /v1/audio/transcribe` (e.g. "Cambridge maths supervision schedule").
    var voiceContextHint: String? = nil
    /// Return in a single-line field, or Done on the in-app keyboard.
    var onSubmit: () -> Void = {}
    /// The field started editing (either keyboard).
    var onBeginEditing: () -> Void = {}

    @State private var id = UUID()
    @State private var keyboard = InAppKeyboard()
    @FocusState private var systemFocused: Bool
    @State private var focusGeneration = 0
    @State private var voiceRecorder = VoiceRecorder()
    private var entry: TextEntryController { TextEntryController.shared }
    private var vps: VPSConnection { VPSConnection.shared }

    init(_ placeholder: String, text: Binding<String>, kind: Kind = .plain, multiline: Bool = false,
         minHeight: CGFloat = 0, autoFocus: Bool = false, snippets: [(String, String)] = [],
         showMic: Bool = true, voiceContextHint: String? = nil,
         onSubmit: @escaping () -> Void = {}, onBeginEditing: @escaping () -> Void = {}) {
        self.placeholder = placeholder
        self._text = text
        self.kind = kind
        self.multiline = multiline
        self.minHeight = minHeight
        self.autoFocus = autoFocus
        self.snippets = snippets
        self.showMic = showMic
        self.voiceContextHint = voiceContextHint
        self.onSubmit = onSubmit
        self.onBeginEditing = onBeginEditing
    }

    private var usingInApp: Bool { entry.activeInAppField == id }
    private var micVisible: Bool { showMic && vps.isConfigured }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: multiline ? .top : .center, spacing: 6) {
                if usingInApp { inAppDisplay } else { systemField }
                if micVisible {
                    if voiceRecorder.isRecording { recordingTimerPill }
                    voiceMicButton
                }
                Button {
                    if usingInApp { closeInApp() } else { openInApp(remember: true) }
                } label: {
                    Image(systemName: usingInApp ? "keyboard.chevron.compact.down" : "keyboard")
                        .font(.body)
                        .foregroundStyle(usingInApp ? Theme.accent : Theme.ink2)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(usingInApp ? "Hide the in-app keyboard" : "Type with the in-app keyboard")
                .accessibilityIdentifier("textEntry.keyboardButton")
            }
            if voiceRecorder.isRecording {
                recordingStrip
            } else if voiceRecorder.isTranscribing {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Transcribing voice…")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                }
            } else if let voiceError = voiceRecorder.lastError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(Theme.again)
                    Text(voiceError)
                        .font(.caption)
                        .foregroundStyle(Theme.again)
                    Spacer(minLength: 4)
                    if voiceRecorder.hasPendingRetry {
                        Button("Retry transcribe") {
                            Task { await handleRetry() }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .accessibilityIdentifier("textEntry.retryTranscribe")
                        Button("Dismiss") { voiceRecorder.dismissPending() }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    } else {
                        Button {
                            voiceRecorder.lastError = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundStyle(Theme.ink2)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if usingInApp {
                InAppKeyboardView(keyboard: $keyboard, text: $text, snippets: snippets,
                                  onDone: { closeInApp(); onSubmit() },
                                  onSystemKeyboard: { useSystemKeyboard() })
            }
        }
        .onChange(of: systemFocused) { _, focused in
            guard focused else { return }
            onBeginEditing()
            if entry.startsInApp {
                openInApp(remember: false)
            } else {
                watchForMissingKeyboard()
            }
        }
        .onAppear {
            guard autoFocus else { return }
            Task { @MainActor in
                // Let a sheet finish presenting before taking focus.
                try? await Task.sleep(for: .milliseconds(450))
                if entry.startsInApp { openInApp(remember: false) } else { systemFocused = true }
            }
        }
        .onDisappear {
            if usingInApp { entry.activeInAppField = nil }
            voiceRecorder.cancel()
        }
    }

    private var voiceMicButton: some View {
        Button {
            Task { await handleMicTap() }
        } label: {
            ZStack {
                if voiceRecorder.isRecording {
                    Circle()
                        .fill(Theme.again.opacity(0.18 + voiceRecorder.audioLevel * 0.25))
                        .frame(width: 34, height: 34)
                        .scaleEffect(0.92 + voiceRecorder.audioLevel * 0.22)
                        .animation(.easeOut(duration: 0.14), value: voiceRecorder.audioLevel)
                    Image(systemName: "stop.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.again)
                } else if voiceRecorder.isTranscribing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.body)
                        .foregroundStyle(Theme.ink2)
                }
            }
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(voiceRecorder.isTranscribing)
        .accessibilityLabel(voiceRecorder.isRecording ? "Stop voice recording and transcribe" : "Dictate with voice")
        .accessibilityIdentifier("textEntry.micButton")
    }

    private var recordingTimerPill: some View {
        HStack(spacing: 4) {
            Circle().fill(Theme.again).frame(width: 7, height: 7)
            Text(voiceRecorder.formattedElapsed)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(Theme.again)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Theme.again.opacity(0.12), in: Capsule())
        .accessibilityLabel("Recording \(voiceRecorder.formattedElapsed)")
        .accessibilityIdentifier("textEntry.recordingTimer")
    }

    private func insertSpoken(_ spoken: String) {
        onBeginEditing()
        if text.isEmpty {
            text = spoken
        } else if text.hasSuffix(" ") || text.hasSuffix("\n") {
            text += spoken
        } else {
            text += " " + spoken
        }
    }

    private func handleRetry() async {
        let hint = voiceContextHint ?? (placeholder.isEmpty ? nil : placeholder)
        if let spoken = await voiceRecorder.retryTranscribe(contextHint: hint), !spoken.isEmpty {
            insertSpoken(spoken)
        }
    }

    private var recordingStrip: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Theme.again)
                .frame(width: 8, height: 8)
                .scaleEffect(0.85 + voiceRecorder.audioLevel * 0.5)
                .animation(.easeOut(duration: 0.14), value: voiceRecorder.audioLevel)
            Text("Recording \(voiceRecorder.formattedElapsed)")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(Theme.again)
            Spacer()
            Button("Cancel") {
                voiceRecorder.cancel()
            }
            .font(.caption.weight(.medium))
            .buttonStyle(.bordered)
            .controlSize(.mini)
            Button("Done") {
                Task { await handleMicTap() }
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderedProminent)
            .tint(Theme.again)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.again.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func handleMicTap() async {
        if voiceRecorder.isRecording {
            let hint = voiceContextHint ?? (placeholder.isEmpty ? nil : placeholder)
            if let spoken = await voiceRecorder.stopAndTranscribe(contextHint: hint), !spoken.isEmpty {
                insertSpoken(spoken)
            }
        } else if !voiceRecorder.isTranscribing {
            systemFocused = false
            closeInApp()
            voiceRecorder.onAutoTranscript = { insertSpoken($0) }
            _ = await voiceRecorder.startRecording()
        }
    }

    @ViewBuilder
    private var systemField: some View {
        Group {
            if multiline {
                TextEditor(text: $text)
                    .frame(minHeight: minHeight)
                    .scrollContentBackground(.hidden)
            } else {
                TextField(placeholder, text: $text)
                    .submitLabel(.done)
                    .onSubmit(onSubmit)
            }
        }
        .focused($systemFocused)
        .font(kind == .code ? Font.system(.body, design: .monospaced) : Font.body)
        .keyboardType(kind == .number ? UIKeyboardType.numberPad : UIKeyboardType.default)
        .textInputAutocapitalization(kind == .name ? TextInputAutocapitalization.sentences : TextInputAutocapitalization.never)
        .autocorrectionDisabled(kind != .name)
        .accessibilityIdentifier("textEntry.systemField")
    }

    /// What the field looks like while the in-app keyboard types into it: the text and a caret.
    private var inAppDisplay: some View {
        HStack(alignment: .lastTextBaseline, spacing: 1) {
            if text.isEmpty {
                BlinkingCaret()
                Text(placeholder).foregroundStyle(Theme.ink2.opacity(0.7))
            } else {
                Text(text).foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: multiline)
                BlinkingCaret()
            }
            Spacer(minLength: 0)
        }
        .font(kind == .code ? Font.system(.body, design: .monospaced) : Font.body)
        .lineLimit(multiline ? nil : 1)
        .truncationMode(.head)
        .frame(minHeight: multiline ? minHeight : 0, alignment: .topLeading)
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(Theme.accentSoft.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent, lineWidth: 1.5))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text.isEmpty ? placeholder : text)
        .accessibilityIdentifier("textEntry.inAppDisplay")
    }

    private func openInApp(remember: Bool) {
        systemFocused = false
        keyboard = InAppKeyboard(multiline: multiline, autoCapitalise: kind == .name, text: text)
        if kind == .number { keyboard.page = .numbers }
        entry.activeInAppField = id
        if remember {
            entry.inAppPreferred = true
            entry.userChoseSystem = false
            entry.log("in-app keyboard chosen")
        }
        onBeginEditing()
    }

    private func closeInApp() {
        if entry.activeInAppField == id { entry.activeInAppField = nil }
    }

    private func useSystemKeyboard() {
        closeInApp()
        entry.userChoseSystem = true
        entry.inAppPreferred = false
        entry.log("system keyboard chosen")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            systemFocused = true
        }
    }

    /// Automatic mode: if the field has focus but no on-screen keyboard appears (the Swift
    /// Playgrounds bug), switch to the in-app keyboard and remember that for next time.
    private func watchForMissingKeyboard() {
        focusGeneration += 1
        let generation = focusGeneration
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(TextEntryPolicy.graceSeconds))
            guard generation == focusGeneration, systemFocused, !usingInApp else { return }
            if entry.shouldFallBack(afterFocusFor: TextEntryPolicy.graceSeconds) {
                entry.log("no on-screen keyboard after \(TextEntryPolicy.graceSeconds) s: using the in-app keyboard")
                entry.inAppPreferred = true
                openInApp(remember: false)
            }
        }
    }
}

private struct BlinkingCaret: View {
    @State private var on = true

    var body: some View {
        Rectangle()
            .fill(Theme.accent)
            .frame(width: 2, height: 20)
            .opacity(on ? 1 : 0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true)) { on = false }
            }
            .accessibilityHidden(true)
    }
}

/// A plain on-screen keyboard made of SwiftUI buttons. It doesn't use the iPadOS text-input
/// system at all, so it works even when the system keyboard can't appear.
struct InAppKeyboardView: View {
    @Binding var keyboard: InAppKeyboard
    @Binding var text: String
    var snippets: [(String, String)] = []
    var onDone: () -> Void
    var onSystemKeyboard: () -> Void

    private let keyHeight: CGFloat = 46
    private let spacing: CGFloat = 6

    var body: some View {
        VStack(spacing: spacing) {
            if !snippets.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: spacing) {
                        ForEach(snippets, id: \.0) { label, snippet in
                            keyButton(.snippet(label: label, text: snippet), width: nil)
                        }
                    }
                }
            }
            ForEach(Array(keyboard.rows().enumerated()), id: \.offset) { _, row in
                KeyRow(units: row.map(\.widthUnits), spacing: spacing) { widths in
                    ForEach(Array(row.enumerated()), id: \.offset) { index, key in
                        keyButton(key, width: widths[index])
                    }
                }
                .frame(height: keyHeight)
            }
            HStack {
                Button("Use the system keyboard", action: onSystemKeyboard)
                    .buttonStyle(.borderless)
                    .font(.footnote)
                    .accessibilityIdentifier("textEntry.useSystemKeyboard")
                Spacer()
                Text("In-app keyboard").font(.footnote).foregroundStyle(Theme.ink2)
            }
        }
        .padding(10)
        .frame(maxWidth: 720)
        .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityIdentifier("textEntry.inAppKeyboard")
        .task { await smokeTypingTest() }
    }

    private func keyButton(_ key: InAppKey, width: CGFloat?) -> some View {
        let label = keyboard.label(for: key)
        let special: Bool = {
            switch key {
            case .character, .space, .snippet: return false
            default: return true
            }
        }()
        let highlighted = key == .shift && keyboard.shift != .off || key == .done
        return Button {
            press(key)
        } label: {
            Text(label)
                .font(keyFont(label: label, special: special))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.horizontal, width == nil ? 12 : 0)
                .frame(width: width, height: keyHeight)
                .foregroundStyle(highlighted ? Color.white : Theme.ink)
                .background(highlighted ? Theme.accent : (special ? Theme.line : Theme.surface),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 0, x: 0, y: 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .buttonRepeatBehavior(key == .backspace ? .enabled : .disabled)
        .accessibilityLabel(accessibilityName(key, label: label))
        .accessibilityIdentifier("key.\(accessibilityName(key, label: label))")
    }

    private func press(_ key: InAppKey) {
        if keyboard.press(key, text: &text) { onDone() }
    }

    /// CI only (`MM_SMOKE_SCREEN=typing`, never set on a device): types a title by pressing the
    /// keys through the same code path as a tap, then presses Done after the screenshot is taken.
    /// ci/launch-smoke.sh checks that the notebook "Smoke typed" was created.
    private func smokeTypingTest() async {
        guard ProcessInfo.processInfo.environment["MM_SMOKE_SCREEN"] == "typing" else { return }
        let keys: [InAppKey] = "smoke typed".map { $0 == " " ? .space : .character(String($0)) }
        for key in keys {
            try? await Task.sleep(for: .milliseconds(150))
            press(key)
        }
        AppLog.shared.info("smoke typing: field reads '\(text)'")
        try? await Task.sleep(for: .seconds(20))
        guard !Task.isCancelled else { return }
        press(.done)
    }

    private func keyFont(label: String, special: Bool) -> Font {
        if special { return Font.callout.weight(.semibold) }
        if label.count > 1 { return Font.callout.monospaced() }  // snippets
        return Font.title3
    }

    private func accessibilityName(_ key: InAppKey, label: String) -> String {
        switch key {
        case .shift: return "shift"
        case .backspace: return "delete"
        case .space: return "space"
        case .newline: return "return"
        case .done: return "done"
        case .page: return "page \(label)"
        case .character, .snippet: return label
        }
    }
}

/// Lays out one keyboard row with keys sized by their width units.
private struct KeyRow<Content: View>: View {
    let units: [Double]
    let spacing: CGFloat
    @ViewBuilder let content: ([CGFloat]) -> Content

    var body: some View {
        GeometryReader { geo in
            let total = units.reduce(0, +)
            // Rows with fewer letter keys (the third row on the number pages) stay centred.
            let fullRowUnits = max(total, 10)
            let available = geo.size.width - spacing * CGFloat(max(units.count - 1, 0))
            let unit = available / CGFloat(fullRowUnits)
            let widths = units.map { CGFloat($0) * unit }
            HStack(spacing: spacing) { content(widths) }
                .frame(width: geo.size.width)
        }
    }
}

/// A sheet that asks for a name (new notebook, …). Replaces SwiftUI `.alert` text fields, which
/// can't host the in-app keyboard.
struct NameEntrySheet: View {
    let title: String
    let placeholder: String
    let confirmLabel: String
    var message: String? = nil
    var initialText = ""
    let onConfirm: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var seeded = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let message {
                        Text(message).foregroundStyle(Theme.ink2)
                    }
                    TextEntryField(placeholder, text: $name, kind: .name, autoFocus: true, onSubmit: confirm)
                        .padding(10)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                }
                .padding(20)
            }
            .background(Theme.background)
            .onAppear {
                if !seeded { seeded = true; name = initialText }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmLabel, action: confirm)
                        .accessibilityIdentifier("nameEntry.confirm")
                }
            }
        }
        .presentationSizing(.form)
    }

    private func confirm() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        dismiss()
        onConfirm(trimmed)
    }
}
