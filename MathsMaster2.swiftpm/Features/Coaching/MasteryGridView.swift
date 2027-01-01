import SwiftUI

/// Mastery Grid tab inside AI Coaching (#8): shows all attempted Example Sheet & Past Paper
/// questions across courses with status, α/β self-grade, time/attempts, and mastery trend over time.
struct MasteryGridView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.openRoute) private var openRoute

    var selectedCourseID: UUID?

    private let gridColumns = [
        GridItem(.adaptive(minimum: 168, maximum: 240), spacing: 12)
    ]

    private var snapshot: MasteryGridSnapshot {
        let orderedCourses = library.activeCourses
        let coursesByID = Dictionary(safePairs: orderedCourses.map { ($0.id, $0) })
        let courseRank = Dictionary(safePairs: orderedCourses.enumerated().map { ($0.element.id, $0.offset) })
        let inputs: [MasteryDocumentInput] = library.allDocuments.compactMap { doc in
            guard doc.kind.isQuestionDocument,
                  let course = coursesByID[doc.courseID] else { return nil }
            return MasteryDocumentInput(
                documentID: doc.id,
                courseID: doc.courseID,
                courseName: course.name,
                kind: doc.kind,
                title: doc.title,
                updatedAt: doc.updatedAt,
                sheet: doc.sheet,
                pastPaperMeta: doc.pastPaperMeta
            )
        }
        return MasteryGridBuilder.build(documents: inputs, courseFilter: selectedCourseID, courseRank: courseRank)
    }

    var body: some View {
        let data = snapshot
        VStack(alignment: .leading, spacing: 20) {
            if data.allItems.isEmpty {
                Panel {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("No attempted sheet or past-paper questions yet", systemImage: "square.grid.3x3")
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                        Text("As you work through Example Sheets and Past Papers—marking questions Done, Attempted, Stuck, or grading them α / β—they appear here automatically with your mastery trend over time.")
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink2)
                    }
                }
            } else {
                summaryBanner(data)
                if data.trend.count >= 2 {
                    trendPanel(data.trend)
                }
                ForEach(data.groups) { group in
                    courseSection(group)
                }
            }
        }
    }

    private func summaryBanner(_ data: MasteryGridSnapshot) -> some View {
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("MASTERY OVERVIEW")
                        .font(.caption.weight(.bold))
                        .tracking(1)
                        .foregroundStyle(Theme.accent)
                    Spacer()
                    let pct = Int((data.overallMastery * 100).rounded())
                    Text("\(pct)% overall mastery")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(masteryColor(data.overallMastery))
                        .monospacedDigit()
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 12)], spacing: 12) {
                    metricTile(title: "Attempted", value: "\(data.totalQuestions)", tint: Theme.accent)
                    metricTile(title: "α Alpha", value: "\(data.alphaCount)", tint: TriposGrade.alpha.tint)
                    metricTile(title: "β Beta", value: "\(data.betaCount)", tint: TriposGrade.beta.tint)
                    metricTile(title: "Done", value: "\(data.doneCount)", tint: Theme.good)
                    metricTile(title: "Stuck", value: "\(data.stuckCount)", tint: Theme.again)
                    if let dur = PastPaperMeta.formatCompactDuration(data.totalElapsedSeconds) {
                        metricTile(title: "Timed", value: dur, tint: Theme.ink)
                    }
                }
            }
        }
    }

    private func metricTile(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value)
                .font(.title2.bold())
                .monospacedDigit()
                .foregroundStyle(tint)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.ink2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func trendPanel(_ points: [MasteryTrendPoint]) -> some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("MASTERY TREND OVER TIME")
                        .font(.caption.weight(.bold))
                        .tracking(1)
                        .foregroundStyle(Theme.accent)
                    Spacer()
                    Text("Weekly average score")
                        .font(.caption)
                        .foregroundStyle(Theme.ink2)
                }
                HStack(alignment: .bottom, spacing: 12) {
                    ForEach(points) { pt in
                        VStack(spacing: 6) {
                            Text("\(Int((pt.averageMastery * 100).rounded()))%")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(Theme.ink2)
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(masteryColor(pt.averageMastery))
                                .frame(height: max(12, CGFloat(pt.averageMastery) * 84))
                            Text(pt.label)
                                .font(.caption2)
                                .foregroundStyle(Theme.ink2)
                                .lineLimit(1)
                            Text("\(pt.questionCount) Q")
                                .font(.caption2)
                                .foregroundStyle(Theme.ink2.opacity(0.8))
                                .monospacedDigit()
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .frame(height: 142, alignment: .bottom)
            }
        }
    }

    private func courseSection(_ group: MasteryCourseGroup) -> some View {
        let course = library.manifest.course(group.courseID)
        let colour = course?.colour.color ?? Theme.accent
        let pct = Int((group.averageMastery * 100).rounded())

        return Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Circle().fill(colour).frame(width: 11, height: 11)
                    Text(group.courseName).font(.headline)
                    Spacer()
                    HStack(spacing: 8) {
                        if group.alphaCount > 0 {
                            chip("\(group.alphaCount)α", tint: TriposGrade.alpha.tint)
                        }
                        if group.betaCount > 0 {
                            chip("\(group.betaCount)β", tint: TriposGrade.beta.tint)
                        }
                        if group.stuckCount > 0 {
                            chip("\(group.stuckCount) stuck", tint: Theme.again)
                        }
                        Text("\(pct)%")
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()
                            .foregroundStyle(masteryColor(group.averageMastery))
                    }
                }

                LazyVGrid(columns: gridColumns, spacing: 10) {
                    ForEach(group.items) { item in
                        questionCell(item)
                    }
                }
            }
        }
    }

    private func questionCell(_ item: MasteryQuestionItem) -> some View {
        let tint = cellTint(for: item)
        return Button {
            if let doc = library.document(item.documentID) {
                openRoute(.documentQuestion(doc, item.questionNumber))
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(item.questionLabel)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Theme.ink)
                    Spacer()
                    if let grade = item.grade {
                        Text(grade.shortLabel)
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .foregroundStyle(.white)
                            .background(grade.tint, in: Capsule())
                    } else {
                        Text(statusLabel(item.status))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .foregroundStyle(tint)
                            .background(tint.opacity(0.14), in: Capsule())
                    }
                }

                Text(item.badgeText ?? item.documentTitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text(item.documentKind == .pastPaper ? "Past Paper" : "Sheet")
                        .font(.caption2)
                        .foregroundStyle(Theme.ink2)
                    Spacer()
                    if let dur = PastPaperMeta.formatCompactDuration(item.elapsedSeconds) {
                        Label(dur, systemImage: "timer")
                            .font(.caption2)
                            .foregroundStyle(Theme.ink2)
                            .monospacedDigit()
                    } else {
                        Text("\(item.attempts) pass\(item.attempts == 1 ? "" : "es")")
                            .font(.caption2)
                            .foregroundStyle(Theme.ink2)
                    }
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(tint.opacity(0.32), lineWidth: 1.2)
            )
        }
        .buttonStyle(.plain)
    }

    private func chip(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption.weight(.bold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(tint)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private func cellTint(for item: MasteryQuestionItem) -> Color {
        if let grade = item.grade { return grade.tint }
        switch item.status {
        case .done: return Theme.good
        case .attempted: return Theme.easy
        case .stuck: return Theme.again
        case .notStarted: return Theme.ink2
        }
    }

    private func statusLabel(_ status: QuestionStatus) -> String {
        switch status {
        case .done: return "Done"
        case .attempted: return "Attempted"
        case .stuck: return "Stuck"
        case .notStarted: return "New"
        }
    }

    private func masteryColor(_ score: Double) -> Color {
        if score >= 0.8 { return Theme.good }
        if score >= 0.55 { return Theme.hard }
        return Theme.again
    }
}
