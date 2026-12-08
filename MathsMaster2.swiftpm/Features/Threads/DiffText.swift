import SwiftUI

/// A text diff as coloured source text: additions green, removals red and struck through.
/// Long unchanged stretches are shortened to their ends so the change stays in view.
enum DiffText {
    static func attributed(_ result: TextDiff.Result, context: Int = 70) -> AttributedString {
        var out = AttributedString()
        for segment in result.segments {
            var text = segment.text
            if segment.kind == .same, text.count > context * 2 + 20 {
                text = String(text.prefix(context)) + " … " + String(text.suffix(context))
            }
            var piece = AttributedString(text)
            switch segment.kind {
            case .same: piece.foregroundColor = .secondary
            case .added:
                piece.foregroundColor = Theme.good
                piece.backgroundColor = Theme.good.opacity(0.14)
            case .removed:
                piece.foregroundColor = Theme.again
                piece.backgroundColor = Theme.again.opacity(0.12)
                piece.strikethroughStyle = .single
            }
            out += piece
        }
        return out
    }
}
