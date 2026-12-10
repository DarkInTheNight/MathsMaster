import SwiftUI
import PDFKit
import UIKit

/// Direct finger-drag editor for example-sheet questions (design plan §3.7).
/// Drag top-to-bottom on a PDF page to create an explicit start+end question band, drag any band's
/// top or bottom handle to resize live, tap a badge to extend across a page break, reorder, or delete,
/// or tap Auto-detect (VPS vision AI with local fallback). All changes commit in one batch on Done.
struct QuestionEditorSheet: View {
    enum InteractionMode: String, CaseIterable, Identifiable {
        case select, scroll
        var id: Self { self }
        var title: String { self == .select ? "Select" : "Scroll" }
    }

    private struct PendingInkDelete: Identifiable {
        let id = UUID()
        let bandID: UUID
        let displayTitle: String
        let originalNumber: Int
        let mergeTargetNumber: Int?
    }

    let model: EditorModel
    @Environment(\.dismiss) private var dismiss

    @State private var interactionMode: InteractionMode = .select
    @State private var draftBands: [QuestionBand] = []
    @State private var draftSource: DetectionSource = .manual
    @State private var originalNumbers: [UUID: Int] = [:]
    @State private var deletedMergeTargets: [Int: Int] = [:]
    @State private var undoStack: [[QuestionBand]] = []
    @State private var extendingBandID: UUID?
    @State private var statusBanner: String?
    @State private var pendingInkDelete: PendingInkDelete?
    @State private var hasLoadedDraft = false
    @State private var isSaving = false

