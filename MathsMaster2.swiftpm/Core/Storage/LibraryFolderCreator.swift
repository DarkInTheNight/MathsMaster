import Foundation

/// Creates (or reopens) the library folder inside a parent folder the user picked, so the library
/// name is typed in the app's own text field rather than the system picker's "New folder" field.
enum LibraryFolderCreator {
    static let defaultName = "MathsMaster"

    enum CreateError: Error, Equatable, LocalizedError {
        case notAFolder(String)
        var errorDescription: String? {
            switch self {
            case .notAFolder(let name): return "A file called \\"\\(name)\\" already exists there. Choose another name."
            }
        }
    }

    /// A folder name safe to create: trimmed, no path separators, not empty or dot-only.
    static func sanitisedName(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? defaultName : cleaned
    }

    /// Returns the library folder `parent/name`, creating it only if missing. An existing folder
    /// is returned as is (never emptied or replaced); `existed` says which happened.
    static func createFolder(named raw: String, in parent: URL) throws -> (url: URL, existed: Bool) {
        let name = sanitisedName(raw)
        let url = parent.appendingPathComponent(name, isDirectory: true)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) {
            guard isDir.boolValue else { throw CreateError.notAFolder(name) }
            return (url, true)
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return (url, false)
    }
}
