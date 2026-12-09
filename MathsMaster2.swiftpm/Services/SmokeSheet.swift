import UIKit

/// CI screenshots only (`MM_SMOKE_SCREEN=sheet` or `sheetprint`, never set on a device): a sample example sheet with
/// real, extractable text, so the launch smoke test can show question detection and the question panel.
enum SmokeSheet {
    static let fileName = "Sample sheet.pdf"

    static func pdf() -> Data {
        let size = CGSize(width: 595.276, height: 841.89)
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size))
        let body = [NSAttributedString.Key.font: UIFont.systemFont(ofSize: 12)]
        let title = [NSAttributedString.Key.font: UIFont.boldSystemFont(ofSize: 18)]
        func draw(_ text: String, _ x: CGFloat, _ y: CGFloat, _ attributes: [NSAttributedString.Key: Any]) {
            (text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: attributes)
        }
        let pages: [[(String, CGFloat, CGFloat)]] = [
            [("1. Let V be a finite-dimensional vector space and T: V → V linear.", 72, 130),
             ("Show that ker T ⊆ ker T² and that the inclusion can be strict.", 90, 148),
             ("2. Prove that a matrix A is diagonalisable if and only if its minimal", 72, 260),
             ("polynomial is a product of distinct linear factors.", 90, 278),
             ("(a) State the Cayley–Hamilton theorem.", 90, 310),
             ("(b) Deduce that every eigenvalue is a root of the minimal polynomial.", 90, 328),
             ("3. Let A be a real symmetric matrix. Show that all eigenvalues of A are real", 72, 520),
             ("and that eigenvectors for distinct eigenvalues are orthogonal.", 90, 538)],
            [("4. Compute the Jordan normal form of the matrix with rows (2,1,0), (0,2,1), (0,0,2).", 72, 90),
             ("5. Find the dimension of the space of 3×3 matrices commuting with that matrix.", 72, 300)],
        ]
        return renderer.pdfData { context in
            for (pageIndex, rows) in pages.enumerated() {
                context.beginPage()
                if pageIndex == 0 { draw("Linear Algebra: Example Sheet 1", 72, 60, title) }
                for row in rows { draw(row.0, row.1, row.2, body) }
                draw("\(pageIndex + 1)", size.width / 2 - 3, size.height - 40, body)
            }
        }
    }
}

extension LibraryStore {
    /// CI only: writes the sample sheet into the first course and gives it an answer format.
    func seedSmokeSheet(in course: Course, format: AnswerFormat?) async -> DocumentSummary? {
        guard let store = fileStore, let shelf = shelfURL(course, kind: .exampleSheet) else { return nil }
        do {
            try await store.ensureDirectory(shelf)
            try await store.writeData(SmokeSheet.pdf(), to: shelf.appendingPathComponent(SmokeSheet.fileName))
        } catch {
            AppLog.shared.error("Smoke sheet: \(error.localizedDescription)")
            return nil
        }
        await rescan(course)
        func sample() -> DocumentSummary? {
            documents(in: course, kind: .exampleSheet).first { $0.fileURL.lastPathComponent == SmokeSheet.fileName }
        }
        guard let summary = sample(), var manifest = try? await loadManifest(for: summary) else { return sample() }
        var info = manifest.sheet ?? ExampleSheetInfo()
        info.format = format
        info.lastQuestion = 2
        info.setStatus(.done, for: 1)
        info.setStatus(.attempted, for: 2)
        manifest.sheet = info
        try? await saveManifest(manifest, for: summary)
        return sample()
    }
}
