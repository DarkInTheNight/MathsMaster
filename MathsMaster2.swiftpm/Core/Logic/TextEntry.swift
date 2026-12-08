import Foundation

// Text entry that always works, even when the system keyboard doesn't.
//
// Apps run from Swift Playgrounds 4.7 on recent iPadOS show a blinking caret in every text field
// (and Paste works) but the system on-screen keyboard never appears. Apple's forums have several
// reports, including Apple's own sample apps, and an Apple engineer calls it a compatibility problem
// between Swift Playground and the new iPadOS. It also affects system UI shown inside the app (the
// folder picker's "New folder" name). It is not caused by this app's code, so the app works around
// it: every text field is a `TextEntryField` (UI/Components/TextEntryField.swift), which falls back to an
// in-app keyboard made of ordinary buttons when the system keyboard doesn't show up.
// This file is the Foundation-only logic, unit-tested by `swift test`.

/// Settings › Typing.
enum TextEntryMode: String, CaseIterable, Sendable {
    /// System keyboard; switch to the in-app keyboard if the system one doesn't appear.
    case automatic
    /// Always type with the in-app keyboard.
    case inAppKeyboard
    /// Never switch (the keyboard button next to each field still works).
    case systemKeyboard

    var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .inAppKeyboard: return "Always in-app keyboard"
        case .systemKeyboard: return "System keyboard only"
        }
    }
}

/// When to use the in-app keyboard instead of the system one.
enum TextEntryPolicy {
    /// A docked or split iPad keyboard is far taller than this; the shortcut bar that iPadOS shows
    /// instead of the keyboard (hardware keyboard, or the Playgrounds bug) is about 55–70 pt.
    static let minimumKeyboardHeight: Double = 150
    /// How long a focused system field may wait for the keyboard before the in-app one takes over.
    static let graceSeconds: Double = 0.9

    /// Height of the part of a keyboard frame (screen coordinates, from the keyboard notifications)
    /// that actually covers the screen. A keyboard animating off screen covers nothing.
    static func visibleHeight(frameMinY: Double, frameHeight: Double, screenHeight: Double) -> Double {
        guard frameHeight > 0, screenHeight > 0 else { return 0 }
        let top = max(0, frameMinY)
        let bottom = min(screenHeight, frameMinY + frameHeight)
        return max(0, bottom - top)
    }

    static func isSoftwareKeyboardVisible(height: Double) -> Bool {
        height >= minimumKeyboardHeight
    }

    /// Whether a field should open straight into the in-app keyboard when it's tapped.
    /// `inAppPreferred` is remembered across launches: set when the system keyboard failed to
    /// appear (or the user picked the in-app keyboard), cleared when they pick the system one.
    static func startsInApp(mode: TextEntryMode, inAppPreferred: Bool) -> Bool {
        switch mode {
        case .inAppKeyboard: return true
        case .systemKeyboard: return false
        case .automatic: return inAppPreferred
        }
    }

    /// Whether a system field that has had focus for `secondsSinceFocus` should hand over to the
    /// in-app keyboard. Never with a hardware keyboard (typing works there without an on-screen
    /// keyboard), and never once the user explicitly chose the system keyboard this session
    /// (a floating keyboard reports no frame, so it would look missing).
    static func shouldFallBack(mode: TextEntryMode,
                               secondsSinceFocus: Double,
                               softwareKeyboardHeight: Double,
                               hardwareKeyboard: Bool,
                               userChoseSystem: Bool) -> Bool {
        guard mode == .automatic, !hardwareKeyboard, !userChoseSystem else { return false }
        return secondsSinceFocus >= graceSeconds && !isSoftwareKeyboardVisible(height: softwareKeyboardHeight)
    }
}

// MARK: - In-app keyboard

enum InAppKeyboardPage: Sendable, Equatable {
    case letters, numbers, symbols
}

enum InAppKey: Hashable, Sendable {
    case character(String)
    case shift
    case backspace
    case space
    case newline
    case done
    case page(InAppKeyboardPage)
    case snippet(label: String, text: String)

    /// Relative width in its row.
    var widthUnits: Double {
        switch self {
        case .character, .snippet: return 1
        case .space: return 7
        case .shift, .backspace, .page, .newline, .done: return 1.5
        }
    }
}

/// The in-app keyboard's state and what each key does to the text. Editing always happens at the
/// end of the text (no caret movement): enough for names, titles, search and quick card fixes.
struct InAppKeyboard: Sendable, Equatable {
    enum Shift: Sendable, Equatable { case off, once, locked }

