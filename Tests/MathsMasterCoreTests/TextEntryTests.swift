import Foundation
import Testing
@testable import MathsMasterCore

@Suite struct TextEntryPolicyTests {
    @Test func visibleHeight() {
        // Docked iPad keyboard at the bottom of a 1180 pt screen.
        #expect(TextEntryPolicy.visibleHeight(frameMinY: 780, frameHeight: 400, screenHeight: 1180) == 400)
        // Keyboard frame moved off screen (hidden) covers nothing.
        #expect(TextEntryPolicy.visibleHeight(frameMinY: 1180, frameHeight: 400, screenHeight: 1180) == 0)
        // Floating keyboard / no keyboard reports a zero frame.
        #expect(TextEntryPolicy.visibleHeight(frameMinY: 0, frameHeight: 0, screenHeight: 1180) == 0)
        // Only the shortcut bar (hardware keyboard, or the Playgrounds bug).
        let bar = TextEntryPolicy.visibleHeight(frameMinY: 1125, frameHeight: 55, screenHeight: 1180)
        #expect(bar == 55)
        #expect(!TextEntryPolicy.isSoftwareKeyboardVisible(height: bar))
        #expect(TextEntryPolicy.isSoftwareKeyboardVisible(height: 400))
    }

    @Test func startsInApp() {
        #expect(TextEntryPolicy.startsInApp(mode: .inAppKeyboard, inAppPreferred: false))
        #expect(!TextEntryPolicy.startsInApp(mode: .systemKeyboard, inAppPreferred: true))
        #expect(TextEntryPolicy.startsInApp(mode: .automatic, inAppPreferred: true))
        #expect(!TextEntryPolicy.startsInApp(mode: .automatic, inAppPreferred: false))
    }

    @Test func fallsBackOnlyWhenTheKeyboardIsMissing() {
        func fallBack(_ mode: TextEntryMode = .automatic, after seconds: Double = 1.0, height: Double = 0,
                      hardware: Bool = false, choseSystem: Bool = false) -> Bool {
            TextEntryPolicy.shouldFallBack(mode: mode, secondsSinceFocus: seconds, softwareKeyboardHeight: height,
                                           hardwareKeyboard: hardware, userChoseSystem: choseSystem)
        }
        // The Playgrounds bug: caret, no keyboard (or just the shortcut bar) after the grace period.
        #expect(fallBack())
        #expect(fallBack(height: 55))
        // The keyboard came up.
        #expect(!fallBack(height: 400))
        // Too early to tell.
        #expect(!fallBack(after: 0.3))
        // A hardware keyboard types without an on-screen keyboard.
        #expect(!fallBack(hardware: true))
        // The user asked for the system keyboard (e.g. a floating one, which reports no frame).
        #expect(!fallBack(choseSystem: true))
        // Only Automatic switches by itself.
        #expect(!fallBack(.systemKeyboard))
        #expect(!fallBack(.inAppKeyboard))
    }

    @Test func modeRoundTripsThroughItsRawValue() {
        for mode in TextEntryMode.allCases {
            #expect(TextEntryMode(rawValue: mode.rawValue) == mode)
            #expect(!mode.title.isEmpty)
        }
    }
}

@Suite struct InAppKeyboardTests {
    /// Types a string by pressing the keys a user would press (letters page, shift for capitals).
    private func type(_ keys: [InAppKey], into text: inout String, keyboard: inout InAppKeyboard) -> Bool {
        var finished = false
        for key in keys { finished = keyboard.press(key, text: &text) || finished }
        return finished
    }

    private func letters(_ s: String) -> [InAppKey] {
        s.map { $0 == " " ? .space : .character(String($0)) }
    }

    @Test func typesATitleWithAutomaticCapital() {
        var kb = InAppKeyboard(multiline: false, autoCapitalise: true, text: "")
        #expect(kb.shift == .once)
        var text = ""
        let finished = type(letters("linear algebra"), into: &text, keyboard: &kb)
        #expect(text == "Linear algebra")
        #expect(!finished)
        #expect(kb.press(.done, text: &text))
        #expect(text == "Linear algebra")
    }

    @Test func capitalAfterASentence() {
        var kb = InAppKeyboard(autoCapitalise: true)
        var text = ""
        _ = type(letters("hi. there"), into: &text, keyboard: &kb)
        #expect(text == "Hi. There")
    }

