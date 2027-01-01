import SwiftUI

/// Single-pass deck count summary across all courses (eliminates O(C × N) repeated scans in `View.body`).
private struct CourseDeckCounts {
    var total = 0
    var activePool = 0
    var bookwork = 0
    var riders = 0
    var starred = 0
    var struggling = 0
}

private struct DeckSummarySnapshot {
    var all = CourseDeckCounts()
    var byCourse: [UUID: CourseDeckCounts] = [:]

    @MainActor
    static func compute(store: CardStore, library: LibraryStore) -> DeckSummarySnapshot {
        var all = CourseDeckCounts()
        var byCourse: [UUID: CourseDeckCounts] = [:]
        byCourse.reserveCapacity(library.manifest.courses.count)

        for card in store.cards where !card.isDeleted {
            var c = byCourse[card.courseID, default: CourseDeckCounts()]
            c.total += 1
            all.total += 1
            if card.starred { c.starred += 1; all.starred += 1 }
            if !card.isFullCourseOnly {
                c.activePool += 1
                all.activePool += 1
                if card.isBookwork { c.bookwork += 1; all.bookwork += 1 }
                if card.isRiderOrPractice { c.riders += 1; all.riders += 1 }
                let s = store.states[card.id] ?? .new
                if FreeStudyBuilder.isStruggling(s) { c.struggling += 1; all.struggling += 1 }
            }
            byCourse[card.courseID] = c
        }
        return DeckSummarySnapshot(all: all, byCourse: byCourse)
    }

    @MainActor
    static func compute(courseID: UUID, store: CardStore) -> CourseDeckCounts {
        var c = CourseDeckCounts()
        for card in store.cards where !card.isDeleted && card.courseID == courseID {
            c.total += 1
            if card.starred { c.starred += 1 }
            if !card.isFullCourseOnly {
                c.activePool += 1
                if card.isBookwork { c.bookwork += 1 }
                if card.isRiderOrPractice { c.riders += 1 }
                let s = store.states[card.id] ?? .new
                if FreeStudyBuilder.isStruggling(s) { c.struggling += 1 }
            }
        }
        return c
    }
}

/// Thin K-segment pass progress bar for an active Phase 2 course (v0.34 §5.3).
private struct PassProgressBar: View {
    let currentPass: Int
    let targetPasses: Int
    let clearedInPass: Int
    let mainPoolCount: Int

    var body: some View {
        let segments = max(1, targetPasses)
        let fraction = mainPoolCount > 0 ? min(1.0, Double(clearedInPass) / Double(mainPoolCount)) : 0.0
        HStack(spacing: 4) {
            ForEach(1...segments, id: \.self) { pass in
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.line.opacity(0.65))
                        if pass < currentPass {
                            Capsule().fill(Theme.good)
                        } else if pass == currentPass {
                            Capsule()
                                .fill(fraction >= 1.0 ? Theme.good : Theme.accent)
                                .frame(width: max(fraction > 0 ? 4 : 0, geo.size.width * fraction))
                        }
                    }
                }
                .frame(height: 6)
            }
        }
        .accessibilityLabel("Pass \(currentPass) of \(segments), \(clearedInPass) of \(mainPoolCount) cleared")
    }
}

/// Compact incremental new-cards strip shown on Phase 2 courses when mid-term Inbox cards land as `.uninitialised` (v0.34 §5.3).
private struct NewCardsInitStrip: View {
    let course: Course
    let uninitialisedCards: [Card]
    let onWalk: () -> Void
    let onAddAll: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.caption)
                .foregroundStyle(Theme.accent)
            Text("Initialise \(uninitialisedCards.count) new card\(uninitialisedCards.count == 1 ? "" : "s")")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.ink)
            Spacer()
            Button("Walk \(uninitialisedCards.count)", action: onWalk)
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            Button("Add all to Pool", action: onAddAll)
                .buttonStyle(.bordered)
                .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.accentSoft.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private func formatShortMasteryDate(_ date: CalendarDate) -> String {
    date.date().formatted(.dateTime.day().month(.abbreviated))
}

private func formatFullMasteryDate(_ date: CalendarDate) -> String {
    date.date().formatted(.dateTime.day().month(.abbreviated).year())
}

/// Sidebar → Cards: Exam Mastery hero, decks, flexible Free Study, AI topic-gather, browser and stats.
struct CardsHomeView: View {
    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library
    @Environment(DeleteActions.self) private var actions
    @Environment(\.openRoute) private var openRoute
    // CI screenshots only: MM_SMOKE_SCREEN=anki opens the import sheet.
    @State private var showingAnkiImport = ProcessInfo.processInfo.environment["MM_SMOKE_SCREEN"] == "anki"
    @State private var showingTopicGather = false
    @State private var topicGatherCourseID: UUID?
    @State private var bootstrapCourse: Course?
    @State private var goalCourse: Course?
    @State private var pastPaperFilter: PastPaperRevision.Filter = .needsWork
    @State private var showAllPastPaperItems = false

