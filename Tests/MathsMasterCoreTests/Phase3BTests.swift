import Foundation
import Testing
@testable import MathsMasterCore

// MARK: - 1. CoachingStore / CoachingProfile Deduplication, Resolution & Merge

@Suite struct Phase3BCoachingTests {
    private let courseLA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let courseAn = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

    @Test func weaknessDeduplicationNormalizesCaseHyphensAndUnderscores() {
        var profile = CoachingProfile()
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_010_000)

        let first = profile.recordDetectedWeaknesses([
            VPSDetectedWeakness(
                category: "missing_hypothesis",
                concept: "Rank-Nullity",
                summary: "Forgot finite-dimensionality"
            )
        ], courseID: courseLA, at: t1)

        #expect(first.count == 1)
        #expect(profile.weaknesses.count == 1)
        #expect(profile.weaknesses[0].count == 1)
        #expect(profile.weaknesses[0].status == .active)

        // Variant casing/punctuation in same course should deduplicate & increment count.
        let second = profile.recordDetectedWeaknesses([
            VPSDetectedWeakness(
                category: "Missing Hypothesis",
                concept: "rank nullity",
                summary: "Forgets to check finite-dimensionality before invoking rank-nullity theorem"
            )
        ], courseID: courseLA, at: t2)

        #expect(second.count == 1)
        #expect(profile.weaknesses.count == 1)
        #expect(profile.weaknesses[0].id == first[0].id)
        #expect(profile.weaknesses[0].count == 2)
        #expect(profile.weaknesses[0].firstSeenAt == t1)
        #expect(profile.weaknesses[0].lastSeenAt == t2)
        #expect(profile.weaknesses[0].summary.contains("invoking rank-nullity"))

        // Same concept in a DIFFERENT course stays separate.
        _ = profile.recordDetectedWeaknesses([
            VPSDetectedWeakness(category: "missing_hypothesis", concept: "Rank-Nullity", summary: "Other course")
        ], courseID: courseAn, at: t2)
        #expect(profile.weaknesses.count == 2)
    }

    @Test func blindPracticeEvaluationResolvesImprovesAndReopens() {
        var profile = CoachingProfile()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = Date(timeIntervalSince1970: 1_700_005_000)
        let t2 = Date(timeIntervalSince1970: 1_700_010_000)
        let t3 = Date(timeIntervalSince1970: 1_700_020_000)

        let created = profile.recordDetectedWeaknesses([
            VPSDetectedWeakness(category: "missing_hypothesis", concept: "Rank-nullity", summary: "Checks finite dim"),
            VPSDetectedWeakness(category: "quantifier_error", concept: "Uniform convergence", summary: "Swaps forall/exists"),
        ], courseID: courseLA, at: t0)
        let id1 = created[0].id
        let id2 = created[1].id

        // 1. Incorrect verdict MUST NOT resolve even if resolvedWeaknessIds mistakenly includes an ID.
        let badEval = VPSEvaluatePracticeResponse(
            verdict: "incorrect",
            feedbackMarkdown: "Check infinite-dimensional spaces.",
            resolvedWeaknessIds: [id1],
            newWeaknesses: []
        )
        profile.recordBlindPracticeEvaluation(
            courseID: courseLA,
            practiceId: "prac_1",
            questionMarkdown: "Let \\(T: V \\to W\\) be injective...",
            targetWeaknessIds: [id1],
            evaluation: badEval,
            at: t1
        )
        #expect(profile.weaknesses.first { $0.id == id1 }?.status == .active)
        #expect(profile.weaknesses.first { $0.id == id1 }?.practiceHistory.count == 1)
        #expect(profile.weaknesses.first { $0.id == id1 }?.practiceHistory.first?.resolved == false)

        // 2. minor_issues resolves id1 (in resolvedWeaknessIds) and marks id2 (not resolved) as improving,
        //    plus logs a newly observed weakness.
        let mixedEval = VPSEvaluatePracticeResponse(
            verdict: "minor_issues",
            feedbackMarkdown: "Nice counterexample; tighten the quantifier.",
            resolvedWeaknessIds: [id1],
            newWeaknesses: [
                VPSDetectedWeakness(category: "edge_case", concept: "Zero vector space", summary: "Missed dim = 0")
            ]
        )
        profile.recordBlindPracticeEvaluation(
            courseID: courseLA,
            practiceId: "prac_2",
            questionMarkdown: "Consider a sequence of linear operators...",
            targetWeaknessIds: [id1, id2],
            evaluation: mixedEval,
            at: t2
        )
        #expect(profile.weaknesses.first { $0.id == id1 }?.status == .resolved)
        #expect(profile.weaknesses.first { $0.id == id2 }?.status == .improving)
        #expect(profile.weaknesses.count == 3)
        #expect(profile.recentSnippets(for: courseLA).count == 2)
        #expect(profile.targetableWeaknesses(for: courseLA).map(\.id).contains(id1) == false)

        // 3. If the resolved weakness recurs in a later attempt check, it reopens to .active.
        _ = profile.recordDetectedWeaknesses([
            VPSDetectedWeakness(category: "missing_hypothesis", concept: "Rank-nullity", summary: "Forgot finite-dim again")
        ], courseID: courseLA, at: t3)
        let reopened = profile.weaknesses.first { $0.id == id1 }
        #expect(reopened?.status == .active)
        #expect(reopened?.count == 2)
    }

    @Test func coachingProfileMergeAndJSONRoundTrip() throws {
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_010_000)

        var a = CoachingProfile(updatedAt: t1)
        let wA = a.recordDetectedWeaknesses([
            VPSDetectedWeakness(category: "sign_error", concept: "Determinant", summary: "Dropped (-1)^{i+j}")
        ], courseID: courseLA, at: t1)

        var b = a
        b.setStatus(.resolved, for: wA[0].id, at: t2)
        _ = b.recordDetectedWeaknesses([
            VPSDetectedWeakness(category: "edge_case", concept: "Empty set", summary: "Assumed non-empty")
        ], courseID: courseAn, at: t2)

        let merged = CoachingProfile.merge(a, b)
        #expect(merged.weaknesses.count == 2)
        #expect(merged.weaknesses.first { $0.concept == "Determinant" }?.status == .resolved)

        let data = try JSONCoding.encode(merged)
        let decoded = try JSONCoding.decode(CoachingProfile.self, from: data)
        #expect(decoded.weaknesses.count == 2)
        #expect(decoded.weaknesses.first { $0.concept == "Empty set" }?.courseID == courseAn)
    }
}

