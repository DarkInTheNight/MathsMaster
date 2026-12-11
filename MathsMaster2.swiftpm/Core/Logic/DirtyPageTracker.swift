import Foundation

/// Lightweight stroke snapshot in page-stack coordinates, used to detect which pages' ink changed
/// on a stroke edit without running `PolylineClipper` or comparing full `PKDrawing`s across all pages.
struct StrokeSpan: Equatable, Hashable, Sendable {
    var bounds: Rect
    var pointCount: Int
    var creationTime: Double
    var maskBounds: Rect?
    var inkTypeRaw: String
    var colorRGBA: UInt32

    init(
        bounds: Rect,
        pointCount: Int = 1,
        creationTime: Double = 0,
        maskBounds: Rect? = nil,
        inkTypeRaw: String = "pen",
        colorRGBA: UInt32 = 0
    ) {
        self.bounds = bounds
        self.pointCount = pointCount
        self.creationTime = creationTime
        self.maskBounds = maskBounds
        self.inkTypeRaw = inkTypeRaw
        self.colorRGBA = colorRGBA
    }
}

/// Pure dirty-page & lazy-loading window logic for large-PDF ink canvases (B1).
/// Kept in `Core` so every edge case (single-page stroke, cross-page stroke, erase, lasso move,
/// undo, and ±3 lazy window bounds) is unit-tested under `swift test`.
enum DirtyPageTracker {
    /// Default number of pages either side of the visible viewport to pre-load `.drawing` files for.
    static let defaultLazyMargin = 3

    /// The page indices in `layout` whose frame is touched by a stroke with `bounds` (stack coordinates).
    /// Matches `InkCanvasController.splitDrawing`'s fast-path and cross-page candidate rules.
    static func affectedPageIndices(for bounds: Rect, in layout: PageStackLayout) -> [Int] {
        guard layout.count > 0 else { return [] }
        guard let home = layout.pageIndex(forY: bounds.midY) else { return [] }
        if layout.frames[home].contains(bounds) {
            return [home]
        }
        guard let candidates = layout.pages(intersecting: bounds.y, bounds.maxY) else { return [] }
        return candidates.filter { layout.frames[$0].intersects(bounds) }
    }

    /// Groups stroke spans by owning page ID. Only non-empty pages are stored in the returned map.
    static func snapshotByPage(
        strokes: [StrokeSpan],
        pageIDs: [UUID],
        layout: PageStackLayout
    ) -> [UUID: [StrokeSpan]] {
        guard !strokes.isEmpty, layout.count == pageIDs.count else { return [:] }
        var map: [UUID: [StrokeSpan]] = [:]
        for span in strokes {
            for index in affectedPageIndices(for: span.bounds, in: layout) {
                map[pageIDs[index], default: []].append(span)
            }
        }
        return map
    }

    /// Returns the set of page IDs whose stroke spans changed between `previous` and `current`
    /// (covering added strokes, erased strokes, pixel-erased masks, lasso moves across pages, and undo/redo).
    static func dirtyPages(
        previous: [UUID: [StrokeSpan]],
        current: [UUID: [StrokeSpan]]
    ) -> Set<UUID> {
        var dirty = Set<UUID>()
        for (id, spans) in current where previous[id] != spans {
            dirty.insert(id)
        }
        for id in previous.keys where current[id] == nil {
            dirty.insert(id)
        }
        return dirty
    }

    /// Convenience: computes dirty page IDs directly from two stroke lists.
    static func dirtyPages(
        previousStrokes: [StrokeSpan],
        currentStrokes: [StrokeSpan],
        pageIDs: [UUID],
        layout: PageStackLayout
    ) -> Set<UUID> {
        let prev = snapshotByPage(strokes: previousStrokes, pageIDs: pageIDs, layout: layout)
        let curr = snapshotByPage(strokes: currentStrokes, pageIDs: pageIDs, layout: layout)
        return dirtyPages(previous: prev, current: curr)
    }

    /// The closed range of page indices to lazily load around a visible `range` (±`margin`, clamped to `0..<totalPages`).
    static func lazyWindow(
        around range: ClosedRange<Int>,
        totalPages: Int,
        margin: Int = defaultLazyMargin
    ) -> ClosedRange<Int>? {
        guard totalPages > 0 else { return nil }
        let m = max(0, margin)
        let lo = max(0, min(range.lowerBound, totalPages - 1) - m)
        let hi = min(totalPages - 1, max(range.upperBound, 0) + m)
        guard lo <= hi else { return nil }
        return lo...hi
    }

    /// The closed range of page indices to lazily load around a single `pageIndex` (±`margin`).
    static func lazyWindow(
        around pageIndex: Int,
        totalPages: Int,
        margin: Int = defaultLazyMargin
    ) -> ClosedRange<Int>? {
        guard totalPages > 0 else { return nil }
        let clamped = min(max(pageIndex, 0), totalPages - 1)
        return lazyWindow(around: clamped...clamped, totalPages: totalPages, margin: margin)
    }
}
