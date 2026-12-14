import SwiftUI
import PencilKit

/// AI Coaching & Blind Targeted Practice hub (#8):
/// - **Blind Practice** (default): generates a Cambridge Tripos-style practice question targeting
///   1–2 active weaknesses *without spoiling which weakness*, with full Apple Pencil + finger
///   scratchpad, progressive 3-level Socratic hints, and multi-method Socratic evaluation that
///   reveals the hidden trap afterward and marks conquered weaknesses resolved.
/// - **My Mistakes**: optional inspection/management of active, improving, and resolved weaknesses.
/// - **Mastery Grid**: cross-course grid of attempted Example Sheet & Past Paper questions + trend.
struct CoachingView: View {
    enum Tab: String, CaseIterable, Hashable {
        case blindPractice = "Blind Practice"
        case mistakes = "My Mistakes"
        case masteryGrid = "Mastery Grid"
    }

    enum MistakeFilter: String, CaseIterable, Hashable {
        case active = "Active"
        case improving = "Improving"
        case resolved = "Resolved"
        case all = "All"

        var status: WeaknessStatus? {
            switch self {
            case .active: return .active
            case .improving: return .improving
            case .resolved: return .resolved
            case .all: return nil
            }
        }
    }

    var initialCourseID: UUID? = nil

    @Environment(LibraryStore.self) private var library
    @Environment(CoachingStore.self) private var coaching

    @State private var tab: Tab = .blindPractice
    @State private var selectedCourseID: UUID?
    @State private var difficulty: PracticeDifficulty = .standard

    // Blind practice session state
    @State private var isGenerating = false
    @State private var generateError: String?
    @State private var currentPractice: VPSBlindPracticeResponse?
    @State private var practiceCourseID: UUID?
    @State private var revealedHintCount = 0

    // Attempt scratchpad & optional typed response
    @State private var drawing = PKDrawing()
    @State private var scratchpad = ScratchpadState()
    @State private var canvasController = AttemptCanvasController()
    @State private var canUndoInk = false
    @State private var canRedoInk = false
    @State private var showTypedAttempt = false
    @State private var typedAttempt = ""

    // Evaluation state
    @State private var isEvaluating = false
    @State private var evaluateError: String?
    @State private var evaluation: VPSEvaluatePracticeResponse?

    // My Mistakes tab state
    @State private var mistakeFilter: MistakeFilter = .active
    @State private var showingAddWeakness = false
    @State private var filterMistakesByCourse = false

    private var activeCourses: [Course] {
        library.manifest.courses.filter { !$0.archived }
    }