// MARK: - 2. VPSClient Coaching & Outline Endpoints + Backward-Compatible Decoding

@Suite struct Phase3BVPSClientTests {
    private func makeClient(_ server: MockVPSServer) -> VPSClient {
        VPSClient(
            configuration: VPSConfiguration(baseURL: URL(string: "https://vps.example.test")!, token: server.token),
            transport: MockVPSTransport(server: server)
        )
    }

    @Test func blindPracticeAndEvaluateRoundTrip() async throws {
        let server = MockVPSServer()
        let client = makeClient(server)

        let status = try await client.status()
        #expect(status.coaching == true)
        #expect(status.docOutline == true)

        let w = VPSWeaknessIn(id: "w-1", category: "missing_hypothesis", concept: "Rank-nullity", summary: "Forgot finite dim", count: 3)
        let practice = try await client.generateBlindPractice(
            courseName: "Linear Algebra",
            weaknesses: [w],
            recentQuestionSnippets: ["Previous question"],
            difficulty: .triposRider
        )
        #expect(!practice.questionMarkdown.isEmpty)
        #expect(practice.targetWeaknessIds == ["w-1"])
        #expect(practice.hints.count == 3)
        #expect(!practice.hiddenTrapNote.isEmpty)

        let eval = try await client.evaluateBlindPractice(
            courseName: "Linear Algebra",
            questionMarkdown: practice.questionMarkdown,
            targetWeaknessIds: practice.targetWeaknessIds,
            hiddenTrapNote: practice.hiddenTrapNote,
            attemptImage: Data([0x89, 0x50, 0x4E, 0x47]),
            attemptText: "Take the right shift operator on R[x]."
        )
        #expect(eval.verdict == "correct")
        #expect(eval.resolvedWeaknessIds == ["w-1"])
        #expect(eval.newWeaknesses.isEmpty)
        #expect(server.requests.contains("POST /v1/coaching/blind-practice"))
        #expect(server.requests.contains("POST /v1/coaching/evaluate-practice"))
    }

    @Test func extractDocumentOutlineDecodesEntries() async throws {
        let server = MockVPSServer()
        let client = makeClient(server)

        let response = try await client.extractDocumentOutline(
            courseId: "c-la",
            relativePath: "Lecture notes/LA notes.pdf"
        )
        #expect(response.source == "bookmarks")
        #expect(response.pageCount == 24)
        #expect(response.entries.count == 3)
        #expect(response.entries[0] == DocumentOutlineEntry(title: "Lecture 1: Vector Spaces", page: 0, level: 0))
        #expect(response.entries[1].level == 1)
        #expect(server.requests.contains("POST /v1/docs/extract-outline"))
    }

