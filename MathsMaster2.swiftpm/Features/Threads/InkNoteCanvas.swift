import SwiftUI
import PencilKit

/// A small white pad to write a question on with the Pencil (finger scrolls). No tool palette: one black pen, so it can't
/// disturb another canvas on screen. Always black on white, which is also how the image is sent.
struct InkNoteCanvas: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    var undoTrigger = 0

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = PKCanvasView()
        canvas.overrideUserInterfaceStyle = .light
        canvas.drawingPolicy = .pencilOnly
        canvas.backgroundColor = .white
        canvas.isOpaque = true
        canvas.alwaysBounceVertical = true
        canvas.tool = PKInkingTool(.pen, color: .black, width: 3)
        canvas.delegate = context.coordinator
        canvas.drawing = drawing
        return canvas
    }

    func updateUIView(_ canvas: PKCanvasView, context: Context) {
        context.coordinator.parent = self
        if canvas.drawing != drawing { canvas.drawing = drawing }
        let c = context.coordinator
        if canvas.bounds.height > 0 {
            let lowest = canvas.drawing.bounds.isEmpty ? 0 : canvas.drawing.bounds.maxY
            let needed = max(canvas.bounds.height, lowest + canvas.bounds.height * 0.6)
            if canvas.contentSize.height < needed || canvas.contentSize.width != canvas.bounds.width {
                canvas.contentSize = CGSize(width: canvas.bounds.width, height: needed)
            }
        }
        if undoTrigger != c.lastUndo {
            c.lastUndo = undoTrigger
            canvas.undoManager?.undo()
        }
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        var parent: InkNoteCanvas
        var lastUndo = 0
        init(_ parent: InkNoteCanvas) { self.parent = parent }
        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) { parent.drawing = canvasView.drawing }
    }
}
