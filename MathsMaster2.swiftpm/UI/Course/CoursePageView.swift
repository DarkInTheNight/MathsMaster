import SwiftUI
import UniformTypeIdentifiers

/// A course's home: header, then the four shelves (design plan §2.4).
struct CoursePageView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(TriposBankStore.self) private var triposBank
    @Environment(\.openRoute) private var openRoute
    @Environment(DeleteActions.self) private var actions
    let course: Course

    @State private var importKind: DocumentKind = .lectureNotes
    @State private var showingImporter = false
    @State private var showingNewNotebook = false
    @State private var showingMultiImport = false
    @State private var showingAnkiImport = false
    @State private var makeCards: MakeCardsRequest?
    @State private var showingMineSheets = false
    @State private var pastPapersNeedsWorkOnly = false
    @State private var bankYearFilter: Int? = nil
    @State private var bankSectionFilter: TriposSection? = nil
    @State private var bankStatusFilter: TriposAttemptFilter = .all
    @State private var showAllBankQuestions = false
    @State private var bankOpenError: String?
    @State private var renamingHandout: DocumentSummary?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                header
                CourseNotesSection(course: course, importPDF: { importKind = .lectureNotes; showingImporter = true },
                                   newNotebook: { showingNewNotebook = true },
                                   makeCards: { document in
                                       makeCards = MakeCardsRequest(documentPath: relativeCourseDocumentPath(for: document))
                                   },
                                   showingMultiImport: $showingMultiImport)
                ExampleSheetsHubSection(
                    course: course,
                    showingMineSheets: $showingMineSheets,
                    makeCards: { document in
                        makeCards = MakeCardsRequest(documentPath: relativeCourseDocumentPath(for: document))
                    }
                )
                otherDocumentsShelf
                pastPapersShelf
                cardsShelf
            }
            .padding(24)
            .frame(maxWidth: 1200, alignment: .leading)
        }
        .background(Theme.background)
        .navigationTitle(course.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    openRoute(.coaching(courseID: course.id))
                } label: {
                    Label("AI Coaching", systemImage: "brain.head.profile")
                }
                Button {
                    makeCards = MakeCardsRequest(documentPath: nil)
                } label: {
                    Label("Make cards with Antigravity", systemImage: "sparkles")
                }
                Button {
                    openRoute(.review(.course(course.id)))
                } label: {
                    Label("Review this course", systemImage: "rectangle.on.rectangle.angled")
                }
                addMenu
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.pdf], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                let kind = importKind
                Task { await library.importPDFs(urls, into: course, kind: kind) }
            case .failure(let error):
                AppLog.shared.error("PDF picker failed: \(error.localizedDescription)")
            }
        }
        // A sheet, not an alert: alert text fields can't host the in-app keyboard (UI/Components/TextEntryField.swift).
        .sheet(isPresented: $showingNewNotebook) {
            NameEntrySheet(title: "New notebook", placeholder: "Title your notebook", confirmLabel: "Create") { title in
                Task {
                    if let document = await library.createNotebook(in: course, title: title) {
                        openRoute(.document(document))
                    }
                }
            }
        }
        .sheet(item: $makeCards) { request in
            GenerateCardsSheet(course: course, preselectedDocumentPath: request.documentPath)
        }
        .sheet(isPresented: $showingAnkiImport) {
            AnkiImportView(preferredCourseID: course.id)
        }
        .sheet(isPresented: $showingMineSheets) {
            MineSheetsSheet(course: course, preselected: Set(library.documents(in: course, kind: .exampleSheet).map(\.id)))
        }
        .sheet(item: $renamingHandout) { doc in
            NameEntrySheet(
                title: "Rename document",
                placeholder: "Document title",
                confirmLabel: "Rename",
                initialText: doc.title
            ) { newTitle in
                guard !newTitle.isEmpty, newTitle != doc.title else { return }
                Task {
                    if var manifest = try? await library.loadManifest(for: doc) {
                        manifest.title = newTitle
                        try? await library.saveManifest(manifest, for: doc)
                    }
                }
            }
        }
        .alert("Couldn't open past paper", isPresented: Binding(get: { bankOpenError != nil }, set: { if !$0 { bankOpenError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(bankOpenError ?? "")
        }
        .refreshable { await library.rescan(course) }
        .task(id: course.id) {
            await library.rescan(course)
            // CI only: the launch smoke test types a notebook title with the in-app keyboard.
            if ProcessInfo.processInfo.environment["MM_SMOKE_SCREEN"] == "typing" {
                TextEntryController.shared.mode = .inAppKeyboard
                showingNewNotebook = true
            }
        }
    }

    private var addMenu: some View {
        Menu {
            Button {
                importKind = .lectureNotes
                showingImporter = true
            } label: {
                Label("Import lecture notes…", systemImage: "doc.richtext")
            }
            Button {
                showingMultiImport = true
            } label: {
                Label("Import Lecture PDFs (combine)…", systemImage: "doc.on.doc")
            }
            Button {
                importKind = .exampleSheet
                showingImporter = true
            } label: {
                Label("Import example sheet…", systemImage: "list.number")
            }
            Button {
                importKind = .courseDocument
                showingImporter = true
            } label: {
                Label("Import handout / document…", systemImage: "doc.text")
            }
            Button {
                importKind = .pastPaper
                showingImporter = true
            } label: {
                Label("Import past paper…", systemImage: "graduationcap")
            }
            Button {
                showingNewNotebook = true
            } label: {
                Label("New notebook", systemImage: "square.and.pencil")
            }
            Divider()
            Button {
                showingAnkiImport = true
            } label: {
                Label("Import Anki deck…", systemImage: "square.and.arrow.down")
            }
        } label: {
            Label("Add", systemImage: "plus")
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 0) {
            RoundedRectangle(cornerRadius: 3).fill(course.colour.color).frame(width: 6)
            VStack(alignment: .leading, spacing: 6) {
                Text(subtitle.uppercased())
                    .font(.caption.weight(.bold))
                    .tracking(0.8)
                    .foregroundStyle(course.colour.color)
                Text(course.name)
                    .font(.largeTitle.bold())
                    .foregroundStyle(Theme.ink)
                Text(progressLine)
                    .foregroundStyle(Theme.ink2)
            }
            .padding(20)
            Spacer(minLength: 0)
        }
        .background(course.colour.color.opacity(0.09), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .longPressDelete(actions.request(for: course))
    }

    private var subtitle: String {
        var parts = [course.term.displayName]
        if let year = (library.manifest.year(id: course.yearID) ?? library.manifest.currentYear)?.term(course.term)?.start.year { parts[0] += " \(year)" }
        if let lectures = course.lectures { parts.append("\(lectures) lectures") }
        return parts.joined(separator: " · ")
    }

    private var progressLine: String {
        let notes = library.documents(in: course, kind: .lectureNotes).count
        let sheets = library.documents(in: course, kind: .exampleSheet).count
        let handouts = courseHandouts.count
        let papers = library.documents(in: course, kind: .pastPaper).count
        let notebooks = library.documents(in: course, kind: .notebook).count
        var parts = ["\(notes) lecture notes", "\(sheets) example sheets"]
        if handouts > 0 { parts.append("\(handouts) handout\(handouts == 1 ? "" : "s")") }
        if papers > 0 { parts.append("\(papers) past paper\(papers == 1 ? "" : "s")") }
        parts.append("\(notebooks) notebooks")
        return parts.joined(separator: " · ")
    }

    private var courseHandouts: [DocumentSummary] {
        library.documents(in: course, kind: .courseDocument).filter { doc in
            doc.supoMeta == nil || doc.supoMeta?.role == .courseHandout
        }
    }

    private func relativeCourseDocumentPath(for document: DocumentSummary) -> String {
        if let store = library.fileStore {
            let fullRel = store.relativePath(of: document.fileURL)
            if fullRel.hasPrefix(course.folder + "/") {
                return String(fullRel.dropFirst(course.folder.count + 1))
            }
        }
        return "\(LibraryLayout.Shelf(kind: document.kind).rawValue)/\(document.fileURL.lastPathComponent)"
    }

    @ViewBuilder
    private var otherDocumentsShelf: some View {
        let handouts = courseHandouts
        if handouts.isEmpty {
            Button {
                importKind = .courseDocument
                showingImporter = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "doc.text")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink2)
                    Text("Other documents & handouts — Import syllabi, formula sheets, practice sheets or handouts…")
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink2)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Label("Add", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Theme.accentSoft, in: Capsule())
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1.2, dash: [5, 5]))
                )
            }
            .buttonStyle(.plain)
        } else {
            let columns = [GridItem(.adaptive(minimum: 130, maximum: 170), spacing: 20, alignment: .top)]
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Other documents & handouts").font(.title2.bold())
                    Spacer()
                    Button {
                        importKind = .courseDocument
                        showingImporter = true
                    } label: {
                        Label("Add", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
                    ForEach(handouts) { doc in
                        NavigationLink(value: AppRoute.document(doc)) {
                            DocumentTile(document: doc, colour: course.colour.color)
                        }
                        .buttonStyle(.plain)
                        .longPressDelete(actions.request(for: doc)) {
                            Button {
                                renamingHandout = doc
                            } label: {
                                Label("Rename…", systemImage: "pencil")
                            }
                            Button {
                                makeCards = MakeCardsRequest(documentPath: relativeCourseDocumentPath(for: doc))
                            } label: {
                                Label("Make cards with Antigravity", systemImage: "sparkles")
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func shelf(_ kind: DocumentKind, empty: String) -> some View {
        let documents = library.documents(in: course, kind: kind)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(shelfTitle(kind)).font(.title2.bold())
                Spacer()
                if kind == .exampleSheet && !documents.isEmpty {
                    Button {
                        showingMineSheets = true
                    } label: {
                        Label("Mine example sheets for flashcards (Antigravity)", systemImage: "sparkles")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            if documents.isEmpty {
                Button {
                    if kind == .notebook {
                        showingNewNotebook = true
                    } else {
                        importKind = kind
                        showingImporter = true
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: kind == .notebook ? "square.and.pencil" : "square.and.arrow.down")
                            .font(.title2)
                        Text(empty).multilineTextAlignment(.leading)
                        Spacer()
                    }
                    .foregroundStyle(Theme.ink2)
                    .padding(20)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1.5, dash: [6, 6]))
                    )
                }
                .buttonStyle(.plain)
            } else {
                DocumentGrid(documents: documents, colourFor: { _ in course.colour.color }, makeCards: { document in
                    makeCards = MakeCardsRequest(documentPath: "\(LibraryLayout.Shelf(kind: document.kind).rawValue)/\(document.fileURL.lastPathComponent)")
                })
            }
        }
    }

    @ViewBuilder
    private var pastPapersShelf: some View {
        let allPapers = library.documents(in: course, kind: .pastPaper)
        let revisionEntries = library.pastPaperRevisionEntries(in: course.id)
        let needsWorkEntries = revisionEntries.filter(\.needsWork)
        let needsWorkPaperIDs = Set(needsWorkEntries.map(\.documentID))
        let shownPapers = pastPapersNeedsWorkOnly
            ? allPapers.filter { needsWorkPaperIDs.contains($0.id) }
            : allPapers

        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text("Past papers").font(.title2.bold())
                Spacer()
                if !needsWorkEntries.isEmpty {
                    Button {
                        pastPapersNeedsWorkOnly.toggle()
                    } label: {
                        Label(
                            pastPapersNeedsWorkOnly ? "Needs work (\(needsWorkPaperIDs.count))" : "Needs work (\(needsWorkEntries.count) Q)",
                            systemImage: pastPapersNeedsWorkOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(pastPapersNeedsWorkOnly ? Theme.hard : Theme.ink2)
                    .controlSize(.small)
                }
                Button {
                    importKind = .pastPaper
                    showingImporter = true
                } label: {
                    Label("Import Past Paper PDF", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if allPapers.isEmpty && triposBank.questions(forCourse: course).isEmpty {
                Button {
                    importKind = .pastPaper
                    showingImporter = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "graduationcap")
                            .font(.title2)
                        Text("Import past paper PDFs for timed exam practice and α/β grading. Filenames like 2024_Paper2.pdf are tagged automatically.")
                            .multilineTextAlignment(.leading)
                        Spacer()
                    }
                    .foregroundStyle(Theme.ink2)
                    .padding(20)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1.5, dash: [6, 6]))
                    )
                }
                .buttonStyle(.plain)
            } else if !allPapers.isEmpty {
                if !needsWorkEntries.isEmpty {
                    pastPaperRevisionStrip(entries: needsWorkEntries, papers: allPapers)
                }
                if shownPapers.isEmpty {
                    Panel {
                        Text("No past papers match the Needs work filter.")
                            .foregroundStyle(Theme.ink2)
                    }
                } else {
                    VStack(spacing: 10) {
                        ForEach(shownPapers) { paper in
                            pastPaperRow(paper)
                        }
                    }
                }
            }

            courseTriposQuestionBank
        }
    }

    @ViewBuilder
    private var courseTriposQuestionBank: some View {
        let allUnlocked = triposBank.questions(forCourse: course)
        let hiddenCount = triposBank.hiddenMockLockedCount(forCourse: course)
        if !allUnlocked.isEmpty || hiddenCount > 0 {
            let filtered = triposBank.questions(
                forCourse: course,
                year: bankYearFilter,
                section: bankSectionFilter,
                attemptStatus: bankStatusFilter
            )
            let availableYears = Array(Set(allUnlocked.map(\.year))).sorted(by: >)
            let displayed = showAllBankQuestions ? filtered : Array(filtered.prefix(12))

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Label("Tripos Question Bank (\(allUnlocked.count) questions)", systemImage: "books.vertical")
                        .font(.headline)
                        .foregroundStyle(Theme.ink)
                    Spacer()
                    if bankYearFilter != nil || bankSectionFilter != nil || bankStatusFilter != .all {
                        Button("Clear filters") {
                            bankYearFilter = nil
                            bankSectionFilter = nil
                            bankStatusFilter = .all
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                    }
                }

                if hiddenCount > 0 {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.accent)
                        Text("\(hiddenCount) question\(hiddenCount == 1 ? "" : "s") hidden — \(triposBank.lockedPapersNote ?? "locked for Full Mock practice").")
                            .font(.caption)
                            .foregroundStyle(Theme.ink2)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.accentSoft.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                // Filters: Year, Short/Long, Attempt Status
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Menu {
                            Button("All years") { bankYearFilter = nil }
                            ForEach(availableYears, id: \.self) { y in
                                Button(String(y)) { bankYearFilter = y }
                            }
                        } label: {
                            Label(bankYearFilter.map(String.init) ?? "All years", systemImage: "calendar")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        bankFilterPill("All", selected: bankSectionFilter == nil) { bankSectionFilter = nil }
                        bankFilterPill("Short (I)", selected: bankSectionFilter == .sectionI) { bankSectionFilter = .sectionI }
                        bankFilterPill("Long (II)", selected: bankSectionFilter == .sectionII) { bankSectionFilter = .sectionII }

                        Divider().frame(height: 18).padding(.horizontal, 2)

                        Menu {
                            ForEach(TriposAttemptFilter.allCases, id: \.self) { f in
                                Button {
                                    bankStatusFilter = f
                                } label: {
                                    if bankStatusFilter == f {
                                        Label(f.rawValue, systemImage: "checkmark")
                                    } else {
                                        Text(f.rawValue)
                                    }
                                }
                            }
                        } label: {
                            Label(bankStatusFilter == .all ? "Status: All" : "Status: \(bankStatusFilter.rawValue)", systemImage: "line.3.horizontal.decrease.circle")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if filtered.isEmpty {
                    Panel {
                        Text("No unlocked Tripos questions match these filters.")
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink2)
                    }
                } else {
                    VStack(spacing: 8) {
                        ForEach(displayed) { q in
                            TriposQuestionRowCard(
                                question: q,
                                progress: triposBank.progress(for: q.id),
                                showCourseBadge: false
                            ) {
                                openBankQuestion(q)
                            }
                        }
                    }

                    if filtered.count > 12 {
                        Button {
                            showAllBankQuestions.toggle()
                        } label: {
                            Text(showAllBankQuestions ? "Show fewer" : "Show all \(filtered.count) questions")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                }
            }
            .padding(16)
            .background(Theme.surface2.opacity(0.55), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func bankFilterPill(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .bold : .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .foregroundStyle(selected ? Color.white : Theme.ink)
                .background(selected ? Theme.accent : Theme.surface, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func openBankQuestion(_ question: TriposQuestion) {
        guard let paper = triposBank.paper(id: question.paperID) else {
            bankOpenError = "Could not find paper \(question.paperID) in the Tripos bank."
            return
        }
        Task {
            guard let doc = await triposBank.prepareDocument(for: paper, question: question, preferredCourseID: course.id, library: library) else {
                bankOpenError = triposBank.lastError ?? "Could not open \(paper.displayTitle)."
                return
            }
            let context = TriposEditorContext(
                paperID: paper.id,
                questionID: question.id,
                initialPageIndex: question.pageStartZeroBased,
                isFullMock: false
            )
            openRoute(.triposPaper(doc, initialQuestion: question.questionNumber, context: context))
        }
    }

    private func pastPaperRevisionStrip(entries: [PastPaperRevision.QuestionEntry], papers: [DocumentSummary]) -> some View {
        let byID = Dictionary(safePairs: papers.map { ($0.id, $0) })
        let stuckCount = entries.filter(\.isStuck).count
        let betaCount = entries.filter(\.isBeta).count
        let partialCount = entries.filter { $0.grade == .partial }.count
        var parts: [String] = []
        if stuckCount > 0 { parts.append("\(stuckCount) stuck") }
        if partialCount > 0 { parts.append("\(partialCount) partial") }
        if betaCount > 0 { parts.append("\(betaCount)β") }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "flag.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.again)
                Text("REVISION FOCUS · \(parts.joined(separator: " · "))")
                    .font(.caption.weight(.bold))
                    .tracking(0.6)
                    .foregroundStyle(Theme.ink2)
                Spacer()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(entries.prefix(12)) { entry in
                        if let doc = byID[entry.documentID] {
                            let tint = entry.grade?.tint ?? Theme.again
                            let tag = entry.grade?.shortLabel ?? "Stuck"
                            let paperShort = doc.pastPaperMeta?.badgeText ?? doc.title
                            Button {
                                openRoute(.documentQuestion(doc, entry.questionNumber))
                            } label: {
                                HStack(spacing: 6) {
                                    Text(paperShort)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Theme.ink)
                                    Text(entry.questionLabel)
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(Theme.ink)
                                    Text(tag)
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .foregroundStyle(.white)
                                        .background(tint, in: Capsule())
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Theme.surface, in: Capsule())
                                .overlay(Capsule().strokeBorder(tint.opacity(0.35)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(Theme.surface2.opacity(0.7), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func pastPaperRow(_ paper: DocumentSummary) -> some View {
        let meta = paper.pastPaperMeta
        let sheet = paper.sheet
        let totalTime = meta.flatMap { PastPaperMeta.formatCompactDuration($0.totalElapsedSeconds) }

        return NavigationLink(value: AppRoute.document(paper)) {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(course.colour.color)
                    .frame(width: 5, height: 46)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(paper.title)
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        if let badge = meta?.badgeText {
                            Text(badge)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .foregroundStyle(Theme.accent)
                                .background(Theme.accentSoft, in: Capsule())
                        }
                    }

                    HStack(spacing: 10) {
                        if let sheet, !sheet.questions.isEmpty {
                            Text("\(sheet.doneCount)/\(sheet.questions.count) done")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                        } else {
                            Text("Tap to open & detect questions")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                        }

                        if let meta {
                            if meta.alphaCount > 0 {
                                gradeChip("\(meta.alphaCount)α", tint: TriposGrade.alpha.tint)
                            }
                            if meta.betaCount > 0 {
                                gradeChip("\(meta.betaCount)β", tint: TriposGrade.beta.tint)
                            }
                            if meta.partialCount > 0 {
                                gradeChip("\(meta.partialCount) partial", tint: TriposGrade.partial.tint)
                            }
                            if meta.stuckGradeCount > 0 {
                                gradeChip("\(meta.stuckGradeCount) stuck", tint: TriposGrade.stuck.tint)
                            }
                        } else if let sheet, sheet.stuckCount > 0 {
                            gradeChip("\(sheet.stuckCount) stuck", tint: TriposGrade.stuck.tint)
                        }

                        if let totalTime {
                            Label(totalTime, systemImage: "timer")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Theme.ink2)
                                .monospacedDigit()
                        }
                    }
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.ink2.opacity(0.6))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .longPressDelete(actions.request(for: paper)) {
            Button {
                makeCards = MakeCardsRequest(documentPath: "\(LibraryLayout.Shelf(kind: paper.kind).rawValue)/\(paper.fileURL.lastPathComponent)")
            } label: {
                Label("Make cards with Antigravity", systemImage: "sparkles")
            }
        }
    }

    private func gradeChip(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption.weight(.bold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(tint)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private func shelfTitle(_ kind: DocumentKind) -> String {
        switch kind {
        case .lectureNotes: return "Lecture notes"
        case .exampleSheet: return "Example sheets"
        case .pastPaper: return "Past papers"
        case .notebook: return "Notebooks"
        case .courseDocument: return "Other documents"
        }
    }

    private var cardsShelf: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Cards").font(.title2.bold())
            CourseDeckSummaryView(course: course)
            LectureCardActions(course: course)
        }
    }
}

/// Opens the "Make cards with Claude" sheet, optionally with one document preselected.
struct MakeCardsRequest: Identifiable {
    let id = UUID()
    var documentPath: String?
}