    @Test func checkAttemptDecodesWithAndWithoutDetectedWeaknesses() throws {
        let legacyJSON = Data(#"{"verdict": "minor_issues", "summary": "Missing check.", "html": "<p>Missing check.</p>", "issues": []}"#.utf8)
        let legacy = try JSONCoding.decode(VPSCheckAttemptResult.self, from: legacyJSON)
        #expect(legacy.detectedWeaknesses == nil)
        #expect(AttemptMarking(result: legacy).detectedWeaknesses.isEmpty)

        let modernJSON = Data(#"""
        {
          "verdict": "minor_issues",
          "summary": "Check finite dimension.",
          "html": "<p>Check finite dimension.</p>",
          "issues": [],
          "detectedWeaknesses": [
            {"category": "missing_hypothesis", "concept": "Rank-nullity", "summary": "Assumed finite dim"}
          ]
        }
        """#.utf8)
        let modern = try JSONCoding.decode(VPSCheckAttemptResult.self, from: modernJSON)
        #expect(modern.detectedWeaknesses?.count == 1)
        #expect(AttemptMarking(result: modern).detectedWeaknesses.first?.concept == "Rank-nullity")
    }
}

// MARK: - 3. Unified Instant Search: LaTeX Normalization, Ranking, Filters & FTS5

@Suite struct Phase3BUnifiedSearchTests {
    private let courseLA = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    private let courseAnalysis = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!

    @Test func latexNormalizationMakesMathAndHTMLSearchable() {
        let normalized = UnifiedSearch.normalizeForSearch(
            "<b>Statement:</b> Cauchy\\(-\\)Schwarz inequality for \\(\\langle u, v \\rangle\\) in \\(\\mathbb{R}^n\\) with \\text{eigenvalue} \\(\\lambda\\)."
        )
        #expect(normalized.contains("cauchy"))
        #expect(normalized.contains("schwarz"))
        #expect(normalized.contains("eigenvalue"))
        #expect(normalized.contains("lambda"))
        #expect(normalized.contains("r"))
        #expect(!normalized.contains("<b>"))
        #expect(!normalized.contains("\\("))
    }

    @Test func unifiedSearchRanksTitleAboveBodyAndAppliesFiltersAndOutlineMatches() {
        let cardTitleMatch = Card.new(
            courseID: courseLA,
            front: "Definition of \\(\\text{eigenvalue}\\) and eigenvector",
            back: "A scalar \\(\\lambda\\) such that \\(Av = \\lambda v\\)."
        )
        let cardBodyMatch = Card.new(
            courseID: courseLA,
            front: "Spectral Theorem for real symmetric matrices",
            back: "Every real symmetric matrix has real <b>eigenvalue</b>s and an orthonormal eigenbasis."
        )
        let cardAnalysis = Card.new(
            courseID: courseAnalysis,
            front: "Cauchy\\(-\\)Schwarz Inequality",
            back: "\\(|\\langle x, y \\rangle| \\le \\|x\\|\\|y\\|\\)."
        )

        let notesDoc = SearchableDocument(
            id: UUID(),
            courseID: courseLA,
            kind: .lectureNotes,
            title: "Linear Algebra Notes",
            outline: [
                DocumentOutlineEntry(title: "Lecture 1: Vector Spaces", page: 0, level: 0),
                DocumentOutlineEntry(title: "Lecture 9: Eigenvalues and Diagonalisation", page: 34, level: 0),
            ]
        )
        let pastPaperDoc = SearchableDocument(
            id: UUID(),
            courseID: courseLA,
            kind: .pastPaper,
            title: "2024 Paper 2",
            pastPaperBadge: "2024 · Paper 2 · Section II"
        )

        let courseNames = [courseLA: "Linear Algebra", courseAnalysis: "Analysis & Topology"]

        // 1. "eigenvalue" ranks card with eigenvalue in front ahead of body-only match, and also hits the Lecture 9 outline entry!
        let eigenHits = UnifiedSearch.search(
            query: "eigenvalue",
            filter: .all,
            cards: [cardBodyMatch, cardTitleMatch, cardAnalysis],
            documents: [notesDoc, pastPaperDoc],
            courseNames: courseNames
        )
        let cardHits = eigenHits.filter { if case .card = $0.kind { return true } else { return false } }
        #expect(cardHits.count == 2)
        if case .card(let firstID, _, _) = cardHits[0].kind {
            #expect(firstID == cardTitleMatch.id)
        } else {
            Issue.record("Expected card hit first")
        }
        #expect(eigenHits.contains { hit in
            if case .document(let id, _, let page, _) = hit.kind {
                return id == notesDoc.id && page == 34
            }
            return false
        })

        // 2. "Cauchy" matches `Cauchy\(-\)Schwarz`.
        let cauchyHits = UnifiedSearch.search(
            query: "Cauchy",
            filter: .cards,
            cards: [cardBodyMatch, cardTitleMatch, cardAnalysis],
            documents: [notesDoc, pastPaperDoc],
            courseNames: courseNames
        )
        #expect(cauchyHits.count == 1)
        if case .card(let cid, _, _) = cauchyHits[0].kind {
            #expect(cid == cardAnalysis.id)
        }

        // 3. Past Papers filter returns only past paper documents.
        let ppHits = UnifiedSearch.search(
            query: "2024 Paper 2",
            filter: .pastPapers,
            cards: [cardTitleMatch],
            documents: [notesDoc, pastPaperDoc],
            courseNames: courseNames
        )
        #expect(ppHits.count == 1)
        if case .document(let docID, let kind, _, _) = ppHits[0].kind {
            #expect(docID == pastPaperDoc.id)
            #expect(kind == .pastPaper)
        }
    }

    @Test func fts5IndexMatchesNormalizedLatexCards() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mm-phase3b-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = try LocalIndexCache(databaseURL: dir.appendingPathComponent("test.sqlite"))
        defer { cache.close() }

        let card = Card.new(
            courseID: courseAnalysis,
            front: "Statement of Cauchy\\(-\\)Riemann equations",
            back: "\\(\\frac{\\partial u}{\\partial x} = \\frac{\\partial v}{\\partial y}\\)"
        )
        cache.replaceSearchEntries([LocalIndexCache.searchItem(for: card)], forEntityType: .card)

        let hits = cache.search("Cauchy Riemann")
        #expect(hits.count == 1)
        #expect(hits[0].entityID == card.id)
    }
}

// MARK: - 4. DocumentManifest.outline Backward Compatibility & ConflictMerge

@Suite struct Phase3BDocumentOutlineTests {
    @Test func legacyDocumentManifestWithoutOutlineDecodesCleanly() throws {
        let docID = UUID()
        let pageID = UUID()
        let legacyJSON = Data("""
        {
          "schemaVersion": 1,
          "id": "\(docID.uuidString)",
          "kind": "lectureNotes",
          "title": "Linear Algebra",
          "sourcePDF": "LA.pdf",
          "pages": [
            {
              "id": "\(pageID.uuidString)",
              "size": {"width": 595.276, "height": 841.89},
              "background": {"pdf": {"path": "Courses/Linear Algebra/Lecture notes/LA.pdf", "pageIndex": 0}}
            }
          ],
          "bookmarks": [],
          "tags": [],
          "createdAt": "2026-10-01T09:00:00Z",
          "updatedAt": "2026-10-01T09:00:00Z"
        }
        """.utf8)

        let decoded = try JSONCoding.decode(DocumentManifest.self, from: legacyJSON)
        #expect(decoded.id == docID)
        #expect(decoded.outline == nil)
        #expect(decoded.pages.count == 1)
    }

    @Test func documentOutlineRoundTripsAndPreservesAcrossConflictMerge() throws {
        let docID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_010_000)
        let entries = [
            DocumentOutlineEntry(title: "Lecture 1: Groups", page: 0, level: 0),
            DocumentOutlineEntry(title: "Section 1.1: Subgroups", page: 3, level: 1),
        ]

        let olderWithOutline = DocumentManifest(
            id: docID, kind: .lectureNotes, title: "Groups", sourcePDF: "Groups.pdf",
            pages: [Page(background: .template(.default))], outline: entries, createdAt: t1, updatedAt: t1
        )
        let newerWithoutOutline = DocumentManifest(
            id: docID, kind: .lectureNotes, title: "Groups", sourcePDF: "Groups.pdf",
            pages: olderWithOutline.pages, outline: nil, createdAt: t1, updatedAt: t2
        )

        let encoded = try JSONCoding.encode(olderWithOutline)
        let decoded = try JSONCoding.decode(DocumentManifest.self, from: encoded)
        #expect(decoded.outline == entries)

        let merged = ConflictMerge.merge(olderWithOutline, newerWithoutOutline)
        #expect(merged.outline == entries)
    }
}

// MARK: - 5. Lecture Card-Coverage Gutter & Mastery Grid

@Suite struct Phase3BCoverageAndMasteryTests {
    @Test func lectureCoverageClassifiesSolidFadingLapsedAndUncardedPages() {
        let courseID = UUID()
        let docID = UUID()
        let p0 = Page(background: .template(.default))
        let p1 = Page(background: .template(.default))
        let p2 = Page(background: .template(.default))
        let p3 = Page(background: .template(.default))

        let now = Date(timeIntervalSince1970: 1_700_100_000)
        let fsrs = FSRS()

        var solidCard = Card.new(courseID: courseID, front: "Def 1", back: "Back 1")
        solidCard.source = Anchor(documentID: docID, pageID: p0.id, rect: nil)

        var newCard = Card.new(courseID: courseID, front: "Def 2", back: "Back 2")
        newCard.source = Anchor(documentID: docID, pageID: p1.id, rect: nil)

        var lapsedCard = Card.new(courseID: courseID, front: "Thm 3", back: "Back 3")
        lapsedCard.source = Anchor(documentID: docID, pageID: p2.id, rect: nil)

        let states: [UUID: CardSchedule] = [
            solidCard.id: CardSchedule(
                phase: .review, step: 0, stability: 40, difficulty: 4.5,
                due: now.addingTimeInterval(25 * 86_400),
                lastReview: now.addingTimeInterval(-1 * 86_400),
                intervalDays: 26, reps: 5, lapses: 0, firstReview: nil, totalMs: 0
            ),
            newCard.id: .new,
            lapsedCard.id: CardSchedule(
                phase: .relearning, step: 0, stability: 1.5, difficulty: 7.0,
                due: now.addingTimeInterval(-3600),
                lastReview: now.addingTimeInterval(-7200),
                intervalDays: 0, reps: 3, lapses: 2, firstReview: nil, totalMs: 0
            ),
        ]

        let coverage = DocumentCoverage.compute(
            pages: [p0, p1, p2, p3],
            documentID: docID,
            cards: [solidCard, newCard, lapsedCard],
            states: states,
            fsrs: fsrs,
            now: now
        )
        #expect(coverage.map(\.health) == [.solid, .fading, .lapsed, .uncarded])
        let summary = DocumentCoverage.summarize(coverage)
        #expect(summary.totalCards == 3)
        #expect(summary.cardedPageCount == 3)
        #expect(summary.uncardedPages == 1)
        #expect(summary.overallHealth == .lapsed)
    }

    @Test func masteryGridAggregatesSheetsAndPastPapersWithTrend() {
        let courseID = UUID()
        let week1 = Date(timeIntervalSince1970: 1_760_000_000)
        let week2 = week1.addingTimeInterval(8 * 86_400)

        let sheetDoc = MasteryDocumentInput(
            documentID: UUID(),
            courseID: courseID,
            courseName: "Linear Algebra",
            kind: .exampleSheet,
            title: "Sheet 1",
            updatedAt: week1,
            sheet: ExampleSheetInfo(questions: [
                SheetQuestion(number: 1, status: .done),
                SheetQuestion(number: 2, status: .stuck),
                SheetQuestion(number: 3, status: .notStarted),
            ]),
            pastPaperMeta: nil
        )
        let paperDoc = MasteryDocumentInput(
            documentID: UUID(),
            courseID: courseID,
            courseName: "Linear Algebra",
            kind: .pastPaper,
            title: "2024 Paper 2",
            updatedAt: week2,
            sheet: ExampleSheetInfo(questions: [
                SheetQuestion(number: 1, status: .done),
                SheetQuestion(number: 2, status: .attempted),
            ]),
            pastPaperMeta: PastPaperMeta(
                year: 2024,
                paper: "Paper 2",
                elapsedSecondsByQuestion: [1: 1200, 2: 900],
                gradeByQuestion: [1: .alpha, 2: .beta]
            )
        )

        let snapshot = MasteryGridBuilder.build(documents: [sheetDoc, paperDoc])
        #expect(snapshot.totalQuestions == 4) // Q3 notStarted excluded
        #expect(snapshot.alphaCount == 1)
        #expect(snapshot.betaCount == 1)
        #expect(snapshot.stuckCount == 1)
        #expect(snapshot.totalElapsedSeconds == 2100)
        #expect(snapshot.groups.count == 1)
        #expect(snapshot.trend.count == 2)
    }
}
