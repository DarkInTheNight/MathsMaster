import Foundation
import Testing
@testable import MathsMasterCore

// v0.17: Ask-AI semantic search wire contract + local PDF page FTS5 indexing.

@Suite struct SemanticSearchContractTests {
    private static let sampleResponse = #"""
    {
      "query": "keyhole contour with a branch cut",
      "expandedTerms": ["keyhole contour", "branch cut", "residue theorem"],
      "summary": "",
      "hits": [
        {
          "id": "h1", "kind": "documentPage", "courseId": "11111111-1111-4111-8111-111111111111",
          "courseName": "Complex Analysis", "documentId": "22222222-2222-4222-8222-222222222222",
          "documentKind": "exampleSheet", "cardId": null, "questionId": null, "pageIndex": 1,
          "title": "Example Sheet 3 — Q7", "subtitle": "Example Sheet · Complex Analysis · p. 2",
          "snippet": "Evaluate the integral…", "whyItMatches": "Uses a keyhole contour.", "confidence": 0.92
        },
        { "id": "h2", "kind": "pastPaperQuestion", "questionId": "ib-2019-p1-q3", "title": "2019 Paper 1 Q3" }
      ],
      "indexedStats": { "cards": 412, "pdfPages": 1280, "pastPaperQuestions": 1820 }
    }
    """#

    @Test func decodesSemanticResponse() throws {
        let r = try JSONCoding.decode(VPSSemanticSearchResponse.self, from: Data(Self.sampleResponse.utf8))
        #expect(r.expandedTerms.count == 3)
        #expect(r.summary.isEmpty)
        #expect(r.hits.count == 2)
        let h = r.hits[0]
        #expect(h.hitKind == .documentPage)
        #expect(h.pageIndex == 1)
        #expect(h.pageBadge == "p. 2")
        #expect(h.documentUUID == UUID(uuidString: "22222222-2222-4222-8222-222222222222"))
        #expect(h.confidence == 0.92)
        #expect(r.hits[1].hitKind == .pastPaperQuestion)
        #expect(r.hits[1].pageIndex == nil)
        #expect(r.indexedStats == VPSSearchIndexedStats(cards: 412, pdfPages: 1280, pastPaperQuestions: 1820))
    }

    @Test func decodesReindexResponse() throws {
        let r = try JSONCoding.decode(VPSSearchReindexResponse.self, from: Data(#"{"ok": true, "cards": 412, "pdfPages": 1280, "pastPaperQuestions": 1820}"#.utf8))
        #expect(r.ok && r.cards == 412 && r.pdfPages == 1280 && r.pastPaperQuestions == 1820)
    }

    @Test func includeLockedMocksDefaultsToFalse() throws {
        #expect(VPSSemanticSearchRequest(query: "x").includeLockedMocks == false)
        let decoded = try JSONCoding.decode(VPSSemanticSearchRequest.self, from: Data(#"{"query": "x"}"#.utf8))
        #expect(decoded.includeLockedMocks == false)
        #expect(decoded.filter == "all")
        #expect(decoded.limit == 12)
        let wire = try JSONCoding.encode(VPSSemanticSearchRequest(query: "x"), pretty: false)
        let obj = try #require(try JSONSerialization.jsonObject(with: wire) as? [String: Any])
        #expect(obj["includeLockedMocks"] as? Bool == false)
        #expect(obj["courseId"] == nil)
    }

    @Test func clientSendsLockedMocksFalseByDefault() async throws {
        let mock = MockVPSServer()
        let client = VPSClient(
            configuration: VPSConfiguration(baseURL: URL(string: "https://mock.test")!, token: "mm_test_token"),
            transport: MockVPSTransport(server: mock)
        )
        let r = try await client.semanticSearch(query: "keyhole contour")
        #expect(!r.hits.isEmpty)
        #expect(mock.lastSemanticSearchRequest?.includeLockedMocks == false)
        #expect(mock.requestLog.contains("POST /v1/search/semantic"))
        let re = try await client.reindexSearch()
        #expect(re.ok && re.pdfPages == 1280)
    }

    @Test func filterWireValues() {
        #expect(UnifiedSearchFilter.notesAndSheets.semanticWireValue == "notesAndSheets")
        #expect(UnifiedSearchFilter.pastPapers.semanticWireValue == "pastPapers")
        #expect(UnifiedSearchFilter.cards.includesPastPapers == false)
        #expect(UnifiedSearchFilter.all.includesPastPapers)
    }
}

@Suite struct PDFPageIndexTests {
    private func tempCache() throws -> (LocalIndexCache, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mm-pdf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try #require(LocalIndexCache.open(libraryID: UUID(), in: dir)), dir)
    }

    @Test func indexesSearchesAndSkipsUnchangedStamp() throws {
        let (cache, dir) = try tempCache()
        defer { cache.close(); try? FileManager.default.removeItem(at: dir) }
        let doc = UUID(), course = UUID()
        let stamp = PDFIndexStamp(mtime: 1_700_000_000, size: 4096)
        #expect(cache.pdfIndexStamp(documentID: doc) == nil)

        cache.replacePDFPages(documentID: doc, courseID: course, stamp: stamp, pages: [
            "Introduction to groups", "",
            "The keyhole contour avoids the branch cut and the residue theorem applies",
        ])
        #expect(cache.pdfIndexStamp(documentID: doc) == stamp)
        #expect(cache.pdfPageCount() == 2) // blank page skipped

        let hits = cache.searchPDFPages("keyhole contour")
        #expect(hits.count == 1)
        #expect(hits[0].documentID == doc)
        #expect(hits[0].pageIndex == 2) // page index preserved despite the skipped blank page
        #expect(hits[0].courseID == course)

        // Re-indexing replaces rather than duplicates.
        cache.replacePDFPages(documentID: doc, courseID: course, stamp: PDFIndexStamp(mtime: 1_700_000_100, size: 5000), pages: ["only keyhole now"])
        #expect(cache.pdfPageCount() == 1)
        #expect(cache.pdfIndexStamp(documentID: doc)?.size == 5000)

        cache.removePDFPages(documentID: doc)
        #expect(cache.searchPDFPages("keyhole").isEmpty)
        #expect(cache.pdfIndexStamp(documentID: doc) == nil)
    }

    @Test func rankingDedupesAndCapsPerDocument() {
        let a = UUID(), b = UUID()
        func hit(_ d: UUID, _ p: Int, _ r: Double) -> PDFPageHit { PDFPageHit(documentID: d, courseID: nil, pageIndex: p, snippet: "s", rank: r) }
        let ranked = UnifiedSearch.rankPDFPageHits([
            hit(a, 0, -1), hit(a, 0, -5), // duplicate page: best (-5) wins
            hit(a, 1, -4), hit(a, 2, -3), hit(a, 3, -2), // a capped at 3 pages
            hit(b, 7, -2.5),
        ], perDocumentLimit: 3)
        #expect(ranked.first?.rank == -5)
        #expect(ranked.filter { $0.documentID == a }.count == 3)
        #expect(ranked.filter { $0.documentID == a && $0.pageIndex == 0 }.count == 1)
        #expect(!ranked.contains { $0.documentID == a && $0.pageIndex == 3 })
        #expect(ranked.map(\.rank) == ranked.map(\.rank).sorted())
        #expect(ranked.contains { $0.documentID == b })
    }

    @Test func unifiedSearchSurfacesPDFPageHitWithBadgeAndJump() {
        let course = UUID(), docID = UUID()
        let doc = SearchableDocument(id: docID, courseID: course, kind: .lectureNotes, title: "Complex Analysis Notes")
        let index = UnifiedSearchIndex.build(cards: [], documents: [doc], courseNames: [course: "Complex Analysis"])
        let hit = PDFPageHit(documentID: docID, courseID: course, pageIndex: 4, snippet: "the keyhole\n contour", rank: -3)
        let response = UnifiedSearch.search(query: "keyhole", index: index, pdfPageHits: [hit])
        let r = response.results.first
        #expect(response.results.count == 1)
        #expect(r?.snippet == "the keyhole contour")
        if case .document(let id, _, let page, let badge)? = r?.kind {
            #expect(id == docID)
            #expect(page == 4)
            #expect(badge == "p. 5")
        } else {
            Issue.record("Expected a document page hit")
        }
        #expect(response.countsByFilter[.notesAndSheets] == 1)
        // Hits for unknown documents (deleted PDFs) are ignored.
        let stale = PDFPageHit(documentID: UUID(), courseID: nil, pageIndex: 0, snippet: "x", rank: -1)
        #expect(UnifiedSearch.search(query: "keyhole", index: index, pdfPageHits: [stale]).results.isEmpty)
    }
}
