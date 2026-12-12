import Foundation

// Static JSON fixtures and JSON builders for MockVPSServer (split from MockVPSServer.swift).

extension MockVPSServer {
    func jobJSON(_ id: String, status: String, queuePosition: Int? = nil, progress: String? = nil,
                         result: String? = nil, errorJSON: String? = nil, scanJSON: String? = nil) -> String {
        let kind = jobs[id]?.request.kind.rawValue ?? "generate_cards"
        let course = jobs[id]?.request.courseId ?? "c-la"
        let prog = progress.map { #"[{"t": "2026-11-22T09:14:04Z", "text": \#(quote($0))}]"# } ?? "[]"
        return """
        {"id": "\(id)", "kind": "\(kind)", "courseId": "\(course)", "courseName": "Linear Algebra", "params": {}, "attachments": [],
         "status": "\(status)", "queuePosition": \(queuePosition.map(String.init) ?? "null"), "createdAt": "2026-11-22T09:14:03.120Z",
         "startedAt": null, "finishedAt": null, "attempts": 1, "progress": \(prog), "result": \(result ?? "null"),
         "checks": \(result == nil ? "null" : #"{"passed": true, "problems": []}"#), "error": \(errorJSON ?? "null"), "usage": null, "scan": \(scanJSON ?? "null"), "device": "Mock iPad"}
        """
    }

    static let scanRunningJSON = #"{"mode": "pages", "note": "Probability.pdf has no text layer (64 MB, 66 pages of photos), so the server is reading its page images instead.", "pagesTotal": 66, "pagesDone": 24, "partsTotal": 9, "partsDone": 3, "etaSeconds": 1800, "current": {"unit": 3, "label": "Pages 25–32 of 66 (part 4 of 9)", "first": 25, "last": 32}}"#

    func resultJSON(_ kind: VPSJobKind) -> String {
        switch kind {
        case .generateCards:
            return #"{"cards": [{"id": "11111111-1111-1111-1111-111111111111", "front": "State Cayley–Hamilton", "back": "<b>Statement:</b> \\(\\chi_A(A) = 0\\).", "label": "Theorem", "lecture": 14, "source": {"document": "Lecture notes/LA notes.pdf", "page": 61}, "tags": [], "status": "new", "origin": {"kind": "claude", "job": "job_mock_1"}, "lint": []}], "report": {"summary": "1 card", "possibleErrors": [{"document": "Lecture notes/LA notes.pdf", "page": 12, "text": "Rank–nullity has dim V where dim U is meant."}], "unclear": [{"document": "Lecture notes/LA notes.pdf", "page": 61, "reading": "[unclear in notes: read as λ]", "cardIndex": 0}], "notDone": []}}"#
        case .enhanceCards: return #"{"changes": [], "report": {}}"#
        case .explain: return #"{"html": "Because \\(x\\) converges."}"#
        case .checkAttempt:
            if checkAttemptWeaknesses.isEmpty {
                return #"{"verdict": "correct", "summary": "Fine.", "html": "<p>Fine.</p>", "issues": []}"#
            }
            let encodedW = (try? String(data: JSONCoding.encode(checkAttemptWeaknesses, pretty: false), encoding: .utf8)) ?? "[]"
            return #"{"verdict": "minor_issues", "summary": "Almost there.", "html": "<p>Check hypotheses.</p>", "issues": [], "detectedWeaknesses": \#(encodedW)}"#
        case .transcribe: return #"{"html": "\\(x^2\\)", "unclear": []}"#
        case .prepareSolutions: return #"{"sheetHash": "mockhash", "filename": "Sheet 1.pdf", "questionCount": 4}"#
        }
    }

    /// A small synthetic conversion in the shape of server/API.md: one deck, three cards, an image, a few reviews.
    static let sampleImportResult = #"""
    {"schemaVersion": 1, "kind": "anki-import", "id": "imp_mock_1",
     "source": {"format": "anki21b", "schema": 18, "filename": "Methods.apkg"},
     "summary": {"decks": 1, "cards": 3, "notes": 3, "reviews": 6, "media": 1, "suspended": 0, "cardsWithWarnings": 0},
     "decks": [{"id": "1795318240149", "name": "IB::Methods", "cardCount": 3, "reviewCount": 6, "suggestedCourseId": "c-methods",
                "scheduler": {"fsrsEnabled": true, "fsrsParams": [0.212, 1.2931, 2.3065, 8.2956, 6.4133, 0.8334, 3.0194, 0.001, 1.8722, 0.1666, 0.796, 1.4835, 0.0614, 0.2629, 1.6483, 0.6014, 1.8729, 0.5425, 0.0912, 0.0658, 0.1542], "fsrsVersion": 6, "desiredRetention": 0.92}}],
     "cards": [
      {"id": "57a4c06b-625f-5089-bea8-408fd4116648", "deck": "1795318240149",
       "front": "Statement and Proof of the Cayley\\(-\\)Hamilton Theorem",
       "back": "<b>Statement:</b> if \\(\\chi_A(t) = \\det(tI - A)\\) then \\[\\chi_A(A) = 0.\\] <img src=\"diagram.png\">",
       "tags": ["cayley-hamilton"], "label": "Theorem", "lecture": 14, "flagged": true, "suspended": false,
       "origin": {"kind": "anki", "noteId": 1795318240212, "noteGuid": "G};A01]J3_", "cardId": 1795318240212, "ord": 0},
       "anki": {"type": "review", "queue": "review", "intervalDays": 40, "reps": 4, "lapses": 0},
       "warnings": [], "createdAt": "2026-09-01T04:00:00Z", "updatedAt": "2026-10-20T10:00:00Z"},
      {"id": "22222222-2222-5222-8222-222222222222", "deck": "1795318240149", "front": "Definition of the rank of a matrix",
       "back": "The dimension of the column space.", "tags": [], "label": "Definition", "lecture": null, "flagged": false, "suspended": true,
       "origin": {"kind": "anki", "noteId": 1795318240213, "noteGuid": "H{B02", "cardId": 1795318240213, "ord": 0},
       "anki": {"type": "review", "queue": "suspended", "intervalDays": 12}, "warnings": [],
       "createdAt": "2026-09-01T04:00:00Z", "updatedAt": "2026-09-01T04:00:00Z"},
      {"id": "33333333-3333-5333-8333-333333333333", "deck": "1795318240149", "front": "Practice: diagonalise a 2x2 matrix",
       "back": "Find eigenvalues, then eigenvectors.", "tags": [], "label": "Practice", "flagged": false, "suspended": false,
       "origin": {"kind": "anki", "noteId": 1795318240214, "noteGuid": "I|C03"},
       "anki": {"type": "new"}, "warnings": [], "createdAt": "2026-09-01T04:00:00Z", "updatedAt": "2026-09-01T04:00:00Z"}
     ],
     "reviews": [
      {"id": "00000000-0000-5000-8000-000000000001", "card": "57a4c06b-625f-5089-bea8-408fd4116648", "t": "2026-09-23T03:30:40.395Z", "rating": 3, "ms": 41000, "session": null, "kind": "learn", "source": "anki",
       "anki": {"revlogId": 1790134240395, "intervalDays": null, "intervalSeconds": 600, "type": 0}},
      {"id": "00000000-0000-5000-8000-000000000002", "card": "57a4c06b-625f-5089-bea8-408fd4116648", "t": "2026-09-23T03:45:00.000Z", "rating": 3, "ms": 9000, "kind": "learn", "source": "anki", "anki": {"revlogId": 1790134240396, "intervalDays": 1}},
      {"id": "00000000-0000-5000-8000-000000000003", "card": "57a4c06b-625f-5089-bea8-408fd4116648", "t": "2026-09-24T08:00:00.000Z", "rating": 3, "ms": 7000, "kind": "review", "source": "anki", "anki": {"revlogId": 1790134240397, "intervalDays": 3}},
      {"id": "00000000-0000-5000-8000-000000000004", "card": "57a4c06b-625f-5089-bea8-408fd4116648", "t": "2026-10-20T08:00:00.000Z", "rating": 4, "ms": 5000, "kind": "review", "source": "anki", "anki": {"revlogId": 1790134240398, "intervalDays": 40}},
      {"id": "00000000-0000-5000-8000-000000000005", "card": "22222222-2222-5222-8222-222222222222", "t": "2026-09-25T08:00:00.000Z", "rating": 1, "ms": 12000, "kind": "learn", "source": "anki", "anki": {"revlogId": 1790134240399}},
      {"id": "00000000-0000-5000-8000-000000000006", "card": "99999999-9999-5999-8999-999999999999", "t": "2026-09-25T08:00:00.000Z", "rating": 3, "ms": 1000, "kind": "review", "source": "anki"}
     ],
     "media": [{"name": "diagram.png", "size": 8, "sha256": "x", "referencedBy": ["57a4c06b-625f-5089-bea8-408fd4116648"]}],
     "warnings": []}
    """#

    func importJSON(_ id: String) -> String {
        """
        {"id": "\(id)", "status": "succeeded", "filename": \(quote(imports[id] ?? "deck.apkg")), "size": 1203344,
         "summary": {"decks": 1, "cards": 214, "notes": 214, "reviews": 1930, "media": 3, "suspended": 2, "cardsWithWarnings": 0},
         "decks": [{"id": "1795318240149", "name": "IB::Methods", "cardCount": 214, "reviewCount": 1930, "suggestedCourseId": "c-methods"}],
         "warnings": [], "error": null}
        """
    }
}