    private var layoutPages: [SheetPageBand] {
        if let pages = model.layout?.pages, !pages.isEmpty { return pages }
        guard let pdf = model.questionsPDF else { return [] }
        return (0..<pdf.pageCount).map { idx in
            let b = pdf.page(at: idx)?.bounds(for: .mediaBox) ?? CGRect(x: 0, y: 0, width: 595, height: 842)
            let w = b.width > 0 ? Double(b.width) : 595
            let h = b.height > 0 ? Double(b.height) : 842
            return SheetPageBand(width: w, height: h, left: w * 0.08, right: w * 0.92, top: 24, bottom: h - 24)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let pdf = model.questionsPDF {
                    let pages = layoutPages
                    ScrollViewReader { proxy in
                        VStack(spacing: 0) {
                            ScrollView {
                                LazyVStack(spacing: 18) {
                                    bannerView
                                    ForEach(0..<pdf.pageCount, id: \.self) { index in
                                        let pageBand = pages.indices.contains(index)
                                            ? pages[index]
                                            : SheetPageBand(width: 595, height: 842, left: 48, right: 547, top: 24, bottom: 818)
                                        BandSelectionPageView(
                                            pdf: pdf,
                                            pageIndex: index,
                                            pageBand: pageBand,
                                            bands: $draftBands,
                                            interactionMode: interactionMode,
                                            extendingBand: extendingBand,
                                            onPushUndo: pushUndo,
                                            onDragCreated: { region in
                                                handleNewRegion(region)
                                            },
                                            onEdgeResizeEnded: {
                                                draftSource = .manual
                                                statusBanner = nil
                                            },
                                            onStartExtend: { bandID in
                                                extendingBandID = bandID
                                                interactionMode = .select
                                                statusBanner = nil
                                            },
                                            onMoveBand: { bandID, delta in
                                                moveBand(id: bandID, by: delta)
                                            },
                                            onDeleteSlice: { bandID, regionIndex in
                                                deleteSlice(bandID: bandID, regionIndex: regionIndex)
                                            },
                                            onDeleteBand: { band in
                                                requestDeleteBand(band)
                                            }
                                        )
                                        .id("sheet-page-\(index)")
                                    }
                                }
                                .padding(18)
                                .frame(maxWidth: 820)
                                .frame(maxWidth: .infinity)
                                .background(ScrollTouchConfigurator(minimumTouches: interactionMode == .select ? 2 : 1))
                            }
                            .background(Theme.background)

                            if pdf.pageCount > 1 {
                                pageJumpBar(pageCount: pdf.pageCount, proxy: proxy)
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("The sheet isn't available", systemImage: "doc.questionmark")
                }
            }
            .navigationTitle("Select questions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                    Button {
                        undoLastEdit()
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(undoStack.isEmpty || isSaving)
                }
                ToolbarItem(placement: .principal) {
                    Picker("Interaction mode", selection: $interactionMode) {
                        ForEach(InteractionMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 200)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        runAutoDetect()
                    } label: {
                        if model.isDetectingQuestions {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Auto-detect", systemImage: "wand.and.stars")
                        }
                    }
                    .disabled(model.isDetectingQuestions || isSaving)
                    Button("Done") {
                        commitAndDismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(isSaving)
                }
            }
            .onAppear {
                guard !hasLoadedDraft else { return }
                hasLoadedDraft = true
                let existing = model.layout?.resolvedBands ?? []
                draftBands = existing
                draftSource = model.layout?.source ?? .manual
                originalNumbers = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0.number) })
                interactionMode = existing.isEmpty ? .select : .scroll
            }
            .confirmationDialog(
                pendingInkDelete.map { "\($0.displayTitle) has written answers" } ?? "",
                isPresented: Binding(
                    get: { pendingInkDelete != nil },
                    set: { if !$0 { pendingInkDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let pending = pendingInkDelete {
                    if let target = pending.mergeTargetNumber {
                        Button("Delete & move answers to Q\(target)", role: .destructive) {
                            confirmInkDelete(pending, mergeInto: target)
                        }
                    }
                    Button("Delete selection (keep answers)", role: .destructive) {
                        confirmInkDelete(pending, mergeInto: nil)
                    }
                }
            } message: {
                Text("Your handwritten answer pages are never deleted.")
            }
        }
    }

    private var extendingBand: QuestionBand? {
        guard let id = extendingBandID else { return nil }
        return draftBands.first { $0.id == id }
    }

    @ViewBuilder
    private var bannerView: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let ext = extendingBand {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Drag on another page to add a continuation to \(ext.displayTitle).")
                            .font(.headline)
                            .foregroundStyle(Theme.accent)
                        Text("Scroll with two fingers, or tap a page button below.")
                            .foregroundStyle(Theme.ink2)
                    }
                    Spacer()
                    Button("Cancel") { extendingBandID = nil }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            } else if model.isDetectingQuestions {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Detecting questions…").font(.headline)
                }
            } else if let statusBanner {
                Text(statusBanner)
                    .font(.headline)
                    .foregroundStyle(Theme.ink)
                Text(helperSubtext)
                    .foregroundStyle(Theme.ink2)
            } else if draftBands.isEmpty {
                Text("Drag from top to bottom on the page to mark each question.")
                    .font(.headline)
                    .foregroundStyle(Theme.accent)
                Text("Or tap Auto-detect (top right). Two fingers scroll.")
                    .foregroundStyle(Theme.ink2)
            } else {
                Text("\(draftBands.count) question\(draftBands.count == 1 ? "" : "s") selected.")
                    .font(.headline)
                    .foregroundStyle(Theme.ink)
                Text(helperSubtext)
                    .foregroundStyle(Theme.ink2)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var helperSubtext: String {
        if interactionMode == .select {
            return "Drag with one finger to add a question, drag top/bottom bars to resize, tap a badge for options. Two fingers scroll."
        }
        return "Scroll to inspect pages, drag top/bottom bars to resize, or switch to Select to draw new questions."
    }

    private func pageJumpBar(pageCount: Int, proxy: ScrollViewProxy) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(0..<pageCount, id: \.self) { index in
                    Button("Page \(index + 1)") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo("sheet-page-\(index)", anchor: .top)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(Theme.surface)
        .overlay(alignment: .top) { Divider() }
    }

    // MARK: Draft Mutations

    private func pushUndo() {
        undoStack.append(draftBands)
        if undoStack.count > 40 { undoStack.removeFirst() }
    }

    private func undoLastEdit() {
        guard let previous = undoStack.popLast() else { return }
        draftBands = previous
        extendingBandID = nil
        draftSource = .manual
        statusBanner = nil
    }

    private func handleNewRegion(_ region: QuestionRegion) {
        pushUndo()
        let result = SheetBandEditing.addRegion(region, to: draftBands, extending: extendingBandID)
        draftBands = result.bands
        extendingBandID = nil
        draftSource = .manual
        statusBanner = nil
    }

    private func moveBand(id: UUID, by delta: Int) {
        guard let idx = draftBands.firstIndex(where: { $0.id == id }) else { return }
        pushUndo()
        draftBands = SheetBandEditing.moveBand(at: idx, by: delta, in: draftBands)
        draftSource = .manual
        statusBanner = nil
    }

    private func deleteSlice(bandID: UUID, regionIndex: Int) {
        pushUndo()
        draftBands = SheetBandEditing.deleteBand(id: bandID, regionIndex: regionIndex, from: draftBands)
        draftSource = .manual
        statusBanner = nil
    }

    private func requestDeleteBand(_ band: QuestionBand) {
        if let origNum = originalNumbers[band.id], model.hasInk(forQuestion: origNum) {
            let idx = draftBands.firstIndex(where: { $0.id == band.id })
            let neighbour: Int? = {
                guard let idx, draftBands.count > 1 else { return nil }
                return idx > 0 ? draftBands[idx - 1].number : draftBands[idx + 1].number
            }()
            pendingInkDelete = PendingInkDelete(
                bandID: band.id,
                displayTitle: band.displayTitle,
                originalNumber: origNum,
                mergeTargetNumber: neighbour
            )
        } else {
            pushUndo()
            draftBands = SheetBandEditing.deleteBand(id: band.id, from: draftBands)
            if extendingBandID == band.id { extendingBandID = nil }
            draftSource = .manual
            statusBanner = nil
        }
    }

    private func confirmInkDelete(_ pending: PendingInkDelete, mergeInto target: Int?) {
        pushUndo()
        if let target {
            deletedMergeTargets[pending.originalNumber] = target
        }
        draftBands = SheetBandEditing.deleteBand(id: pending.bandID, from: draftBands)
        if extendingBandID == pending.bandID { extendingBandID = nil }
        draftSource = .manual
        pendingInkDelete = nil
        statusBanner = nil
    }

    private func runAutoDetect() {
        Task {
            let outcome = await model.autoDetectDraftBands()
            if !outcome.bands.isEmpty {
                pushUndo()
                // Preserve IDs by question number so existing answer pages keep matching their numbers.
                let idByNumber = Dictionary(draftBands.map { ($0.number, $0.id) }, uniquingKeysWith: { first, _ in first })
                draftBands = outcome.bands.map { band in
                    var copy = band
                    if let existingID = idByNumber[band.number] { copy.id = existingID }
                    return copy
                }
                draftSource = outcome.source
                extendingBandID = nil
            }
            statusBanner = outcome.message
            if draftBands.isEmpty { interactionMode = .select }
        }
    }

    private func commitAndDismiss() {
        isSaving = true
        let plan = SheetBandEditing.commitPlan(originalNumbers: originalNumbers, finalBands: draftBands)
        let bandsToSave = draftBands
        let sourceToSave = draftSource
        let mergeTargets = deletedMergeTargets
        Task {
            await model.commitBands(
                bandsToSave,
                source: sourceToSave,
                renumberMap: plan.renumberMap,
                deletedMergeTargets: mergeTargets,
                deletedNumbers: plan.deletedNumbers
            )
            isSaving = false
            dismiss()
        }
    }
}

// MARK: Page Canvas with Finger-Drag Band Selection & Live 60 fps Edge Resizing

private struct BandSelectionPageView: View {
    let pdf: PDFDocument
    let pageIndex: Int
    let pageBand: SheetPageBand
    @Binding var bands: [QuestionBand]
    let interactionMode: QuestionEditorSheet.InteractionMode
    let extendingBand: QuestionBand?
    let onPushUndo: () -> Void
    let onDragCreated: (QuestionRegion) -> Void
    let onEdgeResizeEnded: () -> Void
    let onStartExtend: (UUID) -> Void
    let onMoveBand: (UUID, Int) -> Void
    let onDeleteSlice: (UUID, Int) -> Void
    let onDeleteBand: (QuestionBand) -> Void

