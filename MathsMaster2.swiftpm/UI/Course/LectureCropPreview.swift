import SwiftUI
import PDFKit

/// v0.27: bounded cache of rendered lecture page slices, so flicking between lectures is instant.
@MainActor
enum LectureSliceCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 24
        c.totalCostLimit = 120 * 1024 * 1024
        return c
    }()

    static func key(_ url: URL, page: Int, top: Double, bottom: Double) -> NSString {
        "\(url.path)|\(page)|\(Int((top * 1000).rounded()))|\(Int((bottom * 1000).rounded()))" as NSString
    }

    /// The slice `[top, bottom]` (top-down fractions) of 1-indexed `page`, rendered from the PDF's own vectors.
    static func image(url: URL, page: Int, top: Double, bottom: Double) -> UIImage? {
        let k = key(url, page: page, top: top, bottom: bottom)
        if let hit = cache.object(forKey: k) { return hit }
        guard let doc = PDFDocument(url: url), let pdfPage = doc.page(at: page - 1), let cgPage = pdfPage.pageRef else { return nil }
        let media = pdfPage.bounds(for: .mediaBox)
        let crop = CGRect(x: 0, y: media.height * top, width: media.width, height: media.height * (bottom - top))
        guard crop.width >= 4, crop.height >= 4 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(4, max(1, 1600 / crop.width))
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: crop.size, format: format).image { ctx in
            let cg = ctx.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(origin: .zero, size: crop.size))
            cg.translateBy(x: -crop.minX, y: -crop.minY)
            PageRenderer.drawPDFPage(cgPage, in: cg, size: media.size)
        }
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        cache.setObject(image, forKey: k, cost: cost)
        return image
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
                    if let img = LectureSliceCache.image(url: pdfURL, page: page, top: slice.top, bottom: slice.bottom) {
                        Image(uiImage: img).resizable().scaledToFit().frame(maxWidth: 720)
                            .overlay(Rectangle().stroke(Theme.ink2.opacity(0.2), lineWidth: 0.5))
                    }
                }
            }
        }
    }
}
