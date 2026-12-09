import UIKit
import PDFKit

/// Draws a question as an image cropped from the question PDF (design plan §3.7): the PDF's own vectors, not
/// extracted text, so maths looks exactly as set. A question that runs over a page break is stacked from its pieces.
@MainActor
enum QuestionImageRenderer {
    /// Width of the rendered image in pixels (crisp when the panel shows it at up to ~1.5× the sheet's size on a 2× screen).
    static let pixelWidth: CGFloat = 1500
    /// White space kept above and below the writing, in points.
    static let padding: CGFloat = 4
    /// Gap between the pieces of a question that runs over a page break, in points.
    static let pieceGap: CGFloat = 8

    /// The question as one image (in points: the size it has on the sheet), or nil if the regions are empty or blank.
    static func render(regions: [QuestionRegion], from document: PDFDocument) -> UIImage? {
        var pieces: [UIImage] = []
        for region in regions {
            guard let page = document.page(at: region.page), let cgPage = page.pageRef,
                  let piece = renderPiece(region.rect, page: page, cgPage: cgPage) else { continue }
            pieces.append(piece)
        }
        guard !pieces.isEmpty else { return nil }
        if pieces.count == 1 { return pieces[0] }

        let width = pieces.map(\.size.width).max() ?? 1
        let height = pieces.reduce(CGFloat(0)) { $0 + $1.size.height } + pieceGap * CGFloat(pieces.count - 1)
        let format = UIGraphicsImageRendererFormat()
        format.scale = pieces[0].scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            var y: CGFloat = 0
            for piece in pieces {
                piece.draw(in: CGRect(x: (width - piece.size.width) / 2, y: y, width: piece.size.width, height: piece.size.height))
                y += piece.size.height + pieceGap
            }
        }
    }

    private static func renderPiece(_ rect: Rect, page: PDFPage, cgPage: CGPDFPage) -> UIImage? {
        let media = page.bounds(for: .mediaBox)
        let crop = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            .intersection(CGRect(origin: .zero, size: media.size))
        guard crop.width >= 4, crop.height >= 4 else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = min(4, max(1, pixelWidth / crop.width))
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: crop.size, format: format).image { context in
            let cg = context.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(origin: .zero, size: crop.size))
            cg.translateBy(x: -crop.minX, y: -crop.minY)
            PageRenderer.drawPDFPage(cgPage, in: cg, size: media.size)
        }
        return trimmed(image)
    }

    /// Cuts blank space off the top and bottom (page margins, the empty rest of a page), keeping a little air.
    /// Returns nil if the whole piece is blank.
    static func trimmed(_ image: UIImage) -> UIImage? {
        guard let cg = image.cgImage else { return image }
        let w = cg.width
        let h = cg.height
        guard w > 0, h > 0 else { return nil }
        var pixels = [UInt8](repeating: 255, count: w * h)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return image }
        func rowHasInk(_ row: Int) -> Bool {
            let start = row * w
            for x in 0..<w where pixels[start + x] < 235 { return true }
            return false
        }
        var first = 0
        while first < h, !rowHasInk(first) { first += 1 }
        guard first < h else { return nil }
        var last = h - 1
        while last > first, !rowHasInk(last) { last -= 1 }
        // The top of the next question's first line can reach into the bottom edge of the crop (the text
        // extractor's line boxes are a little tighter than the glyphs). A thin run of ink touching the bottom edge,
        // with a clear gap above it, is such a sliver: drop it.
        if last == h - 1 {
            let sliverMax = Int(6 * image.scale)
            let gapMin = Int(10 * image.scale)
            var runStart = last
            while runStart > first, rowHasInk(runStart - 1) { runStart -= 1 }
            if h - runStart <= sliverMax, runStart > first {
                var p = runStart - 1
                while p > first, !rowHasInk(p) { p -= 1 }
                if runStart - p >= gapMin { last = p }
            }
        }
        let pad = Int(padding * image.scale)
        let top = max(0, first - pad)
        let bottom = min(h, last + 1 + pad)
        if top == 0, bottom == h { return image }
        guard let cropped = cg.cropping(to: CGRect(x: 0, y: top, width: w, height: bottom - top)) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: .up)
    }
}
