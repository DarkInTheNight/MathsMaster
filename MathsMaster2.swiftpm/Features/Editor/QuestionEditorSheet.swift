import SwiftUI
import PDFKit

/// Fixing where questions start (design plan §3.7): the sheet's pages with a line at the start of every question.
/// Drag a line to move a split, tap ✕ to merge a question into the one before it, or turn on "Add a split" and tap
/// where a question begins. Written answers and statuses follow their questions.
struct QuestionEditorSheet: View {
    let model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var confirmFindAgain = false
    @State private var removing: Int?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Group {
                if let pdf = model.questionsPDF, let layout = model.layout {
                    ScrollView {
                        LazyVStack(spacing: 18) {
                            banner(layout)
                            ForEach(0..<pdf.pageCount, id: \.self) { index in
                                SplitPageView(model: model, pdf: pdf, layout: layout, pageIndex: index, adding: adding,
                                              onRemove: { removing = $0 }, onAdded: { number in
                                    adding = false
                                    message = number.map { "Added Q\($0)." } ?? "There's already a question there."
                                })
                            }
                        }
                        .padding(18)
                        .frame(maxWidth: 820)
                        .frame(maxWidth: .infinity)
                    }
                    .background(Theme.background)
                } else {
                    ContentUnavailableView("The sheet isn't available", systemImage: "doc.questionmark")
                }
            }
            .navigationTitle("Where questions start")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Toggle(isOn: $adding) {
                        Label("Add a split", systemImage: "plus.circle")
                    }
                    .toggleStyle(.button)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button("Find the questions again", systemImage: "wand.and.stars") { confirmFindAgain = true }
                        Button("Add a question with no place on the sheet", systemImage: "number") {
                            Task { await model.addQuestionWithoutRegion() }
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Find the questions again?", isPresented: $confirmFindAgain, titleVisibility: .visible) {
                Button("Find them again") { Task { await model.findQuestionsAgain() } }
            } message: {
                Text("This replaces the splits on the sheet with a fresh scan. Your answers and statuses stay with their question numbers.")
            }
            .confirmationDialog(removing.map { "Merge Q\($0) into the question before it?" } ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible) {
                Button("Merge", role: .destructive) {
                    if let number = removing { Task { await model.removeQuestionStart(number: number) } }
                    removing = nil
                }
            } message: {
                Text("The sheet's text for Q\(removing ?? 0) joins the question before it. Anything you wrote for Q\(removing ?? 0) is kept and moves with it.")
            }
            .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK", role: .cancel) {}
            }
        }
    }

    @ViewBuilder
    private func banner(_ layout: SheetLayout) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if layout.starts.isEmpty {
                Text("No questions were found automatically.")
                    .font(.headline)
                Text("Turn on “Add a split” (top left), then tap the page where each question begins.")
            } else if adding {
                Text("Tap the page where the question begins.")
                    .font(.headline)
            } else {
                Text("\(layout.starts.count) question\(layout.starts.count == 1 ? "" : "s") found.")
                    .font(.headline)
                Text("Drag a question's tag to move where it starts. Tap ✕ to merge it into the one before. “Add a split” adds a missed question.")
            }
        }
        .font(.callout)
        .foregroundStyle(adding ? Theme.accent : Theme.ink2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// One page of the question PDF with the question regions tinted and a draggable tag at every start.
private struct SplitPageView: View {
    let model: EditorModel
    let pdf: PDFDocument
    let layout: SheetLayout
    let pageIndex: Int
    let adding: Bool
    let onRemove: (Int) -> Void
    let onAdded: (Int?) -> Void

    @State private var image: UIImage?
    /// Live position while a tag is being dragged (page points).
    @State private var dragY: [Int: Double] = [:]

    private var pageSize: CGSize {
        guard layout.pages.indices.contains(pageIndex) else { return CGSize(width: 595, height: 842) }
        return CGSize(width: layout.pages[pageIndex].width, height: layout.pages[pageIndex].height)
    }

    var body: some View {
        let size = pageSize
        Color.white
            .overlay {
                if let image { Image(uiImage: image).resizable() }
            }
            .aspectRatio(size.width / max(1, size.height), contentMode: .fit)
            .overlay { GeometryReader { geo in overlay(scale: geo.size.width / max(1, size.width), width: geo.size.width) } }
            .overlay(alignment: .bottomTrailing) {
                Text("Page \(pageIndex + 1)")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(8)
            }
            .overlay(Rectangle().strokeBorder(Theme.line))
            .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
            .task(id: pageIndex) {
                guard image == nil, let page = pdf.page(at: pageIndex) else { return }
                let width: CGFloat = 1200
                image = page.thumbnail(of: CGSize(width: width, height: width * size.height / max(1, size.width)), for: .mediaBox)
            }
    }

    private func overlay(scale: CGFloat, width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            // Tinted regions: alternate colours so each question's extent is clear.
            ForEach(model.questions) { question in
                ForEach(Array(question.regions.enumerated()), id: \.offset) { _, region in
                    if region.page == pageIndex {
                        Rectangle()
                            .fill(tint(question.number).opacity(0.10))
                            .frame(width: region.rect.width * scale, height: region.rect.height * scale)
                            .offset(x: region.rect.x * scale, y: region.rect.y * scale)
                            .allowsHitTesting(false)
                    }
                }
            }
            if adding {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { tap in
                        Task {
                            let number = await model.addQuestionStart(page: pageIndex, y: Double(tap.location.y / scale))
                            onAdded(number)
                        }
                    })
            }
            ForEach(layout.starts.filter { $0.page == pageIndex }, id: \.number) { start in
                tag(start, scale: scale, width: width)
            }
        }
    }

    private func tint(_ number: Int) -> Color {
        [Theme.easy, Theme.good, Theme.hard, Theme.accent][abs(number) % 4]
    }

    private func tag(_ start: QuestionStart, scale: CGFloat, width: CGFloat) -> some View {
        let y = CGFloat(dragY[start.number] ?? start.y) * scale
        return ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(tint(start.number))
                .frame(width: width, height: 1.5)
                .offset(y: y)
                .allowsHitTesting(false)
            HStack(spacing: 0) {
                Text("Q\(start.number)")
                    .font(.subheadline.weight(.bold))
                    .monospacedDigit()
                    .padding(.leading, 10)
                    .padding(.trailing, 6)
                    .frame(height: 30)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 3)
                            .onChanged { value in
                                let range = layout.allowedRange(forStartOf: start.number)
                                let proposed = Double((CGFloat(start.y) * scale + value.translation.height) / scale)
                                dragY[start.number] = range.map { min(max(proposed, $0.lowerBound), $0.upperBound) } ?? proposed
                            }
                            .onEnded { _ in
                                let final = dragY[start.number] ?? start.y
                                dragY[start.number] = nil
                                if abs(final - start.y) > 0.5 {
                                    Task { await model.moveQuestionStart(number: start.number, toY: final) }
                                }
                            }
                    )
                if layout.starts.count > 1 {
                    Button {
                        onRemove(start.number)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Merge question \(start.number) into the one before")
                }
            }
            .foregroundStyle(.white)
            .background(tint(start.number), in: Capsule())
            .offset(x: 8, y: y - 15)
        }
    }
}
