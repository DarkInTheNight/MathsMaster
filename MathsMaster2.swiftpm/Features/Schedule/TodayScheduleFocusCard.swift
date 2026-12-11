import SwiftUI

/// Compact, high-signal card shown on `TodayView` whenever the user has upcoming
/// supervisions (within 7 days) or exams (within 60 days).
struct TodayScheduleFocusCard: View {
    @Environment(LibraryStore.self) private var library
    @Environment(CardStore.self) private var cardStore
    @Environment(ScheduleStore.self) private var scheduleStore
    @Environment(\.openRoute) private var openRoute

    @Binding var selection: SidebarItem?

    var body: some View {
        let plan = scheduleStore.studyPlan(library: library, cardStore: cardStore)
        if plan.hasTodayHighlight {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Upcoming Schedule & Focus").font(.title2.bold())
                    Spacer()
                    Button {
                        selection = .planner
                    } label: {
                        Label("Planner", systemImage: "calendar")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Panel {
                    VStack(alignment: .leading, spacing: 14) {
                        let supos = Array(plan.soonSupervisions.prefix(2))
                        let exams = Array(plan.soonExams.prefix(2))

                        ForEach(Array(supos.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { Divider() }
                            supervisionRow(item)
                        }

                        if !supos.isEmpty && !exams.isEmpty {
                            Divider()
                        }

                        ForEach(Array(exams.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { Divider() }
                            examRow(item)
                        }
                    }
                }
            }
        }
    }

    private func supervisionRow(_ item: SupervisionPlanItem) -> some View {
        let color = item.course?.colour.color ?? Theme.easy
        return Button {
            if let course = item.course {
                selection = .course(course.id)
            } else {
                selection = .planner
            }
        } label: {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 2.5)
                    .fill(color)
                    .frame(width: 5, height: 44)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(item.event.title)
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                        Text(daysBadge(item.daysUntil))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(color)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(color.opacity(0.14), in: Capsule())
                    }
                    Text(item.targetSummary)
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink2)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(Theme.ink2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func examRow(_ item: ExamCountdownItem) -> some View {
        let color = item.course?.colour.color ?? Theme.again
        return HStack(spacing: 14) {
            Button {
                if let course = item.course {
                    selection = .course(course.id)
                } else {
                    selection = .planner
                }
            } label: {
                HStack(spacing: 14) {
                    VStack(spacing: 0) {
                        Text("\(item.daysUntil)d")
                            .font(.callout.bold())
                            .monospacedDigit()
                            .foregroundStyle(color)
                    }
                    .frame(width: 44, height: 40)
                    .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.event.title)
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                        Text(item.focusSuggestion)
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink2)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let course = item.course, item.totalCards > 0 {
                Button("Review") {
                    openRoute(.review(.course(course.id)))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else {
                Image(systemName: "chevron.right")
                    .foregroundStyle(Theme.ink2)
            }
        }
    }

    private func daysBadge(_ days: Int) -> String {
        switch days {
        case 0: return "Today"
        case 1: return "Tomorrow"
        default: return "In \(days)d"
        }
    }
}