    @State private var image: UIImage?
    /// Live top-to-bottom drag rectangle (in PDF page points) while drawing a new band.
    @State private var creatingRange: (startY: Double, currentY: Double)?
    /// Tracks whether we already pushed an undo snapshot for the active edge-resize drag.
    @State private var activeResizeKey: String?

    private static let coordSpaceName = "sheetBandPage"

    private var pageSize: CGSize {
        CGSize(width: max(1, pageBand.width), height: max(1, pageBand.height))
    }

    private var spanX: Double { pageBand.left }
    private var spanWidth: Double { max(1, pageBand.right - pageBand.left) }

    var body: some View {
        let size = pageSize
        Color.white
            .overlay {
                if let image { Image(uiImage: image).resizable() }
            }
            .aspectRatio(size.width / size.height, contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    let scale = geo.size.width / size.width
                    overlay(scale: scale, viewSize: geo.size)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Text("Page \(pageIndex + 1)")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(8)
                    .allowsHitTesting(false)
            }
            .overlay(Rectangle().strokeBorder(Theme.line))
            .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
            .task(id: pageIndex) {
                guard image == nil, let page = pdf.page(at: pageIndex) else { return }
                let width: CGFloat = 1200
                image = page.thumbnail(of: CGSize(width: width, height: width * size.height / size.width), for: .mediaBox)
            }
    }

