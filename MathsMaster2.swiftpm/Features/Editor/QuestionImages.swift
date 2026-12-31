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
    /// White space kept on the left and right edges when trimming excess horizontal margin, in points.
    static let horizontalPadding: CGFloat = 6
    /// Gap between the pieces of a question that runs over a page break, in points.
    static let pieceGap: CGFloat = 8
    /// Long-edge pixel dimension for JPEGs sent to the VPS vision question detector.
    nonisolated static let detectionLongEdge: CGFloat = 1200
    /// Maximum pages sent in one AI detection call (raised to 40 for handwritten/marked supervision scripts).
    nonisolated static let maxDetectionPages = 40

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

    /// Renders up to `maxDetectionPages` pages of `document` to ~1200 px JPEGs for VPS vision detection.
    nonisolated static func renderPagesForDetection(pdfData: Data) -> [VPSSheetPageImage] {
        guard let document = PDFDocument(data: pdfData) else { return [] }
        let count = min(document.pageCount, maxDetectionPages)
        var out: [VPSSheetPageImage] = []
        out.reserveCapacity(count)
        for index in 0..<count {
            guard let page = document.page(at: index), let cgPage = page.pageRef else { continue }
            let media = page.bounds(for: .mediaBox)
            guard media.width > 0, media.height > 0 else { continue }
            let normalized = PageSize.normalizedForCanvas(rawWidth: Double(media.width), rawHeight: Double(media.height))
            let hasAnnots = PageRenderer.hasVisibleAnnotations(page)
            let longSide = max(media.width, media.height)
            let scale = min(2.5, detectionLongEdge / longSide)
            let pixelSize = CGSize(width: max(1, (media.width * scale).rounded()),
                                   height: max(1, (media.height * scale).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let image = UIGraphicsImageRenderer(size: pixelSize, format: format).image { context in
                let cg = context.cgContext
                UIColor.white.setFill()
                cg.fill(CGRect(origin: .zero, size: pixelSize))
                cg.scaleBy(x: pixelSize.width / media.width, y: pixelSize.height / media.height)
                PageRenderer.drawPDFPage(cgPage, pdfPage: page, hasAnnotations: hasAnnots, in: cg, size: media.size)
            }
            guard let jpeg = image.jpegData(compressionQuality: 0.75) else { continue }
            out.append(VPSSheetPageImage(pageIndex: index, widthPt: normalized.width, heightPt: normalized.height, jpegData: jpeg))
        }
        return out
    }

    /// Maximum pages sent in one `/v1/sheets/theory-cards` call (matches server limit of 8).
    nonisolated static let maxTheoryPages = 8
    /// Maximum pages sent in one `/v1/sheets/prepare-solutions` call (matches server limit of 12).
    nonisolated static let maxPrepareSolutionsPages = 12
    /// Safety cap on total decoded JPEG bytes for theory-cards requests (server limit is 15 MB).
    nonisolated static let maxTheoryTotalBytes = 12 * 1024 * 1024

    /// Renders up to `maxPages` pages (capped at 12) of an example sheet as JPEGs for theory-cards or prepare-solutions.
    nonisolated static func renderPagesForTheory(pdfData: Data, maxPages: Int = maxTheoryPages) -> [VPSSheetTheoryPage] {
        guard let document = PDFDocument(data: pdfData) else { return [] }
        let count = min(document.pageCount, max(1, min(maxPages, maxPrepareSolutionsPages)))
        var out: [VPSSheetTheoryPage] = []
        out.reserveCapacity(count)
        var totalBytes = 0
        for index in 0..<count {
            guard let page = document.page(at: index), let cgPage = page.pageRef else { continue }
            let media = page.bounds(for: .mediaBox)
            guard media.width > 0, media.height > 0 else { continue }
            let longSide = max(media.width, media.height)
            let scale = min(2.0, 1150 / longSide)
            let pixelSize = CGSize(width: max(1, (media.width * scale).rounded()),
                                   height: max(1, (media.height * scale).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let image = UIGraphicsImageRenderer(size: pixelSize, format: format).image { context in
                let cg = context.cgContext
                UIColor.white.setFill()
                cg.fill(CGRect(origin: .zero, size: pixelSize))
                cg.scaleBy(x: pixelSize.width / media.width, y: pixelSize.height / media.height)
                let hasAnnots = PageRenderer.hasVisibleAnnotations(page)
                PageRenderer.drawPDFPage(cgPage, pdfPage: page, hasAnnotations: hasAnnots, in: cg, size: media.size)
            }
            guard let jpeg = image.jpegData(compressionQuality: 0.72) else { continue }
            if totalBytes + jpeg.count > maxTheoryTotalBytes { break }
            totalBytes += jpeg.count
            out.append(VPSSheetTheoryPage(pageIndex: index, jpegData: jpeg))
        }
        return out
    }

    /// Converts a cropped question image into a compact JPEG `VPSSheetTheoryPage`.
    static func jpegTheoryPage(from image: UIImage, maxLongEdge: CGFloat = 1400) -> VPSSheetTheoryPage? {
        let pxW = image.size.width * image.scale
        let pxH = image.size.height * image.scale
        let longEdge = max(pxW, pxH)
        let targetImage: UIImage
        if longEdge > maxLongEdge && longEdge > 0 {
            let ratio = maxLongEdge / longEdge
            let size = CGSize(width: max(1, (pxW * ratio).rounded()), height: max(1, (pxH * ratio).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            targetImage = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                UIColor.white.setFill()
                UIRectFill(CGRect(origin: .zero, size: size))
                image.draw(in: CGRect(origin: .zero, size: size))
            }
        } else {
            targetImage = image
        }
        guard let jpeg = targetImage.jpegData(compressionQuality: 0.78) else { return nil }
        return VPSSheetTheoryPage(pageIndex: 0, jpegData: jpeg)
    }

    private static func renderPiece(_ rect: Rect, page: PDFPage, cgPage: CGPDFPage) -> UIImage? {
        let media = page.bounds(for: .mediaBox)
        let normalized = PageSize.normalizedForCanvas(rawWidth: Double(media.width), rawHeight: Double(media.height))
        let pageSize = CGSize(width: normalized.width, height: normalized.height)
        let crop = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            .intersection(CGRect(origin: .zero, size: pageSize))
        guard crop.width >= 4, crop.height >= 4 else { return nil }

        let hasAnnots = PageRenderer.hasVisibleAnnotations(page)
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(4, max(1, pixelWidth / crop.width))
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: crop.size, format: format).image { context in
            let cg = context.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(origin: .zero, size: crop.size))
            cg.translateBy(x: -crop.minX, y: -crop.minY)
            PageRenderer.drawPDFPage(cgPage, pdfPage: page, hasAnnotations: hasAnnots, in: cg, size: pageSize)
        }
        return trimmed(image)
    }

    /// Cuts blank space off top, bottom, and excess left/right margins (keeping a little air),
    /// and strips any tiny next-question ascender sliver touching the bottom edge. Returns nil if blank.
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

        // Trim empty left/right margins within [first...last] while preserving horizontalPadding of air.
        var leftInk = w - 1
        var rightInk = 0
        for row in first...last {
            let base = row * w
            for x in 0..<leftInk where pixels[base + x] < 235 {
                leftInk = x
                break
            }
            if rightInk < w - 1 {
                for x in stride(from: w - 1, through: rightInk, by: -1) where pixels[base + x] < 235 {
                    rightInk = x
                    break
                }
            }
        }
        if leftInk > rightInk {
            leftInk = 0
            rightInk = w - 1
        }

        let vPad = Int(padding * image.scale)
        let hPad = Int(horizontalPadding * image.scale)
        let top = max(0, first - vPad)
        let bottom = min(h, last + 1 + vPad)
        let left = max(0, leftInk - hPad)
        let right = min(w, rightInk + 1 + hPad)
        if top == 0, bottom == h, left == 0, right == w { return image }
        guard right > left, bottom > top,
              let cropped = cg.cropping(to: CGRect(x: left, y: top, width: right - left, height: bottom - top)) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: .up)
    }
}
