import Foundation

/// Coordinated atomic persistence for Deck Chat (`Courses/<Course>/deck-chat.json` or `AI/deck-chat.json`).
struct DeckChatStorage: Sendable {
    let store: FileStore
    let fileURL: URL

    init(store: FileStore, courseFolder: URL?) {
        self.store = store
        if let courseFolder {
            self.fileURL = courseFolder.appendingPathComponent(LibraryLayout.deckChatFile)
        } else {
            self.fileURL = store.url(LibraryLayout.globalDeckChatFile)
        }
    }

    init(store: FileStore, fileURL: URL) {
        self.store = store
        self.fileURL = fileURL
    }

    /// Loads `deck-chat.json`, merging any iCloud conflict copies deterministically.
    func load() async -> DeckChatHistory {
        let dir = fileURL.deletingLastPathComponent()
        let canonicalName = fileURL.lastPathComponent
        let dirItems = (try? await store.listDirectory(dir)) ?? []
        let conflicts = dirItems.filter { DeckMerge.isConflictCopy(fileName: $0.lastPathComponent, of: canonicalName) }

        var loaded: DeckChatHistory?
        if await store.existsOrEvicted(fileURL) {
            do {
                loaded = try await store.readJSON(DeckChatHistory.self, at: fileURL)
            } catch {
                await AppLog.shared.error("Couldn't read Deck Chat history \(canonicalName): \(error.localizedDescription)")
            }
        }

        var mergedConflict = false
        for url in conflicts {
            if let other = try? await store.readJSON(DeckChatHistory.self, at: url) {
                loaded = loaded.map { DeckChatHistory.merge($0, other) } ?? other
                try? await store.moveToTrash(url)
                mergedConflict = true
            }
        }

        let result = loaded ?? DeckChatHistory()
        if mergedConflict {
            await save(result)
        }
        return result
    }

    /// Atomically writes `history` to disk.
    func save(_ history: DeckChatHistory) async {
        var copy = history
        copy.updatedAt = Date()
        do {
            try await store.ensureDirectory(fileURL.deletingLastPathComponent())
            try await store.writeJSON(copy, to: fileURL)
        } catch {
            await AppLog.shared.error("Saving Deck Chat history failed: \(error.localizedDescription)")
        }
    }

    /// Clears conversation history with a zombie-proof `clearedAt` marker and saves atomically.
    func clear(existing: DeckChatHistory, at now: Date = Date()) async -> DeckChatHistory {
        let cleared = existing.cleared(at: now)
        await save(cleared)
        return cleared
    }
}
