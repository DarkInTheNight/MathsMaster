import SwiftUI
import UIKit

/// Diagnostic for "the software keyboard never appears". Three fields (SwiftUI, SwiftUI with
/// @FocusState, and a bare UIKit UITextField) plus live keyboard notifications and the system's
/// view of any hardware keyboard. If the UIKit field fails too, the cause is outside our SwiftUI code.
struct KeyboardTestView: View {
    @State private var plain = ""
    @State private var focused = ""
    @State private var uikit = ""
    @State private var appField = ""
    @FocusState private var focusedField: Bool
    private var entry: TextEntryController { TextEntryController.shared }

    var body: some View {
        Form {
            Section {
                TextEntryField("Type here: the app's own text field", text: $appField, kind: .name)
            } header: {
                Text("App text field (used everywhere in the app)")
            } footer: {
                Text("If the system keyboard doesn't appear within a second, the in-app keyboard opens instead. The keyboard button switches by hand.")
            }
            Section("1 · SwiftUI TextField (system keyboard only)") {
                TextField("Tap and type here", text: $plain)
            }
            Section("2 · SwiftUI TextField + @FocusState") {
                TextField("Focused by the button below", text: $focused)
                    .focused($focusedField)
                Button("Focus field 2 in code") { focusedField = true }
            }
            Section("3 · Plain UIKit UITextField") {
                UIKitTextField(text: $uikit)
                    .frame(height: 36)
            }
            Section("What the system reports") {
                LabeledContent("Hardware keyboard", value: entry.hardwareKeyboard ? "CONNECTED" : "none")
                LabeledContent("On-screen keyboard height", value: "\(Int(entry.softwareKeyboardHeight)) pt")
                LabeledContent("Typing mode", value: entry.mode.title)
                LabeledContent("In-app keyboard remembered", value: entry.inAppPreferred ? "yes" : "no")
                LabeledContent("Idiom", value: UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "other")
                LabeledContent("Key window", value: UIApplication.shared.connectedScenes
                    .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first == nil ? "none" : "present")
            }
            Section("Keyboard events") {
                if entry.events.isEmpty { Text("None yet. Tap a field.").foregroundStyle(.secondary) }
                ForEach(Array(entry.events.enumerated()), id: \.offset) { _, e in
                    Text(e).font(.system(.footnote, design: .monospaced))
                }
            }
        }
        .navigationTitle("Keyboard test")
    }
}

private struct UIKitTextField: UIViewRepresentable {
    @Binding var text: String

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.borderStyle = .roundedRect
        field.placeholder = "UIKit field: tap and type"
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        if field.text != text { field.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        @objc func changed(_ field: UITextField) { text.wrappedValue = field.text ?? "" }
    }
}
