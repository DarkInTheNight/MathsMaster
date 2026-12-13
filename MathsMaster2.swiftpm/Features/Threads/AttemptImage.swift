import UIKit
import PencilKit

/// Turns Pencil ink into the PNG sent to Claude: dark ink on white whatever the app's appearance (so it reads in dark mode too),
/// cropped to the writing and capped in size.
enum AttemptImage {
    static let maxSide: CGFloat = 2400

    /// nil when there's no ink. Crops to `drawing.bounds` padded by 24 pt (clamped to `canvasSize` when known), so the
    /// generous blank scratchpad around the writing never bloats the upload.
    static func png(from drawing: PKDrawing, canvasSize: CGSize = CGSize(width: 100_000, height: 100_000)) -> Data? {
        guard !drawing.strokes.isEmpty,
              let bounds = ScratchpadGeometry.cropRect(inkBounds: drawing.bounds, canvasSize: canvasSize) else { return nil }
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