    var page: InAppKeyboardPage = .letters
    var shift: Shift = .off
    /// Return inserts a new line instead of finishing.
    var multiline: Bool
    /// Capitalise the first letter of the text and of each sentence (names and titles).
    var autoCapitalise: Bool

    init(multiline: Bool = false, autoCapitalise: Bool = true, text: String = "") {
        self.multiline = multiline
        self.autoCapitalise = autoCapitalise
        self.shift = Self.wantsCapital(after: text, autoCapitalise: autoCapitalise) ? .once : .off
    }

    static let letterRows: [String] = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
    static let numberRows: [[String]] = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
        ["-", "/", ":", ";", "(", ")", "£", "&", "@", "\""],
        [".", ",", "?", "!", "'"],
    ]
    static let symbolRows: [[String]] = [
        ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="],
        ["_", "\\", "|", "~", "<", ">", "$", "€", "•", "·"],
        // LaTeX: brackets and the \( \) / \[ \] math delimiters (cards use these, never $).
        ["(", ")", "\\(", "\\)", "\\[", "\\]", "\\{", "\\}"],
        [".", ",", "?", "!", "'"],
    ]

    var isUppercase: Bool { shift != .off }

    /// The rows to draw for the current page.
    func rows() -> [[InAppKey]] {
        let bottom: [InAppKey] = [
            .page(page == .letters ? .numbers : .letters),
            .space,
            multiline ? .newline : .done,
        ]
        switch page {
        case .letters:
            let chars = Self.letterRows.map { $0.map { InAppKey.character(String($0)) } }
            return [chars[0], chars[1], [InAppKey.shift] + chars[2] + [InAppKey.backspace], bottom]
        case .numbers:
            let chars = Self.numberRows.map { $0.map(InAppKey.character) }
            return [chars[0], chars[1], [InAppKey.page(.symbols)] + chars[2] + [InAppKey.backspace], bottom]
        case .symbols:
            let chars = Self.symbolRows.map { $0.map(InAppKey.character) }
            return [chars[0], chars[1], chars[2], [InAppKey.page(.numbers)] + chars[3] + [InAppKey.backspace], bottom]
        }
    }

    /// The label shown on a key in the current state.
    func label(for key: InAppKey) -> String {
        switch key {
        case .character(let c): return page == .letters && isUppercase ? c.uppercased() : c
        case .shift: return shift == .locked ? "⇪" : "⇧"
        case .backspace: return "⌫"
        case .space: return "space"
        case .newline: return "return"
        case .done: return "done"
        case .page(.letters): return "ABC"
        case .page(.numbers): return "123"
        case .page(.symbols): return "#+="
        case .snippet(let label, _): return label
        }
    }

    /// Applies a key press. Returns true when the key finishes editing (done, or return in a
    /// single-line field).
    @discardableResult
    mutating func press(_ key: InAppKey, text: inout String) -> Bool {
        switch key {
        case .character(let c):
            let typed = page == .letters && isUppercase ? c.uppercased() : c
            text += typed
            if shift == .once { shift = .off }
            // An apostrophe goes back to the letters, as on the system keyboard.
            if page != .letters, c == "'" { page = .letters }
        case .snippet(_, let snippet):
            text += snippet
        case .shift:
            switch shift {
            case .off: shift = .once
            case .once: shift = .locked
            case .locked: shift = .off
            }
        case .backspace:
            if !text.isEmpty { text.removeLast() }
            if shift != .locked {
                shift = Self.wantsCapital(after: text, autoCapitalise: autoCapitalise) ? .once : .off
            }
        case .space:
            text += " "
            if page != .letters { page = .letters }
            if shift != .locked, Self.wantsCapital(after: text, autoCapitalise: autoCapitalise) { shift = .once }
        case .newline:
            text += "\n"
            if shift != .locked, Self.wantsCapital(after: text, autoCapitalise: autoCapitalise) { shift = .once }
        case .done:
            return true
        case .page(let target):
            page = target
        }
        return false
    }

    /// Whether the next letter should be a capital: at the start, or after ". ", "? ", "! " or a new line.
    static func wantsCapital(after text: String, autoCapitalise: Bool) -> Bool {
        guard autoCapitalise else { return false }
        if text.isEmpty || text.hasSuffix("\n") { return true }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard text.hasSuffix(" "), let last = trimmed.last else { return false }
        return ".?!".contains(last)
    }
}