    @Test func noAutoCapitalForSearch() {
        var kb = InAppKeyboard(autoCapitalise: false)
        var text = ""
        _ = type(letters("eigen"), into: &text, keyboard: &kb)
        #expect(text == "eigen")
    }

    @Test func shiftCyclesOnceLockedOff() {
        var kb = InAppKeyboard(autoCapitalise: false)
        var text = ""
        kb.press(.shift, text: &text)
        #expect(kb.shift == .once)
        kb.press(.character("a"), text: &text)
        kb.press(.character("b"), text: &text)
        #expect(text == "Ab")
        kb.press(.shift, text: &text)
        kb.press(.shift, text: &text)
        #expect(kb.shift == .locked)
        kb.press(.character("c"), text: &text)
        kb.press(.character("d"), text: &text)
        #expect(text == "AbCD")
        kb.press(.shift, text: &text)
        #expect(kb.shift == .off)
        #expect(kb.label(for: .character("e")) == "e")
    }

    @Test func backspaceRemovesWholeCharacters() {
        var kb = InAppKeyboard(autoCapitalise: true, text: "Café ∂")
        var text = "Café ∂"
        kb.press(.backspace, text: &text)
        #expect(text == "Café ")
        kb.press(.backspace, text: &text)
        kb.press(.backspace, text: &text)
        #expect(text == "Caf")
        var empty = ""
        kb.press(.backspace, text: &empty)
        #expect(empty == "")
        #expect(kb.shift == .once)  // back at the start: capital again
    }

    @Test func numbersAndSymbolsPages() {
        var kb = InAppKeyboard(autoCapitalise: false)
        var text = ""
        kb.press(.page(.numbers), text: &text)
        #expect(kb.page == .numbers)
        kb.press(.character("1"), text: &text)
        kb.press(.page(.symbols), text: &text)
        kb.press(.character("\\"), text: &text)
        kb.press(.character("{"), text: &text)
        #expect(text == "1\\{")
        kb.press(.space, text: &text)
        #expect(kb.page == .letters)  // space returns to letters
        // Characters on other pages are never uppercased.
        kb.press(.shift, text: &text)
        kb.press(.page(.numbers), text: &text)
        #expect(kb.label(for: .character("-")) == "-")
    }

    @Test func returnKeyDependsOnMultiline() {
        var single = InAppKeyboard(multiline: false)
        #expect(single.rows().last?.contains(.done) == true)
        #expect(single.rows().last?.contains(.newline) == false)
        var multi = InAppKeyboard(multiline: true, autoCapitalise: false)
        #expect(multi.rows().last?.contains(.newline) == true)
        var text = "a"
        #expect(!multi.press(.newline, text: &text))
        #expect(text == "a\n")
        var t2 = ""
        #expect(single.press(.done, text: &t2))
    }

    @Test func everyPageHasTheEssentialKeys() {
        for page in [InAppKeyboardPage.letters, .numbers, .symbols] {
            var kb = InAppKeyboard()
            kb.page = page
            let keys = kb.rows().flatMap { $0 }
            #expect(keys.contains(.backspace))
            #expect(keys.contains(.space))
            #expect(keys.contains { if case .page = $0 { return true } else { return false } })
            #expect(Set(keys).count == keys.count, "duplicate keys on \(page)")
            for key in keys { #expect(!kb.label(for: key).isEmpty) }
        }
        let letters = InAppKeyboard().rows().flatMap { $0 }.compactMap { key -> String? in
            if case .character(let c) = key { return c } else { return nil }
        }
        #expect(letters.count == 26)
    }

    @Test func symbolPageHasLatexKeys() {
        var kb = InAppKeyboard()
        kb.page = .symbols
        let chars = Set(kb.rows().flatMap { $0 }.compactMap { key -> String? in
            if case .character(let c) = key { return c } else { return nil }
        })
        for needed in ["\\", "{", "}", "^", "_", "(", ")", "[", "]", "\\(", "\\)", "\\[", "\\]"] {
            #expect(chars.contains(needed), "missing \(needed)")
        }
        var text = ""
        kb.press(.character("\\("), text: &text)
        #expect(text == "\\(")
    }

    @Test func snippetsAppendText() {
        var kb = InAppKeyboard(multiline: true, autoCapitalise: false)
        var text = "x = "
        kb.press(.snippet(label: "\\( \\)", text: "\\(  \\)"), text: &text)
        #expect(text == "x = \\(  \\)")
    }
}
