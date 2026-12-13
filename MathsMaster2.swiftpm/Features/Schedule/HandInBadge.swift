import SwiftUI

/// Amber capsule linking a supervision to its hand-in: "Hand-in: Tue 17:00 · due in 2d".
/// Turns red when overdue and green (with a tick) when the linked sheet is finished.
struct HandInBadge: View {
    let deadline: Date
    var isDone: Bool = false
    var now: Date = Date()

    private var overdue: Bool { !isDone && deadline < now }

    private var tint: Color {
        if isDone { return Theme.good }
        return overdue ? Theme.again : Theme.hard
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: isDone ? "checkmark.circle.fill" : "tray.and.arrow.up.fill")
            Text(HandInPlanning.label(for: deadline))
            if isDone {
                Text("· done")
            } else {
                Text("· " + HandInPlanning.countdown(to: deadline, now: now))
            }
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tint.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

/// The row shown on the hand-in day itself: "Hand-in due · Groups Supervision". Tapping it opens the supervision.
struct HandInDueRow: View {
    let supervision: ScheduleEvent
    var tint: Color = Theme.hard
    var compact = false
    var onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                Image(systemName: "tray.and.arrow.up.fill")
                    .font(compact ? .callout : .title3)
                    .foregroundStyle(Theme.hard)
                    .frame(width: compact ? 24 : 30, height: compact ? 24 : 30)
                    .background(Theme.hard.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(HandInPlanning.dueTitle(for: supervision))
                        .font(compact ? .subheadline.weight(.semibold) : .headline)
                        .foregroundStyle(Theme.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let deadline = supervision.handInDeadline {
                        Text("Due " + deadline.formatted(.dateTime.hour().minute())
                             + " · supervision " + supervision.start.formatted(.dateTime.weekday(.abbreviated).hour().minute()))
                            .font(.caption)
                            .foregroundStyle(Theme.ink2)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.ink2.opacity(0.6))
            }
            .padding(.horizontal, compact ? 10 : 0)
            .padding(.vertical, compact ? 8 : 2)
            .background {
                if compact {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.hard.opacity(0.10))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(HandInPlanning.dueTitle(for: supervision))
        .accessibilityHint("Opens the supervision")
    }
}
