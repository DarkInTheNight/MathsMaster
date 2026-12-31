import UIKit
import PencilKit

@MainActor
protocol InkCanvasControllerDelegate: AnyObject {
    /// A stroke finished, was erased, moved, undone… (not called while loading).
    func inkCanvasDrawingDidChange()
    func inkCanvasCurrentPageDidChange(_ index: Int)
    /// The visible page range on screen changed (for ±3 lazy `.drawing` loading).
    func inkCanvasVisiblePagesDidChange(_ range: ClosedRange<Int>)
}

extension InkCanvasControllerDelegate {
    func inkCanvasVisiblePagesDidChange(_ range: ClosedRange<Int>) {}
}

/// The page engine's view (design plan §3.1, plan B): ONE `PKCanvasView` for the whole document,
/// with the pages laid out as a vertical stack underneath it.
///
/// Why one canvas: PencilKit renders ink natively at the canvas's zoom scale, so ink stays sharp at
/// any zoom; there is one undo stack across pages; the lasso can move ink between pages; and
/// fingers scroll and pinch the same scroll view that the Pencil draws on, exactly like Notes.
/// Page backgrounds are tiled layers in a container that is scaled with the zoom, so PDF text
/// and template lines are re-rendered sharp too. Ink is stored per page in page coordinates:
/// `splitDrawing()` cuts the canvas drawing by page, `load` puts the pages back together.
///
/// The controller is created once per open document and wrapped once by SwiftUI, so the canvas
/// is never recreated by a view update (§3.10).
final class InkCanvasController: UIViewController, PKCanvasViewDelegate, PKToolPickerObserver, UIGestureRecognizerDelegate {
    weak var delegate: InkCanvasControllerDelegate?

    let canvas = PageBoundCanvasView()
    let toolPicker = PKToolPicker()
    private let pagesContainer = UIView()
    /// Everything that isn't page (margins and gaps), painted over the ink in the colour of the
    /// desk, so ink can't be seen off the page; see `PageSurroundView`.
    private let surround = PageSurroundView()

    private(set) var layout = PageStackLayout(sizes: [])
    /// The gap between pages. Print-format example sheets use a wider one, so the edge of the paper is obvious.
    private(set) var pageGap: Double = PageStackLayout.gap
    /// Safe-margin guides on every page (Print-format example sheets). On screen only: never exported or printed.
    private(set) var printGuides: PrintGuides?
    private var pageIDs: [UUID] = []
    private var sources: [PageBackgroundSource] = []
    private var pageViews: [UUID: TiledPageView] = [:]
    private(set) var currentPageIndex = 0

    private var isLoading = false
    private var lastLayoutWidth: CGFloat = 0
    /// Zoom relative to "fit width" (1 = page width fills the view).
    private var pendingRelativeZoom: CGFloat = 1
    private var pendingScrollPage: Int?
    private var pendingScrollTopY: Double = 0
    private var bottomObscured: CGFloat = 0
    private var savedNavGestureTouchTypes: [(UIGestureRecognizer, [NSNumber])] = []
    /// Per-page lightweight stroke snapshots from the last observed canvas drawing (B1 dirty-page tracking).
    private var lastObservedSpans: [UUID: [StrokeSpan]] = [:]
    /// Pages whose ink changed since the last autosave took them.
    private var dirtyPageIDs: Set<UUID> = []
    /// Lazily loaded drawings waiting for an in-progress Pencil stroke to finish before merging onto the canvas.
    private var pendingLoadedDrawings: [UUID: PKDrawing] = [:]
    private var lastVisibleRange: ClosedRange<Int>?

    /// False while something covers the canvas (the answer-format chooser): no tool picker then.
    var toolPickerEnabled = true
    /// True while typing inside a side-by-side `TextEntryField` (e.g. `QuestionAIPane`): prevents
    /// `viewDidLayoutSubviews` from stealing first responder or dismissing the keyboard.
    var yieldsFirstResponderToTextEntry = false

    var drawWithFinger = false {
        didSet { canvas.drawingPolicy = drawWithFinger ? .anyInput : .pencilOnly }
    }

    // MARK: View

