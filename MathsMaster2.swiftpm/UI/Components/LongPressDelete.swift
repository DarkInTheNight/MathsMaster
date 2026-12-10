import SwiftUI

/// One confirmed deletion: what to say and what to do. Built by `DeleteActions` (UI/Components/DeleteActions.swift).
struct DeleteRequest: Identifiable {
    let id = UUID()
    var name: String
    var message: String
    var confirmLabel = "Delete"
    var perform: @MainActor () async -> Void

    var title: String { DeleteCopy.title(name) }
}

/// The app's one delete mechanism: long-press the item, choose Delete, confirm.
/// Everything the user can create or add uses this, so deleting works the same everywhere:
///
///     .longPressDelete(actions.request(for: document))
///
/// Pass `extra` to put the item's other long-press actions in the same menu (a view can only have one context menu),
/// `trigger` to open the same confirmation from a swipe action, and `enabled: false` where an item can't be deleted right now.
extension View {
    func longPressDelete(_ request: @escaping @autoclosure () -> DeleteRequest, trigger: Binding<Bool>? = nil,
                         enabled: Bool = true, label: String = "Delete") -> some View {
        modifier(LongPressDelete(make: request, trigger: trigger, enabled: enabled, label: label, extra: EmptyView()))
    }

    func longPressDelete<Extra: View>(_ request: @escaping @autoclosure () -> DeleteRequest, trigger: Binding<Bool>? = nil,
                                      enabled: Bool = true, label: String = "Delete", @ViewBuilder extra: () -> Extra) -> some View {
        modifier(LongPressDelete(make: request, trigger: trigger, enabled: enabled, label: label, extra: extra()))
    }

    /// Presents a single hoisted delete-confirmation alert for a container (such as a `List`) whose rows use plain
    /// `.contextMenu` actions instead of `.longPressDelete`. Keeping `.alert` off individual `ForEach` rows avoids
    /// SwiftUI/UIKit `List` cell-recycling glitches.
    func deleteConfirmation(_ pending: Binding<DeleteRequest?>) -> some View {
        alert(
            pending.wrappedValue?.title ?? "",
            isPresented: Binding(get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }),
            presenting: pending.wrappedValue
        ) { request in
            Button(request.confirmLabel, role: .destructive) {
                Task { await request.perform() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(request.message)
        }
    }
}

private struct LongPressDelete<Extra: View>: ViewModifier {
    let make: () -> DeleteRequest
    let trigger: Binding<Bool>?
    let enabled: Bool
    let label: String
    let extra: Extra
    @State private var pending: DeleteRequest?

    /// Waits for the context menu to close first: an alert raised while the menu is still dismissing can be dropped.
    private func ask() {
        let request = make()
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            pending = request
        }
    }

    func body(content: Content) -> some View {
        content
            .contextMenu {
                extra
                if enabled {
                    Button(role: .destructive) { ask() } label: { Label(label, systemImage: "trash") }
                }
            }
            .onChange(of: trigger?.wrappedValue ?? false) { _, isOn in
                if isOn {
                    trigger?.wrappedValue = false
                    ask()
                }
            }
            // An alert, not a confirmation dialog: it is centred and always has a clear Cancel on iPad.
            .alert(pending?.title ?? "", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { request in
                Button(request.confirmLabel, role: .destructive) {
                    Task { await request.perform() }
                }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                Text(request.message)
            }
    }
}
