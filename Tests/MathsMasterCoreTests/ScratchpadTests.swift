import Foundation
import Testing
@testable import MathsMasterCore

@Suite struct ScratchpadTests {
    @Test func defaultsAllowBothApplePencilAndFinger() {
        let state = ScratchpadState()
        #expect(state.inputMode == .anyInput)
        #expect(state.allowsFingerDrawing)
        #expect(state.panMinimumTouches == 2)
        #expect(state.tool == .pen)
        #expect(state.colour == .ink)
        #expect(state.width == .medium)
        #expect(state.activeStrokeWidth == ScratchpadWidth.medium.points)
    }

    @Test func togglingInputModeUpdatesFingerPolicyAndPanTouches() {
        var state = ScratchpadState()
        state.toggleInputMode()
        #expect(state.inputMode == .pencilOnly)
        #expect(!state.allowsFingerDrawing)
        #expect(state.panMinimumTouches == 1)

        state.toggleInputMode()
        #expect(state.inputMode == .anyInput)
        #expect(state.allowsFingerDrawing)
        #expect(state.panMinimumTouches == 2)
    }

    @Test func selectingColourOrWidthFromEraserRestoresPreviousInkingTool() {
        var state = ScratchpadState()
        state.selectTool(.highlighter)
        #expect(state.activeStrokeWidth == ScratchpadWidth.medium.highlighterPoints)

        state.selectTool(.eraser)
        #expect(state.tool == .eraser)

        state.selectColour(.blue)
        #expect(state.tool == .highlighter)
        #expect(state.colour == .blue)

        state.selectTool(.eraser)
        state.selectWidth(.bold)
        #expect(state.tool == .highlighter)
        #expect(state.width == .bold)
    }

    @Test func applePencilDoubleTapSwitchesBetweenEraserAndInkingTool() {
        var state = ScratchpadState()
        state.selectTool(.pen)

        state.handlePencilDoubleTap(.switchEraser)
        #expect(state.tool == .eraser)

        state.handlePencilDoubleTap(.switchEraser)
        #expect(state.tool == .pen)

        state.handlePencilDoubleTap(.ignore)
        #expect(state.tool == .pen)

        state.selectTool(.highlighter)
        state.handlePencilDoubleTap(.switchPrevious)
        #expect(state.tool == .pen)

        state.handlePencilDoubleTap(.switchPrevious)
        #expect(state.tool == .highlighter)
    }

    @Test func requiredContentHeightIsNeverZeroAndExpandsBelowStrokes() {
        let empty = ScratchpadState.requiredContentHeight(boundsHeight: 0, lowestStrokeY: 0, bottomInset: 100)
        #expect(empty >= 260)

        let screen = ScratchpadState.requiredContentHeight(boundsHeight: 600, lowestStrokeY: 0, bottomInset: 100)
        #expect(screen >= 700)

        let grown = ScratchpadState.requiredContentHeight(boundsHeight: 600, lowestStrokeY: 900, bottomInset: 120)
        #expect(grown > 900 + 300)
    }
}