    private func overlay(scale: CGFloat, viewSize: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            // Background finger-drag surface for creating new question bands in Select mode.
            if interactionMode == .select {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 8, coordinateSpace: .named(Self.coordSpaceName))
                            .onChanged { value in
                                let y0 = clampY(Double(value.startLocation.y / scale))
                                let y1 = clampY(Double(value.location.y / scale))
                                creatingRange = (y0, y1)
                            }
                            .onEnded { value in
                                let y0 = clampY(Double(value.startLocation.y / scale))
                                let y1 = clampY(Double(value.location.y / scale))
                                creatingRange = nil
                                let top = min(y0, y1)
                                let bottom = max(y0, y1)
                                guard bottom - top >= SheetLayout.minimumSeparation else { return }
                                let region = QuestionRegion(
                                    page: pageIndex,
                                    rect: Rect(x: spanX, y: top, width: spanWidth, height: bottom - top)
                                )
                                onDragCreated(region)
                            }
                    )
            }

            // Existing bands on this page.
            ForEach(Array(bands.enumerated()), id: \.element.id) { bandIdx, band in
                ForEach(Array(band.regions.enumerated()), id: \.offset) { regionIdx, region in
                    if region.page == pageIndex {
                        bandSliceView(
                            band: band,
                            bandIndex: bandIdx,
                            region: region,
                            regionIndex: regionIdx,
                            scale: scale
                        )
                    }
                }
            }

