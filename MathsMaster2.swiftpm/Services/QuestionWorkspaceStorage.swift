import Foundation

/// Coordinated on-disk storage for per-question AI chat threads, live working snapshots,
/// and persistent Theory Mini-Decks inside `<document.packageURL>/{threads,attempts,theory}/`.
struct QuestionWorkspaceStorage: Sendable {
    let store: FileStore
    let packageURL: URL
    let installID: String

    var threadsDir: URL { packageURL.appendingPathComponent(LibraryLayout.threadsDir, isDirectory: true) }
    var attemptsDir: URL { packageURL.appendingPathComponent(LibraryLayout.attemptsDir, isDirectory: true) }
    var theoryDir: URL { packageURL.appendingPathComponent(LibraryLayout.questionTheoryDir, isDirectory: true) }

    func attachmentsFolder(for key: QuestionStorageKey) -> URL {
        attemptsDir.appendingPathComponent(key.rawKey, isDirectory: true)
    }

    func clearMarkerURL(for rawKey: String) -> URL {
        threadsDir.appendingPathComponent("\(rawKey).cleared.json")
    }

    func theoryDeckURL(for rawKey: String) -> URL {
        theoryDir.appendingPathComponent("\(rawKey).json")
    }

    // MARK: Chat Threads

    /// Loads and merges all `.jsonl` files for `key.rawKey`, filtering out any messages older than
    /// `<rawKey>.cleared.json` (zombie-proof across offline devices syncing via iCloud).
    func loadThread(key: QuestionStorageKey) async -> ThreadState {
        let items = (try? await store.listDirectory(threadsDir)) ?? []
        let clearDate = await loadClearMarkerDate(rawKey: key.rawKey, directoryItems: items)

        let prefix = key.rawKey + "."
        let exact = key.rawKey + ".jsonl"
        var files: [Data] = []
        for url in items {
            let name = url.lastPathComponent
            guard name.hasSuffix(".jsonl"), (name.hasPrefix(prefix) || name == exact || ThreadLog.isThreadFile(name, cardID: key.rawKey)) else {
                continue
            }
            if let data = try? await store.readData(at: url) {
                files.append(data)
            }
        }
        var merged = ThreadLog.merge(files)
        if let clearDate {
            merged.messages = merged.messages.filter { $0.at > clearDate }
            merged.decisions = merged.decisions.filter { $0.value.at > clearDate }
        }
        return merged
    }

    private func loadClearMarkerDate(rawKey: String, directoryItems: [URL]) async -> Date? {
        let canonicalName = "\(rawKey).cleared.json"
        let canonicalURL = clearMarkerURL(for: rawKey)
        var latest: Date?

        if await store.existsOrEvicted(canonicalURL),
           let marker = try? await store.readJSON(QuestionThreadClearMarker.self, at: canonicalURL) {
            latest = marker.clearedAt
        }
        for url in directoryItems where DeckMerge.isConflictCopy(fileName: url.lastPathComponent, of: canonicalName) {
            if let other = try? await store.readJSON(QuestionThreadClearMarker.self, at: url) {
                latest = latest.map { max($0, other.clearedAt) } ?? other.clearedAt
                try? await store.moveToTrash(url)
            }
        }
        if let latest, latest != (try? await store.readJSON(QuestionThreadClearMarker.self, at: canonicalURL))?.clearedAt {
            try? await store.ensureDirectory(threadsDir)
            try? await store.writeJSON(QuestionThreadClearMarker(rawKey: rawKey, clearedAt: latest), to: canonicalURL)
        }
        return latest
    }

    func appendRecord(_ record: ThreadRecord, key: QuestionStorageKey) async {
        let url = threadsDir.appendingPathComponent(ThreadLog.fileName(cardID: key.rawKey, installID: installID))
        do {
            try await store.ensureDirectory(threadsDir)
            try await store.append(JSONCoding.encodeLine(record), to: url)
        } catch {
            await AppLog.shared.error("Saving question chat record for \(key.rawKey) failed: \(error.localizedDescription)")
        }
    }

    func saveAttachment(_ data: Data, key: QuestionStorageKey, name: String) async -> String? {
        let folder = attachmentsFolder(for: key)
        let url = folder.appendingPathComponent(name)
        do {
            try await store.ensureDirectory(folder)
            try await store.writeData(data, to: url)
            return name
        } catch {
            await AppLog.shared.error("Saving question attachment \(name) failed: \(error.localizedDescription)")
            return nil
        }
    }

