import Foundation

/// Reason why Question AI & Theory Cards are locked during timed exam practice.
enum ExamAILockReason: String, Equatable, Sendable {
    /// Active unsubmitted 3-hour Full Mock (`Sit Full Mock (3h)` before `Finish Mock`, or re-sat mock with running clock).
    case activeFullMock
    /// Single-question timed exam practice clock is actively running on a Past Paper.
    case activeTimedQuestion
}

/// Pure policy engine enforcing authentic timed exam conditions:
/// - Always allowed on Example Sheets.
/// - Allowed on Past Papers / Tripos Question Bank when untimed OR once a Full Mock is finished/submitted.
/// - Strictly locked during active/unsubmitted Full Mocks or while the per-question exam clock is running.
enum ExamPracticeAIPolicy {
    static func lockReason(
        kind: DocumentKind,
        isFullMockMode: Bool,
        mockCompleted: Bool,
        mockTimerRunning: Bool,
        examTimerRunning: Bool
    ) -> ExamAILockReason? {
        guard kind == .pastPaper else { return nil }
        if isFullMockMode && (!mockCompleted || mockTimerRunning) {
            return .activeFullMock
        }
        if examTimerRunning {
            return .activeTimedQuestion
        }
        return nil
    }

    static func isAllowed(
        kind: DocumentKind,
        isFullMockMode: Bool,
        mockCompleted: Bool,
        mockTimerRunning: Bool,
        examTimerRunning: Bool
    ) -> Bool {
        lockReason(
            kind: kind,
            isFullMockMode: isFullMockMode,
            mockCompleted: mockCompleted,
            mockTimerRunning: mockTimerRunning,
            examTimerRunning: examTimerRunning
        ) == nil
    }
}

/// Pure responsive geometry solver for docking `QuestionAIPane` alongside `InkCanvasView`,
/// `QuestionImageArea` (`.top` vs `.side`), and `ReferencePane` without crushing the writing canvas.
enum QuestionAILayout {
    static let defaultSideFraction: Double = 0.38
    static let minSideFraction: Double = 0.26
    static let maxSideFraction: Double = 0.58
    static let tuckedSideFraction: Double = 0.27

    static let defaultBottomFraction: Double = 0.42
    static let minBottomFraction: Double = 0.25
    static let maxBottomFraction: Double = 0.62

    static let aiDividerWidth: Double = 24
    static let grabberWidth: Double = 6
    static let minAIPaneWidth: Double = 290
    static let minSideQuestionWidth: Double = 240
    static let minReferenceWidth: Double = 240

    enum DockMode: String, Equatable, Sendable {
        /// Side-by-side trailing split (`HStack`).
        case trailing
        /// Compact / narrow multitasking bottom split (`VStack`).
        case bottom
    }

    struct Input: Equatable, Sendable {
        var totalWidth: Double
        var totalHeight: Double
        var showQuestionImage: Bool
        var prefersSideQuestion: Bool
        var questionSideFraction: Double
        var showReference: Bool
        var referenceFraction: Double
        var showAI: Bool
        var aiSideFraction: Double
        var aiBottomFraction: Double
    }

    struct Result: Equatable, Sendable {
        var dockMode: DockMode
        /// True when the question crop stays in the leading side column (otherwise promoted to top band).
        var showsQuestionOnSide: Bool
        var questionSideWidth: Double
        var referenceWidth: Double
        var canvasWidth: Double
        var aiWidth: Double
        var aiHeight: Double
    }

    static func clampSideFraction(_ fraction: Double) -> Double {
        min(maxSideFraction, max(minSideFraction, fraction))
    }

    static func clampBottomFraction(_ fraction: Double) -> Double {
        min(maxBottomFraction, max(minBottomFraction, fraction))
    }

    static func minCanvasWidth(for totalWidth: Double) -> Double {
        totalWidth >= 980 ? 340 : 300
    }

