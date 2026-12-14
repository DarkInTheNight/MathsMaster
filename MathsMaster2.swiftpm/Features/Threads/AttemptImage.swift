import UIKit
import PencilKit

/// Turns Pencil ink into the PNG sent to Claude: dark ink on white whatever the app's appearance (so it reads in dark mode too),
/// covering the full canvas width (never tight-cropped) and capped in size.
enum AttemptImage {
    static let maxSide: CGFloat = 2400

    /// nil when there's no ink. Renders the full canvas width from the top down to just below the lowest ink
    /// (see `ScratchpadGeometry.exportRect`) so no edge, margin or stroke is ever cut off; only the blank scroll room below is dropped.
    static func png(from drawing: PKDrawing, canvasSize: CGSize = .zero) -> Data? {
        guard !drawing.strokes.isEmpty,
              let bounds = ScratchpadGeometry.exportRect(inkBounds: drawing.bounds, canvasSize: canvasSize) else { return nil }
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