    var body: some View {
        let summary = DeckSummarySnapshot.compute(store: store, library: library)
        let masterySummaries = store.allCoursesMasterySummaries()
        let masteryByCourse = Dictionary(masterySummaries.map { ($0.courseID, $0) }, uniquingKeysWith: { a, _ in a })
        let todayTotal = masterySummaries.reduce(0) { $0 + $1.todayQueue.count }

        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                ReviewHeroCard()
                flexibleStudyBar(summary.all, todayTotal: todayTotal)
                Panel { DeckAntigravityBar(course: nil) }
                pastPapersRevisionSection
                Text("Decks").font(.title2.bold())
                let courses = library.manifest.courses.filter { !$0.archived }
                if courses.isEmpty {
                    Panel { Text("Add courses first; each course gets a deck.").foregroundStyle(Theme.ink2) }
                }
                ForEach(courses) { course in
                    let counts = summary.byCourse[course.id] ?? CourseDeckCounts()
                    let mastery = masteryByCourse[course.id] ?? store.courseMasterySummary(for: course.id)
                    courseDeckCard(course, counts: counts, mastery: mastery)
                }
                HStack {
                    Button { openRoute(.cardBrowser(courseID: nil)) } label: { Label("All cards", systemImage: "list.bullet.rectangle") }
                    NavigationLink { StatsView() } label: { Label("Statistics", systemImage: "chart.bar") }
                    Button { showingAnkiImport = true } label: { Label("Import from Anki", systemImage: "square.and.arrow.down") }
                }.buttonStyle(.bordered)
            }
            .padding(24)
            .frame(maxWidth: 1100, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.background)
        .navigationTitle("Cards")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    topicGatherCourseID = nil
                    showingTopicGather = true
                } label: {
                    Label("Gather by topic", systemImage: "sparkles")
                }
                Button { showingAnkiImport = true } label: {
                    Label("Import from Anki", systemImage: "square.and.arrow.down")
                }
            }
        }
        .sheet(isPresented: $showingAnkiImport) { AnkiImportView() }
        .sheet(isPresented: $showingTopicGather) {
            TopicGatherSheet(initialCourseID: topicGatherCourseID) { request in
                openRoute(.study(request))
            }
        }
        .sheet(item: $bootstrapCourse) { course in
            BootstrapDeckSheet(course: course)
        }
        .sheet(item: $goalCourse) { course in
            ExamGoalSheet(course: course)
        }
    }

    private func flexibleStudyBar(_ counts: CourseDeckCounts, todayTotal: Int) -> some View {
        let allCount = counts.total
        let bookworkCount = counts.bookwork
        let ridersCount = counts.riders
        let starredCount = counts.starred
        let strugglingCount = counts.struggling
        return Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("FLEXIBLE STUDY").font(.caption.weight(.bold)).tracking(1).foregroundStyle(Theme.accent)
                    Spacer()
                    Text("Course order (#1 → #N) by default · Free Study leaves passes unchanged")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        Button {
                            openRoute(.review(.all))
                        } label: {
                            Label("Today (\(todayTotal))", systemImage: "clock.badge.checkmark")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(todayTotal == 0)

                        Button {
                            openRoute(.study(.freeStudy(.all, filter: .all)))
                        } label: {
                            Label("Full Course (All · \(allCount))", systemImage: "rectangle.stack")
                        }
                        .buttonStyle(.bordered)
                        .disabled(allCount == 0)

                        Button {
                            openRoute(.study(.freeStudy(.all, filter: .bookwork)))
                        } label: {
                            Label("Bookwork (\(bookworkCount))", systemImage: "book.closed")
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.accent)
                        .disabled(bookworkCount == 0)

                        Button {
                            openRoute(.study(.freeStudy(.all, filter: .riders)))
                        } label: {
                            Label("Riders / Practice (\(ridersCount))", systemImage: "function")
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.good)
                        .disabled(ridersCount == 0)

                        Button {
                            openRoute(.study(.freeStudy(.all, filter: .starred)))
                        } label: {
                            Label("Starred (\(starredCount))", systemImage: "star.fill")
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.hard)
                        .disabled(starredCount == 0)

                        if strugglingCount > 0 {
                            Button {
                                openRoute(.study(.freeStudy(.all, filter: .struggling)))
                            } label: {
                                Label("Struggling (\(strugglingCount))", systemImage: "flame")
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.again)
                        }

                        Button {
                            openRoute(.study(.freeStudy(.all, filter: .all, shuffled: true)))
                        } label: {
                            Label("Shuffle", systemImage: "shuffle")
                        }
                        .buttonStyle(.bordered)
                        .disabled(allCount == 0)

                        Button {
                            topicGatherCourseID = nil
                            showingTopicGather = true
                        } label: {
                            Label("Gather by topic (AI)", systemImage: "sparkles")
                        }
                        .buttonStyle(.bordered)
                        .tint(Theme.accent)
                        .disabled(allCount == 0)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var pastPapersRevisionSection: some View {
        let papers = library.allPastPapers
        if !papers.isEmpty {
            let allEntries = library.pastPaperRevisionEntries()
            let filtered = allEntries.filter { $0.matches(pastPaperFilter) }
            let alphaTotal = papers.reduce(0) { $0 + ($1.pastPaperMeta?.alphaCount ?? 0) }
            let betaTotal = papers.reduce(0) { $0 + ($1.pastPaperMeta?.betaCount ?? 0) }
            let stuckTotal = allEntries.filter(\.isStuck).count
            let totalSeconds = papers.reduce(0) { $0 + ($1.pastPaperMeta?.totalElapsedSeconds ?? 0) }
            let byID = Dictionary(safePairs: papers.map { ($0.id, $0) })

            Panel {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("PAST PAPERS REVISION")
                                .font(.caption.weight(.bold))
                                .tracking(1)
                                .foregroundStyle(Theme.accent)
                            let timeSuffix = PastPaperMeta.formatCompactDuration(totalSeconds).map { " · \($0) practised" } ?? ""
                            Text("\(papers.count) paper\(papers.count == 1 ? "" : "s") · \(alphaTotal)α · \(betaTotal)β · \(stuckTotal) stuck\(timeSuffix)")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                        }
                        Spacer()
                    }

                    Picker("Past paper filter", selection: $pastPaperFilter) {
                        ForEach(PastPaperRevision.Filter.allCases, id: \.self) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)

                    if filtered.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: allEntries.isEmpty ? "graduationcap" : "checkmark.seal.fill")
                                .foregroundStyle(allEntries.isEmpty ? Theme.ink2 : Theme.good)
                            Text(allEntries.isEmpty
                                 ? "Open a past paper and mark questions α, β, Partial or Stuck to build your Easter revision queue."
                                 : "No past-paper questions match “\(pastPaperFilter.rawValue)”.")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                        }
                        .padding(.vertical, 4)
                    } else {
                        let visible = showAllPastPaperItems ? filtered : Array(filtered.prefix(6))
                        VStack(spacing: 8) {
                            ForEach(visible) { entry in
                                if let doc = byID[entry.documentID] {
                                    let course = library.manifest.course(entry.courseID)
                                    let tint = entry.grade?.tint ?? Theme.again
                                    let label = entry.grade?.displayName ?? "Stuck"
                                    Button {
                                        openRoute(.documentQuestion(doc, entry.questionNumber))
                                    } label: {
                                        HStack(spacing: 10) {
                                            Circle()
                                                .fill(course?.colour.color ?? Theme.accent)
                                                .frame(width: 9, height: 9)
                                            Text(course?.name ?? "")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(Theme.ink)
                                                .lineLimit(1)
                                            Text("·")
                                                .foregroundStyle(Theme.ink2)
                                            Text(doc.pastPaperMeta?.badgeText ?? doc.title)
                                                .font(.subheadline)
                                                .foregroundStyle(Theme.ink2)
                                                .lineLimit(1)
                                            Text(entry.questionLabel)
                                                .font(.subheadline.weight(.bold))
                                                .foregroundStyle(Theme.ink)
                                            Spacer()
                                            if let dur = PastPaperMeta.formatCompactDuration(entry.elapsedSeconds) {
                                                Label(dur, systemImage: "timer")
                                                    .font(.caption)
                                                    .foregroundStyle(Theme.ink2)
                                                    .monospacedDigit()
                                            }
                                            Text(label)
                                                .font(.caption.weight(.bold))
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 3)
                                                .foregroundStyle(tint)
                                                .background(tint.opacity(0.14), in: Capsule())
                                            Image(systemName: "chevron.right")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(Theme.ink2.opacity(0.6))
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 9)
                                        .background(Theme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        if filtered.count > 6 {
                            Button(showAllPastPaperItems ? "Show fewer" : "Show all \(filtered.count) questions") {
                                showAllPastPaperItems.toggle()
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.accent)
                        }
                    }
                }
            }
        }
    }

    private func courseDeckCard(_ course: Course, counts: CourseDeckCounts, mastery: CourseMasterySummary) -> some View {
        let totalCount = counts.total
        let bookwork = counts.bookwork
        let riders = counts.riders
        let starred = counts.starred
        let struggling = counts.struggling
        let hasResume = store.masteryConfig(for: course.id).initResumeCardID != nil

        return Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Circle().fill(course.colour.color).frame(width: 12, height: 12)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(course.name).font(.headline)
                            if mastery.isInitialised {
                                Button {
                                    goalCourse = course
                                } label: {
                                    Text("Target \(formatShortMasteryDate(mastery.targetDate)) ▾")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(Theme.accent)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        if mastery.isInitialised {
                            let spotSuffix = mastery.dueSpotRepeat.isEmpty ? "" : " · \(mastery.dueSpotRepeat.count) spot"
                            Text("Pass \(mastery.currentPass) of \(mastery.targetPasses) · \(mastery.clearedInPassCount)/\(mastery.mainPoolCount) · \(mastery.todayQueue.count) today\(spotSuffix)")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                            PassProgressBar(
                                currentPass: mastery.currentPass,
                                targetPasses: mastery.targetPasses,
                                clearedInPass: mastery.clearedInPassCount,
                                mainPoolCount: mastery.mainPoolCount
                            )
                            .frame(maxWidth: 260)
                        } else {
                            let starSuffix = starred > 0 ? " · \(starred) ★" : ""
                            Text("\(totalCount) cards\(starSuffix) · Not initialised")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                    Spacer()

                    Menu {
                        Button {
                            openRoute(.study(.freeStudy(.course(course.id), filter: .all)))
                        } label: {
                            Label("Full Course (All · \(totalCount))", systemImage: "rectangle.stack")
                        }
                        Button {
                            openRoute(.study(.freeStudy(.course(course.id), filter: .bookwork)))
                        } label: {
                            Label("Bookwork (\(bookwork))", systemImage: "book.closed")
                        }
                        .disabled(bookwork == 0)
                        Button {
                            openRoute(.study(.freeStudy(.course(course.id), filter: .riders)))
                        } label: {
                            Label("Riders / Practice (\(riders))", systemImage: "function")
                        }
                        .disabled(riders == 0)
                        Button {
                            openRoute(.study(.freeStudy(.course(course.id), filter: .starred)))
                        } label: {
                            Label("Starred (\(starred))", systemImage: "star.fill")
                        }
                        .disabled(starred == 0)
                        if struggling > 0 {
                            Button {
                                openRoute(.study(.freeStudy(.course(course.id), filter: .struggling)))
                            } label: {
                                Label("Struggling (\(struggling))", systemImage: "flame")
                            }
                        }
                        Button {
                            openRoute(.study(.freeStudy(.course(course.id), filter: .all, shuffled: true)))
                        } label: {
                            Label("Shuffle all", systemImage: "shuffle")
                        }
                        Divider()
                        Button {
                            topicGatherCourseID = course.id
                            showingTopicGather = true
                        } label: {
                            Label("Gather by topic (AI)…", systemImage: "sparkles")
                        }
                        if mastery.isInitialised {
                            Button {
                                goalCourse = course
                            } label: {
                                Label("Pass goal & target date…", systemImage: "target")
                            }
                        }
                    } label: {
                        Label("Study", systemImage: "bolt.circle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(totalCount == 0)

                    Button("Browse") { openRoute(.cardBrowser(courseID: course.id)) }.buttonStyle(.bordered)

                    if mastery.isInitialised {
                        if !mastery.todayQueue.isEmpty {
                            Button("Today (\(mastery.todayQueue.count))") {
                                openRoute(.review(.course(course.id)))
                            }
                            .buttonStyle(.borderedProminent)
                        } else if !mastery.unseenInPass.isEmpty {
                            let batch = min(10, mastery.unseenInPass.count)
                            Button("Continue (+\(batch))") {
                                openRoute(.study(.continuePass(course.id, courseName: course.name)))
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            Button("Done ✓") {
                                goalCourse = course
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.good)
                        }
                    } else if totalCount > 0 {
                        Button("1-Tap Bootstrap…") {
                            bootstrapCourse = course
                        }
                        .buttonStyle(.bordered)

                        Button(hasResume ? "Resume Init" : "Initialise (#1 → #\(totalCount))") {
                            openRoute(.study(.initialiseCourse(course.id, courseName: course.name)))
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                if mastery.isInitialised && mastery.uninitialisedCount > 0 {
                    NewCardsInitStrip(
                        course: course,
                        uninitialisedCards: mastery.uninitialisedCards,
                        onWalk: {
                            openRoute(.study(.initialiseCourse(course.id, courseName: course.name)))
                        },
                        onAddAll: {
                            let ids = mastery.uninitialisedCards.map(\.id)
                            Task { await store.setPoolTier(.mainPool, for: ids) }
                        }
                    )
                }
            }
        }
        .longPressDelete(actions.request(deckOf: course)) {
            Button { openRoute(.cardBrowser(courseID: course.id)) } label: { Label("Browse cards", systemImage: "list.bullet.rectangle") }
        }
    }
}

/// The Cards shelf on a course page.
struct CourseDeckSummaryView: View {
    let course: Course
    @Environment(CardStore.self) private var store
    @Environment(DeleteActions.self) private var actions
    @Environment(\.openRoute) private var openRoute
    @State private var newCard: Card?
    @State private var showingAnkiImport = false
    @State private var showingTopicGather = false
    @State private var showingBootstrap = false
    @State private var showingGoal = false

    var body: some View {
        let counts = DeckSummarySnapshot.compute(courseID: course.id, store: store)
        let mastery = store.courseMasterySummary(for: course.id)
        let totalCount = counts.total
        let bookworkCount = counts.bookwork
        let ridersCount = counts.riders
        let starredCount = counts.starred
        let hasResume = store.masteryConfig(for: course.id).initResumeCardID != nil

        return Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    Image(systemName: "rectangle.on.rectangle.angled").font(.title2).foregroundStyle(course.colour.color)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("\(course.name) deck").font(.headline)
                            if mastery.isInitialised {
                                Button {
                                    showingGoal = true
                                } label: {
                                    Text("Target \(formatShortMasteryDate(mastery.targetDate)) ▾")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(Theme.accent)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        if mastery.isInitialised {
                            Text("Pass \(mastery.currentPass) of \(mastery.targetPasses) · \(mastery.clearedInPassCount)/\(mastery.mainPoolCount) · \(mastery.todayQueue.count) today")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                            PassProgressBar(
                                currentPass: mastery.currentPass,
                                targetPasses: mastery.targetPasses,
                                clearedInPass: mastery.clearedInPassCount,
                                mainPoolCount: mastery.mainPoolCount
                            )
                            .frame(maxWidth: 280)
                        } else {
                            let starSuffix = starredCount > 0 ? " · \(starredCount) ★" : ""
                            Text("\(totalCount) cards\(starSuffix) · Not initialised")
                                .foregroundStyle(Theme.ink2)
                        }
                    }
                    Spacer()
                    Button { showingAnkiImport = true } label: { Label("Import Anki", systemImage: "square.and.arrow.down") }
                        .buttonStyle(.bordered)
                    Button { newCard = Card.new(courseID: course.id, front: "", back: "") } label: { Label("New", systemImage: "plus") }
                        .buttonStyle(.bordered)
                    Button("Browse") { openRoute(.cardBrowser(courseID: course.id)) }.buttonStyle(.bordered)
                }

                if mastery.isInitialised && mastery.uninitialisedCount > 0 {
                    NewCardsInitStrip(
                        course: course,
                        uninitialisedCards: mastery.uninitialisedCards,
                        onWalk: {
                            openRoute(.study(.initialiseCourse(course.id, courseName: course.name)))
                        },
                        onAddAll: {
                            let ids = mastery.uninitialisedCards.map(\.id)
                            Task { await store.setPoolTier(.mainPool, for: ids) }
                        }
                    )
                }

                DeckAntigravityBar(course: course)

                if totalCount > 0 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            if mastery.isInitialised {
                                if !mastery.todayQueue.isEmpty {
                                    Button {
                                        openRoute(.review(.course(course.id)))
                                    } label: {
                                        Label("Today (\(mastery.todayQueue.count))", systemImage: "clock.badge.checkmark")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                } else if !mastery.unseenInPass.isEmpty {
                                    let batch = min(10, mastery.unseenInPass.count)
                                    Button {
                                        openRoute(.study(.continuePass(course.id, courseName: course.name)))
                                    } label: {
                                        Label("Continue (+\(batch))", systemImage: "forward.fill")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }

                                if !mastery.dueSpotRepeat.isEmpty {
                                    Button {
                                        openRoute(.study(.spotRepeats(.course(course.id), courseName: course.name)))
                                    } label: {
                                        Label("Spot-Repeats (\(mastery.dueSpotRepeat.count))", systemImage: "arrow.trianglehead.2.clockwise")
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(Theme.hard)
                                    .controlSize(.small)
                                }
                            } else {
                                Button {
                                    openRoute(.study(.initialiseCourse(course.id, courseName: course.name)))
                                } label: {
                                    Label(hasResume ? "Resume Init" : "Initialise (#1 → #\(totalCount))", systemImage: "tray.and.arrow.down")
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button {
                                    showingBootstrap = true
                                } label: {
                                    Label("1-Tap Bootstrap…", systemImage: "bolt.fill")
                                }
                                .buttonStyle(.bordered)
                                .tint(Theme.accent)
                                .controlSize(.small)
                            }

                            Button {
                                openRoute(.study(.freeStudy(.course(course.id), filter: .all)))
                            } label: {
                                Label("Full Course (All · \(totalCount))", systemImage: "rectangle.stack")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                openRoute(.study(.freeStudy(.course(course.id), filter: .bookwork)))
                            } label: {
                                Label("Bookwork (\(bookworkCount))", systemImage: "book.closed")
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.accent)
                            .controlSize(.small)
                            .disabled(bookworkCount == 0)

                            Button {
                                openRoute(.study(.freeStudy(.course(course.id), filter: .riders)))
                            } label: {
                                Label("Riders / Practice (\(ridersCount))", systemImage: "function")
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.good)
                            .controlSize(.small)
                            .disabled(ridersCount == 0)

                            Button {
                                openRoute(.study(.freeStudy(.course(course.id), filter: .starred)))
                            } label: {
                                Label("Starred (\(starredCount))", systemImage: "star.fill")
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.hard)
                            .controlSize(.small)
                            .disabled(starredCount == 0)

                            Button {
                                openRoute(.study(.freeStudy(.course(course.id), filter: .all, shuffled: true)))
                            } label: {
                                Label("Shuffle", systemImage: "shuffle")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                showingTopicGather = true
                            } label: {
                                Label("Gather by topic (AI)", systemImage: "sparkles")
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.accent)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .longPressDelete(actions.request(deckOf: course))
        .sheet(item: $newCard) { card in CardEditorView(card: card) { _ in } }
        .sheet(isPresented: $showingAnkiImport) { AnkiImportView(preferredCourseID: course.id) }
        .sheet(isPresented: $showingTopicGather) {
            TopicGatherSheet(initialCourseID: course.id) { request in
                openRoute(.study(request))
            }
        }
        .sheet(isPresented: $showingBootstrap) {
            BootstrapDeckSheet(course: course)
        }
        .sheet(isPresented: $showingGoal) {
            ExamGoalSheet(course: course)
        }
    }
}

/// Searchable list of cards, with edit, star, flag, pool tier, delete and Free Study launch.
struct CardBrowserView: View {
    let courseID: UUID?
    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library
    @Environment(DeleteActions.self) private var actions
    @Environment(\.openRoute) private var openRoute
    @State private var search = ""
    @State private var editing: Card?
    @State private var thread: ThreadRequest?
    @State private var filter: Filter = .all
    /// Hoisted out of `ForEach` rows so no `List` cell hosts its own `.alert` modifier.
    @State private var pendingDelete: DeleteRequest?
    enum Filter: String, CaseIterable {
        case all = "All"
        case bookwork = "Bookwork"
        case riders = "Riders / Practice"
        case starred = "Starred"
        case flagged = "Flagged"
        case fullCourseOnly = "Full-course only"
        case new = "New"
    }

    private var shown: [Card] {
        let filtered = store.cards(in: courseID).filter { card in
            switch filter {
            case .all: break
            case .bookwork: if !card.isBookwork { return false }
            case .riders: if !card.isRiderOrPractice { return false }
            case .starred: if !card.starred { return false }
            case .flagged: if !card.flagged { return false }
            case .fullCourseOnly: if !card.isFullCourseOnly { return false }
            case .new: if !store.state(of: card).isNew { return false }
            }
            guard !search.isEmpty else { return true }
            return card.front.localizedCaseInsensitiveContains(search) || card.back.localizedCaseInsensitiveContains(search)
                || card.tags.contains { $0.localizedCaseInsensitiveContains(search) }
        }
        // v0.34 §5.1: Single-course browser defaults strictly to CourseOrder (#1 → #N).
        if courseID != nil {
            return CourseOrder.sorted(filtered)
        }
        return filtered.sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        let visibleCards = shown
        List {
            // Not `.searchable`: the search bar can't use the in-app keyboard (UI/Components/TextEntryField.swift).
            HStack(alignment: .top) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.ink2).padding(.top, 8)
                TextEntryField("Search cards", text: $search)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Filter.allCases, id: \.self) { option in
                        let selected = filter == option
                        Button {
                            filter = option
                        } label: {
                            Text(option.rawValue)
                                .font(.subheadline.weight(selected ? .semibold : .regular))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(selected ? Theme.accent : Theme.surface2, in: Capsule())
                                .foregroundStyle(selected ? Color.white : Theme.ink)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
            ForEach(visibleCards) { card in
                let cName = library.manifest.course(card.courseID)?.name ?? ""
                CardBrowserRow(card: card, courseName: cName,
                               onOpen: { openRoute(.study(.singleCard(card, courseName: cName))) },
                               onEdit: { editing = card }, onThread: { thread = ThreadRequest(cardID: card.id) },
                               onDelete: { afterMenu in askDelete(actions.request(for: card), afterMenu: afterMenu) })
            }
        }
        .navigationTitle(courseID.flatMap { library.manifest.course($0)?.name } ?? "All cards")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if !visibleCards.isEmpty {
                    Menu {
                        let scope: ReviewScope = courseID.map { .course($0) } ?? .all
                        let title = search.isEmpty ? "\(filter.rawValue) cards" : "Search: \(search)"
                        Button {
                            openRoute(.study(.customCards(visibleCards.map(\.id), scope: scope, title: title, inOrder: true)))
                        } label: {
                            Label("Course Order", systemImage: "list.number")
                        }
                        Button {
                            openRoute(.study(.customCards(visibleCards.map(\.id), scope: scope, title: title, shuffled: true)))
                        } label: {
                            Label("Shuffled", systemImage: "shuffle")
                        }
                        Button {
                            openRoute(.study(.customCards(visibleCards.map(\.id), scope: scope, title: title, inOrder: false)))
                        } label: {
                            Label("As listed", systemImage: "list.bullet")
                        }
                    } label: {
                        Label("Free Study (\(visibleCards.count))", systemImage: "rectangle.stack")
                    }
                }
                Button { editing = Card.new(courseID: courseID ?? library.manifest.courses.first?.id ?? UUID(), front: "", back: "") } label: {
                    Label("New card", systemImage: "plus")
                }
                .disabled(library.manifest.courses.isEmpty)
            }
        }
        .sheet(item: $editing) { card in CardEditorView(card: card) { _ in } }
        .fullScreenCover(item: $thread) { CardThreadView(request: $0) }
        .deleteConfirmation($pendingDelete)
    }

    private func askDelete(_ request: DeleteRequest, afterMenu: Bool) {
        if afterMenu {
            Task {
                try? await Task.sleep(for: .milliseconds(250))
                pendingDelete = request
            }
        } else {
            pendingDelete = request
        }
    }
}

/// One card in the browser: tap to open that single card in practice view; `•••` menu / long-press for Antigravity, pool tier, manual Edit, and Delete.
private struct CardBrowserRow: View {
    let card: Card
    let courseName: String
    let onOpen: () -> Void
    let onEdit: () -> Void
    let onThread: () -> Void
    let onDelete: (_ afterMenu: Bool) -> Void
    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library
    @Environment(\.openRoute) private var openRoute

    var body: some View {
        let isFullOnly = card.isFullCourseOnly
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Button(action: onOpen) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(card.label.displayName).font(.caption.weight(.bold)).foregroundStyle(Theme.accent)
                            if card.starred { Image(systemName: "star.fill").foregroundStyle(Theme.hard) }
                            if card.flagged { Image(systemName: "flag.fill").foregroundStyle(Theme.hard) }
                            if isFullOnly { Image(systemName: "archivebox").foregroundStyle(Theme.ink2) }
                            if let n = card.courseOrder { CourseOrderBadge(order: n) }
                            Spacer()
                            Text(courseName).font(.caption).foregroundStyle(Theme.ink2)
                        }
                        Text(CardText.plainPreview(card.front)).font(.headline).lineLimit(2)
                        Text(CardText.plainPreview(card.back)).font(.subheadline).foregroundStyle(Theme.ink2).lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Menu {
                    rowMenuItems(isFullOnly: isFullOnly)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                        .foregroundStyle(Theme.ink2)
                        .padding(4)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Card options")
            }

            if let anchor = card.source {
                SourceJumpButton(anchor: anchor, compact: true)
            }
        }
        .contextMenu {
            rowMenuItems(isFullOnly: isFullOnly)
        }
        .swipeActions {
            Button { onThread() } label: { Label("Antigravity", systemImage: "sparkles") }.tint(Theme.accent)
            // Not role: .destructive: the card stays until the confirmation is accepted.
            Button { onDelete(false) } label: { Label("Delete", systemImage: "trash") }.tint(.red)
            Button {
                Task { await store.setPoolTier(isFullOnly ? .mainPool : .fullCourseOnly, for: card) }
            } label: {
                Label(isFullOnly ? "Main Pool" : "Full-only", systemImage: isFullOnly ? "tray.and.arrow.up" : "archivebox")
            }
            Button { toggle { $0.starred.toggle() } } label: { Label("Star", systemImage: "star") }.tint(Theme.hard)
        }
    }

    @ViewBuilder
    private func rowMenuItems(isFullOnly: Bool) -> some View {
        Button(action: onOpen) { Label("Open card", systemImage: "rectangle.portrait.and.arrow.right") }
        Button(action: onThread) { Label("Talk to Antigravity about this card", systemImage: "bubble.left.and.bubble.right") }
        if let anchor = card.source, let doc = library.document(anchor.documentID) {
            Button {
                openRoute(.documentPage(doc, pageID: anchor.pageID, pageIndex: nil))
            } label: {
                let pageSuffix = library.cachedSourcePageNumber(for: anchor).map { " (p. \($0))" } ?? ""
                Label("Open in notes\(pageSuffix)", systemImage: "doc.text.magnifyingglass")
            }
        }
        Divider()
        Button { toggle { $0.starred.toggle() } } label: { Label(card.starred ? "Remove star" : "Star", systemImage: card.starred ? "star.slash" : "star") }
        Button { toggle { $0.flagged.toggle() } } label: { Label(card.flagged ? "Remove flag" : "Flag", systemImage: "flag") }
        Button {
            Task { await store.setPoolTier(isFullOnly ? .mainPool : .fullCourseOnly, for: card) }
        } label: {
            Label(isFullOnly ? "In Main Pool" : "Full-course only", systemImage: isFullOnly ? "tray.and.arrow.up" : "archivebox")
        }
        Divider()
        Button(action: onEdit) { Label("Edit HTML manually", systemImage: "pencil") }
        Button(role: .destructive) { onDelete(true) } label: { Label("Delete", systemImage: "trash") }
    }

    private func toggle(_ change: @escaping (inout Card) -> Void) {
        var c = card
        change(&c)
        Task { await store.save(c) }
    }
}

/// The Exam Mastery Review block at the top of Today & Cards Home (v0.34 §5.3).
struct ReviewHeroCard: View {
    var precomputedCounts: ReviewQueue.Counts? = nil
    @Environment(CardStore.self) private var store
    @Environment(\.openRoute) private var openRoute
    @State private var showingGlobalGoal = false

    var body: some View {
        let summaries = store.allCoursesMasterySummaries()
        let counts = ExamMastery.todayCounts(from: summaries)
        let todayCount = counts.total
        let spotCount = counts.spotRepeatsDue
        let anyInitialised = counts.activeCourseCount > 0
        let uninitCourseCount = counts.uninitialisedCourseCount
        let today = StudyDay.day(of: Date())
        let targetDate = store.examTargetDate ?? ExamMastery.defaultTargetDate(for: today)
        let streak = store.streak

        Panel {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text("EXAM MASTERY")
                            .font(.caption.weight(.bold))
                            .tracking(1)
                            .foregroundStyle(Theme.accent)

                        Button {
                            showingGlobalGoal = true
                        } label: {
                            Text("Target: \(formatFullMasteryDate(targetDate)) · \(store.defaultTargetPasses)× passes ▾")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Theme.accentSoft, in: Capsule())
                                .foregroundStyle(Theme.accent)
                        }
                        .buttonStyle(.plain)
                    }

                    if todayCount > 0 {
                        Text("\(todayCount) card\(todayCount == 1 ? "" : "s") today").font(.title2.bold())
                        Text("About \(max(1, todayCount * 2)) min · in course order").foregroundStyle(Theme.ink2)
                    } else if anyInitialised {
                        Text("All done for today").font(.title2.bold())
                        Text("Today's pass targets met ✓").foregroundStyle(Theme.ink2)
                    } else if uninitCourseCount > 0 {
                        Text("Ready to initialise").font(.title2.bold())
                        Text("\(uninitCourseCount) deck\(uninitCourseCount == 1 ? "" : "s") ready for 1-tap bootstrap").foregroundStyle(Theme.ink2)
                    } else {
                        Text("All done").font(.title2.bold())
                        Text("No cards yet. Add cards in a course.").foregroundStyle(Theme.ink2)
                    }

                    if streak > 0 {
                        Label("\(streak)-day streak", systemImage: "flame.fill")
                            .font(.subheadline)
                            .foregroundStyle(Theme.hard)
                    }
                }

                Spacer()

                if spotCount > 0 {
                    Button {
                        openRoute(.study(.spotRepeats(.all)))
                    } label: {
                        Label("Spot-Repeats (\(spotCount))", systemImage: "arrow.trianglehead.2.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.hard)
                }

                NavigationLink { StatsView() } label: { Image(systemName: "chart.bar") }.buttonStyle(.bordered)

                Button { openRoute(.review(.all)) } label: {
                    Label("Start Today's Plan", systemImage: "play.fill").padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(todayCount == 0)
            }
        }
        .sheet(isPresented: $showingGlobalGoal) {
            ExamGoalSheet(course: nil)
        }
    }
}