    func attachmentData(key: QuestionStorageKey, name: String) async -> Data? {
        guard !name.contains("/"), !name.contains("..") else { return nil }
        return try? await store.readData(at: attachmentsFolder(for: key).appendingPathComponent(name))
    }

    /// Writes a zombie-proof `.cleared.json` marker and moves local `.jsonl` & `attempts/<rawKey>/` to `.trash`.
    func clearThread(key: QuestionStorageKey, at now: Date = Date()) async {
        do {
            try await store.ensureDirectory(threadsDir)
            try await store.writeJSON(QuestionThreadClearMarker(rawKey: key.rawKey, clearedAt: now), to: clearMarkerURL(for: key.rawKey))
        } catch {
            await AppLog.shared.error("Writing clear marker for \(key.rawKey) failed: \(error.localizedDescription)")
        }

        let items = (try? await store.listDirectory(threadsDir)) ?? []
        let prefix = key.rawKey + "."
        let exact = key.rawKey + ".jsonl"
        for url in items {
            let name = url.lastPathComponent
            if name.hasSuffix(".jsonl"), (name.hasPrefix(prefix) || name == exact) {
                try? await store.moveToTrash(url)
            }
        }
        let attFolder = attachmentsFolder(for: key)
        if await store.exists(attFolder) {
            try? await store.moveToTrash(attFolder)
        }
    }

    /// Fast startup scan returning the set of `rawKey`s that currently have non-empty saved chat history.
    func scanChatKeys() async -> Set<String> {
        let items = (try? await store.listDirectory(threadsDir)) ?? []
        var candidates = Set<String>()
        for url in items {
            let name = url.lastPathComponent
            guard name.hasSuffix(".jsonl"), !name.hasPrefix(".") else { continue }
            let stem = LibraryLayout.stripExtension(name)
            // `<rawKey>.<install8>` -> `<rawKey>`
            if let dot = stem.lastIndex(of: ".") {
                candidates.insert(String(stem[..<dot]))
            } else {
                candidates.insert(stem)
            }
        }
        var nonEmpty = Set<String>()
        for rawKey in candidates {
            let dummy = QuestionStorageKey(rawKey: rawKey, serverThreadID: rawKey, triposQuestionID: nil, questionNumber: 1)
            let state = await loadThread(key: dummy)
            if !state.messages.isEmpty {
                nonEmpty.insert(rawKey)
            }
        }
        return nonEmpty
    }

    // MARK: Persistent Theory Mini-Decks

    /// Eviction-safe load of `theory/<rawKey>.json`, merging any iCloud conflict copies deterministically.
    func loadTheoryDeck(rawKey: String) async -> QuestionTheoryDeck? {
        let canonicalName = "\(rawKey).json"
        let canonicalURL = theoryDeckURL(for: rawKey)
        let dirItems = (try? await store.listDirectory(theoryDir)) ?? []
        let conflicts = dirItems.filter { DeckMerge.isConflictCopy(fileName: $0.lastPathComponent, of: canonicalName) }

        var loaded: QuestionTheoryDeck?
        if await store.existsOrEvicted(canonicalURL) {
            do {
                loaded = try await store.readJSON(QuestionTheoryDeck.self, at: canonicalURL)
            } catch {
                await AppLog.shared.error("Couldn't read theory deck \(canonicalName) (evicted/offline): \(error.localizedDescription)")
                return nil
            }
        }

        var mergedConflict = false
        for url in conflicts {
            if let other = try? await store.readJSON(QuestionTheoryDeck.self, at: url) {
                loaded = loaded.map { QuestionTheoryDeck.merge($0, other) } ?? other
                try? await store.moveToTrash(url)
                mergedConflict = true
            }
        }

        if mergedConflict, let deck = loaded {
            try? await store.writeJSON(deck, to: canonicalURL)
        }
        return loaded
    }

    func saveTheoryDeck(_ deck: QuestionTheoryDeck) async {
        let url = theoryDeckURL(for: deck.storageKey)
        do {
            try await store.ensureDirectory(theoryDir)
            try await store.writeJSON(deck, to: url)
        } catch {
            await AppLog.shared.error("Saving theory deck \(deck.storageKey) failed: \(error.localizedDescription)")
        }
    }

