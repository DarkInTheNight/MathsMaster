import Foundation

enum LibraryBootstrapError: Error, Equatable, LocalizedError {
    case evictedInICloud

    var errorDescription: String? {
        switch self {
        case .evictedInICloud:
            return "library.json is stored in iCloud and hasn't finished downloading yet. Wait a moment and try opening the library again."
        }
    }
}

/// Opens the library at `root`, creating the standard layout only if neither `library.json` nor
/// an evicted iCloud placeholder (`.library.json.icloud`) exists yet.
/// An existing library is only read (under `NSFileCoordinator`), never overwritten or re-initialised
/// (a new app copy with a fresh bundle ID and sandbox points at the same iCloud folder).
enum LibraryBootstrap {
    static func openOrCreate(root: URL) throws -> (manifest: LibraryManifest, created: Bool) {
        let fm = FileManager.default
        let manifestURL = root.appendingPathComponent(LibraryLayout.manifestFile)
        let placeholderURL = LibraryLayout.iCloudPlaceholderURL(for: manifestURL)

        if fm.fileExists(atPath: manifestURL.path) {
            let data = try coordinatedRead(at: manifestURL)
            return (try JSONCoding.decode(LibraryManifest.self, from: data), false)
        }

        if fm.fileExists(atPath: placeholderURL.path) {
            try? fm.startDownloadingUbiquitousItem(at: manifestURL)
            // On iCloud Drive, a coordinated read waits for the download when online.
            // If it still can't be read (offline / timeout), refuse to overwrite with a fresh library.
            guard let data = try? coordinatedRead(at: manifestURL) else {
                throw LibraryBootstrapError.evictedInICloud
            }
            return (try JSONCoding.decode(LibraryManifest.self, from: data), false)
        }

        let manifest = LibraryManifest.makeNew()
        for dir in LibraryLayout.standardDirectories {
            try fm.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try coordinatedWrite(try JSONCoding.encode(manifest), to: manifestURL)
        return (manifest, true)
    }

    private static func coordinatedRead(at url: URL) throws -> Data {
        var coordinationError: NSError?
        var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            result = Result { try Data(contentsOf: readURL) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    private static func coordinatedWrite(_ data: Data, to url: URL) throws {
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { writeURL in
            do { try data.write(to: writeURL, options: .atomic) } catch { writeError = error }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }
}
