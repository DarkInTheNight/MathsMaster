import SwiftUI
import PDFKit

/// The reference pane ◫ (design plan §3.2, §3.7): a second document beside the canvas.
/// For example sheets it shows the questions and follows the question navigator.
struct ReferencePane: View {
    let model: EditorModel
    let pdf: PDFDocument

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(model.referenceTitle ?? "Reference")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Button {
                    model.showReference = false
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .accessibilityLabel("Close reference pane")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.surface)
            Divider()
            ReferencePDFView(document: pdf, target: model.referenceTarget)
        }
    }
}

struct ReferencePDFView: UIViewRepresentable {
    let document: PDFDocument
    let target: EditorModel.ReferenceTarget?

    final class Coordinator {
        var lastToken: UUID?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = UIColor(hex: 0xE9E6E0)
        view.document = document
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document !== document {
            view.document = document
            context.coordinator.lastToken = nil
        }
        guard let target, target.token != context.coordinator.lastToken else { return }
        context.coordinator.lastToken = target.token
        guard let page = document.page(at: target.pageIndex) else { return }
        // Let the layout settle first (the pane may have just appeared).
        DispatchQueue.main.async {
            if let topY = target.topY {
                let media = page.bounds(for: .mediaBox)
                // PDF space has its origin at the bottom left; `topY` is measured from the top.
                view.go(to: PDFDestination(page: page, at: CGPoint(x: media.minX, y: media.maxY - CGFloat(topY) + 24)))
            } else {
                view.go(to: page)
            }
        }
    }
}

