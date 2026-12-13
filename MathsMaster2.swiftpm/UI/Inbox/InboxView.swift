import SwiftUI

/// Sidebar → Inbox: what Claude proposed, grouped by job, with Claude's report and per-card accept / edit / reject (design plan §4.5).
struct InboxView: View {
    @Environment(InboxStore.self) private var inbox
    @Environment(CardStore.self) private var cardStore
    @Environment(LibraryStore.self) private var library
    @Environment(DeleteActions.self) private var actions
    @Environment(\.openRoute) private var openRoute

    @State private var selection: Selection?
    @State private var editing: EditTarget?
    @State private var showSheetDetail = false
    @State private var isWide = false
    @State private var notice: String?

    struct Selection: Hashable { var jobID: String; var cardID: UUID }
    struct EditTarget: Identifiable {
        var card: Card
        var proposal: InboxCard
        var job: InboxJobFile
        var id: UUID { proposal.id }
    }

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > 900
            Group {
                if wide {
                    HStack(spacing: 0) {
                        list.frame(width: 400)
                        Divider()
                        detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    list
                }
            }
            .onChange(of: wide, initial: true) { isWide = wide }
            .sheet(isPresented: $showSheetDetail) {
                NavigationStack {
                    detail
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { showSheetDetail = false } } }
                }
            }
        }
        .background(Theme.background)
        .navigationTitle("Inbox")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { target in
            // The editor saves the edited card into the deck (with the proposal's text kept as a revision).
            CardEditorView(card: target.card) { _ in
                if let entry = inbox.resolved(target.job).entries.first(where: { $0.id == target.proposal.id }) {
                    advance(after: entry, in: target.job) { await inbox.editedAndAccepted(target.proposal, in: target.job) }
                }
            }
        }
        .task {
            await inbox.reload()
            inbox.resumePolling()
            await inbox.refreshReadiness()
            if selection == nil { selectFirst() }
        }
        .refreshable { await inbox.reload() }
    }

    // MARK: List

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if !inbox.readiness.isReady && inbox.readiness != .unknown {
                    AIReadinessBanner(readiness: inbox.readiness) { Task { await inbox.refreshReadiness() } }
                }
                if let message = inbox.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.again).font(.callout)
                }
                if let notice { Text(notice).font(.callout).foregroundStyle(Theme.ink2) }

                ForEach(inbox.pending) { item in
                    Panel { PendingJobRow(item: item) }
                        .longPressDelete(actions.request(for: item))
                }

                ForEach(inbox.sortedJobs) { job in jobSection(job) }

                if inbox.sortedJobs.isEmpty && inbox.pending.isEmpty { emptyState }
            }
            .padding(20)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "tray").font(.system(size: 40, weight: .light)).foregroundStyle(Theme.ink2)
            Text("Nothing to triage").font(.title3.bold())
            Text("Open a course and choose “Make cards with Antigravity”. The proposed cards, and Antigravity's notes on your notes, will wait here.")
                .multilineTextAlignment(.center).foregroundStyle(Theme.ink2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    @ViewBuilder
    private func jobSection(_ job: InboxJobFile) -> some View {
        let resolved = inbox.resolved(job)
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.title).font(.headline)
                        Text(countLine(resolved)).font(.caption).foregroundStyle(Theme.ink2)
                    }
                    Spacer()
                    if !resolved.pending.isEmpty {
                        Button("Accept all (\(resolved.pending.count))") { Task { await inbox.acceptAll(in: job) } }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                    }
                }
                if job.checksPassed == false {
                    Label("Antigravity's own checks still found problems in some cards. They're marked below.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(Theme.hard)
                }
                ReportView(job: job, onOpen: { path, page in open(path: path, page: page, courseID: job.courseID) })
                ForEach(resolved.pending) { entry in
                    Button {
                        selection = Selection(jobID: job.id, cardID: entry.id)
                        showSheetDetail = !isWide
                    } label: { CardRow(entry: entry, selected: selection == Selection(jobID: job.id, cardID: entry.id)) }
                    .buttonStyle(.plain)
                    .longPressDelete(actions.request(forProposal: entry, in: job)) {
                        Button { Task { await inbox.accept(entry.card, in: job) } } label: { Label("Accept", systemImage: "checkmark") }
                    }
                }
                if resolved.isFullyTriaged { Label("All triaged", systemImage: "checkmark.circle").foregroundStyle(Theme.good).font(.callout) }
            }
        }
        .longPressDelete(actions.request(for: job))
    }

    private func countLine(_ r: InboxLogic.Resolved) -> String {
        var parts = ["\(r.pending.count) to triage"]
        if r.acceptedCount > 0 { parts.append("\(r.acceptedCount) accepted") }
        if r.rejectedCount > 0 { parts.append("\(r.rejectedCount) rejected") }
        if r.hiddenCount > 0 { parts.append("\(r.hiddenCount) hidden (rejected before)") }
        return parts.joined(separator: " · ")
    }

    private func selectFirst() {
        for job in inbox.sortedJobs {
            if let first = inbox.resolved(job).pending.first { selection = Selection(jobID: job.id, cardID: first.id); return }
        }
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let selection, let job = inbox.jobs.first(where: { $0.id == selection.jobID }),
           let entry = inbox.resolved(job).entries.first(where: { $0.id == selection.cardID }) {
            CardDetail(entry: entry, job: job,
                       mediaFolder: cardStore.mediaFolder(for: job.courseID),
                       onAccept: { advance(after: entry, in: job) { await inbox.accept(entry.card, in: job) } },
                       onReject: { advance(after: entry, in: job) { await inbox.reject(entry.card, in: job) } },
                       onEdit: { Task {
                           let card = await inbox.deckCard(for: entry.card, in: job)
                           editing = EditTarget(card: card, proposal: entry.card, job: job)
                       } },
                       onOpenSource: { source in open(path: source.document, page: source.page, courseID: job.courseID) })
        } else {
            ContentUnavailableView("Pick a card", systemImage: "rectangle.on.rectangle",
                                   description: Text("Choose a proposed card on the left to read it, then accept, edit or reject it."))
        }
    }

    /// Runs the decision, then moves to the next card still waiting in the same job (or any job).
    private func advance(after entry: InboxLogic.Entry, in job: InboxJobFile, _ action: @escaping () async -> Void) {
        Task {
            let before = inbox.resolved(job).pending.map(\.id)
            await action()
            showSheetDetail = false
            if let i = before.firstIndex(of: entry.id), let next = before.dropFirst(i + 1).first ?? before.first(where: { $0 != entry.id }) {
                selection = Selection(jobID: job.id, cardID: next)
            } else {
                selection = nil
                selectFirst()
            }
        }
    }

    private func open(path: String, page: Int?, courseID: UUID) {
        Task {
            if let document = await inbox.prepareOpen(path: path, page: page, courseID: courseID) {
                showSheetDetail = false
                openRoute(.document(document))
            } else {
                notice = "Couldn't find “\((path as NSString).lastPathComponent)” in this library."
            }
        }
    }
}

