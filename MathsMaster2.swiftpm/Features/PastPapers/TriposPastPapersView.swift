import SwiftUI

/// Top-level "Past Papers" hub: Cambridge Tripos Past Paper Bank with Full Mock Lock (3h timer +
/// unattempted question strip) and All Questions Browser, plus any manually imported course papers.
struct TriposPastPapersView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case fullPapers = "Full Papers"
        case allQuestions = "All Questions"
        var id: String { rawValue }
    }

    @Environment(LibraryStore.self) private var library
    @Environment(TriposBankStore.self) private var triposBank
    @Environment(\.openRoute) private var openRoute

    @State private var mode: Mode = .fullPapers

    // Full Papers filters (default to the current academic Part, e.g. IB in 2026–27, II in 2027–28)
    @State private var selectedPartFull: String? = CambridgeCalendar.currentPart().shortCode
    @State private var expandedUnattemptedPaperIDs: Set<String> = []

    // All Questions filters
    @State private var selectedPartQuestions: String? = CambridgeCalendar.currentPart().shortCode
    @State private var hasAppliedLibraryPartDefault = false
    @State private var selectedCourse: String? = nil
    @State private var myCoursesOnly = false
    @State private var minYear: Int? = nil
    @State private var maxYear: Int? = nil
    @State private var selectedSection: TriposSection? = nil
    @State private var attemptStatus: TriposAttemptFilter = .all
    @State private var searchText = ""
    @State private var shownQuestionLimit = 60
    @State private var questionResults: [TriposQuestion] = []

    @State private var isOpeningPaper = false
    @State private var openError: String?

    private var parts: [String] {
        library.orderedParts.map(\.shortCode)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                modePickerBar

                if let error = triposBank.lastError {
                    bannerCard(icon: "exclamationmark.triangle.fill", tint: Theme.hard, title: error, subtitle: nil)
                }

                if !triposBank.loaded {
                    ProgressView("Loading Past Paper Bank…")
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else if !triposBank.hasBank {
                    emptyBankCard
                    importedCoursePapersSection
                } else {
                    switch mode {
                    case .fullPapers:
                        fullPapersContent
                        importedCoursePapersSection
                    case .allQuestions:
                        allQuestionsContent
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 1160, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.background)
        .onAppear {
            if !hasAppliedLibraryPartDefault {
                hasAppliedLibraryPartDefault = true
                let partCode = library.currentPart.shortCode
                selectedPartFull = partCode
                selectedPartQuestions = partCode
            }
        }
        .task(id: questionFilterKey) {
            guard mode == .allQuestions || questionResults.isEmpty, triposBank.hasBank else { return }
            await recomputeQuestionResults()
        }
        .onChange(of: mode) { _, new in
            if new == .allQuestions { Task { await recomputeQuestionResults() } }
        }
        .navigationTitle("Past Papers")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await triposBank.reload() }
                } label: {
                    Label("Reload bank", systemImage: "arrow.clockwise")
                }
            }
        }
        .refreshable {
            await triposBank.reload()
        }
        .overlay {
            if isOpeningPaper {
                ZStack {
                    Color.black.opacity(0.18).ignoresSafeArea()
                    ProgressView("Opening past paper…")
                        .padding(20)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
        }
        .alert("Couldn't open past paper", isPresented: Binding(get: { openError != nil }, set: { if !$0 { openError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(openError ?? "")
        }
    }

    // MARK: Mode Picker

    private var modePickerBar: some View {
        HStack(spacing: 14) {
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 400)

            Spacer()

            if triposBank.hasBank {
                let lockedCount = triposBank.papers.filter { triposBank.isMockLocked($0) }.count
                HStack(spacing: 12) {
                    Label("\(triposBank.papers.count) papers", systemImage: "doc.text")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.ink2)
                    if lockedCount > 0 {
                        Label("\(lockedCount) locked for mock", systemImage: "lock.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                    }
                }
            }
        }
    }

    // MARK: Mode 1 — Full Papers (Mock Exams)

    @ViewBuilder
    private var fullPapersContent: some View {
        HStack(spacing: 8) {
            filterChip("All Parts", selected: selectedPartFull == nil) { selectedPartFull = nil }
            ForEach(parts, id: \.self) { p in
                filterChip("Part \(p)", selected: selectedPartFull == p) { selectedPartFull = p }
            }
            Spacer()
        }

        let filteredPapers = triposBank.papers.filter { paper in
            guard let part = selectedPartFull else { return true }
            return paper.part == part
        }

        let groups = groupedPapersByPartAndYear(filteredPapers)
        if groups.isEmpty {
            Panel {
                ContentUnavailableView(
                    "No papers for this Part",
                    systemImage: "graduationcap",
                    description: Text("Try selecting another Part filter.")
                )
            }
        } else {
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Text("Part \(group.part) · \(String(group.year))")
                            .font(.title3.bold())
                            .foregroundStyle(Theme.ink)
                        let allLocked = group.papers.allSatisfy { triposBank.isMockLocked($0) }
                        if allLocked {
                            Label("Mock Locked", systemImage: "lock.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .foregroundStyle(Theme.accent)
                                .background(Theme.accentSoft, in: Capsule())
                        }
                        Spacer()
                        Button(allLocked ? "Unlock \(String(group.year))" : "Lock all \(String(group.year))") {
                            for p in group.papers {
                                triposBank.setMockLocked(!allLocked, for: p)
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    LazyVStack(spacing: 12) {
                        ForEach(group.papers) { paper in
                            fullPaperCard(paper)
                        }
                    }
                }
            }
        }
    }

    private func fullPaperCard(_ paper: TriposPaper) -> some View {
        let locked = triposBank.isMockLocked(paper)
        let completed = triposBank.isMockCompleted(paper)
        let unattempted = triposBank.unattemptedQuestions(in: paper)
        let attempted = paper.questions.count - unattempted.count
        let gradeSummary = triposBank.state.gradeSummary(for: paper)
        let mockElapsed = triposBank.state.mockElapsedSecondsByPaper[paper.id] ?? 0

        return Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(paper.paper)
                                .font(.headline)
                                .foregroundStyle(Theme.ink)
                            Text("Part \(paper.part) · \(String(paper.year))")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .foregroundStyle(Theme.ink2)
                                .background(Theme.surface2, in: Capsule())
                            if completed {
                                Label(
                                    PastPaperMeta.formatCompactDuration(mockElapsed).map { "Mock done · \($0)" } ?? "Mock done",
                                    systemImage: "checkmark.seal.fill"
                                )
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .foregroundStyle(Theme.good)
                                .background(Theme.good.opacity(0.14), in: Capsule())
                            }
                        }

                        HStack(spacing: 10) {
                            Text("\(paper.questions.count) questions")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                            if let pc = paper.pageCount, pc > 0 {
                                Text("· \(pc) pages")
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.ink2)
                            }
                            if attempted > 0 {
                                Text("· \(attempted)/\(paper.questions.count) attempted")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Theme.accent)
                            }
                            if let gradeSummary {
                                Text(gradeSummary)
                                    .font(.caption.weight(.bold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .foregroundStyle(Theme.good)
                                    .background(Theme.good.opacity(0.13), in: Capsule())
                            }
                        }
                    }

                    Spacer(minLength: 10)

                    Toggle(isOn: Binding(
                        get: { triposBank.isMockLocked(paper) },
                        set: { triposBank.setMockLocked($0, for: paper) }
                    )) {
                        Label("Lock as Full Mock", systemImage: locked ? "lock.fill" : "lock.open")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(locked ? Theme.accent : Theme.ink2)
                    }
                    .toggleStyle(.switch)
                    .fixedSize()
                }

                HStack(spacing: 10) {
                    Button {
                        launchFullMock(paper)
                    } label: {
                        Label("Sit Full Mock (3h)", systemImage: "timer")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)

                    if !locked {
                        Button {
                            launchPaper(paper, question: paper.questions.first)
                        } label: {
                            Label("Open Paper", systemImage: "doc.text.magnifyingglass")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    } else {
                        Text("Questions hidden from course browsing until unlocked or mock finished.")
                            .font(.caption)
                            .foregroundStyle(Theme.ink2)
                    }

                    Spacer()
                }

                // Once unlocked or mock finished, show the "Unattempted Questions (N)" strip!
                if (!locked || completed), !unattempted.isEmpty {
                    Divider()
                    unattemptedStrip(paper: paper, questions: unattempted)
                }
            }
        }
    }

    private func unattemptedStrip(paper: TriposPaper, questions: [TriposQuestion]) -> some View {
        let expanded = expandedUnattemptedPaperIDs.contains(paper.id)
        let shown = expanded ? questions : Array(questions.prefix(8))

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Unattempted Questions (\(questions.count))", systemImage: "sparkles")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.ink2)
                Spacer()
                if questions.count > 8 {
                    Button(expanded ? "Show fewer" : "Show all \(questions.count)") {
                        if expanded {
                            expandedUnattemptedPaperIDs.remove(paper.id)
                        } else {
                            expandedUnattemptedPaperIDs.insert(paper.id)
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(shown) { q in
                        Button {
                            launchPaper(paper, question: q)
                        } label: {
                            HStack(spacing: 6) {
                                Text(q.displayLabel)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Theme.ink)
                                Text(q.section.shortLabel)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .foregroundStyle(q.section == .sectionI ? Theme.easy : Theme.hard)
                                    .background((q.section == .sectionI ? Theme.easy : Theme.hard).opacity(0.14), in: Capsule())
                                Text(q.courseName)
                                    .font(.caption)
                                    .foregroundStyle(Theme.ink2)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Theme.surface2, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: Mode 2 — All Questions Browser

    @ViewBuilder
    private var allQuestionsContent: some View {
        if let lockNote = triposBank.lockedPapersNote {
            bannerCard(
                icon: "lock.fill",
                tint: Theme.accent,
                title: lockNote,
                subtitle: "Mock-locked papers are hidden here so questions aren't spoiled before you sit them."
            )
        }

        questionsFilterPanel

        let results = questionResults
        HStack {
            Text("\(results.count) question\(results.count == 1 ? "" : "s")")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.ink2)
            Spacer()
            if hasActiveQuestionFilters {
                Button("Reset filters") {
                    resetQuestionFilters()
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.accent)
            }
        }

        if results.isEmpty {
            Panel {
                ContentUnavailableView(
                    "No matching questions",
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text("Try widening your filters or unlocking more papers in Full Papers mode.")
                )
            }
        } else {
            LazyVStack(spacing: 10) {
                ForEach(results.prefix(shownQuestionLimit)) { q in
                    TriposQuestionRowCard(
                        question: q,
                        progress: triposBank.progress(for: q.id),
                        showCourseBadge: true
                    ) {
                        if let paper = triposBank.paper(id: q.paperID) {
                            launchPaper(paper, question: q)
                        }
                    }
                }
            }

            if results.count > shownQuestionLimit {
                Button {
                    shownQuestionLimit += 60
                } label: {
                    Text("Show more (\(results.count - shownQuestionLimit) remaining)")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
    }

    private var questionsFilterPanel: some View {
        let availableCourses = triposBank.availableCourses(part: selectedPartQuestions)
        let years = triposBank.allYears

        return Panel {
            VStack(alignment: .leading, spacing: 14) {
                // Keyword search via TextEntryField (NEVER bare TextField or .searchable!)
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Theme.ink2)
                    TextEntryField("Filter by keyword, topic, or question number…", text: $searchText, kind: .plain)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Theme.ink2)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                // Part + Section
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        filterChip("All Parts", selected: selectedPartQuestions == nil) {
                            selectedPartQuestions = nil
                            shownQuestionLimit = 60
                        }
                        ForEach(parts, id: \.self) { p in
                            filterChip("Part \(p)", selected: selectedPartQuestions == p) {
                                selectedPartQuestions = p
                                shownQuestionLimit = 60
                            }
                        }

                        Divider().frame(height: 20).padding(.horizontal, 4)

                        filterChip("All Sections", selected: selectedSection == nil) {
                            selectedSection = nil
                            shownQuestionLimit = 60
                        }
                        ForEach(TriposSection.allCases, id: \.self) { sec in
                            filterChip(sec.displayName, selected: selectedSection == sec) {
                                selectedSection = sec
                                shownQuestionLimit = 60
                            }
                        }
                    }
                }

                // Course + Year range menus
                HStack(spacing: 10) {
                    Menu {
                        Button {
                            selectedCourse = nil
                            myCoursesOnly = false
                        } label: {
                            if selectedCourse == nil && !myCoursesOnly {
                                Label("All courses", systemImage: "checkmark")
                            } else {
                                Text("All courses")
                            }
                        }
                        Button {
                            selectedCourse = nil
                            myCoursesOnly = true
                        } label: {
                            if myCoursesOnly {
                                Label("My library courses", systemImage: "checkmark")
                            } else {
                                Text("My library courses")
                            }
                        }
                        Divider()
                        ForEach(availableCourses, id: \.self) { course in
                            Button {
                                myCoursesOnly = false
                                selectedCourse = course
                            } label: {
                                if selectedCourse == course {
                                    Label(course, systemImage: "checkmark")
                                } else {
                                    Text(course)
                                }
                            }
                        }
                    } label: {
                        Label(
                            selectedCourse ?? (myCoursesOnly ? "My courses" : "All courses"),
                            systemImage: "book.closed"
                        )
                        .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if !years.isEmpty {
                        Menu {
                            Button("Any start year") { minYear = nil }
                            ForEach(years.reversed(), id: \.self) { y in
                                Button(String(y)) {
                                    minYear = y
                                    if let max = maxYear, max < y { maxYear = y }
                                }
                            }
                        } label: {
                            Label(minYear.map { "From \($0)" } ?? "From year", systemImage: "calendar")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Menu {
                            Button("Any end year") { maxYear = nil }
                            ForEach(years, id: \.self) { y in
                                Button(String(y)) {
                                    maxYear = y
                                    if let min = minYear, min > y { minYear = y }
                                }
                            }
                        } label: {
                            Label(maxYear.map { "To \($0)" } ?? "To year", systemImage: "calendar")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Spacer()
                }

                // Attempt Status pills
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(TriposAttemptFilter.allCases, id: \.self) { status in
                            filterChip(status.rawValue, selected: attemptStatus == status) {
                                attemptStatus = status
                                shownQuestionLimit = 60
                            }
                        }
                    }
                }
            }
        }
    }

    /// Filter inputs bundled so `.task(id:)` re-runs the (off-main) filtering whenever any of them changes.
    private struct QuestionFilterKey: Hashable {
        var part: String?
        var course: String?
        var myCoursesOnly: Bool
        var minYear: Int?
        var maxYear: Int?
        var section: TriposSection?
        var attempt: TriposAttemptFilter
        var search: String
        var revision: Int
    }

    private var questionFilterKey: QuestionFilterKey {
        QuestionFilterKey(part: selectedPartQuestions, course: selectedCourse, myCoursesOnly: myCoursesOnly,
                          minYear: minYear, maxYear: maxYear, section: selectedSection, attempt: attemptStatus,
                          search: searchText, revision: triposBank.revision)
    }

    /// Filters the 2,500-question bank on a background task so typing/switching never blocks the main thread.
    private func recomputeQuestionResults() async {
        let filter = TriposBankFilter(
            part: selectedPartQuestions, courseName: selectedCourse, coursePart: nil,
            minYear: minYear, maxYear: maxYear, section: selectedSection, attemptStatus: attemptStatus,
            searchText: searchText, excludeMockLocked: true
        )
        let papers = triposBank.papers
        let state = triposBank.state
        let courses: [(String, TriposPart?)] = myCoursesOnly
            ? library.manifest.courses.filter { !$0.archived }.map { ($0.name, $0.knownPart) }
            : []
        let onlyMine = myCoursesOnly
        // Debounce keystrokes.
        try? await Task.sleep(nanoseconds: 120_000_000)
        if Task.isCancelled { return }
        let list = await Task.detached(priority: .userInitiated) { () -> [TriposQuestion] in
            let base = filter.filter(papers: papers, state: state)
            guard onlyMine else { return base }
            return base.filter { q in courses.contains { q.matchesCourse(name: $0.0, part: $0.1) } }
        }.value
        if !Task.isCancelled { questionResults = list }
    }

    private var hasActiveQuestionFilters: Bool {
        selectedPartQuestions != nil || selectedCourse != nil || myCoursesOnly
            || minYear != nil || maxYear != nil || selectedSection != nil
            || attemptStatus != .all || !searchText.isEmpty
    }

    private func resetQuestionFilters() {
        selectedPartQuestions = nil
        selectedCourse = nil
        myCoursesOnly = false
        minYear = nil
        maxYear = nil
        selectedSection = nil
        attemptStatus = .all
        searchText = ""
        shownQuestionLimit = 60
    }

    // MARK: Manually Imported Course Past Papers

    @ViewBuilder
    private var importedCoursePapersSection: some View {
        let imported = library.allPastPapers
        if !imported.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Text("Imported Course Past Papers")
                    .font(.title2.bold())
                DocumentGrid(documents: imported) { doc in
                    library.course(of: doc)?.colour.color ?? Theme.accent
                }
            }
            .padding(.top, 8)
        }
    }

    // MARK: Empty State

    private var emptyBankCard: some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                Label("Cambridge Tripos Past Paper Bank", systemImage: "graduationcap")
                    .font(.title3.bold())
                Text("No Past papers/tripos-bank.json index was found in your library folder yet. Run tools/fetch-tripos-papers.py into your MathsMaster/Past papers folder to populate Cambridge Part IA, IB & II papers with Full Mock lock and per-course question browsing.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink2)
                Button {
                    Task { await triposBank.reload() }
                } label: {
                    Label("Check again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: Helpers & Launching

    private struct PaperGroup: Identifiable {
        let part: String
        let year: Int
        let papers: [TriposPaper]
        var id: String { "\(part)-\(year)" }
    }

    private func groupedPapersByPartAndYear(_ papers: [TriposPaper]) -> [PaperGroup] {
        var order: [String] = []
        var map: [String: [TriposPaper]] = [:]
        // Order by newest Year first when viewing a specific part,
        // or by canonical Part order (current Part first) then newest Year first when viewing All Parts.
        let currentPart = library.currentPart
        let sorted = papers.sorted { lhs, rhs in
            if selectedPartFull != nil {
                if lhs.year != rhs.year { return lhs.year > rhs.year }
                return lhs.paperNumber < rhs.paperNumber
            } else {
                let lp = CambridgeCalendar.partRank(TriposPart(shortCode: lhs.part), currentPart: currentPart)
                let rp = CambridgeCalendar.partRank(TriposPart(shortCode: rhs.part), currentPart: currentPart)
                if lp != rp { return lp < rp }
                if lhs.year != rhs.year { return lhs.year > rhs.year }
                return lhs.paperNumber < rhs.paperNumber
            }
        }
        for p in sorted {
            let key = "\(p.part)-\(p.year)"
            if map[key] == nil { order.append(key) }
            map[key, default: []].append(p)
        }
        return order.compactMap { key in
            guard let list = map[key], let first = list.first else { return nil }
            return PaperGroup(part: first.part, year: first.year, papers: list)
        }
    }

    private func launchFullMock(_ paper: TriposPaper) {
        isOpeningPaper = true
        Task {
            defer { isOpeningPaper = false }
            guard let doc = await triposBank.prepareDocument(for: paper, question: nil, preferredCourseID: nil, library: library) else {
                openError = triposBank.lastError ?? "Could not open \(paper.displayTitle)."
                return
            }
            let context = TriposEditorContext(
                paperID: paper.id,
                questionID: nil,
                initialPageIndex: 0,
                isFullMock: true,
                mockDurationSeconds: 3 * 3600
            )
            openRoute(.triposPaper(doc, initialQuestion: paper.questions.first?.questionNumber, context: context))
        }
    }

    private func launchPaper(_ paper: TriposPaper, question: TriposQuestion?) {
        isOpeningPaper = true
        Task {
            defer { isOpeningPaper = false }
            guard let doc = await triposBank.prepareDocument(for: paper, question: question, preferredCourseID: nil, library: library) else {
                openError = triposBank.lastError ?? "Could not open \(paper.displayTitle)."
                return
            }
            let context = TriposEditorContext(
                paperID: paper.id,
                questionID: question?.id,
                initialPageIndex: question?.pageStartZeroBased ?? 0,
                isFullMock: false
            )
            openRoute(.triposPaper(doc, initialQuestion: question?.questionNumber, context: context))
        }
    }

    private func filterChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .foregroundStyle(selected ? Color.white : Theme.ink)
                .background(selected ? Theme.accent : Theme.surface2, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func bannerCard(icon: String, tint: Color, title: String, subtitle: String?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                }
            }
            Spacer()
        }
        .padding(14)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// Reusable question row card used in both `TriposPastPapersView` and `CoursePageView`'s Question Bank.
struct TriposQuestionRowCard: View {
    let question: TriposQuestion
    let progress: TriposQuestionProgress
    var showCourseBadge: Bool = true
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(showCourseBadge ? question.fullCitation : question.shortCitation)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(Theme.ink)

                        Text(question.section.shortLabel)
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .foregroundStyle(question.section == .sectionI ? Theme.easy : Theme.hard)
                            .background((question.section == .sectionI ? Theme.easy : Theme.hard).opacity(0.14), in: Capsule())

                        if showCourseBadge {
                            Text(question.courseName)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .foregroundStyle(Theme.accent)
                                .background(Theme.accentSoft, in: Capsule())
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        statusBadge
                    }

                    if let snippet = question.snippet, !snippet.isEmpty {
                        Text(snippet)
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink2)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }

                    HStack(spacing: 10) {
                        Text("p. \(question.pageStart)\(question.pageEnd > question.pageStart ? "–\(question.pageEnd)" : "")")
                            .font(.caption)
                            .foregroundStyle(Theme.ink2)
                        if let duration = PastPaperMeta.formatCompactDuration(progress.elapsedSeconds) {
                            Label(duration, systemImage: "timer")
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                                .monospacedDigit()
                        }
                        if progress.attemptCount > 0 {
                            Text("\(progress.attemptCount) attempt\(progress.attemptCount == 1 ? "" : "s")")
                                .font(.caption)
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.ink2.opacity(0.6))
                    .padding(.top, 4)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.04), radius: 5, y: 2)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var statusBadge: some View {
        if let grade = progress.grade {
            Label(grade.shortLabel, systemImage: grade.symbol)
                .font(.caption.weight(.bold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .foregroundStyle(.white)
                .background(grade.tint, in: Capsule())
        } else if progress.attemptStatus != .notStarted {
            Label(progress.attemptStatus.displayName, systemImage: progress.attemptStatus.symbol)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .foregroundStyle(progress.attemptStatus.tint)
                .background(progress.attemptStatus.tint.opacity(0.14), in: Capsule())
        } else {
            Text("Unattempted")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .foregroundStyle(Theme.ink2)
                .background(Theme.surface2, in: Capsule())
        }
    }
}
