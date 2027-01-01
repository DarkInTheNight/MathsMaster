import Foundation

/// Coordinated atomic persistence for the Antigravity Supervision Assistant (`AI/supervision-chat.json`).
struct SupervisionChatStorage: Sendable {
    let store: FileStore
    let fileURL: URL

    init(store: FileStore) {
        self.store = store
        self.fileURL = store.url(LibraryLayout.supervisionChatFile)
    }

    init(store: FileStore, fileURL: URL) {
        self.store = store
        self.fileURL = fileURL
    }

    func load() async -> SupervisionChatHistory {
        let dir = fileURL.deletingLastPathComponent()
        let canonicalName = fileURL.lastPathComponent
        let dirItems = (try? await store.listDirectory(dir)) ?? []
        let conflicts = dirItems.filter { DeckMerge.isConflictCopy(fileName: $0.lastPathComponent, of: canonicalName) }

        var loaded: SupervisionChatHistory?
        if await store.existsOrEvicted(fileURL) {
            do {
                loaded = try await store.readJSON(SupervisionChatHistory.self, at: fileURL)
            } catch {
                await AppLog.shared.error("Couldn't read Supervision Chat history: \(error.localizedDescription)")
            }
        }

        var mergedConflict = false
        for url in conflicts {
            if let other = try? await store.readJSON(SupervisionChatHistory.self, at: url) {
                loaded = loaded.map { SupervisionChatHistory.merge($0, other) } ?? other
                try? await store.moveToTrash(url)
                mergedConflict = true
            }
        }

        let result = loaded ?? SupervisionChatHistory()
        if mergedConflict {
            await save(result)
        }
        return result
    }

    func save(_ history: SupervisionChatHistory) async {
        var copy = history
        copy.updatedAt = Date()
        do {
            try await store.ensureDirectory(fileURL.deletingLastPathComponent())
            try await store.writeJSON(copy, to: fileURL)
        } catch {
            await AppLog.shared.error("Saving Supervision Chat history failed: \(error.localizedDescription)")
        }
    }

    func clear(existing: SupervisionChatHistory, at now: Date = Date()) async -> SupervisionChatHistory {
        let cleared = existing.cleared(at: now)
        await save(cleared)
        return cleared
    }
}
