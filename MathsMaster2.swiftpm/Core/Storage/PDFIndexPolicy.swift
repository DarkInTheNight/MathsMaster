import Foundation

/// v0.18: the safety rules for the background PDF full-text indexer (`PDFPageIndexer`).
///
/// Pure Foundation so the decisions are unit-tested in CI. They exist because the v0.17 indexer opened every PDF of a
/// real library (120 PDFs, 326 MB, one file of 81 MB) in a tight loop right after launch, which can get the app killed
/// by iPadOS (memory), and could silently trigger iCloud downloads of PDFs that were evicted from the device.
enum PDFIndexPolicy {
    /// Files bigger than this are never opened by the indexer (scanned past papers / huge scans).
    static let maxFileBytes: Int64 = 40 * 1_024 * 1_024
    /// Only the first pages of very long documents are indexed.
    static let maxPagesPerDocument = 400
    /// Per-page text is capped so one pathological page can't bloat the cache.
    static let maxCharactersPerPage = 30_000
    /// Quiet period after the last library rescan before any PDF is opened (launch must stay 100% smooth).
    static let startupDelayMilliseconds = 3_000
    /// Pause between two PDFs so typing, ink and search keep priority.
    static let betweenDocumentsMilliseconds = 60
    /// PDFKit/CoreGraphics parsing can recurse deeply; background threads only get ~512 KB by default.
    static let extractionStackBytes = 16 * 1_024 * 1_024

    enum FileState: Equatable, Sendable {
        /// Readable right now without any download.
        case local(PDFIndexStamp)
        case missing
        /// An iCloud placeholder / evicted file: opening it would force a download, so it is skipped for now.
        case notDownloaded
        case tooLarge
    }

    /// `true` for the `.name.pdf.icloud` placeholders iCloud Drive leaves for evicted files.
    static func isICloudPlaceholderName(_ fileName: String) -> Bool {
        fileName.hasPrefix(".") && fileName.hasSuffix(".icloud")
    }

    /// Decides from file metadata only (never reads file content, never triggers a download).
    static func fileState(of url: URL) -> FileState {
        if isICloudPlaceholderName(url.lastPathComponent) { return .notDownloaded }
        let keys: Set<URLResourceKey> = [
            .fileSizeKey, .contentModificationDateKey, .isRegularFileKey,
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else { return .missing }
        if values.isRegularFile == false { return .missing }
        if values.isUbiquitousItem == true {
            let status = values.ubiquitousItemDownloadingStatus
            if status != .current && status != .downloaded { return .notDownloaded }
        }
        guard let size = values.fileSize, size > 0,
              let mtime = values.contentModificationDate?.timeIntervalSince1970 else {
            return .missing
        }
        if Int64(size) > maxFileBytes { return .tooLarge }
        return .local(PDFIndexStamp(mtime: mtime, size: Int64(size)))
    }

    /// Clamps an extracted page's text before it is stored.
    static func clamp(pageText: String) -> String {
        pageText.count > maxCharactersPerPage ? String(pageText.prefix(maxCharactersPerPage)) : pageText
    }
}

/// Crash-loop breaker for the PDF indexer: the document being opened is recorded in `UserDefaults` BEFORE PDFKit
/// touches it and cleared right after. If the app dies in between (PDFKit crash, memory kill), the next launch finds
/// the leftover marker and permanently quarantines that exact file (id + size) so one bad PDF can never crash the
/// app again on every launch.
struct PDFIndexCrashGuard: @unchecked Sendable {
    private let defaults: UserDefaults
    private let currentKey = "pdfIndexer.inFlight"
    private let poisonedKey = "pdfIndexer.quarantined"
    private static let maxQuarantined = 500

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func token(documentID: UUID, size: Int64) -> String {
        "\(documentID.uuidString)|\(size)"
    }

    /// Call once per indexing pass, before any PDF is opened: quarantines whatever was in flight when the app died.
    func recoverFromPreviousCrash() {
        guard let leftover = defaults.string(forKey: currentKey) else { return }
        var list = defaults.stringArray(forKey: poisonedKey) ?? []
        if !list.contains(leftover) { list.append(leftover) }
        if list.count > Self.maxQuarantined { list.removeFirst(list.count - Self.maxQuarantined) }
        defaults.set(list, forKey: poisonedKey)
        defaults.removeObject(forKey: currentKey)
    }

    func isQuarantined(documentID: UUID, size: Int64) -> Bool {
        (defaults.stringArray(forKey: poisonedKey) ?? []).contains(Self.token(documentID: documentID, size: size))
    }

    func begin(documentID: UUID, size: Int64) {
        defaults.set(Self.token(documentID: documentID, size: size), forKey: currentKey)
    }

    func end() {
        defaults.removeObject(forKey: currentKey)
    }

    func clearQuarantine() {
        defaults.removeObject(forKey: poisonedKey)
        defaults.removeObject(forKey: currentKey)
    }
}
