import SwiftUI

/// Single-pass deck count summary across all courses (eliminates O(C × N) repeated scans in `View.body`).
private struct CourseDeckCounts {
    var total = 0
    var studyable = 0
    var bookwork = 0
    var riders = 0
    var starred = 0
    var struggling = 0
    var learningDue = 0
    var reviewDue = 0
    var newAvailable = 0
    var newDue = 0

    var dueCounts: ReviewQueue.Counts {
        ReviewQueue.Counts(new: newDue, learning: learningDue, review: reviewDue)
    }
}

private struct DeckSummarySnapshot {
    var all = CourseDeckCounts()
    var byCourse: [UUID: CourseDeckCounts] = [:]

    @MainActor
    static func compute(store: CardStore, library: LibraryStore, now: Date = Date()) -> DeckSummarySnapshot {
        let q = ReviewQueue(fsrs: store.fsrs, now: now)
        let buried = store.buriedTodayIDs(at: now)
        let remainingNewLimit = max(store.newPerDay - q.newIntroducedToday(store.states), 0)
        let currentTerm = library.currentTerm
        let currentTermCourseIDs = Set(library.manifest.courses.filter { $0.term == currentTerm }.map(\.id))

        var all = CourseDeckCounts()
        var byCourse: [UUID: CourseDeckCounts] = [:]
        byCourse.reserveCapacity(library.manifest.courses.count)

        for card in store.cards where !card.isDeleted {
            var c = byCourse[card.courseID, default: CourseDeckCounts()]
            c.total += 1
            all.total += 1
            if !card.suspended {
                c.studyable += 1
                all.studyable += 1
                if card.isBookwork { c.bookwork += 1; all.bookwork += 1 }
                if card.isRiderOrPractice { c.riders += 1; all.riders += 1 }
                if card.starred { c.starred += 1; all.starred += 1 }
                let s = store.states[card.id] ?? .new
                if FreeStudyBuilder.isStruggling(s) { c.struggling += 1; all.struggling += 1 }
                if !buried.contains(card.id) {
                    if q.isDueLearning(s) {
                        c.learningDue += 1
                        all.learningDue += 1
                    } else if q.isDueReview(s) || q.isPlanDue(card, s) {
                        c.reviewDue += 1
                        all.reviewDue += 1
                    } else if s.isNew {
                        c.newAvailable += 1
                        if currentTermCourseIDs.contains(card.courseID) {
                            all.newAvailable += 1
                        }
                    }
                }
            }
            byCourse[card.courseID] = c
        }

        all.newDue = min(all.newAvailable, remainingNewLimit)
        for id in Array(byCourse.keys) {
            if var c = byCourse[id] {
                c.newDue = min(c.newAvailable, remainingNewLimit)
                byCourse[id] = c
            }
        }
        return DeckSummarySnapshot(all: all, byCourse: byCourse)
    }

    @MainActor
    static func compute(courseID: UUID, store: CardStore, now: Date = Date()) -> CourseDeckCounts {
        let q = ReviewQueue(fsrs: store.fsrs, now: now)
        let buried = store.buriedTodayIDs(at: now)
        let remainingNewLimit = max(store.newPerDay - q.newIntroducedToday(store.states), 0)
        var c = CourseDeckCounts()

        for card in store.cards where !card.isDeleted && card.courseID == courseID {
            c.total += 1
            if !card.suspended {
                c.studyable += 1
                if card.isBookwork { c.bookwork += 1 }
                if card.isRiderOrPractice { c.riders += 1 }
                if card.starred { c.starred += 1 }
                let s = store.states[card.id] ?? .new
                if FreeStudyBuilder.isStruggling(s) { c.struggling += 1 }
                if !buried.contains(card.id) {
                    if q.isDueLearning(s) {
                        c.learningDue += 1
                    } else if q.isDueReview(s) || q.isPlanDue(card, s) {
                        c.reviewDue += 1
                    } else if s.isNew {
                        c.newAvailable += 1
                    }
                }
            }
        }
        c.newDue = min(c.newAvailable, remainingNewLimit)
        return c
    }
}

