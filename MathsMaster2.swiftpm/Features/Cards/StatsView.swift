import SwiftUI
import Charts

struct StatsView: View {
    @Environment(CardStore.self) private var store
    @State private var snapshot: Stats.Snapshot?

    var body: some View {
        Group {
            if let snapshot {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        HStack(spacing: 16) {
                            stat("Streak", "\(snapshot.streak) days")
                            stat("Reviews (30 d)", "\(snapshot.total30Days)")
                            stat("Time (30 d)", String(format: "%.0f min", snapshot.minutes30Days))
                            stat("Cards", "\(snapshot.cardCount)")
                            stat("Retention (30 d)", snapshot.retentionText)
                        }
                        chart("Reviews per day", snapshot.perDay, Theme.accent)
                        chart("Due forecast (next 30 days)", snapshot.forecast, Theme.easy)
                        Panel {
                            VStack(alignment: .leading) {
                                Text("Maturity").font(.headline)
                                Chart(snapshot.maturity, id: \.label) {
                                    BarMark(x: .value("State", $0.label), y: .value("Cards", $0.count))
                                        .foregroundStyle(Theme.good)
                                }
                                .frame(height: 180)
                            }
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: 1100, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ProgressView("Calculating statistics…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.background)
        .navigationTitle("Statistics")
        .task(id: store.entries.count ^ (store.cards.count << 16)) {
            await store.ensureReviewsLoaded()
            let cards = store.cards
            let states = store.states
            let entries = store.entries
            let effectiveReviews = store.effectiveReviews
            let baseParameters = FSRSParameters(desiredRetention: store.desiredRetention)
            let deckParameters = store.allDeckParameters()
            let now = Date()
            let calendar = Calendar.current
            let computed = await Task.detached(priority: .userInitiated) {
                Stats.computeSnapshot(
                    cards: cards,
                    states: states,
                    entries: entries,
                    effectiveReviews: effectiveReviews,
                    baseParameters: baseParameters,
                    deckParameters: deckParameters,
                    now: now,
                    calendar: calendar
                )
            }.value
            guard !Task.isCancelled else { return }
            snapshot = computed
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        Panel {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.caption).foregroundStyle(Theme.ink2)
                Text(value).font(.title2.bold().monospacedDigit())
            }
        }
    }

    private func chart(_ title: String, _ data: [Stats.DayCount], _ colour: Color) -> some View {
        Panel {
            VStack(alignment: .leading) {
                Text(title).font(.headline)
                Chart(data) {
                    BarMark(x: .value("Day", $0.id, unit: .day), y: .value("Cards", $0.count))
                        .foregroundStyle(colour)
                }
                .frame(height: 180)
            }
        }
    }
}