            // Live translucent preview while dragging a new band.
            if let range = creatingRange {
                liveCreationPreview(startY: range.startY, currentY: range.currentY, scale: scale)
            }
        }
        .frame(width: viewSize.width, height: viewSize.height, alignment: .topLeading)
        .coordinateSpace(name: Self.coordSpaceName)
    }

    private func bandSliceView(band: QuestionBand,
                               bandIndex: Int,
                               region: QuestionRegion,
                               regionIndex: Int,
                               scale: CGFloat) -> some View {
        let color = tint(band.number)
        let x = CGFloat(region.rect.x) * scale
        let y = CGFloat(region.rect.y) * scale
        let w = max(24, CGFloat(region.rect.width) * scale)
        let h = max(12, CGFloat(region.rect.height) * scale)
        let resizeTopKey = "\(band.id.uuidString)-\(regionIndex)-top"
        let resizeBottomKey = "\(band.id.uuidString)-\(regionIndex)-bottom"

        return ZStack(alignment: .topLeading) {
            // Tinted crop area + border (non-blocking inside so taps/drags outside handles still feel natural).
            Rectangle()
                .fill(color.opacity(0.12))
                .overlay(Rectangle().strokeBorder(color.opacity(0.75), lineWidth: 1.5))
                .frame(width: w, height: h)
                .offset(x: x, y: y)
                .allowsHitTesting(false)

            // Full-width top resize handle (44 pt vertical touch target).
            resizeHandle(color: color, width: w, key: resizeTopKey, bandID: band.id, regionIndex: regionIndex, edge: .top, scale: scale)
                .offset(x: x, y: y - 22)

            // Full-width bottom resize handle (44 pt vertical touch target).
            resizeHandle(color: color, width: w, key: resizeBottomKey, bandID: band.id, regionIndex: regionIndex, edge: .bottom, scale: scale)
                .offset(x: x, y: y + h - 22)

            // Badge menu at top-left of the band.
            Menu {
                Button {
                    onStartExtend(band.id)
                } label: {
                    Label("Add continuation on another page", systemImage: "text.append")
                }
                if bandIndex > 0 {
                    Button {
                        onMoveBand(band.id, -1)
                    } label: {
                        Label("Move up (to Q\(bands[bandIndex - 1].number))", systemImage: "arrow.up")
                    }
                }
                if bandIndex + 1 < bands.count {
                    Button {
                        onMoveBand(band.id, 1)
                    } label: {
                        Label("Move down (to Q\(bands[bandIndex + 1].number))", systemImage: "arrow.down")
                    }
                }
                Divider()
                if band.regions.count > 1 {
                    Button(role: .destructive) {
                        onDeleteSlice(band.id, regionIndex)
                    } label: {
                        Label("Remove this page's part", systemImage: "scissors")
                    }
                }
                Button(role: .destructive) {
                    onDeleteBand(band)
                } label: {
                    Label("Delete \(band.displayTitle)", systemImage: "trash")
                }
            } label: {
                HStack(spacing: 4) {
                    Text(regionIndex == 0 ? band.displayTitle : "\(band.displayTitle) cont.")
                        .font(.caption.weight(.bold))
                        .monospacedDigit()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .foregroundStyle(.white)
                .background(color, in: Capsule())
                .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
            }
            .offset(x: max(6, x + 6), y: max(4, y + 6))
        }
    }

    private func resizeHandle(color: Color,
                              width: CGFloat,
                              key: String,
                              bandID: UUID,
                              regionIndex: Int,
                              edge: BandEdge,
                              scale: CGFloat) -> some View {
        ZStack {
            Color.clear
            Rectangle()
                .fill(color)
                .frame(width: width, height: 2)
            Capsule()
                .fill(color)
                .frame(width: 40, height: 6)
                .overlay(Capsule().strokeBorder(.white.opacity(0.9), lineWidth: 1))
        }
        .frame(width: width, height: 44)
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.coordSpaceName))
                .onChanged { value in
                    if activeResizeKey != key {
                        activeResizeKey = key
                        onPushUndo()
                    }
                    let yPt = clampY(Double(value.location.y / scale))
                    bands = SheetBandEditing.resizeRegion(
                        bandID: bandID,
                        regionIndex: regionIndex,
                        edge: edge,
                        toY: yPt,
                        pageHeight: pageBand.height,
                        in: bands
                    )
                }
                .onEnded { _ in
                    activeResizeKey = nil
                    onEdgeResizeEnded()
                }
        )
    }

    private func liveCreationPreview(startY: Double, currentY: Double, scale: CGFloat) -> some View {
        let top = min(startY, currentY)
        let bottom = max(startY, currentY)
        let nextNumber = extendingBand?.number ?? ((bands.map(\.number).max() ?? 0) + 1)
        let previewTitle = extendingBand.map { "\($0.displayTitle) cont." } ?? "Q\(nextNumber)"
        let color = tint(nextNumber)
        let x = CGFloat(spanX) * scale
        let y = CGFloat(top) * scale
        let w = CGFloat(spanWidth) * scale
        let h = max(2, CGFloat(bottom - top) * scale)

        return ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(color.opacity(0.18))
                .overlay(
                    Rectangle()
                        .strokeBorder(color, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                )
                .frame(width: w, height: h)
                .offset(x: x, y: y)
            Text(previewTitle)
                .font(.caption.weight(.bold))
                .monospacedDigit()
                .padding(.horizontal, 10)
                .frame(height: 26)
                .foregroundStyle(.white)
                .background(color, in: Capsule())
                .offset(x: max(6, x + 6), y: max(4, y + 6))
        }
        .allowsHitTesting(false)
    }

    private func clampY(_ y: Double) -> Double {
        max(0, min(pageBand.height, y))
    }

    private func tint(_ number: Int) -> Color {
        [Theme.easy, Theme.good, Theme.hard, Theme.accent][abs(number) % 4]
    }
}

/// Configures the enclosing SwiftUI `ScrollView`'s pan gesture so Select mode lets one finger
/// draw bands without scroll interference while two fingers still pan smoothly.
private struct ScrollTouchConfigurator: UIViewRepresentable {
    let minimumTouches: Int

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let touches = minimumTouches
        Self.apply(touches, from: uiView)
        Task { @MainActor in
            Self.apply(touches, from: uiView)
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {
        Self.apply(1, from: uiView)
    }

    private static func apply(_ touches: Int, from uiView: UIView) {
        var current = uiView.superview
        while let view = current {
            if let scrollView = view as? UIScrollView {
                if scrollView.panGestureRecognizer.minimumNumberOfTouches != touches {
                    scrollView.panGestureRecognizer.minimumNumberOfTouches = touches
                }
                break
            }
            current = view.superview
        }
    }
}
