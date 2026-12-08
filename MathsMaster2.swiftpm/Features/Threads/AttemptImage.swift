import UIKit
import PencilKit

/// Turns Pencil ink into the PNG sent to Claude: dark ink on white whatever the app's appearance (so it reads in dark mode too),
/// cropped to the writing and capped in size.
enum AttemptImage {
    static let maxSide: CGFloat = 2400

    /// nil when there's no ink.
    static func png(from drawing: PKDrawing) -> Data? {
        guard !drawing.strokes.isEmpty else { return nil }
        let bounds = drawing.bounds.insetBy(dx: -32, dy: -32)
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let scale = min(2, maxSide / max(bounds.width, bounds.height))
        var ink = UIImage()
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            ink = drawing.image(from: bounds, scale: max(scale, 0.25))
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = ink.scale
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: ink.size, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: ink.size))
            ink.draw(at: .zero)
        }
        return image.pngData()
    }
}
