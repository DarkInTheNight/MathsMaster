import SwiftUI
import UIKit
import VisionKit

/// Thin `VNDocumentCameraViewController` wrapper for 1-tap scanning of marked scripts,
/// supervision notes, and handouts on iPad/iPhone. Renders scanned pages into an A4-width-normalized
/// PDF `Data` payload off the main thread so PencilKit stroke widths stay natural.
struct DocumentScannerView: UIViewControllerRepresentable {
    static var isSupported: Bool { VNDocumentCameraViewController.isSupported }

    let onComplete: (Data) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onComplete: onComplete, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let onComplete: (Data) -> Void
        let onCancel: () -> Void

        init(onComplete: @escaping (Data) -> Void, onCancel: @escaping () -> Void) {
            self.onComplete = onComplete
            self.onCancel = onCancel
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            let cancel = onCancel
            Task { @MainActor in cancel() }
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            let message = error.localizedDescription
            let cancel = onCancel
            Task { @MainActor in
                AppLog.shared.error("Document scanner failed: \(message)")
                cancel()
            }
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            let pageCount = scan.pageCount
            guard pageCount > 0 else {
                onCancel()
                return
            }
            var images: [UIImage] = []
            images.reserveCapacity(pageCount)
            for i in 0..<pageCount {
                images.append(scan.imageOfPage(at: i))
            }
            let complete = onComplete
            let cancel = onCancel
            Task.detached(priority: .userInitiated) {
                let pdfData = Self.renderPDF(from: images)
                await MainActor.run {
                    if let pdfData {
                        complete(pdfData)
                    } else {
                        cancel()
                    }
                }
            }
        }

        private static func renderPDF(from images: [UIImage]) -> Data? {
            guard !images.isEmpty else { return nil }
            let first = pageRect(for: images[0])
            let renderer = UIGraphicsPDFRenderer(bounds: first)
            return renderer.pdfData { ctx in
                for image in images {
                    let bounds = pageRect(for: image)
                    ctx.beginPage(withBounds: bounds, pageInfo: [:])
                    UIColor.white.setFill()
                    ctx.fill(bounds)
                    image.draw(in: bounds)
                }
            }
        }

        /// Normalizes scanned camera images to A4 short-edge (`595.276 pt`) preserving exact aspect ratio.
        private static func pageRect(for image: UIImage) -> CGRect {
            let rawW = max(1, Double(image.size.width * image.scale))
            let rawH = max(1, Double(image.size.height * image.scale))
            let targetShort = PageSize.a4Portrait.width
            if rawW <= rawH {
                let scale = targetShort / rawW
                return CGRect(x: 0, y: 0, width: targetShort, height: (rawH * scale * 10).rounded() / 10)
            } else {
                let scale = targetShort / rawH
                return CGRect(x: 0, y: 0, width: (rawW * scale * 10).rounded() / 10, height: targetShort)
            }
        }
    }
}
