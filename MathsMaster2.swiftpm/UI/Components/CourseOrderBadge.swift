import SwiftUI

/// Unobtrusive `#34` marker: a card's chronological position in its course.
struct CourseOrderBadge: View {
    let order: Int

    var body: some View {
        Text("#\(order)")
            .font(.caption.monospaced())
            .foregroundStyle(Theme.ink2.opacity(0.8))
            .accessibilityLabel("Card \(order) in course order")
    }
}
