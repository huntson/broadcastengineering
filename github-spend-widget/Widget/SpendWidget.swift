import WidgetKit
import SwiftUI

struct Entry: TimelineEntry {
    let date: Date
    let snapshot: Snapshot?
    let message: String?
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry {
        Entry(date: Date(), snapshot: nil, message: "Loading")
    }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        Task { completion(await load()) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        Task {
            let entry = await load()
            // Ask for hourly; WidgetKit decides when it actually runs.
            let next = Calendar.current.date(byAdding: .hour, value: 1, to: Date()) ?? Date()
            completion(Timeline(entries: [entry], policy: .after(next)))
        }
    }

    private func load() async -> Entry {
        do {
            let back = MonthSelection.load()
            // Offline: the last numbers saved for this month, not the network error.
            return Entry(date: Date(), snapshot: try await Billing.fetchOrSaved(monthsAgo: back), message: nil)
        } catch {
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return Entry(date: Date(), snapshot: nil, message: msg)
        }
    }
}

struct SpendWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: Entry

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                switch family {
                case .systemSmall: SmallSpend(snap: snap)
                case .systemLarge: LargeSpend(snap: snap)
                default:           MediumSpend(snap: snap)
                }
            } else {
                Message(text: entry.message ?? "No data")
            }
        }
        .containerBackground(Palette.ink, for: .widget)
    }
}

struct SpendWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "GitHubSpendWidget", provider: Provider()) { entry in
            SpendWidgetView(entry: entry)
        }
        .configurationDisplayName("GitHub Spend")
        .description("Usage-based GitHub charges for the current month.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

@main
struct SpendWidgetBundle: WidgetBundle {
    var body: some Widget { SpendWidget() }
}
