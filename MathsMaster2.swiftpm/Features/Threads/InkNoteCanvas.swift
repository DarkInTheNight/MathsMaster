import SwiftUI
import UIKit
import PencilKit

/// A compact white pad to write a question with Apple Pencil or finger (black on white, matching the sent PNG).
/// Uses a `PKCanvasView` subclass that keeps `contentSize` synced on `layoutSubviews`, disables single-finger
/// scroll when `.anyInput` is active so touches never scroll away, and supports Pen/Eraser + Pencil double-tap.
struct InkNoteCanvas: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    var tool: ScratchpadTool = .pen
    var inputMode: ScratchpadInputMode = .anyInput
    var undoTrigger = 0
    var onPencilDoubleTap: ((ScratchpadPencilTapAction) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> SizedInkCanvasView {
        let canvas = SizedInkCanvasView()
        canvas.overrideUserInterfaceStyle = .light
        canvas.backgroundColor = .white
        canvas.isOpaque = true
        canvas.isUserInteractionEnabled = true
        canvas.isMultipleTouchEnabled = true
        canvas.isScrollEnabled = false
        canvas.delaysContentTouches = false
        canvas.canCancelContentTouches = false
        canvas.delegate = context.coordinator
        canvas.drawing = drawing

        let pencilTap = UIPencilInteraction()
        pencilTap.delegate = context.coordinator
        canvas.addInteraction(pencilTap)

        applyConfig(to: canvas)
        return canvas
    }

    func updateUIView(_ canvas: SizedInkCanvasView, context: Context) {
        let c = context.coordinator
        c.parent = self
        applyConfig(to: canvas)
        if !c.isUpdatingFromCanvas && canvas.drawing != drawing {
            c.isApplyingExternal = true
            canvas.drawing = drawing
            c.isApplyingExternal = false
        }
        if undoTrigger != c.lastUndo {
            c.lastUndo = undoTrigger
            canvas.undoManager?.undo()
        }
    }

    private func applyConfig(to canvas: PKCanvasView) {
        canvas.drawingPolicy = inputMode.allowsFingerDrawing ? .anyInput : .pencilOnly
        canvas.drawingGestureRecognizer.isEnabled = true
        switch tool {
        case .eraser:
            canvas.tool = PKEraserTool(.vector)
        case .pen, .highlighter:
            canvas.tool = PKInkingTool(.pen, color: .black, width: 3)
        }
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate, UIPencilInteractionDelegate {
        var parent: InkNoteCanvas
        var lastUndo = 0
        var isApplyingExternal = false
        var isUpdatingFromCanvas = false

        init(_ parent: InkNoteCanvas) { self.parent = parent }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            guard !isApplyingExternal else { return }
            isUpdatingFromCanvas = true
            parent.drawing = canvasView.drawing
            isUpdatingFromCanvas = false
        }

        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
            let mapped: ScratchpadPencilTapAction
            switch UIPencilInteraction.preferredTapAction {
            case .ignore: mapped = .ignore
            case .switchPrevious: mapped = .switchPrevious
            default: mapped = .switchEraser
            }
            parent.onPencilDoubleTap?(mapped)
        }
    }
}

/// Ensures `PKCanvasView.contentSize` tracks `bounds.size` on every layout pass so ink is never
/// clipped to an initial `{0, 0}` content size.
final class SizedInkCanvasView: PKCanvasView {
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if abs(contentSize.width - bounds.width) > 0.5 || abs(contentSize.height - bounds.height) > 0.5 {
            contentSize = bounds.size
        }
    }
}
