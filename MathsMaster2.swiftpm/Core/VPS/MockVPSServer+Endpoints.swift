import Foundation

// Mock endpoints for sheets, AI study, coaching, outlines, schedule, calendar, search and audio (split from MockVPSServer.swift).

extension MockVPSServer {
    func detectSheetQuestions(_ body: Data?) -> Reply {
        guard sheetDetectAvailable else {
            return error(404, "not_found", "Sheet detection is not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSSheetDetectRequest.self, from: body), !req.pages.isEmpty else {
            return error(422, "invalid_request", "pages must be non-empty")
        }
        let response = sheetDetectResponse ?? VPSSheetDetectResponse(
            provider: "mock",
            model: "mock-vision",
            durationMs: 120,
            questions: [
                VPSSheetDetectedQuestion(number: 1, label: "1.", regions: [VPSSheetDetectedRegion(page: 0, x: 58, y: 160, width: 480, height: 80)]),
                VPSSheetDetectedQuestion(number: 2, label: "2*", regions: [VPSSheetDetectedRegion(page: 0, x: 58, y: 250, width: 480, height: 110)]),
            ]
        )
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func gatherTopicCards(_ body: Data?) -> Reply {
        guard aiStudyAvailable else {
            return error(503, "ai_unavailable", "AI study helpers are not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSTopicGatherRequest.self, from: body),
              !req.topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return error(422, "invalid_request", "topic must be non-empty")
        }
        let response = topicGatherResponse ?? VPSStudyCardsResponse(
            provider: "mock",
            model: "mock-fast",
            durationMs: 95,
            cardIds: req.cards.prefix(2).map(\.id),
            summary: "Matched \(min(2, req.cards.count)) cards for \(req.topic).",
            missingConcepts: ["Worked examples"]
        )
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func sheetTheoryCards(_ body: Data?) -> Reply {
        guard aiStudyAvailable else {
            return error(503, "ai_unavailable", "AI study helpers are not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSSheetTheoryRequest.self, from: body),
              (!req.pages.isEmpty || !(req.questionText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)) else {
            return error(400, "empty_input", "Provide at least one page image or questionText.")
        }
        let generated: [VPSGeneratedTheoryCard]? = req.generateMissingCards == true ? [
            VPSGeneratedTheoryCard(
                front: "State the Boundary Case Lemma",
                back: "Check the boundary points separately before applying the interior estimate.",
                label: "Theorem",
                tags: ["theory"],
                concept: "Boundary case lemma"
            )
        ] : nil
        let response = sheetTheoryResponse ?? VPSStudyCardsResponse(
            provider: "mock",
            model: "mock-fast",
            durationMs: 110,
            cardIds: req.cards.prefix(2).map(\.id),
            summary: "Key definitions and theorems needed for \(req.filename).",
            missingConcepts: ["Boundary case lemma"],
            generatedCards: generated
        )
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func postQuestionChat(_ threadID: String, _ body: Data?) -> Reply {
        guard let body, let req = try? JSONCoding.decode(VPSQuestionChatRequest.self, from: body) else {
            return error(422, "invalid_request", "Invalid question chat request.")
        }
        guard !req.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || req.workingImage != nil || !req.noteAttachments.isEmpty else {
            return error(400, "empty_message", "Send some text, handwritten working, or a note attachment.")
        }
        lastQuestionChatRequest = req
        counter += 1
        let runID = "run_qchat_\(counter)"
        let userEntry = VPSQuestionChatEntry(
            id: "\(runID)-u",
            role: "user",
            runId: runID,
            at: Date(),
            text: req.message
        )
        let assistantEntry = VPSQuestionChatEntry(
            id: "\(runID)-a",
            role: "assistant",
            runId: runID,
            at: Date(),
            text: questionChatReplyText,
            proposals: [],
            theoryCards: questionChatTheoryCards.isEmpty ? nil : questionChatTheoryCards,
            detectedWeaknesses: []
        )
        questionChatThreads[threadID, default: []].append(contentsOf: [userEntry, assistantEntry])
        let entryJSON = String(decoding: jsonData(assistantEntry), as: UTF8.self)
        let sse = """
        event: run
        data: {"runId": "\(runID)", "threadId": "\(threadID)", "sessionId": "s-qchat-\(counter)"}

        event: status
        data: {"text": "Inspecting your working"}

        event: delta
        data: {"text": \(quote(questionChatReplyText))}

        event: done
        data: {"runId": "\(runID)", "message": \(entryJSON), "usage": {"durationMs": 120, "numTurns": 1}}


        """
        return Reply(status: 200, headers: ["Content-Type": "text/event-stream", "X-Run-Id": runID], body: Data(sse.utf8))
    }

    func getQuestionChat(_ threadID: String) -> Reply {
        guard let messages = questionChatThreads[threadID] else {
            return error(404, "not_found", "No such question chat thread.")
        }
        let thread = VPSQuestionChatThread(id: threadID, messages: messages)
        return Reply(status: 200, body: jsonData(thread))
    }

    func questionChatRunEvents(_ threadID: String, runID: String) -> Reply {
        guard let messages = questionChatThreads[threadID],
              let lastAssistant = messages.last(where: { $0.role == "assistant" && $0.runId == runID }) else {
            return error(404, "not_found", "No such run.")
        }
        let entryJSON = String(decoding: jsonData(lastAssistant), as: UTF8.self)
        let sse = """
        event: done
        data: {"runId": "\(runID)", "message": \(entryJSON)}


        """
        return Reply(status: 200, headers: ["Content-Type": "text/event-stream", "X-Run-Id": runID], body: Data(sse.utf8))
    }

    func deleteQuestionChat(_ threadID: String) -> Reply {
        if questionChatThreads.removeValue(forKey: threadID) == nil {
            return error(404, "not_found", "No such question chat thread.")
        }
        return json(#"{"deleted": \#(quote(threadID))}"#)
    }

    func socraticHint(_ body: Data?) -> Reply {
        guard socraticHintsAvailable else {
            return error(503, "ai_unavailable", "Socratic hints are not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSSocraticHintRequest.self, from: body) else {
            return error(422, "invalid_request", "Invalid Socratic hint request.")
        }
        lastHintRequest = req
        let key = req.sheetHash ?? req.filename
        let hasCached = preparedSolutions[key] != nil || preparedSolutions[req.filename] != nil
        let defaultHint: String
        switch req.hintLevel {
        case 1:
            defaultHint = "Look at your setup for Q\(req.questionNumber): what invariant or theorem connects the hypotheses to the goal?"
        case 2:
            defaultHint = "Check the boundary step in your working for Q\(req.questionNumber) — does the key linear map preserve dimension?"
        default:
            defaultHint = "Next milestone for Q\(req.questionNumber): express the subspace using a basis extended from the kernel, then count dimensions."
        }
        let response = socraticHintResponse ?? VPSSocraticHintResponse(
            provider: "mock",
            model: "mock-socratic",
            durationMs: 140,
            hint: defaultHint,
            hintLevel: req.hintLevel,
            referencedCachedSolution: hasCached
        )
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func prepareSolutions(_ body: Data?) -> Reply {
        guard solutionsCacheAvailable else {
            return error(503, "ai_unavailable", "Solutions cache is not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSPrepareSolutionsRequest.self, from: body) else {
            return error(422, "invalid_request", "Invalid prepare-solutions request.")
        }
        lastPrepareSolutionsRequest = req
        let hash = req.sheetHash ?? String(Self.sha(Data(req.filename.utf8)).prefix(16))
        if !req.force, let existing = preparedSolutions[hash] ?? preparedSolutions[req.filename] {
            let response = VPSPrepareSolutionsResponse(
                status: "ready",
                cached: true,
                sheetHash: hash,
                filename: existing.filename,
                provider: "mock",
                model: "mock-reasoning",
                questionCount: existing.questionCount,
                jobId: nil
            )
            let data = jsonData(response)
            return Reply(status: 200, body: data)
        }
        counter += 1
        let jobId = "job_prep_\(counter)"
        let qCount = max(1, req.questionNumbers?.count ?? 4)
        preparedSolutions[hash] = (req.filename, qCount)
        preparedSolutions[req.filename] = (req.filename, qCount)
        let response = VPSPrepareSolutionsResponse(
            status: "queued",
            cached: false,
            sheetHash: hash,
            filename: req.filename,
            questionCount: nil,
            jobId: jobId
        )
        let data = jsonData(response)
        return Reply(status: 202, body: data)
    }

    func solutionsStatus(_ query: [URLQueryItem]) -> Reply {
        let hash = query.first(where: { $0.name == "sheetHash" })?.value
        let filename = query.first(where: { $0.name == "filename" })?.value
        guard hash != nil || filename != nil else {
            return error(400, "bad_request", "provide sheetHash or filename")
        }
        let found = hash.flatMap { preparedSolutions[$0] } ?? filename.flatMap { preparedSolutions[$0] }
        let response: VPSSolutionsStatusResponse
        if let found {
            response = VPSSolutionsStatusResponse(
                ready: true,
                status: "ready",
                sheetHash: hash,
                filename: found.filename,
                provider: "mock",
                model: "mock-reasoning",
                questionCount: found.questionCount,
                questions: (1...found.questionCount).map {
                    VPSSolutionsQuestionSummary(questionNumber: $0, keyTheorems: ["Key theorem \($0)"], hintCount: 3)
                }
            )
        } else {
            response = VPSSolutionsStatusResponse(
                ready: false,
                status: "missing",
                sheetHash: hash,
                filename: filename,
                questionCount: 0,
                questions: []
            )
        }
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func coachingBlindPractice(_ body: Data?) -> Reply {
        guard coachingAvailable else {
            return error(503, "ai_unavailable", "AI coaching is not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSBlindPracticeRequest.self, from: body),
              !req.courseName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !req.weaknesses.isEmpty else {
            return error(400, "empty_weaknesses", "provide courseName and at least one weakness")
        }
        let targetIDs = req.weaknesses.prefix(2).map(\.id)
        let response = blindPracticeResponse ?? VPSBlindPracticeResponse(
            provider: "mock",
            model: "mock-coach",
            durationMs: 240,
            practiceId: "prac_mock_\(counter + 1)",
            questionMarkdown: "Let \\(T: V \\to W\\) be an injective linear map with \\(\\dim V = \\dim W\\). Must \\(T\\) be surjective? Prove or give a counterexample.",
            targetWeaknessIds: Array(targetIDs),
            hiddenTrapNote: "Checks whether the student remembers the finite-dimensionality hypothesis.",
            hints: [
                "Level 1: Check every hypothesis in the statement carefully.",
                "Level 2: Does rank-nullity apply if \\(V\\) is infinite-dimensional?",
                "Level 3: Try the right-shift operator on \\(\\mathbb{R}[x]\\)."
            ]
        )
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func coachingEvaluatePractice(_ body: Data?) -> Reply {
        guard coachingAvailable else {
            return error(503, "ai_unavailable", "AI coaching is not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSEvaluatePracticeRequest.self, from: body),
              !req.questionMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ((req.attemptImage?.isEmpty == false) || (req.attemptText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)) else {
            return error(400, "empty_attempt", "provide attemptImage or attemptText")
        }
        let response = evaluatePracticeResponse ?? VPSEvaluatePracticeResponse(
            provider: "mock",
            model: "mock-coach",
            durationMs: 210,
            verdict: "correct",
            feedbackMarkdown: "Clean counterexample! You spotted the infinite-dimensional case immediately.",
            resolvedWeaknessIds: req.targetWeaknessIds,
            newWeaknesses: []
        )
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func docsExtractOutline(_ body: Data?) -> Reply {
        guard docOutlineAvailable else {
            return error(503, "pypdf_missing", "Outline extraction is not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSExtractOutlineRequest.self, from: body),
              (req.relativePath?.isEmpty == false || (req.pages?.isEmpty == false) || req.outlineText?.isEmpty == false) else {
            return error(400, "bad_request", "provide relativePath, pages, or outlineText")
        }
        let response = extractOutlineResponse ?? VPSExtractOutlineResponse(
            entries: [
                DocumentOutlineEntry(title: "Lecture 1: Vector Spaces", page: 0, level: 0),
                DocumentOutlineEntry(title: "Section 1.1: Subspaces", page: 2, level: 1),
                DocumentOutlineEntry(title: "Lecture 2: Linear Maps", page: 6, level: 0),
            ],
            source: "bookmarks",
            pageCount: 24
        )
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func scheduleFetchICal(_ body: Data?) -> Reply {
        guard let body, let req = try? JSONCoding.decode(VPSFetchICalRequest.self, from: body),
              req.url.lowercased().hasPrefix("https://") else {
            return error(400, "bad_url", "URL must use https://")
        }
        let icsLines: [String] = [
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "BEGIN:VEVENT",
            "UID:mock-ical-1@cam.ac.uk",
            "DTSTART:20261012T090000Z",
            "DTEND:20261012T100000Z",
            "SUMMARY:Linear Algebra",
            "LOCATION:MR2",
            "END:VEVENT",
            "END:VCALENDAR",
            ""
        ]
        let defaultICS: String = icsLines.joined(separator: "\r\n")
        let response: VPSFetchICalResponse
        if let custom = fetchICalResponse {
            response = custom
        } else {
            response = VPSFetchICalResponse(ical: defaultICS, bytes: defaultICS.utf8.count)
        }
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func scheduleApplyNatural(_ body: Data?) -> Reply {
        guard scheduleAIAvailable else {
            return error(503, "ai_unavailable", "Schedule AI is not enabled on this server.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSScheduleApplyNaturalRequest.self, from: body),
              !req.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return error(400, "bad_request", "instruction must be non-empty")
        }
        lastApplyNaturalRequest = req
        let response: VPSScheduleApplyNaturalResponse
        if let custom = applyNaturalScheduleResponse {
            response = custom
        } else {
            let operation = VPSScheduleOperation(
                op: .add,
                eventId: nil,
                title: "Probability Supervision",
                courseId: req.courses.first?.id,
                start: JSONCoding.parseISODate("2026-12-17T16:00:00Z"),
                end: JSONCoding.parseISODate("2026-12-17T17:00:00Z"),
                location: "CMS MR4",
                notes: "Sheet 3"
            )
            response = VPSScheduleApplyNaturalResponse(
                provider: "mock",
                model: "mock-fast",
                durationMs: 180,
                summary: "Added Probability Supervision on Thursday 16:00.",
                operations: [operation]
            )
        }
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func calendarPutSupervisions(_ body: Data?) -> Reply {
        guard supervisionsFeedAvailable else {
            return error(503, "unavailable", "Supervisions feed is not enabled.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSSupervisionsSyncRequest.self, from: body) else {
            return error(400, "bad_request", "Invalid supervisions payload.")
        }
        syncedSupervisions = req.events
        let response = VPSSupervisionsSyncResponse(
            saved: req.events.count,
            eventCount: req.events.count,
            feedPath: "/v1/calendar/supervisions.ics?token=cal_mock_secret",
            updatedAt: JSONCoding.parseISODate("2026-12-11T22:50:00.000Z")
        )
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func calendarSupervisionsFeedInfo() -> Reply {
        guard supervisionsFeedAvailable else {
            return error(503, "unavailable", "Supervisions feed is not enabled.")
        }
        let response = VPSSupervisionsFeedInfo(
            feedPath: "/v1/calendar/supervisions.ics?token=cal_mock_secret",
            eventCount: syncedSupervisions.count,
            updatedAt: syncedSupervisions.isEmpty ? nil : JSONCoding.parseISODate("2026-12-11T22:50:00.000Z")
        )
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func calendarGCalStatus() -> Reply {
        let response = VPSGoogleCalendarStatus(
            configured: gcalConfigured,
            mode: gcalConfigured ? gcalMode : "none",
            calendarName: gcalConfigured ? gcalCalendarName : nil
        )
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func calendarGCalSync(_ body: Data?) -> Reply {
        if let body, let req = try? JSONCoding.decode(VPSGoogleCalendarSyncRequest.self, from: body) {
            lastGCalSyncSupervisions = req.supervisions
        }
        if let custom = gcalSyncResponse {
            let data = jsonData(custom)
            return Reply(status: 200, body: data)
        }
        let response: VPSGoogleCalendarSyncResponse
        if gcalConfigured {
            response = VPSGoogleCalendarSyncResponse(
                ok: true,
                configured: true,
                mode: gcalMode,
                created: lastGCalSyncSupervisions.count,
                updated: 0,
                deleted: 0,
                unchanged: 0,
                syncedAt: JSONCoding.parseISODate("2026-12-11T23:10:00Z"),
                error: nil
            )
        } else {
            response = VPSGoogleCalendarSyncResponse(
                ok: false,
                configured: false,
                mode: "none",
                error: "Google Calendar push sync is not configured yet."
            )
        }
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func searchSemantic(_ body: Data?) -> Reply {
        guard let body, let req = try? JSONCoding.decode(VPSSemanticSearchRequest.self, from: body),
              !req.query.trimmingCharacters(in: .whitespaces).isEmpty else {
            return error(400, "bad_query", "Missing search query.")
        }
        lastSemanticSearchRequest = req
        let response = semanticSearchResponse ?? VPSSemanticSearchResponse(
            query: req.query,
            expandedTerms: ["keyhole contour", "branch cut", "residue theorem"],
            summary: "",
            hits: [
                VPSSemanticSearchHit(
                    id: "mock-hit-1", kind: "documentPage", courseId: req.courseId, courseName: "Complex Analysis",
                    documentId: nil, documentKind: "exampleSheet", cardId: nil, questionId: nil, pageIndex: 1,
                    title: "Example Sheet 3 — Q7", subtitle: "Example Sheet · Complex Analysis · p. 2",
                    snippet: "Evaluate the integral using a keyhole contour…",
                    whyItMatches: "Uses a keyhole contour around the branch cut.", confidence: 0.92
                ),
            ],
            indexedStats: VPSSearchIndexedStats(cards: 412, pdfPages: 1280, pastPaperQuestions: 1820)
        )
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }

    func audioTranscribe(_ body: Data?) -> Reply {
        guard voiceTranscribeAvailable else {
            return error(503, "ai_unavailable", "Voice transcription is not enabled.")
        }
        guard let body, let req = try? JSONCoding.decode(VPSAudioTranscribeRequest.self, from: body),
              !req.data.isEmpty else {
            return error(400, "bad_audio", "Missing audio data.")
        }
        lastTranscribeRequest = req
        let response: VPSAudioTranscribeResponse
        if let custom = transcribeAudioResponse {
            response = custom
        } else {
            response = VPSAudioTranscribeResponse(
                provider: "mock",
                model: "mock-voice",
                durationMs: 220,
                text: "Move my Probability supo from Tuesday 2pm to Thursday 4pm"
            )
        }
        let data = jsonData(response)
        return Reply(status: 200, body: data)
    }
}
