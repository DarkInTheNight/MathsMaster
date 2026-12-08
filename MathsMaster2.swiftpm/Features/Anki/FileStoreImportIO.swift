import Foundation

/// `AnkiImportIO` on the library folder, through `FileStore` (coordinated, iCloud-safe).
struct FileStoreImportIO: AnkiImportIO {
    let store: FileStore

    func read(_ path: String) async throws -> Data? {
        let url = store.url(path)
        guard await store.exists(url) else { return nil }
        return try await store.readData(at: url)
    }

    func write(_ data: Data, to path: String) async throws {
        try await store.writeData(data, to: store.url(path))
    }

    func append(_ data: Data, to path: String) async throws {
        try await store.append(data, to: store.url(path))
    }

    func list(_ folder: String) async throws -> [String] {
        try await store.listDirectory(store.url(folder)).map(\.lastPathComponent)
    }
}