    override func loadView() {
        let root = UIView()
        root.backgroundColor = UIColor(hex: 0xE9E6E0)
        view = root

        canvas.frame = root.bounds
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        canvas.delegate = self
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.drawingPolicy = drawWithFinger ? .anyInput : .pencilOnly
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.alwaysBounceVertical = true
        canvas.showsVerticalScrollIndicator = true
        canvas.showsHorizontalScrollIndicator = false
        canvas.bouncesZoom = true
        canvas.overrideUserInterfaceStyle = .light
        canvas.tool = PKInkingTool(.pen, color: .black, width: 2)
        root.addSubview(canvas)

        pagesContainer.isUserInteractionEnabled = false
        pagesContainer.layer.anchorPoint = .zero
        pagesContainer.layer.position = .zero
        canvas.insertSubview(pagesContainer, at: 0)

        surround.isUserInteractionEnabled = false
        surround.layer.anchorPoint = .zero
        surround.layer.position = .zero
        surround.deskColour = root.backgroundColor ?? .gray
        canvas.addSubview(surround)

        // The Pencil may only start a stroke on a page (stack coordinates = canvas point / zoom).
        canvas.pencilMayTouch = { [weak self] point in
            guard let self, self.layout.count > 0 else { return true }
            let zoom = Double(max(self.canvas.zoomScale, 0.01))
            return self.layout.pageIndex(containingX: Double(point.x) / zoom, y: Double(point.y) / zoom) != nil
        }
        // First Apple Pencil (or finger-drawing) touch on the paper reclaims PKToolPicker cleanly.
        canvas.onDrawingTouchBegan = { [weak self] in
            guard let self else { return }
            let wasYielding = self.yieldsFirstResponderToTextEntry
                || TextEntryController.shared.activeInAppField != nil
                || TextEntryController.shared.softwareKeyboardHeight > 0
            if wasYielding {
                self.yieldsFirstResponderToTextEntry = false
                TextEntryController.shared.activeInAppField = nil
                self.view.window?.endEditing(true)
                self.activateToolPicker()
            } else if self.toolPickerEnabled, !self.canvas.isFirstResponder {
                self.activateToolPicker()
            }
        }

        toolPicker.stateAutosaveName = "MathsMaster.editor.tools"
        toolPicker.addObserver(canvas)
        toolPicker.addObserver(self)

        let undoTap = UITapGestureRecognizer(target: self, action: #selector(twoFingerTap))
        undoTap.numberOfTouchesRequired = 2
        undoTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        undoTap.delegate = self
        canvas.addGestureRecognizer(undoTap)
        let redoTap = UITapGestureRecognizer(target: self, action: #selector(threeFingerTap))
        redoTap.numberOfTouchesRequired = 3
        redoTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        redoTap.delegate = self
        canvas.addGestureRecognizer(redoTap)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        activateToolPicker()
        protectPencilFromNavigationGestures(true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        protectPencilFromNavigationGestures(false)
    }

    /// Shows the system tool picker for the canvas (it follows the first responder).
    func activateToolPicker() {
        guard toolPickerEnabled else { return }
        toolPicker.setVisible(true, forFirstResponder: canvas)
        if canvas.window != nil, !canvas.isFirstResponder {
            canvas.becomeFirstResponder()
        }
    }

    func hideToolPicker() {
        toolPicker.setVisible(false, forFirstResponder: canvas)
        canvas.resignFirstResponder()
    }

    /// The back-swipe gestures of the navigation stack must not steal Pencil strokes that start
    /// near the edge (§3.10): while the editor is on screen they only respond to fingers.
    private func protectPencilFromNavigationGestures(_ protect: Bool) {
        if protect {
            guard savedNavGestureTouchTypes.isEmpty, let nav = navigationController else { return }
            for recognizer in nav.view.gestureRecognizers ?? [] {
                savedNavGestureTouchTypes.append((recognizer, recognizer.allowedTouchTypes))
                recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            }
        } else {
            for (recognizer, types) in savedNavGestureTouchTypes { recognizer.allowedTouchTypes = types }
            savedNavGestureTouchTypes = []
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        canvas.sendSubviewToBack(pagesContainer)
        canvas.bringSubviewToFront(surround)
        let width = view.bounds.width
        guard width > 0, layout.count > 0 else { return }
        if width != lastLayoutWidth {
            let hadPreviousWidth = lastLayoutWidth > 0
            let relative = hadPreviousWidth ? canvas.zoomScale / fitScale(for: lastLayoutWidth) : pendingRelativeZoom
            let unzoomedTopY = hadPreviousWidth ? canvas.contentOffset.y / max(canvas.zoomScale, 0.01) : 0
            let anchorPage = hadPreviousWidth ? currentPageIndex : (pendingScrollPage ?? 0)
            lastLayoutWidth = width
            applyZoomLimits()
            canvas.zoomScale = clampZoom(fitScale(for: width) * relative)
            updateGeometry()
            if hadPreviousWidth {
                let newZoom = max(canvas.zoomScale, 0.01)
                let maxY = max(-canvas.contentInset.top, canvas.contentSize.height + canvas.contentInset.bottom - canvas.bounds.height)
                let restoredY = min(maxY, max(-canvas.contentInset.top, unzoomedTopY * newZoom))
                canvas.setContentOffset(CGPoint(x: canvas.contentOffset.x, y: restoredY), animated: false)
                updateVisiblePages()
            } else {
                scrollTo(pageIndex: anchorPage, topY: pendingScrollTopY, animated: false)
            }
            pendingScrollPage = nil
            pendingScrollTopY = 0
        } else {
            updateGeometry()
        }
        let textEntryActive = yieldsFirstResponderToTextEntry
            || TextEntryController.shared.activeInAppField != nil
            || TextEntryController.shared.softwareKeyboardHeight > 0
        if !textEntryActive, canvas.window != nil, !canvas.isFirstResponder, presentedViewController == nil {
            activateToolPicker()
        }
    }

    // MARK: Loading pages and ink

    /// Call before `load`: the gap between pages and whether to draw the print safe-margin guides.
    func configure(pageGap: Double, printGuides: PrintGuides?) {
        self.pageGap = pageGap
        self.printGuides = printGuides
    }

    /// Shows `pages` with their backgrounds and ink (page coordinates, keyed by page ID).
    /// Called once when the document opens and again after page edits (insert, move, delete…).
    func load(pageIDs: [UUID], sources: [PageBackgroundSource], drawings: [UUID: PKDrawing],
              darkPaper: Bool, scrollToPage: Int? = nil, scrollTopY: Double = 0, relativeZoom: CGFloat? = nil) {
        isLoading = true
        defer { isLoading = false }

        self.pageIDs = pageIDs
        self.sources = sources
        layout = PageStackLayout(sizes: sources.map { PageSize(width: Double($0.size.width), height: Double($0.size.height)) }, gap: pageGap)

        let style: UIUserInterfaceStyle = darkPaper ? .dark : .light
        canvas.overrideUserInterfaceStyle = style
        toolPicker.colorUserInterfaceStyle = style

        var merged = PKDrawing()
        for (i, id) in pageIDs.enumerated() {
            guard let page = drawings[id], !page.strokes.isEmpty else { continue }
            let frame = layout.frames[i]
            merged.append(page.transformed(using: CGAffineTransform(translationX: frame.x, y: frame.y)))
        }
        canvas.drawing = merged
        canvas.undoManager?.removeAllActions()
        dirtyPageIDs = []
        pendingLoadedDrawings = [:]
        lastVisibleRange = nil
        lastObservedSpans = currentSpansByPage()

        for view in pageViews.values { view.removeFromSuperview() }
        pageViews = [:]
        pagesContainer.bounds = CGRect(x: 0, y: 0, width: layout.width, height: layout.height)
        surround.update(layout: layout, guides: printGuides)

        if let relativeZoom { pendingRelativeZoom = relativeZoom }
        if lastLayoutWidth > 0 {
            applyZoomLimits()
            if let relativeZoom { canvas.zoomScale = clampZoom(fitScale(for: lastLayoutWidth) * relativeZoom) }
            updateGeometry()
            if let scrollToPage { scrollTo(pageIndex: scrollToPage, topY: scrollTopY, animated: false) }
        } else {
            pendingScrollPage = scrollToPage
            pendingScrollTopY = scrollTopY
            viewIfLoaded?.setNeedsLayout()
        }
    }

    /// Merges lazily loaded per-page `.drawing`s onto the live canvas without disturbing existing strokes,
    /// zoom, scroll position, or the undo stack. Defers if the Pencil is actively mid-stroke.
    func mergeLoadedDrawings(_ drawings: [UUID: PKDrawing]) {
        let nonEmpty = drawings.filter { !$0.value.strokes.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        let state = canvas.drawingGestureRecognizer.state
        if state == .began || state == .changed {
            for (id, drawing) in nonEmpty {
                if var existing = pendingLoadedDrawings[id] {
                    existing.append(drawing)
                    pendingLoadedDrawings[id] = existing
                } else {
                    pendingLoadedDrawings[id] = drawing
                }
            }
            return
        }
        applyLoadedDrawings(nonEmpty)
    }

    private func applyLoadedDrawings(_ drawings: [UUID: PKDrawing]) {
        guard !drawings.isEmpty else { return }
        let indexByID = Dictionary(safePairs: pageIDs.enumerated().map { ($0.element, $0.offset) })
        var addition = PKDrawing()
        var mergedIDs = Set<UUID>()
        for (id, pageDrawing) in drawings {
            guard !pageDrawing.strokes.isEmpty, let i = indexByID[id] else { continue }
            let frame = layout.frames[i]
            addition.append(pageDrawing.transformed(using: CGAffineTransform(translationX: frame.x, y: frame.y)))
            mergedIDs.insert(id)
        }
        guard !mergedIDs.isEmpty else { return }
        isLoading = true
        var updated = canvas.drawing
        updated.append(addition)
        canvas.drawing = updated
        isLoading = false
        // Update the baseline snapshot for the newly loaded pages so they aren't falsely treated as dirty
        // (any page already in `dirtyPageIDs` stays dirty so user strokes drawn before load still save).
        lastObservedSpans = currentSpansByPage()
    }

    /// True if any page has ink changes not yet taken by autosave.
    var hasDirtyPages: Bool { !dirtyPageIDs.isEmpty }

    /// Returns and clears the set of page IDs dirtied since the last save.
    func takeDirtyPageIDs() -> Set<UUID> {
        let taken = dirtyPageIDs
        dirtyPageIDs.removeAll()
        return taken
    }

    /// Marks specific page IDs as dirty (e.g. to retry after a failed write).
    func markPagesDirty(_ ids: Set<UUID>) {
        dirtyPageIDs.formUnion(ids)
    }

    /// The canvas drawing cut into pages, in page coordinates, with every stroke confined to the
    /// pages: the part of a stroke that is off a page (in a margin, in a gap, past an edge) is
    /// cut away, and a stroke that runs from one page into the next becomes one stroke per page.
    /// So nothing outside a page is stored or exported, even if it got onto the canvas.
    func splitDrawing() -> [UUID: PKDrawing] {
        splitDrawing(forPageIDs: Set(pageIDs))
    }

    /// Clips and returns drawings ONLY for the requested `targetIDs` (B1 dirty-page autosave).
    /// Strokes on untouched pages are skipped in O(log P) with zero `PolylineClipper` work.
    func splitDrawing(forPageIDs targetIDs: Set<UUID>) -> [UUID: PKDrawing] {
        guard !targetIDs.isEmpty, !pageIDs.isEmpty else { return [:] }
        var targetIndices = Set<Int>()
        targetIndices.reserveCapacity(targetIDs.count)
        for (i, id) in pageIDs.enumerated() where targetIDs.contains(id) {
            targetIndices.insert(i)
        }
        guard !targetIndices.isEmpty else { return [:] }

        var buckets: [Int: [PKStroke]] = [:]
        buckets.reserveCapacity(targetIndices.count)
        for stroke in canvas.drawing.strokes {
            let bounds = stroke.renderBounds
            guard let home = layout.pageIndex(forY: Double(bounds.midY)) else { continue }
            let rect = Rect(bounds)
            if layout.frames[home].contains(rect) {
                if targetIndices.contains(home) {
                    buckets[home, default: []].append(stroke)  // the usual case: wholly inside its page
                }
                continue
            }
            guard let candidates = layout.pages(intersecting: Double(bounds.minY), Double(bounds.maxY)) else { continue }
            for i in candidates where targetIndices.contains(i) && layout.frames[i].intersects(rect) {
                buckets[i, default: []].append(contentsOf: Self.confine(stroke, to: layout.frames[i]))
            }
        }
        var result: [UUID: PKDrawing] = [:]
        result.reserveCapacity(targetIndices.count)
        for i in targetIndices {
            let id = pageIDs[i]
            let strokes = buckets[i] ?? []
            let frame = layout.frames[i]
            var pageDrawing = strokes.isEmpty
                ? PKDrawing()
                : PKDrawing(strokes: strokes).transformed(using: CGAffineTransform(translationX: -frame.x, y: -frame.y))
            if let pending = pendingLoadedDrawings[id], !pending.strokes.isEmpty {
                var merged = pending
                merged.append(pageDrawing)
                pageDrawing = merged
            }
            result[id] = pageDrawing
        }
        return result
    }

    private func currentSpansByPage() -> [UUID: [StrokeSpan]] {
        let spans: [StrokeSpan] = canvas.drawing.strokes.map { stroke in
            StrokeSpan(
                bounds: Rect(stroke.renderBounds),
                pointCount: stroke.path.count,
                creationTime: stroke.path.creationDate.timeIntervalSinceReferenceDate,
                maskBounds: stroke.mask.map { Rect($0.bounds) },
                inkTypeRaw: stroke.ink.inkType.rawValue,
                colorRGBA: Self.packedRGBA(stroke.ink.color)
            )
        }
        return DirtyPageTracker.snapshotByPage(strokes: spans, pageIDs: pageIDs, layout: layout)
    }

    private static func packedRGBA(_ color: UIColor) -> UInt32 {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            let rb = UInt32(min(max(Int((r * 255).rounded()), 0), 255))
            let gb = UInt32(min(max(Int((g * 255).rounded()), 0), 255))
            let bb = UInt32(min(max(Int((b * 255).rounded()), 0), 255))
            let ab = UInt32(min(max(Int((a * 255).rounded()), 0), 255))
            return (rb << 24) | (gb << 16) | (bb << 8) | ab
        }
        var w: CGFloat = 0
        if color.getWhite(&w, alpha: &a) {
            let wb = UInt32(min(max(Int((w * 255).rounded()), 0), 255))
            let ab = UInt32(min(max(Int((a * 255).rounded()), 0), 255))
            return (wb << 24) | (wb << 16) | (wb << 8) | ab
        }
        return 0
    }

    /// The parts of `stroke` inside `frame`, cut exactly at the edge (points on the edge are
    /// interpolated, pressure and width with them). A stroke that is entirely inside comes back
    /// untouched. Strokes with a mask (partly erased by the pixel eraser) are kept whole.
    static func confine(_ stroke: PKStroke, to frame: Rect) -> [PKStroke] {
        let controlPoints = Array(stroke.path)
        guard !controlPoints.isEmpty else { return [] }
        let transform = stroke.transform
        let canvasPoints = controlPoints.map { (x: Double($0.location.applying(transform).x), y: Double($0.location.applying(transform).y)) }
        let runs = PolylineClipper.clip(canvasPoints, to: frame)
        if runs.count == 1, let run = runs.first, run.count == canvasPoints.count, run.allSatisfy({ $0.t == 0 }) { return [stroke] }
        if stroke.mask != nil { return runs.isEmpty ? [] : [stroke] }
        // Point sizes live in the stroke's own space; the new strokes use canvas space.
        let scale = CGFloat(abs(transform.a * transform.d - transform.b * transform.c).squareRoot())
        func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
        return runs.map { run in
            let points: [PKStrokePoint] = run.map { sample in
                let a = controlPoints[sample.index]
                let location = CGPoint(x: sample.x, y: sample.y)
                let size = CGSize(width: a.size.width * scale, height: a.size.height * scale)
                guard sample.t > 0, sample.index + 1 < controlPoints.count else {
                    return PKStrokePoint(location: location, timeOffset: a.timeOffset, size: size, opacity: a.opacity,
                                         force: a.force, azimuth: a.azimuth, altitude: a.altitude)
                }
                let b = controlPoints[sample.index + 1]
                let t = CGFloat(sample.t)
                return PKStrokePoint(
                    location: location,
                    timeOffset: a.timeOffset + (b.timeOffset - a.timeOffset) * Double(t),
                    size: CGSize(width: lerp(a.size.width, b.size.width, t) * scale, height: lerp(a.size.height, b.size.height, t) * scale),
                    opacity: lerp(a.opacity, b.opacity, t), force: lerp(a.force, b.force, t),
                    azimuth: lerp(a.azimuth, b.azimuth, t), altitude: lerp(a.altitude, b.altitude, t))
            }
            return PKStroke(ink: stroke.ink, path: PKStrokePath(controlPoints: points, creationDate: stroke.path.creationDate),
                            transform: .identity, mask: nil)
        }
    }

    // MARK: Ink on the last page (auto-appending pages) and blank pages (export)

    /// The strokes on page `index` that count as writing: how many, and how long (points).
    func inkSummary(ofPage index: Int) -> InkSummary {
        guard layout.frames.indices.contains(index) else { return .empty }
        let frame = layout.frames[index]
        var summary = InkSummary()
        for stroke in canvas.drawing.strokes {
            let bounds = stroke.renderBounds
            guard layout.pageIndex(forY: Double(bounds.midY)) == index, frame.intersects(Rect(bounds)) else { continue }
            let t = stroke.transform
            let scale = abs(t.a * t.d - t.b * t.c).squareRoot()
            var length: CGFloat = 0
            var previous: CGPoint?
            for point in stroke.path {
                if let previous { length += hypot(point.location.x - previous.x, point.location.y - previous.y) }
                previous = point.location
            }
            summary.strokeCount += 1
            summary.totalLength += Double(length * scale)
        }
        return summary
    }

    /// Indices of the pages that have any ink (no cutting; a cheap pass for export decisions).
    func pagesWithInk() -> Set<Int> {
        var result = Set<Int>()
        for stroke in canvas.drawing.strokes {
            let bounds = stroke.renderBounds
            if let i = layout.pageIndex(forY: Double(bounds.midY)), layout.frames[i].intersects(Rect(bounds)) { result.insert(i) }
        }
        return result
    }

    /// Adds pages after the last one without touching the ink, the undo stack or the zoom, so the
    /// notebook can grow while the owner is writing. Returns false (and changes nothing) if the new
    /// pages would move the existing ones (a wider page); the caller then reloads instead.
    @discardableResult
    func appendPages(ids: [UUID], sources newSources: [PageBackgroundSource]) -> Bool {
        let newLayout = PageStackLayout(sizes: (sources + newSources).map { PageSize(width: Double($0.size.width), height: Double($0.size.height)) }, gap: pageGap)
        guard newLayout.width == layout.width, Array(newLayout.frames.prefix(layout.count)) == layout.frames else { return false }
        pageIDs += ids
        sources += newSources
        layout = newLayout
        pagesContainer.bounds = CGRect(x: 0, y: 0, width: layout.width, height: layout.height)
        surround.update(layout: layout, guides: printGuides)
        updateGeometry()
        return true
    }

    // MARK: Zoom and geometry

    private func fitScale(for width: CGFloat) -> CGFloat {
        max(0.1, width / CGFloat(layout.width))
    }

    /// Zoom 50–500 % of fit width (fit width on a 13″ Air in portrait is about real size).
    private func applyZoomLimits() {
        let fit = fitScale(for: lastLayoutWidth)
        canvas.minimumZoomScale = fit * 0.5
        canvas.maximumZoomScale = fit * 5
    }

    private func clampZoom(_ zoom: CGFloat) -> CGFloat {
        min(max(zoom, canvas.minimumZoomScale), canvas.maximumZoomScale)
    }

    /// Zoom relative to fit width, for remembering per document.
    var relativeZoom: CGFloat {
        lastLayoutWidth > 0 ? canvas.zoomScale / fitScale(for: lastLayoutWidth) : pendingRelativeZoom
    }

    private func updateGeometry() {
        let zoom = canvas.zoomScale
        pagesContainer.transform = CGAffineTransform(scaleX: zoom, y: zoom)
        pagesContainer.layer.position = .zero
        surround.transform = CGAffineTransform(scaleX: zoom, y: zoom)
        surround.layer.position = .zero
        surround.setEdgeWidth(1 / zoom)
        let contentSize = CGSize(width: CGFloat(layout.width) * zoom, height: CGFloat(layout.height) * zoom)
        if canvas.contentSize != contentSize { canvas.contentSize = contentSize }
        // Centre the pages when they are narrower than the view; leave room for the tool picker.
        let side = max(0, (canvas.bounds.width - contentSize.width) / 2)
        let insets = UIEdgeInsets(top: 0, left: side, bottom: bottomObscured, right: side)
        if canvas.contentInset != insets { canvas.contentInset = insets }
        updateVisiblePages()
    }

    func scrollTo(pageIndex: Int, topY: Double = 0, animated: Bool) {
        guard layout.frames.indices.contains(pageIndex) else { return }
        let zoom = canvas.zoomScale
        let maxY = max(-canvas.contentInset.top, canvas.contentSize.height + canvas.contentInset.bottom - canvas.bounds.height)
        let frame = layout.frames[pageIndex]
        let clampedTopY = min(max(0, topY), max(0, frame.height - 12))
        let y = min(maxY, max(-canvas.contentInset.top, (CGFloat(frame.y + clampedTopY) - 12) * zoom))
        canvas.setContentOffset(CGPoint(x: canvas.contentOffset.x, y: y), animated: animated)
        if !animated { updateVisiblePages() }
    }

    /// Keeps tiled views only for the pages on screen ±2, so a 120-page PDF stays light.
    private func updateVisiblePages() {
        guard layout.count > 0, canvas.bounds.height > 0 else { return }
        let zoom = max(canvas.zoomScale, 0.01)
        let top = Double(canvas.contentOffset.y / zoom)
        let bottom = Double((canvas.contentOffset.y + canvas.bounds.height) / zoom)
        guard let range = layout.pages(intersecting: top, bottom, extra: 2) else { return }
        let wanted = Set(range.map { pageIDs[$0] })
        for (id, view) in pageViews where !wanted.contains(id) {
            view.removeFromSuperview()
            pageViews[id] = nil
        }
        for i in range where pageViews[pageIDs[i]] == nil {
            let view = TiledPageView(source: sources[i])
            let f = layout.frames[i]
            view.frame = CGRect(x: f.x, y: f.y, width: f.width, height: f.height)
            pagesContainer.addSubview(view)
            pageViews[pageIDs[i]] = view
        }
        // The current page is the one under a line a third of the way down the screen.
        let probe = top + (bottom - top) / 3
        if let current = layout.pageIndex(forY: probe), current != currentPageIndex {
            currentPageIndex = current
            delegate?.inkCanvasCurrentPageDidChange(current)
        }
        if range != lastVisibleRange {
            lastVisibleRange = range
            delegate?.inkCanvasVisiblePagesDidChange(range)
        }
    }

    // MARK: PKCanvasViewDelegate / UIScrollViewDelegate

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !isLoading else { return }
        let current = currentSpansByPage()
        let changed = DirtyPageTracker.dirtyPages(previous: lastObservedSpans, current: current)
        lastObservedSpans = current
        dirtyPageIDs.formUnion(changed)
        if !pendingLoadedDrawings.isEmpty {
            let state = canvas.drawingGestureRecognizer.state
            if state != .began && state != .changed {
                let queued = pendingLoadedDrawings
                pendingLoadedDrawings = [:]
                applyLoadedDrawings(queued)
            }
        }
        delegate?.inkCanvasDrawingDidChange()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateGeometry()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateVisiblePages()
    }

    // MARK: PKToolPickerObserver

    func toolPickerFramesObscuredDidChange(_ toolPicker: PKToolPicker) {
        let obscured = toolPicker.frameObscured(in: view)
        bottomObscured = obscured.isNull ? 0 : max(0, view.bounds.maxY - obscured.minY)
        updateGeometry()
    }

    // MARK: Undo

    var canUndo: Bool { canvas.undoManager?.canUndo ?? false }
    var canRedo: Bool { canvas.undoManager?.canRedo ?? false }

    func undo() {
        canvas.undoManager?.undo()
    }

    func redo() {
        canvas.undoManager?.redo()
    }

    @objc private func twoFingerTap() { undo() }
    @objc private func threeFingerTap() { redo() }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

extension Rect {
    init(_ r: CGRect) {
        self.init(x: Double(r.origin.x), y: Double(r.origin.y), width: Double(r.size.width), height: Double(r.size.height))
    }
}

/// The canvas. Pencil touches that would start a stroke off the pages never reach it: the hit test
/// answers nil for them, so PencilKit doesn't see the touch at all (no extra work per stroke, so no
/// effect on latency). Fingers are untouched, so they still scroll and zoom everywhere.
final class PageBoundCanvasView: PKCanvasView {
    /// Whether a Pencil touch at this point of the canvas (scroll content coordinates) may draw.
    var pencilMayTouch: ((CGPoint) -> Bool)?
    /// Called on the first valid Pencil (or finger-drawing) touch so `InkCanvasController` can reclaim `PKToolPicker`.
    var onDrawingTouchBegan: (() -> Void)?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let pencilMayTouch, let event, event.type == .touches,
           let touches = event.allTouches,
           touches.contains(where: { $0.type == .pencil && $0.phase != .ended && $0.phase != .cancelled }),
           !pencilMayTouch(point) {
            return nil
        }
        return super.hitTest(point, with: event)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let shouldReclaim = touches.contains { touch in
            let isDrawingTouch = touch.type == .pencil || (drawingPolicy == .anyInput && touch.type == .direct)
            guard isDrawingTouch else { return false }
            if let pencilMayTouch {
                return pencilMayTouch(touch.location(in: self))
            }
            return true
        }
        if shouldReclaim {
            onDrawingTouchBegan?()
        }
        super.touchesBegan(touches, with: event)
    }
}

/// The desk around the pages, drawn above the ink in the canvas's scrolling content: a rectangle
/// the size of the whole stack with a hole for every page. Whatever ink sticks out over a page edge
/// (the width of the pen at the edge, or a stroke that is still being drawn) is hidden behind it.
/// A static shape that scrolls and zooms with the content, so it costs nothing while writing.
/// For the Print format it also draws the safe-margin guides: a faint tint and a dashed line inside every page edge.
final class PageSurroundView: UIView {
    override class var layerClass: AnyClass { CAShapeLayer.self }

    private let edges = CAShapeLayer()
    private let guideTint = CAShapeLayer()
    private let guideLine = CAShapeLayer()
    private var hasGuides = false
    private var shape: CAShapeLayer { layer as! CAShapeLayer }

    var deskColour: UIColor = .gray {
        didSet { shape.fillColor = deskColour.cgColor }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        shape.fillRule = .evenOdd
        shape.fillColor = deskColour.cgColor
        edges.fillColor = nil
        edges.strokeColor = UIColor(white: 0, alpha: 0.22).cgColor
        edges.lineWidth = 1
        shape.addSublayer(edges)
        let amber = UIColor(red: 0.86, green: 0.47, blue: 0.08, alpha: 1)
        guideTint.fillRule = .evenOdd
        guideTint.fillColor = amber.withAlphaComponent(0.08).cgColor
        guideLine.fillColor = nil
        guideLine.strokeColor = amber.withAlphaComponent(0.6).cgColor
        guideLine.lineWidth = 1
        shape.addSublayer(guideTint)
        shape.addSublayer(guideLine)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(layout: PageStackLayout, guides: PrintGuides? = nil) {
        let size = CGSize(width: layout.width, height: layout.height)
        bounds = CGRect(origin: .zero, size: size)
        let desk = UIBezierPath(rect: CGRect(origin: .zero, size: size))
        let outlines = UIBezierPath()
        let tint = UIBezierPath()
        let dashed = UIBezierPath()
        for f in layout.frames {
            let r = CGRect(x: f.x, y: f.y, width: f.width, height: f.height)
            desk.append(UIBezierPath(rect: r))
            outlines.append(UIBezierPath(rect: r))
            if let guides {
                let safe = guides.safeRect(in: f)
                let inner = CGRect(x: safe.x, y: safe.y, width: safe.width, height: safe.height)
                tint.append(UIBezierPath(rect: r))
                tint.append(UIBezierPath(rect: inner))
                dashed.append(UIBezierPath(rect: inner))
            }
        }
        shape.path = desk.cgPath
        edges.path = outlines.cgPath
        edges.frame = bounds
        hasGuides = guides != nil
        guideTint.path = hasGuides ? tint.cgPath : nil
        guideLine.path = hasGuides ? dashed.cgPath : nil
        guideTint.frame = bounds
        guideLine.frame = bounds
        applyDash()
    }

    private func applyDash() {
        let w = Double(guideLine.lineWidth)
        guideLine.lineDashPattern = [NSNumber(value: w * 7), NSNumber(value: w * 5)]
    }

    /// Edge line width in content points (1 screen point at the current zoom).
    func setEdgeWidth(_ width: CGFloat) {
        if abs(edges.lineWidth - width) > 0.0001 { edges.lineWidth = width }
        if hasGuides, abs(guideLine.lineWidth - width) > 0.0001 {
            guideLine.lineWidth = width
            applyDash()
        }
    }
}
