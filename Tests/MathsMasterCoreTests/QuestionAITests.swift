import Foundation
import Testing
@testable import MathsMasterCore

struct QuestionAITests {
    private static func utcDate(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: 1_760_000_000 + seconds)
    }

    // MARK: 1. Unified QuestionStorageKey Parity

    @Test func storageKeyParityAcrossTriposBankAndSheets() {
        let docA = UUID()
        let docB = UUID()

        // Tripos Bank question: identical rawKey & serverThreadID regardless of DocumentManifest UUID.
        let keyFromCourseBank = QuestionStorageKey.resolve(
            documentID: docA,
            questionNumber: 11,
            triposQuestionID: "IB-2024-P1-Q11E"
        )
        let keyFromPastPapers = QuestionStorageKey.resolve(
            documentID: docB,
            questionNumber: 11,
            triposQuestionID: "IB-2024-P1-Q11E"
        )
        #expect(keyFromCourseBank == keyFromPastPapers)
        #expect(keyFromCourseBank.rawKey == "ib-2024-p1-q11e")
        #expect(keyFromCourseBank.serverThreadID == "qchat-ib-2024-p1-q11e")
        #expect(keyFromCourseBank.triposQuestionID == "IB-2024-P1-Q11E")

        // Example Sheet / imported Course Past Paper: keyed by documentID + q<N>.
        let sheetKey = QuestionStorageKey.resolve(
            documentID: docA,
            questionNumber: 4,
            triposQuestionID: nil
        )
        #expect(sheetKey.rawKey == "q4")
        #expect(sheetKey.serverThreadID == "qchat-\(docA.uuidString.lowercased())-q4")
        #expect(sheetKey.triposQuestionID == nil)
    }

    // MARK: 2. Strict Timed Exam Guard (ExamPracticeAIPolicy)

    @Test func examPracticeAIPolicyEnforcesTimedExamLock() {
        // Example Sheets are always allowed.
        #expect(ExamPracticeAIPolicy.isAllowed(
            kind: .exampleSheet, isFullMockMode: false, mockCompleted: false, mockTimerRunning: false, examTimerRunning: false
        ))

        // Untimed Past Paper / Tripos Question Bank is allowed.
        #expect(ExamPracticeAIPolicy.isAllowed(
            kind: .pastPaper, isFullMockMode: false, mockCompleted: false, mockTimerRunning: false, examTimerRunning: false
        ))

        // Active unsubmitted Full Mock (even when paused before pressing Play) is locked.
        #expect(ExamPracticeAIPolicy.lockReason(
            kind: .pastPaper, isFullMockMode: true, mockCompleted: false, mockTimerRunning: false, examTimerRunning: false
        ) == .activeFullMock)
        #expect(!ExamPracticeAIPolicy.isAllowed(
            kind: .pastPaper, isFullMockMode: true, mockCompleted: false, mockTimerRunning: true, examTimerRunning: false
        ))

        // Completed / submitted Full Mock unlocks immediately in place.
        #expect(ExamPracticeAIPolicy.isAllowed(
            kind: .pastPaper, isFullMockMode: true, mockCompleted: true, mockTimerRunning: false, examTimerRunning: false
        ))

        // Re-sat Full Mock (timer running again) re-engages lock.
        #expect(ExamPracticeAIPolicy.lockReason(
            kind: .pastPaper, isFullMockMode: true, mockCompleted: true, mockTimerRunning: true, examTimerRunning: false
        ) == .activeFullMock)

        // Per-question timed practice running locks; pausing/stopping unlocks.
        #expect(ExamPracticeAIPolicy.lockReason(
            kind: .pastPaper, isFullMockMode: false, mockCompleted: false, mockTimerRunning: false, examTimerRunning: true
        ) == .activeTimedQuestion)
        #expect(ExamPracticeAIPolicy.isAllowed(
            kind: .pastPaper, isFullMockMode: false, mockCompleted: false, mockTimerRunning: false, examTimerRunning: false
        ))
    }

    // MARK: 3. QuestionTheoryDeck Conflict Merge & Clear Marker

    @Test func theoryDeckMergeRespectsGenerationAndTombstones() throws {
        let docID = UUID()
        let cardA = QuestionTheoryCard(id: UUID(), front: "Card A", back: "Back A", updatedAt: Self.utcDate(10))
        let cardB = QuestionTheoryCard(id: UUID(), front: "Card B", back: "Back B", updatedAt: Self.utcDate(10))

        // Same generation: tombstone on device B must not be resurrected by device A.
        var deckA = QuestionTheoryDeck(
            documentID: docID, questionNumber: 1, storageKey: "q1", generation: 1,
            summary: "Summary A", cards: [cardA, cardB], updatedAt: Self.utcDate(20)
        )
        var deletedB = cardB
        deletedB.deletedAt = Self.utcDate(30)
        deletedB.updatedAt = Self.utcDate(30)
        let deckB = QuestionTheoryDeck(
            documentID: docID, questionNumber: 1, storageKey: "q1", generation: 1,
            summary: "Summary B", cards: [cardA, deletedB], updatedAt: Self.utcDate(30)
        )

        let mergedSameGen = QuestionTheoryDeck.merge(deckA, deckB)
        #expect(mergedSameGen.activeCards.count == 1)
        #expect(mergedSameGen.activeCards.first?.id == cardA.id)

        // Higher generation (Regenerate / Delete Deck) wins outright.
        let cardC = QuestionTheoryCard(id: UUID(), front: "Fresh C", back: "Back C", updatedAt: Self.utcDate(40))
        let regenerated = QuestionTheoryDeck(
            documentID: docID, questionNumber: 1, storageKey: "q1", generation: 2,
            summary: "Regenerated", cards: [cardC], updatedAt: Self.utcDate(40)
        )
        deckA.updatedAt = Self.utcDate(50) // even if older gen has slightly later clock skew
        let mergedHigherGen = QuestionTheoryDeck.merge(deckA, regenerated)
        #expect(mergedHigherGen.generation == 2)
        #expect(mergedHigherGen.activeCards.map(\.id) == [cardC.id])

        // QuestionThreadClearMarker Codable round-trip.
        let marker = QuestionThreadClearMarker(rawKey: "ib-2024-p1-q11e", clearedAt: Self.utcDate(100))
        let data = try JSONCoding.encode(marker, pretty: false)
        let decoded = try JSONCoding.decode(QuestionThreadClearMarker.self, from: data)
        #expect(decoded == marker)
    }

    // MARK: 4. Responsive QuestionAILayout Solver

    @Test func layoutSolverMaintainsReadableWidthsAcrossOrientations() {
        // Landscape 1194x834 with side question + AI pane: 3-column layout, canvas >= 340, AI >= 290.
        let landscape3Col = QuestionAILayout.solve(.init(
            totalWidth: 1194, totalHeight: 834,
            showQuestionImage: true, prefersSideQuestion: true, questionSideFraction: 0.34,
            showReference: false, referenceFraction: 0.4,
            showAI: true, aiSideFraction: 0.38, aiBottomFraction: 0.42
        ))
        #expect(landscape3Col.dockMode == .trailing)
        #expect(landscape3Col.showsQuestionOnSide == true)
        #expect(landscape3Col.canvasWidth >= 340)
        #expect(landscape3Col.aiWidth >= 290)
        #expect(landscape3Col.questionSideWidth >= 240)

        // Portrait 820x1180 with prefersSideQuestion + AI: promotes question to top so canvas stays >= 300.
        let portrait = QuestionAILayout.solve(.init(
            totalWidth: 820, totalHeight: 1180,
            showQuestionImage: true, prefersSideQuestion: true, questionSideFraction: 0.34,
            showReference: false, referenceFraction: 0.4,
            showAI: true, aiSideFraction: 0.38, aiBottomFraction: 0.42
        ))
        #expect(portrait.dockMode == .trailing)
        #expect(portrait.showsQuestionOnSide == false)
        #expect(portrait.canvasWidth >= 300)
        #expect(portrait.aiWidth >= 290)

        // Reference + AI at 820 pt (< 920 pt): docks AI on bottom.
        let refNarrow = QuestionAILayout.solve(.init(
            totalWidth: 820, totalHeight: 1180,
            showQuestionImage: true, prefersSideQuestion: false, questionSideFraction: 0.34,
            showReference: true, referenceFraction: 0.4,
            showAI: true, aiSideFraction: 0.38, aiBottomFraction: 0.42
        ))
        #expect(refNarrow.dockMode == .bottom)
        #expect(refNarrow.aiHeight >= 200)

        // Compact multitasking (< 700 pt): bottom dock.
        let compact = QuestionAILayout.solve(.init(
            totalWidth: 500, totalHeight: 900,
            showQuestionImage: true, prefersSideQuestion: false, questionSideFraction: 0.34,
            showReference: false, referenceFraction: 0.4,
            showAI: true, aiSideFraction: 0.38, aiBottomFraction: 0.42
        ))
        #expect(compact.dockMode == .bottom)
    }

    // MARK: 5. BackupRules for theory/ Conflict Copies

    @Test func backupRulesHandlesQuestionTheoryDir() {
        #expect(BackupRules.shouldUpload("Past papers/Part IB/Part_IB_2024_Paper_1.sheet/theory/ib-2024-p1-q11e.json"))
        #expect(BackupRules.isConflictCopy("Past papers/Part IB/Part_IB_2024_Paper_1.sheet/theory/ib-2024-p1-q11e 2.json"))
        #expect(!BackupRules.shouldUpload("Past papers/Part IB/Part_IB_2024_Paper_1.sheet/theory/ib-2024-p1-q11e 2.json"))
        #expect(BackupRules.shouldUpload("Courses/Analysis II/Example sheets/Sheet 1.sheet/threads/q4.cleared.json"))
    }

    // MARK: 6. MockVPSServer Question AI Chat SSE & Gap Theory Synthesis

    @Test func mockVPSServerQuestionChatSSERoundTripAndGapTheory() async throws {
        let server = MockVPSServer(token: "tok")
        server.questionChatTheoryCards = [
            VPSGeneratedTheoryCard(front: "State Heine-Borel", back: "Closed and bounded in R^n iff compact.", label: "Theorem", tags: ["analysis"])
        ]
        let client = VPSClient(
            configuration: VPSConfiguration(baseURL: URL(string: "https://mock.local")!, token: "tok"),
            transport: MockVPSTransport(server: server)
        )

        let req = VPSQuestionChatRequest(
            courseName: "Analysis II",
            documentKind: "pastPaper",
            documentTitle: "Part IB 2024 · Paper 1",
            filename: "Part_IB_2024_Paper_1.pdf",
            questionNumber: 11,
            questionLabel: "Q11E",
            triposQuestionId: "IB-2024-P1-Q11E",
            message: "Small nudge on next step",
            workingStatus: "blank"
        )

        var sawRun = false
        var sawDelta = false
        var doneEntry: VPSQuestionChatEntry?
        for try await ev in client.sendQuestionChatMessage(threadId: "qchat-ib-2024-p1-q11e", req) {
            switch ev {
            case .run: sawRun = true
            case .delta: sawDelta = true
            case .done(let entry): doneEntry = entry
            case .status, .error: break
            }
        }
        #expect(sawRun)
        #expect(sawDelta)
        #expect(doneEntry != nil)
        #expect(doneEntry?.theoryCards?.count == 1)

        let fetched = try await client.questionChatThread(id: "qchat-ib-2024-p1-q11e")
        #expect(fetched.messages.count == 2)

        try await client.deleteQuestionChatThread(id: "qchat-ib-2024-p1-q11e")

        // Gap theory cards synthesis
        let theory = try await client.sheetTheoryCards(
            filename: "Sheet 1.pdf",
            questionNumber: 1,
            questionText: "Prove convergence.",
            pages: [],
            cards: [],
            generateMissingCards: true
        )
        #expect((theory.generatedCards?.count ?? 0) == 1)
    }
}
