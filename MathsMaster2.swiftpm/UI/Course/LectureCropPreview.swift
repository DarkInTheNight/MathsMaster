import SwiftUI
import PDFKit

/// Thread-safe holder for a `CGPDFDocument` and its serializing lock (CGPDFDocument is not thread-safe for concurrent draws).
private final class LockedPDFDocument: @unchecked Sendable {
    let document: CGPDFDocument
    let lock = NSLock()
    init(_ document: CGPDFDocument) { self.document = document }
}

/// v0.27 / v0.33: bounded, off-main-thread cache of rendered lecture page slices.
/// Renders asynchronously via `Task.detached`, accounts for `/Rotate` on 90°/270° scans,
/// and keys by file mtime+size so edits invalidate stale crops immediately.
enum LectureSliceCache {
    private static let imageCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 24
        c.totalCostLimit = 45 * 1024 * 1024
        return c
    }()

    private static let docCache: NSCache<NSString, LockedPDFDocument> = {
        let c = NSCache<NSString, LockedPDFDocument>()
        c.countLimit = 4
        return c
    }()

    private static func fileStamp(for url: URL) -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "0-0" }
        let mtimeMs = Int64(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return "\(mtimeMs)-\(size)"
    }

    static func key(_ url: URL, stamp: String, page: Int, top: Double, bottom: Double) -> NSString {
        "\(url.path)|\(stamp)|\(page)|\(Int((top * 1000).rounded()))|\(Int((bottom * 1000).rounded()))" as NSString
    }

    /// Synchronous cache lookup only (never performs disk I/O or PDF rasterization).
    static func cachedImage(url: URL, page: Int, top: Double, bottom: Double) -> UIImage? {
        let stamp = fileStamp(for: url)
        let k = key(url, stamp: stamp, page: page, top: top, bottom: bottom)
        return imageCache.object(forKey: k)
    }

    private static func document(for url: URL, stamp: String) -> LockedPDFDocument? {
        let docKey = "\(url.path)|\(stamp)" as NSString
        if let hit = docCache.object(forKey: docKey) { return hit }
        // Use NSFileCoordinator so evicted/iCloud-backed PDFs are read safely off-main.
        var coordinatedData: Data?
        var coordError: NSError?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { readURL in
            coordinatedData = try? Data(contentsOf: readURL, options: [.mappedIfSafe])
        }
        let cgDoc: CGPDFDocument?
        if let data = coordinatedData, let provider = CGDataProvider(data: data as CFData) {
            cgDoc = CGPDFDocument(provider)
        } else {
            cgDoc = CGPDFDocument(url as CFURL)
        }
        guard let cgDoc else { return nil }
        let wrapped = LockedPDFDocument(cgDoc)
        docCache.setObject(wrapped, forKey: docKey)
        return wrapped
    }

    /// Renders the slice `[top, bottom]` (top-down fractions) of 1-indexed `page` asynchronously off `@MainActor`.
    static func renderImage(url: URL, page: Int, top: Double, bottom: Double) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { () -> UIImage? in
            if Task.isCancelled { return nil }
            let stamp = fileStamp(for: url)
            let k = key(url, stamp: stamp, page: page, top: top, bottom: bottom)
            if let hit = imageCache.object(forKey: k) { return hit }

            guard let locked = document(for: url, stamp: stamp),
                  let cgPage = locked.document.page(at: page) else { return nil }
            if Task.isCancelled { return nil }

            let rawBox = cgPage.getBoxRect(.mediaBox)
            let rotation = ((Int(cgPage.rotationAngle) % 360) + 360) % 360
            let pageSize = (rotation == 90 || rotation == 270)
                ? CGSize(width: rawBox.height, height: rawBox.width)
                : rawBox.size
            let crop = CGRect(
                x: 0,
                y: pageSize.height * top,
                width: pageSize.width,
                height: pageSize.height * (bottom - top)
            )
            guard crop.width >= 4, crop.height >= 4 else { return nil }

            let format = UIGraphicsImageRendererFormat()
            format.scale = min(3, max(1, 1440 / crop.width))
            format.opaque = true
            let image = UIGraphicsImageRenderer(size: crop.size, format: format).image { ctx in
                let cg = ctx.cgContext
                UIColor.white.setFill()
                cg.fill(CGRect(origin: .zero, size: crop.size))
                cg.translateBy(x: -crop.minX, y: -crop.minY)
                PageRenderer.drawPDFPage(cgPage, in: cg, size: pageSize, lock: locked.lock)
            }
            if Task.isCancelled { return nil }
            let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
            imageCache.setObject(image, forKey: k, cost: cost)
            return image
        }.value
    }
}

/// Read-only By Lecture preview: the lecture's pages, with the first/last page cropped to the lecture's own band
/// (hiding the end of the previous lecture / start of the next). "Full pages" shows the uncropped boundary pages.
/// Annotation stays in the editor, which always uses full-page coordinates, so ink never misaligns.
struct LectureCropPreview: View {
    let lecture: LectureSection
    let pdfURL: URL
    @State private var showFull = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if lecture.hasSubPageCrop {
                Button { showFull.toggle() } label: {
                    Label(showFull ? "Full pages" : "Cropped", systemImage: showFull ? "doc" : "crop")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Theme.accentSoft, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            LazyVStack(spacing: 10) {
                ForEach(lecture.startPage...lecture.endPage, id: \.self) { page in
                    let slice = showFull ? (top: 0.0, bottom: 1.0) : lecture.verticalSlice(forPage: page)
                    LectureSliceRow(pdfURL: pdfURL, page: page, top: slice.top, bottom: slice.bottom)
                }
            }
        }
    }
}

private struct LectureSliceRow: View {
    let pdfURL: URL
    let page: Int
    let top: Double
    let bottom: Double

    @State private var image: UIImage?
    @State private var failed = false

    private var taskID: String {
        "\(pdfURL.path)|\(page)|\(Int((top * 1000).rounded()))|\(Int((bottom * 1000).rounded()))"
    }

    var body: some View {
        Group {
            if let img = image {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 720)
                    .overlay(Rectangle().stroke(Theme.ink2.opacity(0.2), lineWidth: 0.5))
            } else if !failed {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Theme.surface2.opacity(0.6))
                    .frame(maxWidth: 720, minHeight: 160)
                    .overlay(ProgressView())
            }
        }
        .task(id: taskID) {
            failed = false
            if let hit = LectureSliceCache.cachedImage(url: pdfURL, page: page, top: top, bottom: bottom) {
                image = hit
                return
            }
            image = nil
            let rendered = await LectureSliceCache.renderImage(url: pdfURL, page: page, top: top, bottom: bottom)
            guard !Task.isCancelled else { return }
            image = rendered
            failed = (rendered == nil)
        }
    }
}
