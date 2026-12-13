import Foundation

/// Pure geometry for the flashcard scratchpad (kept Foundation-only so it is unit-tested on every platform).
///
/// The scratchpad starts with generous vertical room (so the student never hits the bottom mid-line) and then
/// grows by a fixed step whenever ink gets close to the bottom. The exported PNG for *Check my work* is cropped
/// to the ink, so the blank room never bloats the upload.
enum ScratchpadGeometry {
    /// Smallest initial scrollable height.
    static let minimumInitialHeight: Double = 1400
    /// The initial height is at least this many viewports tall.
    static let viewportMultiple: Double = 2.5
    /// Grow when the lowest ink is within this distance of the bottom.
    static let growThreshold: Double = 450
    /// How much to add each time.
    static let growStep: Double = 900
    /// Padding around the ink in the exported crop.
    static let cropInset: Double = 24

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

    /// Rectangle (in canvas coordinates) exported for *Check my work*: the ink bounds padded by `cropInset`, clamped to
    /// the canvas. `nil` when there is no ink (an empty or non-finite `inkBounds`) or the crop would be empty.
    static func cropRect(inkBounds: CGRect, canvasSize: CGSize, inset: Double = cropInset) -> CGRect? {
        guard !inkBounds.isNull, !inkBounds.isInfinite, !inkBounds.isEmpty else { return nil }
        let padded = inkBounds.insetBy(dx: CGFloat(-inset), dy: CGFloat(-inset))
        let canvas = CGRect(origin: .zero, size: canvasSize)
        let clamped = padded.intersection(canvas)
        guard !clamped.isNull, clamped.width > 1, clamped.height > 1 else {
            return inkBounds.width > 1 && inkBounds.height > 1 ? inkBounds : nil
        }
        return clamped
    }
}

/// Counts how often the current card was flipped back to the front ("Flip back & try again") before it is graded.
/// Reset whenever a different card (or a fresh attempt at the same card after undo) is shown.
struct ReflipTracker: Equatable, Sendable {
    private(set) var count = 0
    /// Bumped on every flip-back *and* every card change; keys the scratchpad so it never reuses stale ink tiles.
    private(set) var scratchpadGeneration = 0

    /// The student flipped the back down again to retry from memory.
    mutating func reflip() {
        count += 1
        scratchpadGeneration += 1
    }

    /// A different card (or a clear) was shown: fresh scratchpad, fresh count.
    mutating func newCard() {
        count = 0
        scratchpadGeneration += 1
    }
}
