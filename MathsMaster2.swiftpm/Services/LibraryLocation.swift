import Foundation

/// Remembers the user-picked library folder with a security-scoped bookmark (design plan §7.6).
/// Each app copy (Playgrounds, SideStore) keeps its own bookmark in its own sandbox.
@MainActor
final class LibraryLocation {
    enum LocationError: LocalizedError {
        case accessDenied

        var errorDescription: String? {
            switch self {
            case .accessDenied:
                return "iPadOS did not grant access to that folder. Choose the library folder again."
            }
        }
    }

    private let defaultsKey = "libraryFolderBookmark"
    private(set) var accessedURL: URL?
    /// Fallback scope when a newly created child folder's bookmark can't yet acquire its own access
    /// independently of its picked parent folder on iPadOS.
    private var parentAccessedURL: URL?

    var hasBookmark: Bool { UserDefaults.standard.data(forKey: defaultsKey) != nil }

    /// Resolves the saved bookmark and starts security-scoped access. Nil if none or unusable.
    func resolve() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            AppLog.shared.error("Library bookmark could not be resolved")
            return nil
        }
        guard startAccess(url) else {
            AppLog.shared.error("Security-scoped access denied for saved library bookmark: \(url.lastPathComponent)")
            return nil
        }
        stopParentAccess()
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: defaultsKey)
            AppLog.shared.info("Refreshed stale library bookmark")
        }
        return url
    }

    /// Saves a folder chosen in the document picker.
    func save(pickedFolder url: URL) throws {
        guard startAccess(url) else {
            AppLog.shared.error("Security-scoped access denied for picked folder: \(url.lastPathComponent)")
            throw LocationError.accessDenied
        }
        stopParentAccess()
        let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    /// Saves a bookmark for a newly created child folder (`folder`) while its `scopedParent` has active
    /// security-scoped access, then immediately verifies the bookmark resolves with its own access.
    /// Returns the URL to open and whether the caller must keep `scopedParent`'s access active for this session.
    func saveCreatedFolder(_ folder: URL, scopedParent: URL?) throws -> (url: URL, keepParentScope: Bool) {
        let data = try folder.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(data, forKey: defaultsKey)
        if let resolved = resolve() {
            return (resolved, false)
        }
        if let scopedParent {
            AppLog.shared.error("Created library bookmark did not resolve independently; keeping parent folder access for this session")
            if parentAccessedURL != scopedParent {
                parentAccessedURL?.stopAccessingSecurityScopedResource()
                parentAccessedURL = scopedParent
            }
            return (folder, true)
        }
        AppLog.shared.error("Created library bookmark could not start security-scoped access: \(folder.lastPathComponent)")
        throw LocationError.accessDenied
    }

    func forget() {
        accessedURL?.stopAccessingSecurityScopedResource()
        accessedURL = nil
        stopParentAccess()
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    private func startAccess(_ url: URL) -> Bool {
        guard url.startAccessingSecurityScopedResource() else { return false }
        accessedURL?.stopAccessingSecurityScopedResource()
        accessedURL = url
        return true
    }

    private func stopParentAccess() {
        parentAccessedURL?.stopAccessingSecurityScopedResource()
        parentAccessedURL = nil
    }
}
