import Foundation
import Testing
@testable import MathsMasterCore

@Suite struct TriposBankTests {
    // MARK: Decoding `tripos-bank.json` (Phase 2A flat schema & nested schema)

    @Test func decodesPhase2AFlatTriposBankSchema() throws {
        let json = #"""
        {
          "schemaVersion": 1,
          "generatedAt": "2026-12-11T11:27:30.181Z",
          "source": "https://www.maths.cam.ac.uk/undergrad/pastpapers/",
          "years": [2024, 2025],
          "latestYear": 2025,
          "mockLockedYears": [2025],
          "paperCount": 2,
          "questionCount": 3,
          "papers": [
            {
              "id": "IB-2024-P1",
              "year": 2024,
              "part": "IB",
              "paper": "Paper 1",
              "paperNumber": 1,
              "pdfPath": "Part IB/Part_IB_2024_Paper_1.pdf",
              "pageCount": 8,
              "questionCount": 2,
              "mockLocked": false
            },
            {
              "id": "IB-2025-P1",
              "year": 2025,
              "part": "IB",
              "paper": "Paper 1",
              "paperNumber": 1,
              "pdfPath": "Part IB/Part_IB_2025_Paper_1.pdf",
              "pageCount": 9,
              "questionCount": 1,
              "mockLocked": true
            }
          ],
          "questions": [
            {
              "id": "IB-2024-P1-Q1A",
              "year": 2024,
              "part": "IB",
              "paper": "Paper 1",
              "paperNumber": 1,
              "section": "Section I",
              "questionType": "Short",
              "questionNumber": 1,
              "questionLabel": "1A",
              "rawCourseTitle": "Linear Algebra",
              "course": "Linear Algebra",
              "courses": ["Linear Algebra"],
              "pageStart": 2,
              "pageEnd": 2,
              "snippet": "Let V be a finite-dimensional vector space...",
              "pdfPath": "Part IB/Part_IB_2024_Paper_1.pdf",
              "mockLocked": false
            },
            {
              "id": "IB-2024-P1-Q11E",
              "year": 2024,
              "part": "IB",
              "paper": "Paper 1",
              "paperNumber": 1,
              "section": "Section II",
              "questionType": "Long",
              "questionNumber": 11,
              "questionLabel": "11E",
              "rawCourseTitle": "Analysis and Topology",
              "course": "Analysis and Topology",
              "courses": ["Analysis and Topology"],
              "pageStart": 5,
              "pageEnd": 6,
              "snippet": "Prove that every compact subset of a Hausdorff space is closed.",
              "pdfPath": "Part IB/Part_IB_2024_Paper_1.pdf",
              "mockLocked": false
            },
            {
              "id": "IB-2025-P1-Q2B",
              "year": 2025,
              "part": "IB",
              "paper": "Paper 1",
              "paperNumber": 1,
              "section": "Section I",
              "questionType": "Short",
              "questionNumber": 2,
              "questionLabel": "2B",
              "rawCourseTitle": "Linear Algebra",
              "course": "Linear Algebra",
              "courses": ["Linear Algebra"],
              "pageStart": 3,
              "pageEnd": 3,
              "snippet": "State and prove the rank-nullity theorem.",
              "pdfPath": "Part IB/Part_IB_2025_Paper_1.pdf",
              "mockLocked": true
            }
          ]
        }
        """#

        let bank = try JSONCoding.decode(TriposBankFile.self, from: Data(json.utf8))
        #expect(bank.schemaVersion == 1)
        #expect(bank.papers.count == 2)
        // Newest year first
        #expect(bank.papers[0].id == "IB-2025-P1")
        #expect(bank.papers[0].mockLocked == true)
        #expect(bank.papers[0].questions.count == 1)
        #expect(bank.papers[0].libraryRelativePath == "Past papers/Part IB/Part_IB_2025_Paper_1.pdf")

        #expect(bank.papers[1].id == "IB-2024-P1")
        #expect(bank.papers[1].mockLocked == false)
        #expect(bank.papers[1].questions.count == 2)
        let q1 = bank.papers[1].questions[0]
        #expect(q1.number == "1A")
        #expect(q1.questionNumber == 1)
        #expect(q1.section == .sectionI)
        #expect(q1.pageStart == 2)
        #expect(q1.pageStartZeroBased == 1)
        #expect(q1.courseName == "Linear Algebra")

        let q11 = bank.papers[1].questions[1]
        #expect(q11.number == "11E")
        #expect(q11.questionNumber == 11)
        #expect(q11.section == .sectionII)
        #expect(q11.pageStart == 5)
        #expect(q11.pageEnd == 6)
        // Catalogue alias match: "Analysis and Topology" matches "Analysis II"
        #expect(q11.matchesCourse(name: "Analysis II", part: .partIB))
    }

    @Test func decodesNestedSchemaAndDefaults2025Locked() throws {
        let json = #"""
        {
          "papers": [
            {
              "id": "IA-2025-P2",
              "year": 2025,
              "part": "IA",
              "paper": "Paper 2",
              "relativePath": "Part IA/Part_IA_2025_Paper_2.pdf",
              "questions": [
                {
                  "id": "IA-2025-P2-Q3",
                  "number": "3",
                  "section": "sectionI",
                  "courseName": "Differential Equations",
                  "pageStart": 2,
                  "pageEnd": 2
                }
              ]
            },
            {
              "id": "IA-2023-P2",
              "year": 2023,
              "part": "IA",
              "paper": "Paper 2",
              "relativePath": "Part IA/Part_IA_2023_Paper_2.pdf",
              "questions": [
                {
                  "id": "IA-2023-P2-Q10",
                  "number": "10",
                  "section": "sectionII",
                  "courseName": "Differential Equations",
                  "pageStart": 4,
                  "pageEnd": 5
                }
              ]
            }
          ]
        }
        """#

        let bank = try JSONCoding.decode(TriposBankFile.self, from: Data(json.utf8))
        #expect(bank.papers.count == 2)
        let p2025 = try #require(bank.papers.first { $0.year == 2025 })
        let p2023 = try #require(bank.papers.first { $0.year == 2023 })
        #expect(p2025.mockLocked == true)
        #expect(p2023.mockLocked == false)
        #expect(p2025.questions.first?.paperID == "IA-2025-P2")
        #expect(p2025.questions.first?.section == .sectionI)
        #expect(p2023.questions.first?.section == .sectionII)
    }

    // MARK: Mock Lock hiding 2025 from course bank & user state persistence

    @Test func mockLockHides2025FromCourseBankUntilUnlocked() throws {
        let q2024 = TriposQuestion(
            id: "IB-2024-P1-Q1A", paperID: "IB-2024-P1", year: 2024, part: "IB",
            paper: "Paper 1", paperNumber: 1, number: "1A", questionNumber: 1,
            section: .sectionI, courseName: "Linear Algebra", pageStart: 2, pageEnd: 2,
            snippet: "Eigenvalues"
        )
        let q2024Long = TriposQuestion(
            id: "IB-2024-P1-Q10A", paperID: "IB-2024-P1", year: 2024, part: "IB",
            paper: "Paper 1", paperNumber: 1, number: "10A", questionNumber: 10,
            section: .sectionII, courseName: "Linear Algebra", pageStart: 5, pageEnd: 5,
            snippet: "Jordan normal form"
        )
        let q2025 = TriposQuestion(
            id: "IB-2025-P1-Q1B", paperID: "IB-2025-P1", year: 2025, part: "IB",
            paper: "Paper 1", paperNumber: 1, number: "1B", questionNumber: 1,
            section: .sectionI, courseName: "Linear Algebra", pageStart: 2, pageEnd: 2,
            snippet: "Dual spaces"
        )
        let papers = [
            TriposPaper(id: "IB-2025-P1", year: 2025, part: "IB", paper: "Paper 1", relativePath: "Part IB/2025_P1.pdf", mockLocked: true, questions: [q2025]),
            TriposPaper(id: "IB-2024-P1", year: 2024, part: "IB", paper: "Paper 1", relativePath: "Part IB/2024_P1.pdf", mockLocked: false, questions: [q2024, q2024Long]),
        ]

        var state = TriposBankState()
        let courseFilter = TriposBankFilter(courseName: "Linear Algebra", coursePart: .partIB, excludeMockLocked: true)

        // 2025 is locked by default → hidden from Course Question Bank!
        let initial = courseFilter.filter(papers: papers, state: state)
        #expect(initial.map(\.id) == ["IB-2024-P1-Q1A", "IB-2024-P1-Q10A"])
        #expect(TriposBankFilter.hiddenMockLockedCount(papers: papers, state: state, courseName: "Linear Algebra", coursePart: .partIB) == 1)
        #expect(state.lockedPapersNote(in: papers) == "2025 papers locked for Full Mock practice")

        // Filter by Section II only
        var longOnly = courseFilter
        longOnly.section = .sectionII
        #expect(longOnly.filter(papers: papers, state: state).map(\.id) == ["IB-2024-P1-Q10A"])

        // Unlocking 2025 in state reveals 2025 questions even though `paper.mockLocked` in tripos-bank.json stays true.
        state.setMockLocked(false, for: "IB-2025-P1")
        #expect(!state.isMockLocked(papers[0]))
        let unlocked = courseFilter.filter(papers: papers, state: state)
        #expect(unlocked.count == 3)
        #expect(unlocked.contains { $0.id == "IB-2025-P1-Q1B" })
        #expect(state.lockedPapersNote(in: papers) == nil)

        // Locking 2024 hides 2024 from browsing
        state.setMockLocked(true, for: "IB-2024-P1")
        let only2025 = courseFilter.filter(papers: papers, state: state)
        #expect(only2025.map(\.id) == ["IB-2025-P1-Q1B"])
        #expect(state.lockedPapersNote(in: papers) == "2024 papers locked for Full Mock practice")
    }

    @Test func courseMatchingSeparatesPartIBAndPartIINumericalAnalysis() {
        let ibQ = TriposQuestion(
            id: "IB-2024-P4-Q3", paperID: "IB-2024-P4", year: 2024, part: "IB",
            paper: "Paper 4", number: "3", section: .sectionI,
            courseName: "Numerical Analysis", pageStart: 2
        )
        let iiQ = TriposQuestion(
            id: "II-2024-P4-Q14", paperID: "II-2024-P4", year: 2024, part: "II",
            paper: "Paper 4", number: "14", section: .sectionII,
            courseName: "Numerical Analysis (Part II)", pageStart: 7
        )

        #expect(ibQ.matchesCourse(name: "Numerical Analysis", part: .partIB))
        #expect(!ibQ.matchesCourse(name: "Numerical Analysis (Part II)", part: .partII))
        #expect(iiQ.matchesCourse(name: "Numerical Analysis (Part II)", part: .partII))
        #expect(!iiQ.matchesCourse(name: "Numerical Analysis", part: .partIB))
    }

    // MARK: Unattempted-question tracking, grades, state persistence & conflict merge

    @Test func tracksUnattemptedQuestionsFullMockCompletionAndConflictMerge() throws {
        let q1 = TriposQuestion(id: "IB-2024-P2-Q1", paperID: "IB-2024-P2", year: 2024, part: "IB", paper: "Paper 2", number: "1", section: .sectionI, courseName: "Methods", pageStart: 2)
        let q2 = TriposQuestion(id: "IB-2024-P2-Q2", paperID: "IB-2024-P2", year: 2024, part: "IB", paper: "Paper 2", number: "2", section: .sectionI, courseName: "Methods", pageStart: 2)
        let q3 = TriposQuestion(id: "IB-2024-P2-Q11", paperID: "IB-2024-P2", year: 2024, part: "IB", paper: "Paper 2", number: "11", section: .sectionII, courseName: "Quantum Mechanics", pageStart: 5)
        let paper = TriposPaper(id: "IB-2024-P2", year: 2024, part: "IB", paper: "Paper 2", relativePath: "Part IB/2024_P2.pdf", mockLocked: true, questions: [q1, q2, q3])

        var state = TriposBankState()
        #expect(state.unattemptedQuestions(in: paper).count == 3)

        // Student sits full mock, answers Q1 (α) and Q2 (stuck), skips Q3.
        state.updateQuestion(q1.id, grade: .some(.alpha), elapsedSeconds: 900)
        state.updateQuestion(q2.id, grade: .some(.stuck), elapsedSeconds: 600)
        state.markMockCompleted(paperID: paper.id, elapsedSeconds: 10_200, unlockPaper: true)

        #expect(state.isMockCompleted(paper.id))
        #expect(!state.isMockLocked(paper))
        #expect(state.unattemptedQuestions(in: paper).map(\.id) == [q3.id])
        #expect(state.gradeSummary(for: paper) == "1α · 1 stuck")

        // Filter by attempt status
        let unattempted = TriposBankFilter(attemptStatus: .unattempted).filter(papers: [paper], state: state)
        #expect(unattempted.map(\.id) == [q3.id])
        let alphas = TriposBankFilter(attemptStatus: .alpha).filter(papers: [paper], state: state)
        #expect(alphas.map(\.id) == [q1.id])
        let stucks = TriposBankFilter(attemptStatus: .stuck).filter(papers: [paper], state: state)
        #expect(stucks.map(\.id) == [q2.id])

        // JSON round-trip
        let encoded = try JSONCoding.encode(state)
        let decoded = try JSONCoding.decode(TriposBankState.self, from: encoded)
        #expect(decoded.completedMockPaperIDs == state.completedMockPaperIDs)
        #expect(decoded.unlockedPaperIDs == state.unlockedPaperIDs)
        #expect(decoded.progress(for: q1.id).grade == .alpha)
        #expect(decoded.progress(for: q1.id).elapsedSeconds == 900)

        // Conflict copy merge preserves progress from both devices
        var otherDevice = TriposBankState(updatedAt: state.updatedAt.addingTimeInterval(60))
        otherDevice.updateQuestion(q3.id, grade: .some(.beta), elapsedSeconds: 1200)
        let merged = TriposBankState.merge(state, otherDevice)
        #expect(merged.progress(for: q1.id).grade == .alpha)
        #expect(merged.progress(for: q3.id).grade == .beta)
        #expect(merged.unattemptedQuestions(in: paper).isEmpty)

        // BackupRules recognizes iCloud conflict copies of tripos-bank-state.json
        #expect(BackupRules.shouldUpload("Past papers/tripos-bank-state.json"))
        #expect(BackupRules.isConflictCopy("Past papers/tripos-bank-state (1).json"))
        #expect(!BackupRules.shouldUpload("Past papers/tripos-bank-state (1).json"))
    }

    // MARK: VPSClient Socratic Hints & Prepare Solutions

    @Test func vpsClientSocraticHintAndPrepareSolutionsRoundTrip() async throws {
        let server = MockVPSServer(token: "mm_hint_token")
        let client = VPSClient(
            configuration: VPSConfiguration(baseURL: URL(string: "https://vps.example")!, token: "mm_hint_token"),
            transport: MockVPSTransport(server: server)
        )

        // 1. Status advertises solutionsCache & socraticHints
        let status = try await client.status()
        #expect(status.solutionsCache == true)
        #expect(status.socraticHints == true)

        // 2. Initially solutions-status reports missing
        let initialStatus = try await client.sheetSolutionsStatus(filename: "V+M ES1.pdf", sheetHash: "abcdef1234567890")
        #expect(!initialStatus.ready)
        #expect(initialStatus.status == "missing")

        // 3. Request Level 1 Socratic Hint with handwritten working PNG & student message
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let page = VPSSheetTheoryPage(pageIndex: 0, jpegData: Data([0xFF, 0xD8, 0xFF]))
        let hint1 = try await client.requestSocraticHint(
            filename: "V+M ES1.pdf",
            questionNumber: 3,
            hintLevel: 1,
            questionPages: [page],
            attemptImage: fakePNG,
            questionText: "Show that det(AB) = det(A)det(B).",
            studentMessage: "I tried splitting into elementary matrices.",
            sheetHash: "abcdef1234567890",
            courseId: "c-vm"
        )
        #expect(hint1.hintLevel == 1)
        #expect(!hint1.hint.isEmpty)
        #expect(hint1.referencedCachedSolution == false)
        #expect(server.lastHintRequest?.questionNumber == 3)
        #expect(server.lastHintRequest?.attemptImage == fakePNG.base64EncodedString())
        #expect(server.lastHintRequest?.studentMessage == "I tried splitting into elementary matrices.")
        #expect(server.lastHintRequest?.sheetHash == "abcdef1234567890")

        // 4. Queue prepare-solutions in background (202 queued)
        let prep = try await client.prepareSheetSolutions(
            filename: "V+M ES1.pdf",
            pages: [page],
            sheetHash: "abcdef1234567890",
            courseId: "c-vm",
            questionNumbers: [1, 2, 3]
        )
        #expect(prep.status == "queued")
        #expect(prep.cached == false)
        #expect(prep.jobId != nil)
        #expect(server.lastPrepareSolutionsRequest?.questionNumbers == [1, 2, 3])

        // 5. Status now reports ready, and subsequent hint uses cached solution reference
        let readyStatus = try await client.sheetSolutionsStatus(filename: "V+M ES1.pdf", sheetHash: "abcdef1234567890")
        #expect(readyStatus.isReady)
        #expect(readyStatus.questionCount == 3)
        #expect(readyStatus.questions.count == 3)

        let prepAgain = try await client.prepareSheetSolutions(
            filename: "V+M ES1.pdf",
            pages: [page],
            sheetHash: "abcdef1234567890"
        )
        #expect(prepAgain.cached == true)
        #expect(prepAgain.isReady)

        let hint2 = try await client.requestSocraticHint(
            filename: "V+M ES1.pdf",
            questionNumber: 3,
            hintLevel: 2,
            questionPages: [page],
            sheetHash: "abcdef1234567890"
        )
        #expect(hint2.hintLevel == 2)
        #expect(hint2.referencedCachedSolution == true)
    }

    @Test func socraticHintLevelMetadataAndTolerantDecoding() throws {
        #expect(SocraticHintLevel.allCases.map(\.rawValue) == [1, 2, 3])
        #expect(SocraticHintLevel.gentleNudge.title.contains("Gentle nudge"))
        #expect(SocraticHintLevel.deeperClue.title.contains("Deeper clue"))
        #expect(SocraticHintLevel.nextMilestone.title.contains("Next milestone"))

        // Minimal / partial server payloads decode cleanly without crashing
        let partialHint = try JSONCoding.decode(VPSSocraticHintResponse.self, from: Data(#"{"hint": "Check the kernel."}"#.utf8))
        #expect(partialHint.hint == "Check the kernel.")
        #expect(partialHint.hintLevel == 1)
        #expect(partialHint.referencedCachedSolution == nil)

        let partialStatus = try JSONCoding.decode(VPSSolutionsStatusResponse.self, from: Data(#"{"ready": false}"#.utf8))
        #expect(!partialStatus.isReady)
        #expect(partialStatus.status == "missing")
        #expect(partialStatus.questions.isEmpty)
    }
}