/// Sidebar → Cards: decks, review-all, flexible Quizlet-style Free Study, AI topic-gather, browser and stats.
struct CardsHomeView: View {
    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library
    @Environment(DeleteActions.self) private var actions
    @Environment(\.openRoute) private var openRoute
    // CI screenshots only: MM_SMOKE_SCREEN=anki opens the import sheet.
    @State private var showingAnkiImport = ProcessInfo.processInfo.environment["MM_SMOKE_SCREEN"] == "anki"
    @State private var showingTopicGather = false
    @State private var topicGatherCourseID: UUID?
    @State private var pastPaperFilter: PastPaperRevision.Filter = .needsWork
    @State private var showAllPastPaperItems = false

    var body: some View {
        let summary = DeckSummarySnapshot.compute(store: store, library: library)
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                ReviewHeroCard(precomputedCounts: summary.all.dueCounts)
                flexibleStudyBar(summary.all)
                Panel { DeckAntigravityBar(course: nil) }
                pastPapersRevisionSection
                Text("Decks").font(.title2.bold())
                let courses = library.manifest.courses.filter { !$0.archived }
                if courses.isEmpty {
                    Panel { Text("Add courses first; each course gets a deck.").foregroundStyle(Theme.ink2) }
                }
                ForEach(courses) { course in
                    courseDeckCard(course, counts: summary.byCourse[course.id] ?? CourseDeckCounts())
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
    }

    private func flexibleStudyBar(_ counts: CourseDeckCounts) -> some View {
        let allCount = counts.studyable
        let bookworkCount = counts.bookwork
        let ridersCount = counts.riders
        let starredCount = counts.starred
        let strugglingCount = counts.struggling
        let dueCounts = counts.dueCounts
        return Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("FLEXIBLE STUDY").font(.caption.weight(.bold)).tracking(1).foregroundStyle(Theme.accent)
                    Spacer()
                    Text("Free Study never alters your FSRS schedule").font(.caption).foregroundStyle(Theme.ink2)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        Button {
                            openRoute(.review(.all))
                        } label: {
                            Label("Due (\(dueCounts.total))", systemImage: "clock.badge.checkmark")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(dueCounts.total == 0)

                        Button {
                            openRoute(.study(.freeStudy(.all, filter: .all)))
                        } label: {
                            Label("Free Study (All · \(allCount))", systemImage: "rectangle.stack")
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
                            openRoute(.study(.freeStudy(.all, filter: .all, inOrder: true)))
                        } label: {
                            Label("In Course Order", systemImage: "list.number")
                        }
                        .buttonStyle(.bordered)
                        .disabled(allCount == 0)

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

    private func courseDeckCard(_ course: Course, counts: CourseDeckCounts) -> some View {
        let n = counts.total
        let studyableCount = counts.studyable
        let bookwork = counts.bookwork
        let riders = counts.riders
        let starred = counts.starred
        let struggling = counts.struggling
        let c = counts.dueCounts
        return Panel {
            HStack {
                Circle().fill(course.colour.color).frame(width: 12, height: 12)
                VStack(alignment: .leading) {
                    Text(course.name).font(.headline)
                    let starSuffix = starred > 0 ? " · \(starred) ★" : ""
                    Text("\(n) cards · \(c.review + c.learning) due · \(c.new) new\(starSuffix)")
                        .foregroundStyle(Theme.ink2)
                }
                Spacer()
                Menu {
                    Button {
                        openRoute(.study(.freeStudy(.course(course.id), filter: .all)))
                    } label: {
                        Label("Free Study (All)", systemImage: "rectangle.stack")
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
                        openRoute(.study(.freeStudy(.course(course.id), filter: .all, inOrder: true)))
                    } label: {
                        Label("In Course Order", systemImage: "list.number")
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
                } label: {
                    Label("Study", systemImage: "bolt.circle")
                }
                .buttonStyle(.bordered)
                .disabled(studyableCount == 0)

                Button("Browse") { openRoute(.cardBrowser(courseID: course.id)) }.buttonStyle(.bordered)
                Button("Review") { openRoute(.review(.course(course.id))) }.buttonStyle(.borderedProminent)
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

    var body: some View {
        let summary = DeckSummarySnapshot.compute(courseID: course.id, store: store)
        let totalCount = summary.total
        let studyableCount = summary.studyable
        let bookworkCount = summary.bookwork
        let ridersCount = summary.riders
        let starredCount = summary.starred
        let c = summary.dueCounts
        return Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    Image(systemName: "rectangle.on.rectangle.angled").font(.title2).foregroundStyle(course.colour.color)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(course.name) deck").font(.headline)
                        let starSuffix = starredCount > 0 ? " · \(starredCount) ★" : ""
                        Text("\(totalCount) cards · \(c.review + c.learning) due · \(c.new) new\(starSuffix)")
                            .foregroundStyle(Theme.ink2)
                    }
                    Spacer()
                    Button { showingAnkiImport = true } label: { Label("Import Anki", systemImage: "square.and.arrow.down") }
                        .buttonStyle(.bordered)
                    Button { newCard = Card.new(courseID: course.id, front: "", back: "") } label: { Label("New", systemImage: "plus") }
                        .buttonStyle(.bordered)
                    Button("Browse") { openRoute(.cardBrowser(courseID: course.id)) }.buttonStyle(.bordered)
                }

                DeckAntigravityBar(course: course)

                if studyableCount > 0 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Button {
                                openRoute(.review(.course(course.id)))
                            } label: {
                                Label("Due (\(c.total))", systemImage: "clock.badge.checkmark")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(c.total == 0)

                            Button {
                                openRoute(.study(.freeStudy(.course(course.id), filter: .all)))
                            } label: {
                                Label("Free Study (All)", systemImage: "rectangle.stack")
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
                                openRoute(.study(.freeStudy(.course(course.id), filter: .all, inOrder: true)))
                            } label: {
                                Label("In Course Order", systemImage: "list.number")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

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
    }
}

/// Searchable list of cards, with edit, star, flag, suspend, delete and Free Study launch.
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
        case suspended = "Suspended"
        case new = "New"
    }

    private var shown: [Card] {
        store.cards(in: courseID).filter { card in
            switch filter {
            case .all: break
            case .bookwork: if !card.isBookwork { return false }
            case .riders: if !card.isRiderOrPractice { return false }
            case .starred: if !card.starred { return false }
            case .flagged: if !card.flagged { return false }
            case .suspended: if !card.suspended { return false }
            case .new: if !store.state(of: card).isNew { return false }
            }
            guard !search.isEmpty else { return true }
            return card.front.localizedCaseInsensitiveContains(search) || card.back.localizedCaseInsensitiveContains(search)
                || card.tags.contains { $0.localizedCaseInsensitiveContains(search) }
        }
        .sorted { $0.updatedAt > $1.updatedAt }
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
                CardBrowserRow(card: card, courseName: library.manifest.course(card.courseID)?.name ?? "",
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
                            openRoute(.study(.customCards(visibleCards.map(\.id), scope: scope, title: title)))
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

/// One card in the browser: tap to edit; long-press for Delete (and the other actions); swipe for the same.
private struct CardBrowserRow: View {
    let card: Card
    let courseName: String
    let onEdit: () -> Void
    let onThread: () -> Void
    let onDelete: (_ afterMenu: Bool) -> Void
    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library
    @Environment(\.openRoute) private var openRoute

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: onEdit) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(card.label.displayName).font(.caption.weight(.bold)).foregroundStyle(Theme.accent)
                        if card.starred { Image(systemName: "star.fill").foregroundStyle(Theme.hard) }
                        if card.flagged { Image(systemName: "flag.fill").foregroundStyle(Theme.hard) }
                        if card.suspended { Image(systemName: "pause.circle").foregroundStyle(Theme.ink2) }
                        if let n = card.courseOrder { CourseOrderBadge(order: n) }
                        Spacer()
                        Text(courseName).font(.caption).foregroundStyle(Theme.ink2)
                    }
                    Text(CardText.plainPreview(card.front)).font(.headline).lineLimit(2)
                    Text(CardText.plainPreview(card.back)).font(.subheadline).foregroundStyle(Theme.ink2).lineLimit(2)
                }
            }
            .buttonStyle(.plain)

            if let anchor = card.source {
                SourceJumpButton(anchor: anchor, compact: true)
            }
        }
        .contextMenu {
            if let anchor = card.source, let doc = library.document(anchor.documentID) {
                Button {
                    openRoute(.documentPage(doc, pageID: anchor.pageID, pageIndex: nil))
                } label: {
                    let pageSuffix = library.cachedSourcePageNumber(for: anchor).map { " (p. \($0))" } ?? ""
                    Label("Open in notes\(pageSuffix)", systemImage: "doc.text.magnifyingglass")
                }
            }
            Button(action: onThread) { Label("Talk to Antigravity about this card", systemImage: "bubble.left.and.bubble.right") }
            Button { toggle { $0.starred.toggle() } } label: { Label(card.starred ? "Remove star" : "Star", systemImage: card.starred ? "star.slash" : "star") }
            Button { toggle { $0.flagged.toggle() } } label: { Label(card.flagged ? "Remove flag" : "Flag", systemImage: "flag") }
            Button { toggle { $0.suspended.toggle() } } label: { Label(card.suspended ? "Unsuspend" : "Suspend", systemImage: "pause") }
            Button(role: .destructive) { onDelete(true) } label: { Label("Delete", systemImage: "trash") }
        }
        .swipeActions {
            Button { onThread() } label: { Label("Antigravity", systemImage: "sparkles") }.tint(Theme.accent)
            // Not role: .destructive: the card stays until the confirmation is accepted.
            Button { onDelete(false) } label: { Label("Delete", systemImage: "trash") }.tint(.red)
            Button { toggle { $0.suspended.toggle() } } label: { Label("Suspend", systemImage: "pause") }
            Button { toggle { $0.starred.toggle() } } label: { Label("Star", systemImage: "star") }.tint(Theme.hard)
        }
    }

    private func toggle(_ change: @escaping (inout Card) -> Void) {
        var c = card
        change(&c)
        Task { await store.save(c) }
    }
}

/// The Review block at the top of Today (design plan §2.3).
struct ReviewHeroCard: View {
    var precomputedCounts: ReviewQueue.Counts? = nil
    @Environment(CardStore.self) private var store
    @Environment(\.openRoute) private var openRoute

    var body: some View {
        let c = precomputedCounts ?? store.counts(scope: .all)
        let streak = store.streak
        Panel {
            HStack(alignment: .center, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("REVIEW").font(.caption.weight(.bold)).tracking(1).foregroundStyle(Theme.accent)
                    if c.total == 0 {
                        Text("All done").font(.title2.bold())
                        Text(nextDueText).foregroundStyle(Theme.ink2)
                    } else {
                        Text("\(c.review + c.learning) due · \(c.new) new").font(.title2.bold())
                        Text("About \(max(1, c.total * 2)) min").foregroundStyle(Theme.ink2)
                    }
                    if streak > 0 { Label("\(streak)-day streak", systemImage: "flame.fill").font(.subheadline).foregroundStyle(Theme.hard) }
                }
                Spacer()
                NavigationLink { StatsView() } label: { Image(systemName: "chart.bar") }.buttonStyle(.bordered)
                Button { openRoute(.review(.all)) } label: {
                    Label("Start review", systemImage: "play.fill").padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(c.total == 0)
            }
        }
    }

    private var nextDueText: String {
        guard let next = store.nextDue() else { return "No cards scheduled yet. Add cards in a course." }
        return "Next due " + next.formatted(.relative(presentation: .named))
    }
}