// MARK: - Pieces

private struct CardRow: View {
    let entry: InboxLogic.Entry
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(entry.card.label.displayName.uppercased()).font(.caption2.weight(.bold)).foregroundStyle(Theme.accent)
                if let source = entry.card.source { Text(source.label).font(.caption).foregroundStyle(Theme.ink2).lineLimit(1) }
                Spacer()
                if entry.duplicate { Image(systemName: "doc.on.doc").foregroundStyle(Theme.hard) }
                if !entry.unclearReadings.isEmpty { Image(systemName: "questionmark.circle.fill").foregroundStyle(Theme.hard) }
                if !entry.card.lint.isEmpty { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.hard) }
            }
            Text(CardPlainText.snippet(entry.card.front)).font(.subheadline).foregroundStyle(Theme.ink).lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Theme.accentSoft : Theme.surface2.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Claude's report for a job: errors it found in the notes, handwriting it wasn't sure about, what it couldn't do.
private struct ReportView: View {
    let job: InboxJobFile
    let onOpen: (String, Int?) -> Void
    @State private var expanded = false

    var body: some View {
        let report = job.report
        if !report.isEmpty {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 12) {
                    if !report.summary.isEmpty { reportText(report.summary) }
                    if !report.possibleErrors.isEmpty {
                        section("Possible errors in your notes", icon: "exclamationmark.bubble") {
                            ForEach(Array(report.possibleErrors.enumerated()), id: \.offset) { _, e in
                                VStack(alignment: .leading, spacing: 2) {
                                    reportText(e.text)
                                    if let document = e.document { link(document, e.page) }
                                }
                            }
                        }
                    }
                    if !report.unclear.isEmpty {
                        section("Handwriting I couldn't read for sure", icon: "questionmark.circle") {
                            ForEach(Array(report.unclear.enumerated()), id: \.offset) { _, u in
                                VStack(alignment: .leading, spacing: 2) {
                                    reportText(u.reading)
                                    if let document = u.document { link(document, u.page) }
                                }
                            }
                        }
                    }
                    if !report.notDone.isEmpty {
                        section("Not done", icon: "minus.circle") {
                            ForEach(Array(report.notDone.enumerated()), id: \.offset) { _, line in reportText(line) }
                        }
                    }
                }
                .padding(.top, 6)
            } label: {
                Label(reportTitle(report), systemImage: "doc.text.magnifyingglass").font(.subheadline.weight(.semibold))
            }
        }
    }

    private func reportTitle(_ r: InboxReport) -> String {
        var parts = ["Antigravity's report"]
        if !r.possibleErrors.isEmpty { parts.append("\(r.possibleErrors.count) possible error\(r.possibleErrors.count == 1 ? "" : "s")") }
        if !r.unclear.isEmpty { parts.append("\(r.unclear.count) unclear") }
        return parts.joined(separator: " · ")
    }

    private func section<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon).font(.caption.weight(.bold)).foregroundStyle(Theme.ink2)
            content()
        }
    }

    @ViewBuilder
    private func reportText(_ text: String) -> some View {
        if RichMathHTML.containsRichContent(text) {
            RichMathView(content: text, mode: .markdown, style: .compact, fontSize: 15, minHeight: 20)
        } else {
            Text(text).font(.callout)
        }
    }

    private func link(_ document: String, _ page: Int?) -> some View {
        Button { onOpen(document, page) } label: {
            Label(InboxSource(document: document, page: page).label, systemImage: "arrow.up.right.square").font(.caption)
        }
        .buttonStyle(.bordered).controlSize(.mini)
    }
}

