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

    /// The whole thread: every file for the card (both installs, conflict copies, files written by other tools).
    func load(cardID: String) async -> ThreadState {
        let names = (try? await store.listDirectory(threadsFolder)) ?? []
        var files: [Data] = []
        for url in names where ThreadLog.isThreadFile(url.lastPathComponent, cardID: cardID) {
            if let data = try? await store.readData(at: url) { files.append(data) }
        }
        return ThreadLog.merge(files)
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