/// The slim question header of an example sheet (design plan §3.7): previous / next, a pill for every question,
/// done, status, collapse and options. One 44 pt row; the question's image goes under it or beside the page.
struct QuestionStrip: View {
    let model: EditorModel
    let onEdit: () -> Void
    var onTheory: (SheetTheoryTarget) -> Void = { _ in }
    var onOpenAI: (EditorModel.QuestionAITab) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 8) {
            step("chevron.left", label: "Previous question", delta: -1)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        if model.questions.isEmpty && model.isMarkedWorkSheet {
                            if model.isDetectingQuestions {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.mini)
                                    Text("Detecting questions…")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(Theme.ink2)
                                }
                                .padding(.horizontal, 8)
                            } else {
                                Button(action: onEdit) {
                                    Label("Split questions…", systemImage: "scissors")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .frame(height: 30)
                                        .foregroundStyle(Theme.accent)
                                        .background(Theme.accentSoft, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        } else {
                            ForEach(model.questions) { question in
                                pill(question).id(question.number)
                            }
                        }
                    }
                    .padding(.horizontal, 2)
                }
                .onChange(of: model.currentQuestion) { _, q in
                    if let q { withAnimation { proxy.scrollTo(q, anchor: .center) } }
                }
                .onAppear {
                    if let q = model.currentQuestion { proxy.scrollTo(q, anchor: .center) }
                }
            }
            step("chevron.right", label: "Next question", delta: 1)
            if let q = model.currentQuestion {
                doneButton(q)
                if model.isPastPaper {
                    triposGradeMenu(q)
                }
                statusMenu(q)
                if model.isQuestionAIAllowed {
                    aiChatButton(q)
                    theoryButton(q)
                }
            }
            if model.isMarkedWorkSheet {
                Button {
                    model.insertCorrectionPage()
                } label: {
                    Label("Correction", systemImage: "plus.rectangle.on.rectangle")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .foregroundStyle(Theme.ink)
                        .background(Theme.surface2, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Insert correction page")

                if model.hasParentSheet {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { model.showPrintedQuestionPeek.toggle() }
                    } label: {
                        Label(model.showPrintedQuestionPeek ? "Hide Q" : "Show Question", systemImage: model.showPrintedQuestionPeek ? "eye.slash" : "doc.text.magnifyingglass")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .foregroundStyle(model.showPrintedQuestionPeek ? Color.white : Theme.accent)
                            .background(model.showPrintedQuestionPeek ? Theme.accent : Theme.accentSoft, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(model.showPrintedQuestionPeek ? "Hide printed question" : "Show printed question")
                }
            }
            solutionsStatusBadge
            if !model.isMarkedWorkSheet {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { model.panelCollapsed.toggle() }
                } label: {
                    Image(systemName: model.panelCollapsed ? "chevron.down.circle" : "chevron.up.circle")
                        .font(.title3)
                        .frame(width: 34, height: 34)
                }
                .accessibilityLabel(model.panelCollapsed ? "Show the question" : "Hide the question")
            }
            optionsMenu
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(Theme.surface)
    }

    private func step(_ symbol: String, label: String, delta: Int) -> some View {
        let index = model.viewedQuestionIndex ?? 0
        let target = index + delta
        return Button {
            if delta < 0 { model.previousQuestion() } else { model.nextQuestion() }
        } label: {
            Image(systemName: symbol)
                .font(.subheadline.weight(.bold))
                .frame(width: 34, height: 34)
                .background(Theme.surface2, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!model.questions.indices.contains(target))
        .accessibilityLabel(label)
    }

    private func pill(_ question: SheetQuestion) -> some View {
        let isCurrent = model.currentQuestion == question.number
        let grade = model.isPastPaper ? model.triposGrade(of: question.number) : nil
        let pillTint = grade?.tint ?? question.status.tint
        return Button {
            model.goToQuestion(question.number)
        } label: {
            HStack(spacing: 4) {
                if let grade, grade == .alpha || grade == .beta {
                    Text(grade.shortLabel).font(.caption.weight(.bold))
                } else {
                    if question.status == .stuck { Image(systemName: "flag.fill").font(.caption2) }
                    if question.status == .done { Image(systemName: "checkmark").font(.caption2.weight(.bold)) }
                }
                Text(question.displayTitle).font(.subheadline.weight(.semibold)).monospacedDigit()
            }
            .padding(.horizontal, 11)
            .frame(height: 30)
            .foregroundStyle(isCurrent ? Color.white : pillTint)
            .background(isCurrent ? pillTint : pillTint.opacity(0.13), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Question \(question.number), \(grade?.displayName ?? question.status.displayName)")
    }

    /// One tap: done (or back to attempted).
    private func doneButton(_ q: Int) -> some View {
        let done = model.status(of: q) == .done
        return Button {
            model.setStatus(done ? .attempted : .done, for: q)
        } label: {
            Image(systemName: done ? "checkmark.circle.fill" : "checkmark.circle")
                .font(.title3)
                .foregroundStyle(done ? Theme.good : Theme.ink2)
                .frame(width: 34, height: 34)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(done ? "Question \(q) is done. Tap to undo." : "Mark question \(q) done")
    }

    private func statusMenu(_ q: Int) -> some View {
        let status = model.status(of: q)
        return Menu {
            ForEach(QuestionStatus.allCases, id: \.self) { s in
                Button {
                    model.setStatus(s, for: q)
                } label: {
                    Label(s.displayName, systemImage: s.symbol)
                }
            }
        } label: {
            Label(status.displayName, systemImage: status.symbol)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 10)
                .frame(height: 30)
                .foregroundStyle(status.tint)
                .background(status.tint.opacity(0.13), in: Capsule())
        }
    }

    /// Cambridge Tripos self-grade selector for past-paper questions (α / β / Partial / Stuck).
    private func triposGradeMenu(_ q: Int) -> some View {
        let current = model.triposGrade(of: q)
        let tint = current?.tint ?? Theme.ink2
        return Menu {
            ForEach(TriposGrade.allCases, id: \.self) { grade in
                Button {
                    model.setTriposGrade(grade, for: q)
                } label: {
                    if current == grade {
                        Label(grade.displayName, systemImage: "checkmark")
                    } else {
                        Label(grade.displayName, systemImage: grade.symbol)
                    }
                }
            }
            if current != nil {
                Divider()
                Button("Clear grade", role: .destructive) {
                    model.setTriposGrade(nil, for: q)
                }
            }
        } label: {
            HStack(spacing: 4) {
                if let current {
                    Image(systemName: current.symbol).font(.caption)
                    Text(current.shortLabel)
                } else {
                    Text("α / β")
                }
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 10)
            .frame(height: 30)
            .foregroundStyle(tint)
            .background(tint.opacity(0.13), in: Capsule())
        }
        .accessibilityLabel(current.map { "Tripos grade \($0.displayName)" } ?? "Set Tripos grade")
    }

    private func aiChatButton(_ q: Int) -> some View {
        let isActive = model.showQuestionAI && model.questionAITab == .chat
        let hasChat = model.hasSavedChat(forQuestion: q)
        return Button {
            onOpenAI(.chat)
        } label: {
            Label("Antigravity", systemImage: hasChat ? "bubble.left.and.bubble.right.fill" : "sparkles")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 10)
                .frame(height: 30)
                .foregroundStyle(isActive ? Color.white : Theme.accent)
                .background(isActive ? Theme.accent : Theme.accentSoft, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Antigravity chat for question \(q)")
    }

    private func theoryButton(_ q: Int) -> some View {
        let isActive = model.showQuestionAI && model.questionAITab == .theory
        let count = model.savedTheoryCardCount(forQuestion: q)
        let noun = model.isPastPaper ? "paper" : "sheet"
        return Button {
            onOpenAI(.theory)
        } label: {
            Label(count > 0 ? "Theory · \(count)" : "Theory", systemImage: "sparkles")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 10)
                .frame(height: 30)
                .foregroundStyle(isActive ? Color.white : Theme.accent)
                .background(isActive ? Theme.accent : Theme.accentSoft, in: Capsule())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                onOpenAI(.theory)
            } label: {
                Label("Theory Cards for Q\(q)", systemImage: "sparkles")
            }
            Button {
                onTheory(.wholeSheet)
            } label: {
                Label("Theory for whole \(noun)…", systemImage: "rectangle.stack")
            }
        }
        .accessibilityLabel("Theory cards for question \(q)")
    }

    @ViewBuilder
    private var solutionsStatusBadge: some View {
        switch model.solutionsStatus {
        case .preparing:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("Caching")
                    .font(.caption2.weight(.semibold))
            }
            .padding(.horizontal, 7)
            .frame(height: 24)
            .foregroundStyle(Theme.ink2)
            .background(Theme.surface2, in: Capsule())
            .accessibilityLabel("Preparing background solutions")
        case .ready:
            Image(systemName: "bolt.fill")
                .font(.caption2.weight(.bold))
                .foregroundStyle(Theme.good)
                .frame(width: 24, height: 24)
                .background(Theme.good.opacity(0.14), in: Circle())
                .accessibilityLabel("Background solutions ready")
        case .unknown, .missing, .failed:
            EmptyView()
        }
    }

    private var optionsMenu: some View {
        Menu {
            if let line = model.manifest.sheet?.progressLine {
                Text(line)
            }
            if model.isPastPaper, let grades = model.pastPaperMeta.gradeSummary {
                Text(grades)
            }
            if !model.isMarkedWorkSheet || model.hasParentSheet {
                Section("Question image") {
                    Button {
                        model.panelPosition = .top
                    } label: {
                        Label("Above the page", systemImage: model.panelPosition == .top ? "checkmark" : "rectangle.tophalf.inset.filled")
                    }
                    Button {
                        model.panelPosition = .side
                    } label: {
                        Label("Beside the page", systemImage: model.panelPosition == .side ? "checkmark" : "rectangle.lefthalf.inset.filled")
                    }
                }
            }
            if model.isMarkedWorkSheet {
                Button("Insert correction page", systemImage: "plus.rectangle.on.rectangle") {
                    model.insertCorrectionPage()
                }
            }
            if model.isExampleSheet || model.hasParentSheet {
                Button(model.isPastPaper ? "Whole paper" : "Whole sheet", systemImage: "doc.text") {
                    model.showReference.toggle()
                }
            }
            Button("Select or edit questions…", systemImage: "scissors", action: onEdit)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .frame(width: 34, height: 34)
        }
        .accessibilityLabel("Question options")
    }
}

/// The current question as an image cropped from the sheet. Taller than the space it gets: scrolls.
struct QuestionImageArea: View {
    let model: EditorModel
    let number: Int
    let availableWidth: CGFloat
    /// The tallest this may be (top) or the height it fills (side).
    let maxHeight: CGFloat
    var fillsHeight = false
    let onEdit: () -> Void

    /// Question text is shown at most this much bigger than on paper.
    private static let maxMagnification: CGFloat = 1.35

    @State private var showFullPage = false

    var body: some View {
        Group {
            if let image = (showFullPage ? model.fullPageQuestionImage(for: number) : nil) ?? model.questionImage(for: number) {
                let scale = min(Self.maxMagnification, max(0.1, (availableWidth - 24) / max(1, image.size.width)))
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                ScrollView(.vertical, showsIndicators: size.height > maxHeight) {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: size.width, height: size.height)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .frame(height: fillsHeight ? maxHeight : min(size.height + 12, maxHeight))
                .accessibilityLabel("Question \(number)")
                .overlay(alignment: .topTrailing) {
                    if model.isPastPaper {
                        Button {
                            showFullPage.toggle()
                        } label: {
                            Label(showFullPage ? "Cropped question" : "Show full page",
                                  systemImage: showFullPage ? "crop" : "doc.text.image")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(6)
                    }
                }
            } else {
                missing
                    .frame(height: fillsHeight ? maxHeight : min(96, maxHeight))
            }
        }
        .frame(maxWidth: .infinity)
        .background(Theme.surface)
    }

    private var missing: some View {
        VStack(spacing: 8) {
            Text("Question \(number) isn't marked on the \(model.isPastPaper ? "paper" : "sheet") yet.")
                .font(.subheadline)
                .foregroundStyle(Theme.ink2)
            HStack(spacing: 12) {
                Button("Mark questions…", action: onEdit)
                    .buttonStyle(.borderedProminent)
                Button(model.isPastPaper ? "Show the whole paper" : "Show the whole sheet") { model.showReference = true }
                    .buttonStyle(.bordered)
            }
            .controlSize(.small)
        }
        .padding(8)
        .frame(maxWidth: .infinity)
    }
}

extension QuestionStatus {
    var tint: Color {
        switch self {
        case .notStarted: return Theme.ink2
        case .attempted: return Theme.hard
        case .done: return Theme.good
        case .stuck: return Theme.again
        }
    }

    var symbol: String {
        switch self {
        case .notStarted: return "circle"
        case .attempted: return "circle.lefthalf.filled"
        case .done: return "checkmark.circle.fill"
        case .stuck: return "flag.fill"
        }
    }
}