private struct CardDetail: View {
    let entry: InboxLogic.Entry
    let job: InboxJobFile
    let mediaFolder: URL?
    let onAccept: () -> Void
    let onReject: () -> Void
    let onEdit: () -> Void
    let onOpenSource: (InboxSource) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    RichMathView(
                        content: entry.card.front,
                        mode: .cardHTML,
                        style: .card,
                        mediaFolder: mediaFolder,
                        fontSize: 21,
                        minHeight: 54
                    )
                    Divider()
                    RichMathView(
                        content: entry.card.back,
                        mode: .cardHTML,
                        style: .card,
                        mediaFolder: mediaFolder,
                        fontSize: 18,
                        minHeight: 80
                    )
                    notes.padding(16)
                }
            }
            Divider()
            actions.padding(14).background(Theme.surface)
        }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 8) {
            if entry.duplicate {
                Label("A card with this front is already in the deck.", systemImage: "doc.on.doc").foregroundStyle(Theme.hard)
            }
            ForEach(entry.unclearReadings, id: \.self) { reading in
                Label(reading, systemImage: "questionmark.circle.fill").foregroundStyle(Theme.hard)
            }
            ForEach(entry.card.lint, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.hard)
            }
            if let source = entry.card.source {
                Button { onOpenSource(source) } label: { Label("From \(source.label)", systemImage: "arrow.up.right.square") }
                    .buttonStyle(.bordered)
            }
            if entry.card.lecture != nil || !entry.card.tags.isEmpty {
                Text(metaLine).font(.caption).foregroundStyle(Theme.ink2)
            }
        }
        .font(.callout)
    }

    private var metaLine: String {
        var parts: [String] = []
        if let lecture = entry.card.lecture { parts.append("Lecture \(lecture)") }
        parts.append(contentsOf: entry.card.tags)
        return parts.joined(separator: " · ")
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button(role: .destructive, action: onReject) { Label("Reject", systemImage: "xmark") }
                .buttonStyle(.bordered).keyboardShortcut(.leftArrow, modifiers: [])
            Button(action: onEdit) { Label("Edit", systemImage: "pencil") }
                .buttonStyle(.bordered).keyboardShortcut("e", modifiers: [])
            Spacer()
            Button(action: onAccept) { Label("Accept", systemImage: "checkmark") }
                .buttonStyle(.borderedProminent).keyboardShortcut(.rightArrow, modifiers: [])
        }
        .controlSize(.large)
    }
}

/// Front text for list rows: clean plain-text Unicode math preview (never raw LaTeX backslashes).
enum CardPlainText {
    static func snippet(_ html: String) -> String {
        CardText.plainPreview(html, limit: 160)
    }
}
