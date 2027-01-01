import Foundation

/// Reads and writes one course's thread files: `threads/<cardID>.<install>.jsonl` (this install appends only to its own file,
/// so two app copies never write the same file) and the Pencil images in `attempts/<cardID>/`.
struct CardThreadStorage: Sendable {
    let store: FileStore
    let courseFolder: URL
    let installID: String

    private var threadsFolder: URL { courseFolder.appendingPathComponent(LibraryLayout.threadsDir, isDirectory: true) }

    private func attachmentFolder(_ cardID: String) -> URL {
        courseFolder.appendingPathComponent(ThreadLog.attachmentFolder(cardID: cardID), isDirectory: true)
    }

    private func clearMarkerURL(for cardID: String) -> URL {
        threadsFolder.appendingPathComponent("\(cardID).cleared.json")
    }

    /// The whole thread: every file for the card (both installs, conflict copies, files written by other tools),
    /// filtering out any messages/decisions older than `<cardID>.cleared.json`.
    func load(cardID: String) async -> ThreadState {
        let names = (try? await store.listDirectory(threadsFolder)) ?? []
        let clearDate = await loadClearMarkerDate(cardID: cardID, directoryItems: names)
        var files: [Data] = []
        for url in names where ThreadLog.isThreadFile(url.lastPathComponent, cardID: cardID) {
            if let data = try? await store.readData(at: url) { files.append(data) }
        }
        var merged = ThreadLog.merge(files)
        if let clearDate {
            merged.messages = merged.messages.filter { $0.at > clearDate }
            merged.decisions = merged.decisions.filter { $0.value.at > clearDate }
        }
        return merged
    }

    private func loadClearMarkerDate(cardID: String, directoryItems: [URL]) async -> Date? {
        let canonicalName = "\(cardID).cleared.json"
        let canonicalURL = clearMarkerURL(for: cardID)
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
        return latest
    }

    /// Writes a zombie-proof `.cleared.json` marker and moves local `.jsonl` & `attempts/<cardID>/` to `.trash`.
    func clearThread(cardID: String, at now: Date = Date()) async {
        do {
            try await store.ensureDirectory(threadsFolder)
            try await store.writeJSON(QuestionThreadClearMarker(rawKey: cardID, clearedAt: now), to: clearMarkerURL(for: cardID))
        } catch {
            await AppLog.shared.error("Writing clear marker for card \(cardID) failed: \(error.localizedDescription)")
        }

        let items = (try? await store.listDirectory(threadsFolder)) ?? []
        for url in items where ThreadLog.isThreadFile(url.lastPathComponent, cardID: cardID) {
            try? await store.moveToTrash(url)
        }
        let attFolder = attachmentFolder(cardID)
        if await store.exists(attFolder) {
            try? await store.moveToTrash(attFolder)
        }
    }

    func append(_ record: ThreadRecord, cardID: String) async {
        let url = threadsFolder.appendingPathComponent(ThreadLog.fileName(cardID: cardID, installID: installID))
        do { try await store.append(JSONCoding.encodeLine(record), to: url) } catch {
            await AppLog.shared.error("Saving thread for card \(cardID) failed: \(error)")
        }
    }

    /// Stores an image next to the card's thread; returns its file name.
    func saveAttachment(_ data: Data, cardID: String, name: String) async -> String? {
        let url = attachmentFolder(cardID).appendingPathComponent(name)
        do { try await store.writeData(data, to: url); return name } catch {
            await AppLog.shared.error("Saving attachment for card \(cardID) failed: \(error)")
            return nil
        }
    }

    func attachmentData(cardID: String, name: String) async -> Data? {
        guard !name.contains("/"), !name.contains("..") else { return nil }
        return try? await store.readData(at: attachmentFolder(cardID).appendingPathComponent(name))
    }
}