    /// Scans `theory/*.json` once on document open for `0 ms` question switching.
    func scanTheoryDecks() async -> [String: QuestionTheoryDeck] {
        let items = (try? await store.listDirectory(theoryDir)) ?? []
        var keys = Set<String>()
        for url in items {
            let name = url.lastPathComponent
            guard name.hasSuffix(".json"), !name.hasPrefix(".") else { continue }
            let stem = LibraryLayout.stripExtension(name)
            guard !DeckMerge.hasConflictSuffix(stem) else { continue }
            keys.insert(stem)
        }
        var result: [String: QuestionTheoryDeck] = [:]
        for rawKey in keys {
            if let deck = await loadTheoryDeck(rawKey: rawKey) {
                result[rawKey] = deck
            }
        }
        return result
    }

    // MARK: Two-Phase Sheet Band Renumbering

    /// Safely remaps non-Tripos `q<old>` files across `threads/`, `attempts/`, and `theory/` using
    /// two-phase staging (`.tmp-remap-<uuid>-...`) so swaps like `Q3 <-> Q4` never collide or overwrite.
    func remapSheetQuestions(renumberMap: [Int: Int], deletedNumbers: Set<Int>) async {
        let changed = renumberMap.filter { $0.key != $0.value }
        guard !changed.isEmpty || !deletedNumbers.isEmpty else { return }

        let token = UUID().uuidString.prefix(8)

        // 1. Trash files for deleted questions (that weren't remapped).
        for deleted in deletedNumbers where renumberMap[deleted] == nil {
            let rawKey = "q\(deleted)"
            let dummy = QuestionStorageKey(rawKey: rawKey, serverThreadID: rawKey, triposQuestionID: nil, questionNumber: deleted)
            await clearThread(key: dummy)
            let theoryURL = theoryDeckURL(for: rawKey)
            if await store.exists(theoryURL) {
                try? await store.moveToTrash(theoryURL)
            }
        }

        guard !changed.isEmpty else { return }

        // Helper for two-phase coordinated rename within a directory.
        func twoPhaseMove(_ moves: [(from: URL, to: URL)]) {
            var staged: [(tmp: URL, final: URL)] = []
            for move in moves {
                guard FileManager.default.fileExists(atPath: move.from.path) else { continue }
                let tmp = move.from.deletingLastPathComponent()
                    .appendingPathComponent(".tmp-remap-\(token)-\(UUID().uuidString.prefix(6))")
                do {
                    try FileStore.coordinatedMove(move.from, tmp)
                    staged.append((tmp, move.to))
                } catch {
                    // Best-effort: skip missing/locked item.
                }
            }
            for item in staged {
                try? FileStore.coordinatedMove(item.tmp, item.final)
            }
        }

        // 2. Remap `threads/q<old>.*` -> `threads/q<new>.*`
        let threadItems = (try? await store.listDirectory(threadsDir)) ?? []
        var threadMoves: [(URL, URL)] = []
        for (oldN, newN) in changed {
            let oldPrefix = "q\(oldN)."
            let newPrefix = "q\(newN)."
            for url in threadItems where url.lastPathComponent.hasPrefix(oldPrefix) {
                let suffix = String(url.lastPathComponent.dropFirst(oldPrefix.count))
                threadMoves.append((url, threadsDir.appendingPathComponent(newPrefix + suffix)))
            }
        }
        twoPhaseMove(threadMoves)

        // 3. Remap `attempts/q<old>` -> `attempts/q<new>`
        var attemptMoves: [(URL, URL)] = []
        for (oldN, newN) in changed {
            attemptMoves.append((
                attemptsDir.appendingPathComponent("q\(oldN)", isDirectory: true),
                attemptsDir.appendingPathComponent("q\(newN)", isDirectory: true)
            ))
        }
        twoPhaseMove(attemptMoves)

        // 4. Remap `theory/q<old>.json` -> `theory/q<new>.json` and update `storageKey` + `questionNumber` inside.
        var theoryMoves: [(URL, URL)] = []
        for (oldN, newN) in changed {
            theoryMoves.append((theoryDeckURL(for: "q\(oldN)"), theoryDeckURL(for: "q\(newN)")))
        }
        twoPhaseMove(theoryMoves)
        for (_, newN) in changed {
            let newKey = "q\(newN)"
            if var deck = await loadTheoryDeck(rawKey: newKey) {
                deck.questionNumber = newN
                deck.storageKey = newKey
                await saveTheoryDeck(deck)
            }
        }
    }
}
