import Foundation

/// Opens the library at `root`, creating the standard layout only if there is no `library.json` yet.
/// An existing library is only read, never overwritten or re-initialised (a new app copy with a
/// fresh bundle ID and sandbox points at the same iCloud folder).
enum LibraryBootstrap {
    static func openOrCreate(root: URL) throws -> (manifest: LibraryManifest, created: Bool) {
        let fm = FileManager.default
        let manifestURL = root.appendingPathComponent(LibraryLayout.manifestFile)
        if fm.fileExists(atPath: manifestURL.path) {
            let data = try Data(contentsOf: manifestURL)
            return (try JSONCoding.decode(LibraryManifest.self, from: data), false)
        }
        let manifest = LibraryManifest.makeNew()
        for dir in LibraryLayout.standardDirectories {
            try fm.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try JSONCoding.encode(manifest).write(to: manifestURL, options: .atomic)
        return (manifest, true)
    }
}
