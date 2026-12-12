import Foundation
import PDFKit

/// v0.17: low-priority background extraction of per-page PDF text into the local FTS5 `pdf_pages` table.
///
/// Everything here runs off `@MainActor` (callers launch it inside `Task.detached(priority: .utility)`):
/// it never touches UI state, and unchanged PDFs (same `file_mtime` + `file_size`) are skipped without being opened.
enum PDFPageIndexer {
    struct Job: Sendable {
        var documentID: UUID
        var courseID: UUID
        var fileURL: URL
    }

    /// Hard cap so a pathological scan can't hold the cache for minutes.
    private static let maxPagesPerDocument = 1_500

    static func jobs(from documents: [DocumentSummary]) -> [Job] {
        documents.compactMap { doc in
            switch doc.kind {
            case .lectureNotes, .exampleSheet, .pastPaper:
                return Job(documentID: doc.id, courseID: doc.courseID, fileURL: doc.fileURL)
            case .notebook:
                return nil
            }
        }
    }

    /// Incrementally indexes `jobs`, skipping already-indexed PDFs. Returns the number of PDFs (re)indexed.
    @discardableResult
    static func indexPending(_ jobs: [Job], cache: LocalIndexCache) async -> Int {
        var indexed = 0
        for job in jobs {
            if Task.isCancelled { break }
            guard let stamp = stamp(of: job.fileURL) else { continue } // missing or iCloud-evicted: try again later
            if cache.pdfIndexStamp(documentID: job.documentID) == stamp { continue }
            guard let pages = extractPages(from: job.fileURL), !Task.isCancelled else { continue }
            cache.replacePDFPages(documentID: job.documentID, courseID: job.courseID, stamp: stamp, pages: pages)
            indexed += 1
            // Be a good citizen: give typing, ink and search a chance between documents.
            try? await Task.sleep(for: .milliseconds(40))
        }
        return indexed
    }

    static func stamp(of url: URL) -> PDFIndexStamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 else { return nil }
        return PDFIndexStamp(mtime: mtime, size: size)
    }

    static func extractPages(from url: URL) -> [String]? {
        guard let pdf = PDFDocument(url: url), !pdf.isLocked else { return nil }
        let count = min(pdf.pageCount, maxPagesPerDocument)
        var pages: [String] = []
        pages.reserveCapacity(count)
        for i in 0..<count {
            if Task.isCancelled { return nil }
            pages.append(pdf.page(at: i)?.string ?? "")
        }
        return pages
    }
}
