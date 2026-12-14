import Foundation

/// Pure geometry for the flashcard scratchpad (kept Foundation-only so it is unit-tested on every platform).
///
/// The scratchpad starts with generous vertical room (so the student never hits the bottom mid-line) and then
/// grows by a fixed step whenever ink gets close to the bottom. The exported PNG for *Check my work* covers the full
/// canvas width (never cropped to the ink) and stops just below the lowest ink.
enum ScratchpadGeometry {
    /// Smallest initial scrollable height.
    static let minimumInitialHeight: Double = 1400
    /// The initial height is at least this many viewports tall.
    static let viewportMultiple: Double = 2.5
    /// Grow when the lowest ink is within this distance of the bottom.
    static let growThreshold: Double = 450
    /// How much to add each time.
    static let growStep: Double = 900

    /// Initial scrollable height for a viewport of the given height: `max(1400, viewport × 2.5)`.
    static func initialContentHeight(viewportHeight: Double) -> Double {
        max(minimumInitialHeight, max(viewportHeight, 0) * viewportMultiple)
    }

    /// The scrollable height to use now. Never shrinks (`currentHeight` is the present height, `0` for a fresh canvas);
    /// adds `growStep` repeatedly until the lowest ink is more than `growThreshold` from the bottom.
    static func contentHeight(viewportHeight: Double, currentHeight: Double, lowestInkY: Double) -> Double {
        var height = max(currentHeight, initialContentHeight(viewportHeight: viewportHeight))
        guard lowestInkY.isFinite, lowestInkY > 0 else { return height }
        while lowestInkY > height - growThreshold { height += growStep }
        return height
    }

    static let minimumZoom: Double = 0.35
    static let maximumZoom: Double = 3.0

    /// Zoom that fits the whole logical width into `viewportWidth`: clamped to `minimumZoom...1` (never magnifies).
    static func fitZoom(viewportWidth: Double, logicalWidth: Double) -> Double {
        guard viewportWidth > 0, logicalWidth > 0 else { return 1 }
        return min(1, max(minimumZoom, viewportWidth / logicalWidth))
    }

    /// Split ratio limits for the back-of-card divider.
    static let splitRange: ClosedRange<Double> = 0.25...0.80
    static let defaultSplit: Double = 0.55
    static func clampSplit(_ r: Double) -> Double { min(splitRange.upperBound, max(splitRange.lowerBound, r)) }

    /// Padding added beyond the lowest / outermost ink in the exported image.
    static let exportPadding: Double = 48

    /// Rectangle (in canvas coordinates) exported for *Check my work* and other attempt uploads. No tight cropping:
    /// it always starts at the canvas origin and spans the full canvas width, and reaches `exportPadding` below the
    /// lowest ink (the blank scroll room beneath is dropped). If ink strays outside the canvas (negative coordinates or
    /// beyond its width) the rectangle grows to include all of it. `nil` when there is no ink.
    static func exportRect(inkBounds: CGRect, canvasSize: CGSize, padding: Double = exportPadding) -> CGRect? {
        guard !inkBounds.isNull, !inkBounds.isInfinite, !inkBounds.isEmpty,
              inkBounds.width.isFinite, inkBounds.height.isFinite else { return nil }
        let pad = CGFloat(padding)
        let minX = min(0, inkBounds.minX - pad)
        let minY = min(0, inkBounds.minY - pad)
        let maxX = max(canvasSize.width, inkBounds.maxX + pad)
        let maxY = max(inkBounds.maxY + pad, 1)
        let rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard rect.width > 1, rect.height > 1 else { return nil }
        return rect
    }
}

/// Counts how often the current card was flipped back to the front ("Flip back & try again") before it is graded.
/// Reset whenever a different card (or a fresh attempt at the same card after undo) is shown.
struct ReflipTracker: Equatable, Sendable {
    private(set) var count = 0
    /// Bumped on every card change (not on a re-flip, which keeps the student's work); keys the scratchpad so it never reuses stale ink tiles.
    private(set) var scratchpadGeneration = 0

    /// The student flipped the back down again to retry. Their ink is kept, so the scratchpad key does not change.
    mutating func reflip() {
        count += 1
    }

    /// A different card (or a clear) was shown: fresh scratchpad, fresh count.
    mutating func newCard() {
        count = 0
        scratchpadGeneration += 1
    }
}