    private var effectiveCourse: Course? {
        if let id = selectedCourseID, let c = activeCourses.first(where: { $0.id == id }) {
            return c
        }
        if let id = initialCourseID, let c = activeCourses.first(where: { $0.id == id }) {
            return c
        }
        // Prefer the first active course that currently has targetable weaknesses.
        if let withWeakness = activeCourses.first(where: { !coaching.targetableWeaknesses(for: $0.id).isEmpty }) {
            return withWeakness
        }
        return activeCourses.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerControls
                switch tab {
                case .blindPractice:
                    blindPracticeTab
                case .mistakes:
                    mistakesTab
                case .masteryGrid:
                    MasteryGridView(selectedCourseID: filterMistakesByCourse ? effectiveCourse?.id : nil)
                }
            }
            .padding(24)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.background)
        .navigationTitle("AI Coaching")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if tab == .mistakes {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingAddWeakness = true
                    } label: {
                        Label("Add weakness", systemImage: "plus")
                    }
                    .disabled(activeCourses.isEmpty)
                }
            }
        }
        .sheet(isPresented: $showingAddWeakness) {
            AddWeaknessSheet(courses: activeCourses, defaultCourseID: effectiveCourse?.id) { courseID, category, concept, summary in
                Task {
                    await coaching.addWeakness(courseID: courseID, category: category, concept: concept, summary: summary)
                }
            }
        }
        .task {
            if selectedCourseID == nil {
                selectedCourseID = effectiveCourse?.id
            }
            if initialCourseID != nil {
                filterMistakesByCourse = true
            }
            canvasController.onDrawingChange = { updated, canUndo, canRedo in
                drawing = updated
                canUndoInk = canUndo
                canRedoInk = canRedo
            }
            canvasController.onPencilDoubleTap = { action in
                scratchpad.handlePencilDoubleTap(action)
            }
        }
    }

    // MARK: Header & Tabs

    private var headerControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Coaching section", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { t in
                    Text(t.rawValue).tag(t)
                }
            }
            .pickerStyle(.segmented)

            if tab != .blindPractice, let course = effectiveCourse {
                HStack(spacing: 10) {
                    Button {
                        filterMistakesByCourse.toggle()
                    } label: {
                        Label(
                            filterMistakesByCourse ? "Course: \(course.name)" : "All courses",
                            systemImage: filterMistakesByCourse ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(filterMistakesByCourse ? Theme.accent : Theme.ink2)
                    .controlSize(.small)

                    if filterMistakesByCourse {
                        coursePickerMenu(labelPrefix: "Switch course")
                    }
                    Spacer()
                }
            }
        }
    }

    private func coursePickerMenu(labelPrefix: String? = nil) -> some View {
        Menu {
            ForEach(activeCourses) { course in
                let count = coaching.targetableWeaknesses(for: course.id).count
                Button {
                    selectedCourseID = course.id
                } label: {
                    let suffix = count > 0 ? " (\(count) active)" : ""
                    if effectiveCourse?.id == course.id {
                        Label("\(course.name)\(suffix)", systemImage: "checkmark")
                    } else {
                        Text("\(course.name)\(suffix)")
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                if let course = effectiveCourse {
                    Circle().fill(course.colour.color).frame(width: 10, height: 10)
                    Text(labelPrefix ?? course.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                } else {
                    Text("No courses")
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink2)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.ink2)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .disabled(activeCourses.isEmpty)
    }

    // MARK: Tab 1 — Blind Practice (Default)

    private var blindPracticeTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            practiceSetupPanel
            if let error = generateError {
                errorBanner(error)
            }
            if let practice = currentPractice {
                activePracticeWorkspace(practice)
            } else if !isGenerating {
                blindPracticeIntroPanel
            }
        }
    }

    private var practiceSetupPanel: some View {
        let course = effectiveCourse
        let targetable = course.map { coaching.targetableWeaknesses(for: $0.id) } ?? []
        let allForCourse = course.map { coaching.weaknesses(for: $0.id) } ?? []
        let canGenerate = course != nil && !allForCourse.isEmpty && !isGenerating

        return Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("BLIND TARGETED PRACTICE")
                            .font(.caption.weight(.bold))
                            .tracking(1)
                            .foregroundStyle(Theme.accent)
                        Text("Test your weak spots without spoiling the trap")
                            .font(.title3.bold())
                            .foregroundStyle(Theme.ink)
                    }
                    Spacer()
                    if let course {
                        let count = targetable.count
                        let pillText = count > 0 ? "\(count) active in \(course.name)" : (allForCourse.isEmpty ? "No logged mistakes yet" : "All \(allForCourse.count) resolved")
                        Text(pillText)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .foregroundStyle(count > 0 ? Theme.hard : Theme.good)
                            .background((count > 0 ? Theme.hard : Theme.good).opacity(0.14), in: Capsule())
                    }
                }

                HStack(spacing: 12) {
                    coursePickerMenu()

                    Picker("Difficulty", selection: $difficulty) {
                        ForEach(PracticeDifficulty.allCases, id: \.self) { diff in
                            Text(diff.displayName).tag(diff)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 280)

                    Spacer(minLength: 8)

                    Button {
                        Task { await generateBlindPractice() }
                    } label: {
                        if isGenerating {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Generating…")
                            }
                            .padding(.horizontal, 6)
                        } else {
                            Label("Generate Blind Practice Question", systemImage: "sparkles")
                                .padding(.horizontal, 4)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!canGenerate)
                }

                if course != nil && allForCourse.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(Theme.accent)
                        Text("Weaknesses are logged automatically whenever you use “Check my attempt” during card review. Once at least one is recorded for this course, Blind Practice generates fresh unseen Tripos questions targeting them quietly.")
                            .font(.footnote)
                            .foregroundStyle(Theme.ink2)
                        Spacer()
                        Button("Log one manually") {
                            showingAddWeakness = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.top, 4)
                } else if course != nil && targetable.isEmpty && !allForCourse.isEmpty {
                    Text("Every logged weakness in this course is resolved! Generating now will re-test your resolved weaknesses to make sure they stick.")
                        .font(.footnote)
                        .foregroundStyle(Theme.good)
                }
            }
        }
    }

    private var blindPracticeIntroPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                Label("How Blind Practice works", systemImage: "eye.slash")
                    .font(.headline)
                    .foregroundStyle(Theme.ink)
                Text("1. Tap **Generate Blind Practice Question** — the AI silently chooses 1–2 of your active weaknesses and writes a natural Cambridge Tripos problem without naming the trap.\n2. Work through it with Apple Pencil (or typed notes), peeking at progressive Socratic hints only if you get stuck.\n3. Tap **Check my attempt** — any valid proof method is respected, the hidden trap is revealed afterward, and conquered weaknesses are marked resolved automatically.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink2)
            }
        }
    }

    private func activePracticeWorkspace(_ practice: VPSBlindPracticeResponse) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            // Question card (STRICTLY no spoilers about targetWeaknessIds or hiddenTrapNote!)
            Panel {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("Blind Practice Question", systemImage: "doc.text.magnifyingglass")
                            .font(.caption.weight(.bold))
                            .tracking(0.8)
                            .foregroundStyle(Theme.accent)
                        Spacer()
                        Text(difficulty.displayName)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(Theme.accentSoft, in: Capsule())
                            .foregroundStyle(Theme.accent)
                    }

                    RichMathView(
                        content: practice.questionMarkdown,
                        mode: .markdown,
                        style: .card,
                        fontSize: 18,
                        minHeight: 60
                    )

                    if !practice.hints.isEmpty {
                        Divider()
                        progressiveHintsSection(practice.hints)
                    }
                }
            }

            // Full Apple Pencil + finger scratchpad (reuses AttemptScratchpadView)
            Panel {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("Your Working", systemImage: "pencil.tip.crop.circle")
                            .font(.headline)
                        Spacer()
                        Button {
                            showTypedAttempt.toggle()
                        } label: {
                            Label(showTypedAttempt ? "Hide typed notes" : "Add typed notes", systemImage: "keyboard")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    AttemptScratchpadView(
                        controller: canvasController,
                        state: $scratchpad,
                        hasInk: !drawing.strokes.isEmpty,
                        canUndo: canUndoInk,
                        canRedo: canRedoInk,
                        bottomInset: 24
                    )
                    .frame(height: 380)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Theme.line, lineWidth: 1)
                    )

                    if showTypedAttempt {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Optional typed answer or notes")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.ink2)
                            TextEntryField(
                                "Write your proof or notes here…",
                                text: $typedAttempt,
                                multiline: true,
                                minHeight: 90
                            )
                            .padding(10)
                            .background(Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }

                    if let evaluateError {
                        errorBanner(evaluateError)
                    }

                    HStack(spacing: 12) {
                        Button {
                            Task { await evaluateAttempt(for: practice) }
                        } label: {
                            if isEvaluating {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Checking your attempt…")
                                }
                                .padding(.horizontal, 6)
                            } else {
                                Label("Check my attempt", systemImage: "checkmark.bubble.fill")
                                    .padding(.horizontal, 6)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(isEvaluating || (drawing.strokes.isEmpty && typedAttempt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))

                        if drawing.strokes.isEmpty && typedAttempt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("Write on the scratchpad or add typed notes first.")
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                        }
                        Spacer()
                    }
                }
            }

            if let evaluation {
                evaluationPanel(evaluation, practice: practice)
            }
        }
    }

    private func progressiveHintsSection(_ hints: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Socratic Hints (\(revealedHintCount)/\(hints.count))", systemImage: "lightbulb")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Spacer()
                if revealedHintCount < hints.count {
                    Button {
                        withAnimation(.snappy) {
                            revealedHintCount += 1
                        }
                    } label: {
                        Label("Reveal Hint \(revealedHintCount + 1)", systemImage: "eye")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if revealedHintCount > 0 {
                ForEach(0..<min(revealedHintCount, hints.count), id: \.self) { idx in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("HINT \(idx + 1)")
                            .font(.caption2.weight(.bold))
                            .tracking(0.8)
                            .foregroundStyle(Theme.hard)
                        RichMathView(
                            content: hints[idx],
                            mode: .markdown,
                            style: .chat,
                            fontSize: 15,
                            minHeight: 24
                        )
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.hard.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    private func evaluationPanel(_ eval: VPSEvaluatePracticeResponse, practice: VPSBlindPracticeResponse) -> some View {
        let tint = verdictTint(eval.verdict)
        let resolvedSet = Set(eval.resolvedWeaknessIds)

        return Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: verdictIcon(eval.verdict))
                        .font(.title2)
                        .foregroundStyle(tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Supervisor Feedback · \(verdictLabel(eval.verdict))")
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                        if !resolvedSet.isEmpty {
                            Text("\(resolvedSet.count) targeted weakness\(resolvedSet.count == 1 ? "" : "es") conquered & marked resolved!")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.good)
                        }
                    }
                    Spacer()
                    Button {
                        Task { await generateBlindPractice() }
                    } label: {
                        Label("Next Question", systemImage: "arrow.right.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isGenerating)
                }

                RichMathView(
                    content: eval.feedbackMarkdown,
                    mode: .markdown,
                    style: .chat,
                    fontSize: 16,
                    minHeight: 40
                )

                if let proposed = eval.proposedCards, !proposed.isEmpty {
                    ProposedCardsPanel(proposals: proposed, defaultCourseID: practiceCourseID ?? effectiveCourse?.id, sourceTag: "practice")
                }

                // Reveal the hidden trap AFTER evaluation
                if !practice.hiddenTrapNote.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Hidden Trap Revealed", systemImage: "eye.fill")
                            .font(.caption.weight(.bold))
                            .tracking(0.6)
                            .foregroundStyle(Theme.accent)
                        RichMathView(
                            content: practice.hiddenTrapNote,
                            mode: .markdown,
                            style: .compact,
                            fontSize: 15,
                            minHeight: 22
                        )
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.accentSoft.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                // Show which targeted weaknesses were resolved vs still active
                if !practice.targetWeaknessIds.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("TARGETED WEAKNESSES")
                            .font(.caption2.weight(.bold))
                            .tracking(0.8)
                            .foregroundStyle(Theme.ink2)
                        ForEach(practice.targetWeaknessIds, id: \.self) { wid in
                            let item = coaching.weakness(id: wid)
                            let conquered = resolvedSet.contains(wid) && eval.verdict.lowercased() != "incorrect"
                            HStack(spacing: 8) {
                                Image(systemName: conquered ? "checkmark.seal.fill" : "clock.arrow.circlepath")
                                    .foregroundStyle(conquered ? Theme.good : Theme.hard)
                                Text(item?.concept ?? wid)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.ink)
                                if let item {
                                    Text("· \(item.formattedCategory)")
                                        .font(.caption)
                                        .foregroundStyle(Theme.ink2)
                                }
                                Spacer()
                                Text(conquered ? "Resolved" : "Keep practising")
                                    .font(.caption.weight(.bold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .foregroundStyle(conquered ? Theme.good : Theme.hard)
                                    .background((conquered ? Theme.good : Theme.hard).opacity(0.14), in: Capsule())
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }

                if !eval.newWeaknesses.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("NEWLY OBSERVED & LOGGED")
                            .font(.caption2.weight(.bold))
                            .tracking(0.8)
                            .foregroundStyle(Theme.again)
                        ForEach(Array(eval.newWeaknesses.enumerated()), id: \.offset) { _, w in
                            HStack(spacing: 8) {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(Theme.again)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(w.concept) (\(w.category))")
                                        .font(.subheadline.weight(.semibold))
                                    Text(w.summary)
                                        .font(.caption)
                                        .foregroundStyle(Theme.ink2)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Tab 2 — My Mistakes

    private var mistakesTab: some View {
        let courseFilter = filterMistakesByCourse ? effectiveCourse?.id : nil
        let shown = coaching.weaknesses(for: courseFilter, status: mistakeFilter.status)

        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                ForEach(MistakeFilter.allCases, id: \.self) { option in
                    let selected = mistakeFilter == option
                    let count = coaching.weaknesses(for: courseFilter, status: option.status).count
                    Button {
                        mistakeFilter = option
                    } label: {
                        Text("\(option.rawValue) (\(count))")
                            .font(.subheadline.weight(selected ? .semibold : .regular))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(selected ? Theme.accent : Theme.surface, in: Capsule())
                            .foregroundStyle(selected ? Color.white : Theme.ink)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }

            if shown.isEmpty {
                Panel {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(
                            mistakeFilter == .resolved ? "No resolved weaknesses yet" : "No \(mistakeFilter.rawValue.lowercased()) weaknesses",
                            systemImage: mistakeFilter == .resolved ? "checkmark.seal" : "sparkles"
                        )
                        .font(.headline)
                        Text("Whenever you tap “Check my attempt” during review or Blind Practice, recurring slips are logged automatically here—no manual tagging needed.")
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink2)
                    }
                }
            } else {
                VStack(spacing: 12) {
                    ForEach(shown) { item in
                        weaknessRow(item)
                    }
                }
            }
        }
    }

    private func weaknessRow(_ item: WeaknessItem) -> some View {
        let course = library.manifest.course(item.courseID)
        let statusTint = weaknessTint(item.status)

        return Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(course?.colour.color ?? Theme.accent)
                        .frame(width: 10, height: 10)
                        .padding(.top, 5)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(item.concept)
                                .font(.headline)
                                .foregroundStyle(Theme.ink)
                            Text(item.formattedCategory)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Theme.surface2, in: Capsule())
                                .foregroundStyle(Theme.ink2)
                            Text("×\(item.count)")
                                .font(.caption.weight(.bold))
                                .monospacedDigit()
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Theme.hard.opacity(0.16), in: Capsule())
                                .foregroundStyle(Theme.hard)
                        }
                        if let course {
                            Text(course.name)
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                    Spacer()
                    Label(item.status.displayName, systemImage: item.status.symbol)
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .foregroundStyle(statusTint)
                        .background(statusTint.opacity(0.14), in: Capsule())
                }

                Text(item.summary)
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)

                HStack(spacing: 10) {
                    if !item.practiceHistory.isEmpty {
                        HStack(spacing: 4) {
                            Text("Practice:")
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                            ForEach(item.practiceHistory.suffix(6)) { rec in
                                Circle()
                                    .fill(verdictTint(rec.verdict))
                                    .frame(width: 8, height: 8)
                            }
                        }
                    }
                    Text("Last seen \(item.lastSeenAt.formatted(.relative(presentation: .named)))")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                    Spacer()
                    if item.status != .resolved {
                        Button("Mark resolved") {
                            Task { await coaching.setStatus(.resolved, for: item.id) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button("Reopen") {
                            Task { await coaching.setStatus(.active, for: item.id) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Button(role: .destructive) {
                        Task { await coaching.removeWeakness(id: item.id) }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: Network Actions

    private func generateBlindPractice() async {
        guard let course = effectiveCourse else { return }
        let targetable = coaching.targetableWeaknesses(for: course.id)
        let pool = targetable.isEmpty ? coaching.weaknesses(for: course.id) : targetable
        guard !pool.isEmpty else { return }

        isGenerating = true
        generateError = nil
        evaluateError = nil
        evaluation = nil
        revealedHintCount = 0

        do {
            let client = try VPSConnection.shared.makeClient()
            let response = try await client.generateBlindPractice(
                courseName: course.name,
                weaknesses: pool.map { VPSWeaknessIn(item: $0) },
                recentQuestionSnippets: coaching.recentSnippets(for: course.id),
                difficulty: difficulty,
                timeout: 45
            )
            currentPractice = response
            practiceCourseID = course.id
            canvasController.clear()
            drawing = PKDrawing()
            typedAttempt = ""
        } catch {
            generateError = VPSError.from(error).userMessage
        }
        isGenerating = false
    }

    private func evaluateAttempt(for practice: VPSBlindPracticeResponse) async {
        let courseID = practiceCourseID ?? effectiveCourse?.id
        guard let courseID, let course = library.manifest.course(courseID) else { return }

        let imagePNG = drawing.strokes.isEmpty ? nil : AttemptImage.png(from: drawing)
        let textAttempt = typedAttempt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard imagePNG != nil || !textAttempt.isEmpty else { return }

        isEvaluating = true
        evaluateError = nil

        do {
            let client = try VPSConnection.shared.makeClient()
            let response = try await client.evaluateBlindPractice(
                courseName: course.name,
                questionMarkdown: practice.questionMarkdown,
                targetWeaknessIds: practice.targetWeaknessIds,
                hiddenTrapNote: practice.hiddenTrapNote,
                attemptImage: imagePNG,
                attemptMediaType: imagePNG != nil ? "image/png" : nil,
                attemptText: textAttempt.isEmpty ? nil : textAttempt,
                timeout: 45
            )
            evaluation = response
            await coaching.recordBlindPracticeEvaluation(
                courseID: courseID,
                practiceId: practice.practiceId,
                questionMarkdown: practice.questionMarkdown,
                targetWeaknessIds: practice.targetWeaknessIds,
                evaluation: response
            )
        } catch {
            evaluateError = VPSError.from(error).userMessage
        }
        isEvaluating = false
    }

    // MARK: Styling helpers

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.again)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(Theme.ink)
            Spacer()
        }
        .padding(14)
        .background(Theme.again.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func weaknessTint(_ status: WeaknessStatus) -> Color {
        switch status {
        case .active: return Theme.again
        case .improving: return Theme.hard
        case .resolved: return Theme.good
        }
    }

    private func verdictTint(_ verdict: String) -> Color {
        switch verdict.lowercased() {
        case "correct": return Theme.good
        case "minor_issues": return Theme.hard
        default: return Theme.again
        }
    }

    private func verdictIcon(_ verdict: String) -> String {
        switch verdict.lowercased() {
        case "correct": return "checkmark.seal.fill"
        case "minor_issues": return "exclamationmark.circle.fill"
        default: return "xmark.octagon.fill"
        }
    }

    private func verdictLabel(_ verdict: String) -> String {
        switch verdict.lowercased() {
        case "correct": return "Correct"
        case "minor_issues": return "Minor Issues"
        default: return "Needs Work"
        }
    }
}

/// Optional sheet to log a weakness manually (uses `TextEntryField` — never bare `TextField`).
private struct AddWeaknessSheet: View {
    let courses: [Course]
    let defaultCourseID: UUID?
    let onSave: (UUID, String, String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var courseID: UUID
    @State private var category = "missing_hypothesis"
    @State private var concept = ""
    @State private var summary = ""

    private let categoryPresets: [(id: String, label: String)] = [
        ("missing_hypothesis", "Missing hypothesis"),
        ("quantifier_error", "Quantifier error"),
        ("edge_case", "Edge case"),
        ("algebraic_slip", "Algebraic / sign slip"),
        ("proof_structure", "Proof structure"),
        ("definition_gap", "Definition gap"),
    ]

    init(courses: [Course], defaultCourseID: UUID?, onSave: @escaping (UUID, String, String, String) -> Void) {
        self.courses = courses
        self.defaultCourseID = defaultCourseID
        self.onSave = onSave
        self._courseID = State(initialValue: defaultCourseID ?? courses.first?.id ?? UUID())
    }

    private var canSave: Bool {
        !concept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Course").font(.subheadline.weight(.semibold))
                        Picker("Course", selection: $courseID) {
                            ForEach(courses) { course in
                                Text(course.name).tag(course.id)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Category").font(.subheadline.weight(.semibold))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(categoryPresets, id: \.id) { preset in
                                    let selected = category == preset.id
                                    Button {
                                        category = preset.id
                                    } label: {
                                        Text(preset.label)
                                            .font(.caption.weight(selected ? .semibold : .regular))
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 6)
                                            .background(selected ? Theme.accent : Theme.surface2, in: Capsule())
                                            .foregroundStyle(selected ? Color.white : Theme.ink)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Concept").font(.subheadline.weight(.semibold))
                        TextEntryField("e.g. Rank-nullity theorem, Uniform convergence", text: $concept, autoFocus: true)
                            .padding(10)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("What tends to go wrong?").font(.subheadline.weight(.semibold))
                        TextEntryField("e.g. Forgets to check finite-dimensionality before applying rank-nullity", text: $summary, multiline: true, minHeight: 80)
                            .padding(10)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
                .padding(20)
            }
            .background(Theme.background)
            .navigationTitle("Log a weakness")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(
                            courseID,
                            category,
                            concept.trimmingCharacters(in: .whitespacesAndNewlines),
                            summary.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }
}
