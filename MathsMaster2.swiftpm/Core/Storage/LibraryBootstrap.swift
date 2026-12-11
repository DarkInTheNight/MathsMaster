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
        let resolver = ConflictFileResolver(root: root)

        if fm.fileExists(atPath: manifestURL.path) {
            let resolved = try resolver.readMerging(LibraryManifest.self, at: manifestURL) { a, b, aMod, bMod in
                ConflictMerge.merge(a, b, aModified: aMod, bModified: bMod)
            }
            return (resolved.value, false)
        }

        if fm.fileExists(atPath: placeholderURL.path) {
            try? fm.startDownloadingUbiquitousItem(at: manifestURL)
            // On iCloud Drive, a coordinated read waits for the download when online.
            // If it still can't be read (offline / timeout), refuse to overwrite with a fresh library.
            guard let resolved = try? resolver.readMerging(LibraryManifest.self, at: manifestURL, merge: { a, b, aMod, bMod in
                ConflictMerge.merge(a, b, aModified: aMod, bModified: bMod)
            }) else {
                throw LibraryBootstrapError.evictedInICloud
            }
            return (resolved.value, false)
        }

        if !resolver.conflictCopies(for: manifestURL).isEmpty {
            let resolved = try resolver.readMerging(LibraryManifest.self, at: manifestURL) { a, b, aMod, bMod in
                ConflictMerge.merge(a, b, aModified: aMod, bModified: bMod)
            }
            return (resolved.value, false)
        }

        let manifest = LibraryManifest.makeNew()
        for dir in LibraryLayout.standardDirectories {
            try fm.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try ConflictFileResolver.coordinatedWrite(try JSONCoding.encode(manifest), to: manifestURL)
        return (manifest, true)
    }
}
