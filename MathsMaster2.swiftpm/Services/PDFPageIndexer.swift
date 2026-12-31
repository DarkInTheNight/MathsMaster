import Foundation
import PDFKit

/// v0.17/v0.18: low-priority background extraction of per-page PDF text into the local FTS5 `pdf_pages` table.
///
/// Everything here runs off `@MainActor` (callers launch it inside `Task.detached(priority: .utility)`):
/// it never touches UI state or `@Observable` stores (callers pass plain `Job` snapshots), and unchanged PDFs
/// (same `file_mtime` + `file_size`) are skipped without being opened.
///
/// v0.18 safety rules (see `PDFIndexPolicy`):
/// - every PDF open and every page read is wrapped in `autoreleasepool` (no PDFKit/CoreGraphics memory build-up);
/// - PDFs over 40 MB, evicted iCloud placeholders and un-downloaded files are skipped (never forces a download);
/// - at most 400 pages per document and a capped amount of text per page;
/// - PDFKit runs on a dedicated thread with a 16 MB stack (GCD workers only have 512 KB);
/// - a crash-loop breaker quarantines any file the app died on, and the pass pauses when the device is hot.
enum PDFPageIndexer {
    struct Job: Sendable {
        var documentID: UUID
        var courseID: UUID
        var fileURL: URL
    }

    static func jobs(from documents: [DocumentSummary]) -> [Job] {
        documents.compactMap { doc in
            switch doc.kind {
            case .lectureNotes, .exampleSheet, .pastPaper, .courseDocument:
                return Job(documentID: doc.id, courseID: doc.courseID, fileURL: doc.fileURL)
            case .notebook:
                return nil
            }
        }
    }

    /// Incrementally indexes `jobs`, skipping already-indexed PDFs. Returns the number of PDFs (re)indexed.
    @discardableResult
    static func indexPending(
        _ jobs: [Job],
        cache: LocalIndexCache,
        crashGuard: PDFIndexCrashGuard = PDFIndexCrashGuard()
    ) async -> Int {
        crashGuard.recoverFromPreviousCrash()
        var indexed = 0
        for job in jobs {
            if Task.isCancelled { break }

            // Never add load to a hot device; the next library rescan will pick the rest up.
            let thermal = ProcessInfo.processInfo.thermalState
            if thermal == .serious || thermal == .critical { break }

            // Metadata only: skips missing files, iCloud placeholders / evicted files (no blocking download), huge scans.
            guard case .local(let stamp) = PDFIndexPolicy.fileState(of: job.fileURL) else { continue }
            if crashGuard.isQuarantined(documentID: job.documentID, size: stamp.size) { continue }
            if cache.pdfIndexStamp(documentID: job.documentID) == stamp { continue }

            crashGuard.begin(documentID: job.documentID, size: stamp.size)
            let pages = await extractPagesOffThread(from: job.fileURL)
            crashGuard.end()

            guard let pages, !Task.isCancelled else { continue }
            cache.replacePDFPages(documentID: job.documentID, courseID: job.courseID, stamp: stamp, pages: pages)
            indexed += 1

            // Be a good citizen: give typing, ink and search a chance between documents.
            let pause = ProcessInfo.processInfo.isLowPowerModeEnabled
                ? PDFIndexPolicy.betweenDocumentsMilliseconds * 4
                : PDFIndexPolicy.betweenDocumentsMilliseconds
            try? await Task.sleep(for: .milliseconds(pause))
        }
        return indexed
    }

    /// The `(mtime, size)` stamp of a readable local PDF, or nil when it must not be opened right now.
    static func stamp(of url: URL) -> PDFIndexStamp? {
        if case .local(let stamp) = PDFIndexPolicy.fileState(of: url) { return stamp }
        return nil
    }

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    /// Runs the synchronous PDFKit extraction on a dedicated thread with a large stack, so deeply nested PDF
    /// structures can't overflow a 512 KB dispatch-worker stack and no cooperative-pool thread is blocked.
    private static func extractPagesOffThread(from url: URL) async -> [String]? {
        let cancelled = CancelFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<[String]?, Never>) in
                let thread = Thread {
                    continuation.resume(returning: extractPages(from: url, shouldCancel: { cancelled.isSet }))
                }
                thread.name = "MathsMaster.PDFIndexer"
                thread.stackSize = PDFIndexPolicy.extractionStackBytes
                thread.qualityOfService = .utility
                thread.start()
            }
        } onCancel: {
            cancelled.set()
        }
    }

    /// Synchronous extraction of up to `maxPagesPerDocument` pages. Returns nil if the PDF can't be read or is locked.
    static func extractPages(from url: URL, shouldCancel: () -> Bool = { false }) -> [String]? {
        autoreleasepool { () -> [String]? in
            guard let pdf = PDFDocument(url: url), !pdf.isLocked else { return nil }
            let count = min(max(pdf.pageCount, 0), PDFIndexPolicy.maxPagesPerDocument)
            var pages: [String] = []
            pages.reserveCapacity(count)
            for index in 0..<count {
                if shouldCancel() { return nil }
                let text: String = autoreleasepool {
                    PDFIndexPolicy.clamp(pageText: pdf.page(at: index)?.string ?? "")
                }
                pages.append(text)
            }
            return pages
        }
    }
}
