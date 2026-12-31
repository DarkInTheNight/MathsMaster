import SwiftUI
import UIKit
import PencilKit

/// Dedicated `UIViewController` hosting the flashcard attempt `PKCanvasView`.
///
/// Why a `UIViewController` without `PKToolPicker`:
/// - `viewDidLayoutSubviews` always keeps `canvas.contentSize >= bounds.size` so ink is never clipped
///   to an initial `{0, 0}` content size.
/// - `drawingPolicy` defaults to `.anyInput` so both Apple Pencil and finger draw out of the box,
///   with `panGestureRecognizer.minimumNumberOfTouches = 2` while finger-drawing so single-finger
///   strokes are never stolen by scroll.
/// - Tool selection is driven directly from our always-visible inline toolbar (and Apple Pencil
///   double-tap via `UIPencilInteraction`), never relying on `PKToolPicker` which can fail to appear
///   or steal tool state in Swift Playgrounds 4.7.
/// - Navigation back-swipe gestures are restricted to fingers while on screen so edge Pencil strokes
///   register cleanly.
@MainActor
final class AttemptCanvasController: UIViewController, PKCanvasViewDelegate, UIPencilInteractionDelegate, UIGestureRecognizerDelegate {
    let canvas = PKCanvasView()

    var onDrawingChange: ((_ drawing: PKDrawing, _ canUndo: Bool, _ canRedo: Bool) -> Void)?
    var onPencilDoubleTap: ((ScratchpadPencilTapAction) -> Void)?

