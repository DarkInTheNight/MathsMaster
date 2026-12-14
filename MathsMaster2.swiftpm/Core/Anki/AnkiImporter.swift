import Foundation
import CryptoKit

/// The library file operations the importer needs (paths are library-relative, `/`-separated).
/// The app implements it with `FileStore` (coordinated, iCloud-safe); tests use a temp folder.
protocol AnkiImportIO: Sendable {
    func read(_ path: String) async throws -> Data?
    func write(_ data: Data, to path: String) async throws
    func append(_ data: Data, to path: String) async throws
    /// File names (not paths) directly inside a folder; empty if it doesn't exist.
    func list(_ folder: String) async throws -> [String]
}

struct AnkiCourseTarget: Hashable, Sendable {
    var courseID: UUID
    /// Relative folder, e.g. "Courses/Methods".
    var folder: String
}

struct AnkiImportProgress: Sendable, Equatable {
    var stage: String
    /// 0...1, or nil when the length isn't known.
    var fraction: Double?
}

struct AnkiImportSummary: Hashable, Sendable {
    var cardsAdded = 0
    /// Cards already in the library from an earlier import (same stable id): left as they are.
    var cardsAlreadyThere = 0
    /// Cards you deleted in the app earlier; not brought back.
    var cardsDeletedLocally = 0
    /// Cards of decks you chose to skip, or that couldn't be read.
    var cardsSkipped = 0
    var reviewsAdded = 0
    var reviewsAlreadyThere = 0
    /// Review lines for cards that aren't imported, or that couldn't be read.
    var reviewsSkipped = 0
    var mediaStored = 0
    var mediaFailed = 0
    /// Cards Anki had scheduled but whose review history the package doesn't contain; they start as new.
    var cardsWithoutHistory = 0
    var cardsPerCourse: [UUID: Int] = [:]

    var totalCards: Int { cardsAdded + cardsAlreadyThere + cardsDeletedLocally + cardsSkipped }
}

enum AnkiImporter {
    static let importLogFolder = "Reviews/anki-import"