    static func solve(_ input: Input) -> Result {
        let totalW = max(0, input.totalWidth)
        let totalH = max(0, input.totalHeight)
        let sideFrac = clampSideFraction(input.aiSideFraction)
        let bottomFrac = clampBottomFraction(input.aiBottomFraction)

        guard input.showAI else {
            let showSideQ = input.showQuestionImage && input.prefersSideQuestion
            let qW = showSideQ ? max(minSideQuestionWidth, totalW * input.questionSideFraction) : 0
            let refW = input.showReference ? max(minReferenceWidth, totalW * input.referenceFraction) : 0
            let dividers = (showSideQ ? grabberWidth : 0) + (input.showReference ? grabberWidth : 0)
            let canvasW = max(0, totalW - qW - refW - dividers)
            return Result(
                dockMode: .trailing,
                showsQuestionOnSide: showSideQ,
                questionSideWidth: qW,
                referenceWidth: refW,
                canvasWidth: canvasW,
                aiWidth: 0,
                aiHeight: 0
            )
        }

        // Compact multitasking width (< 700 pt): dock AI pane below the canvas.
        if totalW < 700 {
            let refW = input.showReference ? min(max(minReferenceWidth, totalW * input.referenceFraction), max(0, totalW * 0.45)) : 0
            let dividers = input.showReference ? grabberWidth : 0
            let aiH = max(180, totalH * bottomFrac)
            return Result(
                dockMode: .bottom,
                showsQuestionOnSide: false,
                questionSideWidth: 0,
                referenceWidth: refW,
                canvasWidth: max(0, totalW - refW - dividers),
                aiWidth: totalW,
                aiHeight: aiH
            )
        }

        // Reference + AI in 700..<920 pt: dock AI below [ReferencePane | InkCanvasView].
        if input.showReference && totalW < 920 {
            let refW = min(max(minReferenceWidth, totalW * input.referenceFraction), max(minReferenceWidth, totalW - 300 - grabberWidth))
            let aiH = max(200, totalH * bottomFrac)
            return Result(
                dockMode: .bottom,
                showsQuestionOnSide: false,
                questionSideWidth: 0,
                referenceWidth: refW,
                canvasWidth: max(0, totalW - refW - grabberWidth),
                aiWidth: totalW,
                aiHeight: aiH
            )
        }

        let minCanvas = minCanvasWidth(for: totalW)

        // 3-column [Side Question | Canvas | AI] when totalWidth >= 1020 and no ReferencePane.
        if input.showQuestionImage && input.prefersSideQuestion && !input.showReference && totalW >= 1020 {
            let available = totalW - grabberWidth - aiDividerWidth
            var qW = max(minSideQuestionWidth, totalW * input.questionSideFraction)
            var aiW = max(minAIPaneWidth, totalW * sideFrac)
            let maxSideCombined = max(minSideQuestionWidth + minAIPaneWidth, available - minCanvas)
            if qW + aiW > maxSideCombined {
                let excess = (qW + aiW) - maxSideCombined
                let qSlack = max(0, qW - minSideQuestionWidth)
                let aiSlack = max(0, aiW - minAIPaneWidth)
                let totalSlack = qSlack + aiSlack
                if totalSlack > 0 {
                    qW -= excess * (qSlack / totalSlack)
                    aiW -= excess * (aiSlack / totalSlack)
                } else {
                    qW = minSideQuestionWidth
                    aiW = minAIPaneWidth
                }
            }
            let canvasW = max(minCanvas, available - qW - aiW)
            return Result(
                dockMode: .trailing,
                showsQuestionOnSide: true,
                questionSideWidth: qW,
                referenceWidth: 0,
                canvasWidth: canvasW,
                aiWidth: aiW,
                aiHeight: totalH
            )
        }

        // 3-column [ReferencePane | Canvas | AI] when totalWidth >= 920 (question promoted to top if active).
        if input.showReference {
            let available = totalW - grabberWidth - aiDividerWidth
            var refW = max(minReferenceWidth, totalW * input.referenceFraction)
            var aiW = max(minAIPaneWidth, totalW * sideFrac)
            let maxCombined = max(minReferenceWidth + minAIPaneWidth, available - minCanvas)
            if refW + aiW > maxCombined {
                let excess = (refW + aiW) - maxCombined
                let refSlack = max(0, refW - minReferenceWidth)
                let aiSlack = max(0, aiW - minAIPaneWidth)
                let totalSlack = refSlack + aiSlack
                if totalSlack > 0 {
                    refW -= excess * (refSlack / totalSlack)
                    aiW -= excess * (aiSlack / totalSlack)
                } else {
                    refW = minReferenceWidth
                    aiW = minAIPaneWidth
                }
            }
            let canvasW = max(minCanvas, available - refW - aiW)
            return Result(
                dockMode: .trailing,
                showsQuestionOnSide: false,
                questionSideWidth: 0,
                referenceWidth: refW,
                canvasWidth: canvasW,
                aiWidth: aiW,
                aiHeight: totalH
            )
        }

        // Standard 2-column [Canvas | aiSplitDivider | QuestionAIPane] (question crop on top).
        let available = totalW - aiDividerWidth
        let maxAI = max(minAIPaneWidth, available - minCanvas)
        let aiW = min(maxAI, max(minAIPaneWidth, totalW * sideFrac))
        let canvasW = max(0, available - aiW)
        return Result(
            dockMode: .trailing,
            showsQuestionOnSide: false,
            questionSideWidth: 0,
            referenceWidth: 0,
            canvasWidth: canvasW,
            aiWidth: aiW,
            aiHeight: totalH
        )
    }
}