    private var currentState = ScratchpadState()
    private var bottomInset: CGFloat = 110
    /// Scrollable height so far; only ever grows (see `ScratchpadGeometry.contentHeight`).
    private var contentHeight: CGFloat = 0
    private var isApplyingExternal = false
    /// Logical page width (the full-width front scratchpad); captured at the first layout. The content is always this
    /// wide, so shrinking the pane (back of the card) zooms out to show all of it instead of hiding the right side.
    private var logicalWidth: CGFloat = 0
    /// True while the zoom tracks "fit whole width"; cleared when the student pinches or taps 100%.
    private var fitMode = true
    /// Two-finger scroll driver used while fingers draw: PencilKit's own pan recogniser is unreliable with `.anyInput`
    /// (the draw recogniser wins), so we scroll manually and cancel the in-flight finger stroke.
    private lazy var twoFingerPan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pan.cancelsTouchesInView = true
        pan.delegate = self
        return pan
    }()
    private var panStartOffset: CGPoint = .zero
    private var lastStrokeCount = 0
    private var lastStrokeAddedAt = Date.distantPast
    private var savedNavGestureTouchTypes: [(UIGestureRecognizer, [NSNumber])] = []
    private var pendingDrawing: PKDrawing?

    override func loadView() {
        let root = UIView()
        root.backgroundColor = .clear
        view = root

        canvas.frame = root.bounds
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isUserInteractionEnabled = true
        canvas.isMultipleTouchEnabled = true
        canvas.isScrollEnabled = true
        canvas.alwaysBounceVertical = true
        canvas.alwaysBounceHorizontal = true
        canvas.minimumZoomScale = CGFloat(ScratchpadGeometry.minimumZoom)
        canvas.maximumZoomScale = CGFloat(ScratchpadGeometry.maximumZoom)
        canvas.bouncesZoom = true
        canvas.showsVerticalScrollIndicator = true
        canvas.showsHorizontalScrollIndicator = true
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.delaysContentTouches = false
        canvas.canCancelContentTouches = false
        canvas.bounces = true
        canvas.delegate = self
        root.addSubview(canvas)

        let pencilTap = UIPencilInteraction()
        pencilTap.delegate = self
        canvas.addInteraction(pencilTap)

        applyState(currentState)
        if let pending = pendingDrawing {
            isApplyingExternal = true
            canvas.drawing = pending
            lastStrokeCount = pending.strokes.count
            pendingDrawing = nil
            isApplyingExternal = false
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        protectPencilFromNavigationGestures(true)
        ensureContentSize()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        protectPencilFromNavigationGestures(false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if logicalWidth <= 0, canvas.bounds.width > 0 { logicalWidth = canvas.bounds.width }
        ensureContentSize()
        if fitMode { applyFit() }
    }

    // MARK: Zoom

    /// Zoom so the whole logical width is visible (the reveal / overview state).
    func fitWidth() {
        fitMode = true
        guard isViewLoaded else { return }
        applyFit()
    }

    /// 1:1 writing zoom.
    func actualSize() {
        fitMode = false
        guard isViewLoaded else { return }
        canvas.setZoomScale(1, animated: true)
    }

    private func applyFit() {
        guard logicalWidth > 0, canvas.bounds.width > 0 else { return }
        let target = CGFloat(ScratchpadGeometry.fitZoom(viewportWidth: Double(canvas.bounds.width), logicalWidth: Double(logicalWidth)))
        if abs(canvas.zoomScale - target) > 0.001 {
            canvas.setZoomScale(target, animated: false)
        }
        if abs(canvas.contentOffset.x) > 0.5 {
            canvas.setContentOffset(CGPoint(x: 0, y: canvas.contentOffset.y), animated: false)
        }
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        fitMode = false
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        ensureContentSize()
    }

    // MARK: Configuration

    func applyState(_ state: ScratchpadState) {
        currentState = state
        guard isViewLoaded else { return }

        // The canvas owns its scrolling 100%: pencil-only → 1 finger scrolls; finger-drawing → 2 fingers scroll.
        canvas.drawingPolicy = state.allowsFingerDrawing ? .anyInput : .pencilOnly
        canvas.isScrollEnabled = true
        canvas.alwaysBounceVertical = true
        canvas.delaysContentTouches = false
        canvas.panGestureRecognizer.minimumNumberOfTouches = state.panMinimumTouches
        canvas.drawingGestureRecognizer.isEnabled = true
        if canvas.gestureRecognizers?.contains(twoFingerPan) != true { canvas.addGestureRecognizer(twoFingerPan) }
        // Finger drawing: our two-finger pan scrolls. Pencil-only: the canvas's own one-finger pan scrolls.
        twoFingerPan.isEnabled = state.allowsFingerDrawing
        canvas.panGestureRecognizer.isEnabled = !state.allowsFingerDrawing

        switch state.tool {
        case .pen:
            canvas.tool = PKInkingTool(.pen, color: Self.uiColor(for: state.colour), width: CGFloat(state.activeStrokeWidth))
        case .highlighter:
            canvas.tool = PKInkingTool(.marker, color: Self.uiColor(for: state.colour).withAlphaComponent(0.45), width: CGFloat(state.activeStrokeWidth))
        case .eraser:
            canvas.tool = PKEraserTool(.vector)
        }
    }

    func setBottomInset(_ inset: CGFloat) {
        guard abs(bottomInset - inset) > 0.5 else { return }
        bottomInset = inset
        guard isViewLoaded else { return }
        ensureContentSize()
    }

    // MARK: Actions

    func undo() {
        guard isViewLoaded else { return }
        canvas.undoManager?.undo()
        notifyChange()
    }

    func redo() {
        guard isViewLoaded else { return }
        canvas.undoManager?.redo()
        notifyChange()
    }

    func clear() {
        guard isViewLoaded else {
            onDrawingChange?(PKDrawing(), false, false)
            return
        }
        isApplyingExternal = true
        // Full reset: no ink, no undo history, scrolled to the top, content size back to the generous default, and a
        // forced redraw so no stale Metal ink tile of the previous card can survive.
        canvas.drawing = PKDrawing()
        canvas.undoManager?.removeAllActions()
        fitMode = true
        applyFit()
        canvas.setContentOffset(.zero, animated: false)
        contentHeight = 0
        ensureContentSize()
        forceRedraw()
        isApplyingExternal = false
        notifyChange()
    }

    /// Restores a previously saved `PKDrawing` (used when stepping `◀` / `▶` between cards in a session).
    func loadDrawing(_ drawing: PKDrawing) {
        guard isViewLoaded else {
            pendingDrawing = drawing
            onDrawingChange?(drawing, false, false)
            return
        }
        isApplyingExternal = true
        pendingDrawing = nil
        canvas.drawing = drawing
        canvas.undoManager?.removeAllActions()
        lastStrokeCount = drawing.strokes.count
        fitMode = true
        contentHeight = 0
        ensureContentSize()
        applyFit()
        canvas.setContentOffset(.zero, animated: false)
        forceRedraw()
        isApplyingExternal = false
        notifyChange()
    }

    /// Convenience wrapper that decodes `PKDrawing` data (no-op if nil or invalid).
    func loadDrawingData(_ data: Data?) {
        guard let data, !data.isEmpty, let drawing = try? PKDrawing(data: data) else { return }
        loadDrawing(drawing)
    }

    /// Size of the whole scrollable canvas (ink coordinates), used to size the *Check my work* export (full width, never cropped).
    var canvasSize: CGSize {
        guard isViewLoaded else { return CGSize(width: 100_000, height: 100_000) }
        return CGSize(width: max(logicalWidth, canvas.bounds.width / max(canvas.zoomScale, 0.01)), height: contentHeight)
    }

    private func forceRedraw() {
        canvas.setNeedsLayout()
        canvas.setNeedsDisplay(canvas.bounds)
        for sub in canvas.subviews {
            sub.setNeedsDisplay()
            sub.layer.setNeedsDisplay()
        }
        canvas.layer.setNeedsDisplay()
    }

    // MARK: Two-finger scroll

    @objc private func handleTwoFingerPan(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            // Cancel the stroke the first finger started, and drop any dot it already committed.
            canvas.drawingGestureRecognizer.isEnabled = false
            canvas.drawingGestureRecognizer.isEnabled = true
            discardStrayDot()
            panStartOffset = canvas.contentOffset
        case .changed:
            // Don't fight an in-flight pinch; it positions the content itself.
            guard canvas.pinchGestureRecognizer?.state != .changed else { return }
            let zoom = canvas.zoomScale
            let minY = -canvas.contentInset.top
            let maxY = max(minY, contentHeight * zoom - canvas.bounds.height + canvas.contentInset.bottom)
            let maxX = max(0, contentWidth * zoom - canvas.bounds.width)
            let t = pan.translation(in: canvas)
            canvas.contentOffset = CGPoint(x: min(max(panStartOffset.x - t.x, 0), maxX),
                                           y: min(max(panStartOffset.y - t.y, minY), maxY))
        case .ended, .cancelled, .failed:
            discardStrayDot()
        default: break
        }
    }

    /// Removes a tiny stroke added in the last instant (the finger that landed first when two fingers went down to scroll).
    private func discardStrayDot() {
        guard Date().timeIntervalSince(lastStrokeAddedAt) < 0.6,
              let last = canvas.drawing.strokes.last,
              hypot(last.renderBounds.width, last.renderBounds.height) < 14 else { return }
        var drawing = canvas.drawing
        drawing.strokes.removeLast()
        isApplyingExternal = true
        canvas.drawing = drawing
        isApplyingExternal = false
        lastStrokeCount = drawing.strokes.count
        notifyChange()
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g === twoFingerPan
    }

    // MARK: PKCanvasViewDelegate

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !isApplyingExternal else { return }
        let count = canvasView.drawing.strokes.count
        if count > lastStrokeCount { lastStrokeAddedAt = Date() }
        lastStrokeCount = count
        ensureContentSize()
        notifyChange()
    }

    // MARK: UIPencilInteractionDelegate

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        let mapped: ScratchpadPencilTapAction
        switch UIPencilInteraction.preferredTapAction {
        case .ignore: mapped = .ignore
        case .switchPrevious: mapped = .switchPrevious
        default: mapped = .switchEraser
        }
        onPencilDoubleTap?(mapped)
    }

    // MARK: Layout & gestures

    private func notifyChange() {
        let canUndo = canvas.undoManager?.canUndo ?? false
        let canRedo = canvas.undoManager?.canRedo ?? false
        onDrawingChange?(canvas.drawing, canUndo, canRedo)
    }

    private var contentWidth: CGFloat { max(logicalWidth, canvas.bounds.width) }

    private func ensureContentSize() {
        let viewWidth = canvas.bounds.width
        // Viewport height in canvas units (a zoomed-out view shows more of the page).
        let height = canvas.bounds.height / max(canvas.zoomScale, 0.01)
        guard viewWidth > 0, height > 0 else { return }
        let width = contentWidth

        let lowest = canvas.drawing.bounds.isEmpty ? 0.0 : Double(canvas.drawing.bounds.maxY)
        // Generous room from the start, then +900 pt whenever ink gets within 450 pt of the bottom.
        let needed = CGFloat(ScratchpadGeometry.contentHeight(
            viewportHeight: Double(height),
            currentHeight: Double(contentHeight),
            lowestInkY: lowest
        ))
        contentHeight = needed
        let targetSize = CGSize(width: width, height: needed)
        if abs(canvas.contentSize.width - targetSize.width) > 0.5 || abs(canvas.contentSize.height - targetSize.height) > 0.5 {
            canvas.contentSize = targetSize
        }
        let insets = UIEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
        if canvas.contentInset != insets {
            canvas.contentInset = insets
        }
    }

    private func protectPencilFromNavigationGestures(_ protect: Bool) {
        if protect {
            guard savedNavGestureTouchTypes.isEmpty, let nav = navigationController else { return }
            for recognizer in nav.view.gestureRecognizers ?? [] {
                savedNavGestureTouchTypes.append((recognizer, recognizer.allowedTouchTypes))
                recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            }
        } else {
            for (recognizer, types) in savedNavGestureTouchTypes {
                recognizer.allowedTouchTypes = types
            }
            savedNavGestureTouchTypes = []
        }
    }

    static func uiColor(for colour: ScratchpadColour) -> UIColor {
        if let hex = colour.hex {
            return UIColor(hex: hex)
        }
        return .label
    }
}

