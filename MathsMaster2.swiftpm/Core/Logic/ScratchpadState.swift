import Foundation

/// Drawing tool selected in the flashcard scratchpad inline toolbar.
enum ScratchpadTool: String, Codable, CaseIterable, Hashable, Sendable {
    case pen
    case highlighter
    case eraser

    var label: String {
        switch self {
        case .pen: return "Pen"
        case .highlighter: return "Highlighter"
        case .eraser: return "Eraser"
        }
    }

    var systemImage: String {
        switch self {
        case .pen: return "pencil.tip"
        case .highlighter: return "highlighter"
        case .eraser: return "eraser"
        }
    }

    var isInking: Bool { self != .eraser }
}

/// Input policy for the flashcard scratchpad: defaults to `.anyInput` so both Apple Pencil
/// and finger draw out of the box.
enum ScratchpadInputMode: String, Codable, CaseIterable, Hashable, Sendable {
    case anyInput
    case pencilOnly

    var allowsFingerDrawing: Bool { self == .anyInput }

    /// When fingers draw (`.anyInput`), require two fingers to pan so single-finger strokes
    /// are never stolen by scroll. When `.pencilOnly`, one finger scrolls normally.
    var panMinimumTouches: Int { self == .anyInput ? 2 : 1 }

    var label: String {
        switch self {
        case .anyInput: return "Pencil + Finger"
        case .pencilOnly: return "Pencil only"
        }
    }

    var systemImage: String {
        switch self {
        case .anyInput: return "hand.draw"
        case .pencilOnly: return "applepencil"
        }
    }
}

/// Ink colour presets for the flashcard scratchpad toolbar.
enum ScratchpadColour: String, Codable, CaseIterable, Hashable, Sendable {
    case ink
    case blue
    case red
    case teal

    var label: String {
        switch self {
        case .ink: return "Ink"
        case .blue: return "Blue"
        case .red: return "Red"
        case .teal: return "Teal"
        }
    }

    /// sRGB hex for coloured inks; `nil` for `.ink` which uses the dynamic system label colour
    /// (black in light mode and when exported to a white PNG, white on dark backgrounds).
    var hex: UInt32? {
        switch self {
        case .ink: return nil
        case .blue: return 0x1D65D8
        case .red: return 0xD93438
        case .teal: return 0x1F7F74
        }
    }
}

/// Pen stroke width preset.
enum ScratchpadWidth: String, Codable, CaseIterable, Hashable, Sendable {
    case fine
    case medium
    case bold

    var points: Double {
        switch self {
        case .fine: return 2.0
        case .medium: return 3.2
        case .bold: return 5.5
        }
    }

    var highlighterPoints: Double {
        switch self {
        case .fine: return 12.0
        case .medium: return 18.0
        case .bold: return 26.0
        }
    }

    var label: String {
        switch self {
        case .fine: return "Fine"
        case .medium: return "Medium"
        case .bold: return "Bold"
        }
    }
}

/// Abstracted Apple Pencil double-tap preference (mirrors `UIPencilPreferredAction`).
enum ScratchpadPencilTapAction: Equatable, Sendable {
    case switchEraser
    case switchPrevious
    case ignore
}

/// Pure, Foundation-only state for the flashcard attempt scratchpad.
struct ScratchpadState: Equatable, Sendable {
    var tool: ScratchpadTool = .pen
    var previousTool: ScratchpadTool = .eraser
    var lastInkingTool: ScratchpadTool = .pen
    var colour: ScratchpadColour = .ink
    var width: ScratchpadWidth = .medium
    var inputMode: ScratchpadInputMode = .anyInput

    var allowsFingerDrawing: Bool { inputMode.allowsFingerDrawing }
    var panMinimumTouches: Int { inputMode.panMinimumTouches }

    var activeStrokeWidth: Double {
        tool == .highlighter ? width.highlighterPoints : width.points
    }

    mutating func selectTool(_ newTool: ScratchpadTool) {
        guard newTool != tool else { return }
        previousTool = tool
        tool = newTool
        if newTool.isInking {
            lastInkingTool = newTool
        }
    }

    /// Picking a colour while on the eraser automatically switches back to the active inking tool.
    mutating func selectColour(_ newColour: ScratchpadColour) {
        colour = newColour
        if tool == .eraser {
            previousTool = .eraser
            tool = lastInkingTool.isInking ? lastInkingTool : .pen
        }
    }

    mutating func selectWidth(_ newWidth: ScratchpadWidth) {
        width = newWidth
        if tool == .eraser {
            previousTool = .eraser
            tool = lastInkingTool.isInking ? lastInkingTool : .pen
        }
    }

    mutating func toggleInputMode() {
        inputMode = inputMode == .anyInput ? .pencilOnly : .anyInput
    }

    /// Handles Apple Pencil double-tap without relying on `PKToolPicker`.
    mutating func handlePencilDoubleTap(_ action: ScratchpadPencilTapAction) {
        switch action {
        case .switchEraser:
            if tool == .eraser {
                previousTool = .eraser
                tool = lastInkingTool.isInking ? lastInkingTool : .pen
            } else {
                previousTool = tool
                lastInkingTool = tool
                tool = .eraser
            }
        case .switchPrevious:
            let target: ScratchpadTool
            if previousTool != tool {
                target = previousTool
            } else if tool == .eraser {
                target = lastInkingTool.isInking ? lastInkingTool : .pen
            } else {
                target = .eraser
            }
            previousTool = tool
            tool = target
            if target.isInking {
                lastInkingTool = target
            }
        case .ignore:
            break
        }
    }

    /// Computes a guaranteed non-zero scrollable canvas height so `PKCanvasView.contentSize`
    /// is never `{0, 0}` and always keeps extra writing room below the lowest stroke.
    static func requiredContentHeight(boundsHeight: Double, lowestStrokeY: Double, bottomInset: Double = 0) -> Double {
        let viewport = max(boundsHeight, 260)
        let extra = max(viewport * 0.65, 220) + max(bottomInset, 0)
        let lowest = max(lowestStrokeY, 0)
        return max(viewport, lowest > 0 ? lowest + extra : viewport + max(bottomInset, 0))
    }
}
