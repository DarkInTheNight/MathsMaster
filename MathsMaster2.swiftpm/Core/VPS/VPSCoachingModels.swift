import Foundation

// VPS wire types: AI coaching, blind practice and PDF outlines (split from VPSModels.swift).

// MARK: AI Coaching & Blind Practice (#8)

/// Weakness payload sent to `POST /v1/coaching/blind-practice`.
struct VPSWeaknessIn: Codable, Hashable, Sendable {
    var id: String
    var category: String
    var concept: String
    var summary: String
    var count: Int

    init(id: String, category: String, concept: String, summary: String, count: Int = 1) {
        self.id = String(id.prefix(128))
        self.category = String(category.prefix(100))
        self.concept = String(concept.prefix(200))
        self.summary = String(summary.prefix(1000))
        self.count = max(1, count)
    }

    init(item: WeaknessItem) {
        self.init(
            id: item.id,
            category: item.category,
            concept: item.concept,
            summary: item.summary,
            count: item.count
        )
    }
}

/// Request body for `POST /v1/coaching/blind-practice`.
struct VPSBlindPracticeRequest: Codable, Hashable, Sendable {
    var courseName: String
    var weaknesses: [VPSWeaknessIn]
    var recentQuestionSnippets: [String]
    var difficulty: String
}

/// Response body from `POST /v1/coaching/blind-practice`.
struct VPSBlindPracticeResponse: Codable, Hashable, Sendable {
    var provider: String?
    var model: String?
    var durationMs: Int?
    var practiceId: String
    var questionMarkdown: String
    var targetWeaknessIds: [String]
    var hiddenTrapNote: String
    var hints: [String]

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, practiceId, questionMarkdown, targetWeaknessIds, hiddenTrapNote, hints
    }

    init(
        provider: String? = nil,
        model: String? = nil,
        durationMs: Int? = nil,
        practiceId: String,
        questionMarkdown: String,
        targetWeaknessIds: [String],
        hiddenTrapNote: String,
        hints: [String]
    ) {
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.practiceId = practiceId
        self.questionMarkdown = questionMarkdown
        self.targetWeaknessIds = targetWeaknessIds
        self.hiddenTrapNote = hiddenTrapNote
        self.hints = hints
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        practiceId = (try? c.decode(String.self, forKey: .practiceId)) ?? "prac_\(UUID().uuidString.prefix(8).lowercased())"
        questionMarkdown = try c.decode(String.self, forKey: .questionMarkdown)
        targetWeaknessIds = (try? c.decode([String].self, forKey: .targetWeaknessIds)) ?? []
        hiddenTrapNote = (try? c.decode(String.self, forKey: .hiddenTrapNote)) ?? ""
        hints = (try? c.decode([String].self, forKey: .hints)) ?? []
    }
}

/// Request body for `POST /v1/coaching/evaluate-practice`.
struct VPSEvaluatePracticeRequest: Codable, Hashable, Sendable {
    var courseName: String
    var questionMarkdown: String
    var targetWeaknessIds: [String]
    var hiddenTrapNote: String
    var attemptImage: String?
    var attemptMediaType: String?
    var attemptText: String?
}

/// Response body from `POST /v1/coaching/evaluate-practice`.
struct VPSEvaluatePracticeResponse: Codable, Hashable, Sendable {
    var provider: String?
    var model: String?
    var durationMs: Int?
    var verdict: String
    var feedbackMarkdown: String
    var resolvedWeaknessIds: [String]
    var newWeaknesses: [VPSDetectedWeakness]
    /// v0.27: flashcards the student asked for in this chat. Optional and backward-compatible.
    var proposedCards: [VPSProposedCard]?

    enum CodingKeys: String, CodingKey {
        case provider, model, durationMs, verdict, feedbackMarkdown, resolvedWeaknessIds, newWeaknesses
        case proposedCards = "proposed_cards"
    }

    init(
        provider: String? = nil,
        model: String? = nil,
        durationMs: Int? = nil,
        verdict: String,
        feedbackMarkdown: String,
        resolvedWeaknessIds: [String] = [],
        newWeaknesses: [VPSDetectedWeakness] = [],
        proposedCards: [VPSProposedCard]? = nil
    ) {
        self.proposedCards = proposedCards
        self.provider = provider
        self.model = model
        self.durationMs = durationMs
        self.verdict = verdict
        self.feedbackMarkdown = feedbackMarkdown
        self.resolvedWeaknessIds = resolvedWeaknessIds
        self.newWeaknesses = newWeaknesses
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        verdict = try c.decode(String.self, forKey: .verdict)
        feedbackMarkdown = try c.decode(String.self, forKey: .feedbackMarkdown)
        resolvedWeaknessIds = (try? c.decode([String].self, forKey: .resolvedWeaknessIds)) ?? []
        newWeaknesses = (try? c.decode([VPSDetectedWeakness].self, forKey: .newWeaknesses)) ?? []
        proposedCards = try? c.decodeIfPresent([VPSProposedCard].self, forKey: .proposedCards)
    }
}

// MARK: Documents & PDF Outlines (#7)

/// Request body for `POST /v1/docs/extract-outline`.
struct VPSExtractOutlineRequest: Codable, Hashable, Sendable {
    var courseId: String?
    var relativePath: String?
    var pages: [String]?
    var outlineText: String?
}

/// Response body from `POST /v1/docs/extract-outline`.
struct VPSExtractOutlineResponse: Codable, Hashable, Sendable {
    var entries: [DocumentOutlineEntry]
    var source: String
    var pageCount: Int

    enum CodingKeys: String, CodingKey {
        case entries, source, pageCount
    }

    init(entries: [DocumentOutlineEntry], source: String, pageCount: Int) {
        self.entries = entries
        self.source = source
        self.pageCount = pageCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entries = (try? c.decode([DocumentOutlineEntry].self, forKey: .entries)) ?? []
        source = (try? c.decode(String.self, forKey: .source)) ?? "none"
        pageCount = (try? c.decode(Int.self, forKey: .pageCount)) ?? 0
    }
}