/// Wraps the persistent `AttemptCanvasController` once; SwiftUI state updates push tool/policy changes
/// without ever recreating the `PKCanvasView`.
struct AttemptCanvasView: UIViewControllerRepresentable {
    let controller: AttemptCanvasController
    let state: ScratchpadState
    let bottomInset: CGFloat

    func makeUIViewController(context: Context) -> AttemptCanvasController {
        controller.applyState(state)
        controller.setBottomInset(bottomInset)
        return controller
    }

    func updateUIViewController(_ uiViewController: AttemptCanvasController, context: Context) {
        uiViewController.applyState(state)
        uiViewController.setBottomInset(bottomInset)
    }
}

/// Complete flashcard scratchpad: always-visible inline drawing toolbar + responsive Apple Pencil
/// and finger canvas on a clean paper surface.
struct AttemptScratchpadView: View {
    let controller: AttemptCanvasController
    @Binding var state: ScratchpadState
    let hasInk: Bool
    let canUndo: Bool
    let canRedo: Bool
    let bottomInset: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            ZStack(alignment: .topLeading) {
                Theme.surface
                AttemptCanvasView(controller: controller, state: state, bottomInset: bottomInset)
                if !hasInk {
                    Text(state.allowsFingerDrawing
                         ? "Scratchpad — write with Apple Pencil or finger (2 fingers to scroll, pinch to zoom)"
                         : "Scratchpad — write with Apple Pencil (1 finger to scroll, pinch to zoom)")
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink2.opacity(0.7))
                        .padding(.horizontal, 18)
                        .padding(.top, 14)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var toolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // Pen & Eraser
                toolButton(.pen)
                toolButton(.highlighter)
                toolButton(.eraser)

                dividerBar

                // Colour dots
                ForEach(ScratchpadColour.allCases, id: \.self) { colour in
                    colourDot(colour)
                }

                dividerBar

                // Stroke width
                Menu {
                    ForEach(ScratchpadWidth.allCases, id: \.self) { width in
                        Button {
                            state.selectWidth(width)
                        } label: {
                            if state.width == width {
                                Label(width.label, systemImage: "checkmark")
                            } else {
                                Text(width.label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Theme.ink)
                            .frame(width: widthDotSize(state.width), height: widthDotSize(state.width))
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(Theme.surface2, in: Capsule())
                    .foregroundStyle(Theme.ink)
                }
                .accessibilityLabel("Stroke width: \(state.width.label)")

                dividerBar

                // Undo / Redo / Clear
                Button { controller.undo() } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .frame(width: 28, height: 26)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canUndo)
                .accessibilityLabel("Undo stroke")

                Button { controller.redo() } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .frame(width: 28, height: 26)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canRedo)
                .accessibilityLabel("Redo stroke")

                Button(role: .destructive) { controller.clear() } label: {
                    Image(systemName: "trash")
                        .frame(width: 28, height: 26)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!hasInk)
                .accessibilityLabel("Clear scratchpad")

                dividerBar

                // Zoom: whole-width overview vs 1:1 writing zoom
                HStack(spacing: 0) {
                    Button { controller.fitWidth() } label: {
                        Label("Fit", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                    }
                    .accessibilityLabel("Fit whole width")
                    Button { controller.actualSize() } label: {
                        Text("100%")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                    }
                    .accessibilityLabel("Actual size")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.ink2)
                .background(Theme.surface2, in: Capsule())

                dividerBar

                // Finger + Pencil vs Pencil-only toggle
                Button {
                    state.toggleInputMode()
                } label: {
                    Label(state.inputMode.label, systemImage: state.inputMode.systemImage)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(state.allowsFingerDrawing ? Theme.accentSoft : Theme.surface2, in: Capsule())
                        .foregroundStyle(state.allowsFingerDrawing ? Theme.accent : Theme.ink2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Drawing input mode: \(state.inputMode.label)")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }

    private func toolButton(_ tool: ScratchpadTool) -> some View {
        let active = state.tool == tool
        return Button {
            state.selectTool(tool)
        } label: {
            Label(tool.label, systemImage: tool.systemImage)
                .labelStyle(.iconOnly)
                .font(.body.weight(active ? .semibold : .regular))
                .frame(width: 34, height: 30)
                .background(active ? Theme.accent : Theme.surface2, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .foregroundStyle(active ? Color.white : Theme.ink)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tool.label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func colourDot(_ colour: ScratchpadColour) -> some View {
        let active = state.tool.isInking && state.colour == colour
        let fill: Color = colour.hex.map { Color(hex: $0) } ?? Theme.ink
        return Button {
            state.selectColour(colour)
        } label: {
            Circle()
                .fill(fill)
                .frame(width: 22, height: 22)
                .overlay {
                    if active {
                        Circle()
                            .strokeBorder(Theme.surface, lineWidth: 2)
                            .padding(2)
                    }
                }
                .padding(3)
                .overlay {
                    if active {
                        Circle().stroke(Theme.accent, lineWidth: 2)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(colour.label) ink")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func widthDotSize(_ width: ScratchpadWidth) -> CGFloat {
        switch width {
        case .fine: return 5
        case .medium: return 8
        case .bold: return 11
        }
    }

    private var dividerBar: some View {
        Rectangle()
            .fill(Theme.line)
            .frame(width: 1, height: 20)
            .padding(.horizontal, 2)
    }
}