    /// Writes the converted decks into the library: cards into each course's `cards.json`, review lines into
    /// `Reviews/anki-import/<install>-<yyyy-MM>.jsonl`, media into `cards-media/`.
    /// Safe to repeat: card and review ids are stable, so a second run adds only what is new.
    /// - Parameters:
    ///   - targets: Anki deck id → course. Decks not listed are skipped.
    ///   - fetchMedia: downloads one media file by name.
    ///   - installID: this install's id (each install writes its own import log files, so iCloud never conflicts).
    static func apply(_ result: AnkiImportResult,
                      targets: [String: AnkiCourseTarget],
                      installID: String,
                      io: any AnkiImportIO,
                      fetchMedia: @Sendable (String) async throws -> Data,
                      now: Date = Date(),
                      progress: @Sendable (AnkiImportProgress) -> Void = { _ in }) async throws -> AnkiImportSummary {
        var summary = AnkiImportSummary()
        summary.cardsSkipped += result.malformedCards
        summary.reviewsSkipped += result.malformedReviews

        // Group the cards by destination course.
        var byCourse: [UUID: (target: AnkiCourseTarget, cards: [AnkiImportResult.WireCard], decks: [AnkiImportResult.Deck])] = [:]
        var courseOrder: [UUID] = []
        for deck in result.decks {
            guard let target = targets[deck.id] else { continue }
            if byCourse[target.courseID] == nil { byCourse[target.courseID] = (target, [], []); courseOrder.append(target.courseID) }
            byCourse[target.courseID]?.decks.append(deck)
        }
        let deckTarget = targets
        for card in result.cards {
            if let target = deckTarget[card.deck] { byCourse[target.courseID]?.cards.append(card) } else { summary.cardsSkipped += 1 }
        }

        // Media referenced by each course's cards.
        let mediaByName = Dictionary(result.media.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var mappedCardIDs = Set<UUID>()
        let totalMedia = max(1, result.media.count)
        var mediaDone = 0

        for courseID in courseOrder {
            guard let group = byCourse[courseID] else { continue }
            let target = group.target
            let deckPath = target.folder + "/" + LibraryLayout.deckFile
            var deck: DeckFile
            if let data = try await io.read(deckPath) {
                // A deck file that exists but can't be read must never be overwritten with a fresh one.
                deck = try JSONCoding.decode(DeckFile.self, from: data)
            } else {
                deck = DeckFile(courseID: courseID, cards: [])
            }
            var changed = false
            if deck.scheduler == nil, let s = group.decks.compactMap(\.scheduler).first { deck.scheduler = s; changed = true }
            var existing: [UUID: Card] = [:]
            for card in deck.cards { existing[card.id] = card }

            // Which media names does this course need? (cards still to be added only)
            var newCards: [AnkiImportResult.WireCard] = []
            for wire in CourseOrder.ankiSorted(group.cards) {
                mappedCardIDs.insert(wire.id)
                if let old = existing[wire.id] {
                    if old.isDeleted { summary.cardsDeletedLocally += 1 } else { summary.cardsAlreadyThere += 1 }
                } else {
                    newCards.append(wire)
                }
            }
            var renames: [String: String] = [:]
            var needed: [String] = []
            var seen = Set<String>()
            for wire in newCards {
                for name in referencedMedia(in: wire.front) + referencedMedia(in: wire.back) where seen.insert(name).inserted {
                    needed.append(name)
                }
            }
            for name in needed {
                try Task.checkCancellation()
                progress(AnkiImportProgress(stage: "Images (\(mediaDone + 1) of \(totalMedia))", fraction: Double(mediaDone) / Double(totalMedia) * 0.5))
                mediaDone += 1
                guard mediaByName[name] != nil else { summary.mediaFailed += 1; continue }
                do {
                    let data = try await fetchMedia(name)
                    let stored = try await storeMedia(data, name: name, folder: target.folder + "/" + LibraryLayout.cardsMediaDir, io: io)
                    if stored != name { renames[name] = stored }
                    summary.mediaStored += 1
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    summary.mediaFailed += 1
                }
            }

            for (i, wire) in newCards.enumerated() {
                if i % 500 == 0 {
                    progress(AnkiImportProgress(stage: "Cards", fraction: 0.5 + 0.25 * Double(i) / Double(max(1, newCards.count))))
                    try Task.checkCancellation()
                }
                var made = makeCard(wire, courseID: courseID, renames: renames, now: now)
                made.courseOrder = (deck.cards.compactMap(\.courseOrder).max() ?? 0) + 1
                deck.cards.append(made)
                summary.cardsAdded += 1
                summary.cardsPerCourse[courseID, default: 0] += 1
            }
            progress(AnkiImportProgress(stage: "Saving \(deck.cards.count) cards", fraction: 0.75))
            if changed || !newCards.isEmpty {
                try await io.write(try JSONCoding.encode(deck), to: deckPath)
            }
        }

        // Review history: only for cards in mapped decks, only lines not already stored.
        progress(AnkiImportProgress(stage: "Review history", fraction: 0.8))
        var haveIDs = Set<UUID>()
        for name in try await io.list(importLogFolder) where name.hasSuffix(".jsonl") {
            if let data = try await io.read(importLogFolder + "/" + name) {
                for line in JSONCoding.decodeLines(ReviewIDOnly.self, from: data) { haveIDs.insert(line.id) }
            }
        }
        var linesByFile: [String: Data] = [:]
        var fileOrder: [String] = []
        var cardsWithReviews = Set<UUID>()
        for var review in result.reviews {
            guard mappedCardIDs.contains(review.card) else { summary.reviewsSkipped += 1; continue }
            cardsWithReviews.insert(review.card)
            guard haveIDs.insert(review.id).inserted else { summary.reviewsAlreadyThere += 1; continue }
            if review.source == nil { review.source = "anki" }
            let path = reviewFilePath(installID: installID, date: review.t)
            if linesByFile[path] == nil { linesByFile[path] = Data(); fileOrder.append(path) }
            linesByFile[path]?.append(try JSONCoding.encodeLine(review))
            summary.reviewsAdded += 1
        }
        for (i, path) in fileOrder.sorted().enumerated() {
            try Task.checkCancellation()
            progress(AnkiImportProgress(stage: "Writing review history", fraction: 0.8 + 0.2 * Double(i) / Double(max(1, fileOrder.count))))
            if let data = linesByFile[path] { try await io.append(data, to: path) }
        }
        for wire in result.cards where mappedCardIDs.contains(wire.id) && !cardsWithReviews.contains(wire.id) {
            if let t = wire.ankiType, t != "new" { summary.cardsWithoutHistory += 1 }
        }
        progress(AnkiImportProgress(stage: "Done", fraction: 1))
        return summary
    }

    // MARK: Pieces (internal for tests)

    private struct ReviewIDOnly: Decodable { var id: UUID }

    static func makeCard(_ wire: AnkiImportResult.WireCard, courseID: UUID, renames: [String: String], now: Date) -> Card {
        let front = rewriteMedia(wire.front, renames: renames)
        let back = rewriteMedia(wire.back, renames: renames)
        var origin = CardOrigin(kind: .anki)
        origin.ankiNoteID = wire.noteID
        origin.ankiGUID = wire.noteGUID
        let created = wire.createdAt ?? now
        return Card(id: wire.id, courseID: courseID, front: front, back: back,
                    label: wire.label ?? CardLabel.infer(fromFront: front), lecture: wire.lecture, tags: wire.tags,
                    flagged: wire.flagged, suspended: wire.suspended, origin: origin,
                    createdAt: created, updatedAt: wire.updatedAt ?? created)
    }

    /// `Reviews/anki-import/<first 8 of install id>-<yyyy-MM>.jsonl` (UTC month).
    static func reviewFilePath(installID: String, date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        let c = cal.dateComponents([.year, .month], from: date)
        return String(format: "%@/%@-%04d-%02d.jsonl", importLogFolder, String(installID.prefix(8)), c.year ?? 1970, c.month ?? 1)
    }

    /// File names used by `<img src="…">` in the HTML (relative ones only).
    static func referencedMedia(in html: String) -> [String] {
        guard html.contains("src") else { return [] }
        var names: [String] = []
        let pattern = #"<img\b[^>]*?\bsrc\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let ns = html as NSString
        for m in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            for g in 1...2 where m.range(at: g).location != NSNotFound {
                let raw = ns.substring(with: m.range(at: g))
                let name = raw.removingPercentEncoding ?? raw
                if !name.isEmpty, !name.contains("://"), !name.hasPrefix("data:") { names.append(name) }
            }
        }
        return names
    }

    /// Points `<img src>` at the renamed copies in `cards-media/`.
    static func rewriteMedia(_ html: String, renames: [String: String]) -> String {
        guard !renames.isEmpty else { return html }
        var out = html
        for (old, new) in renames {
            for variant in Set([old, old.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? old]) {
                out = out.replacingOccurrences(of: "src=\"\(variant)\"", with: "src=\"\(new)\"")
                out = out.replacingOccurrences(of: "src='\(variant)'", with: "src='\(new)'")
            }
        }
        return out
    }

    /// Stores a media file in `folder`; returns the name it ended up under. Same name and same bytes are reused;
    /// same name with different bytes gets a short hash prefix.
    static func storeMedia(_ data: Data, name: String, folder: String, io: any AnkiImportIO) async throws -> String {
        let safe = LibraryLayout.safeFileName(name)
        if let existing = try await io.read(folder + "/" + safe) {
            if existing == data { return safe }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(8)
            let alt = "\(digest)-\(safe)"
            try await io.write(data, to: folder + "/" + alt)
            return alt
        }
        try await io.write(data, to: folder + "/" + safe)
        return safe
    }
}
