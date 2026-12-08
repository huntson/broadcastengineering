import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Configuration: all accounts, or one picked from the collector's list

struct AccountEntity: AppEntity {
    let id: String
    let name: String

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Account"
    static var defaultQuery = AccountQuery()
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct AccountQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [AccountEntity] {
        let known = (try? await suggestedEntities()) ?? []
        return identifiers.map { id in known.first { $0.id == id } ?? AccountEntity(id: id, name: id) }
    }

    func suggestedEntities() async throws -> [AccountEntity] {
        try await Usage.fetch().accounts.map {
            AccountEntity(id: $0.id, name: "\($0.providerLabel): \($0.name)")
        }
    }
}

struct PickAccount: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "Account"
    static var description = IntentDescription("Show every account, or just one.")

    @Parameter(title: "Account", description: "Leave empty to show every account.")
    var account: AccountEntity?
}

// MARK: - Timeline

struct Entry: TimelineEntry {
    let date: Date
    let snapshot: Snapshot?
    let message: String?
    let accountID: String?
}

struct Provider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> Entry {
        Entry(date: Date(), snapshot: nil, message: "Loading", accountID: nil)
    }

    func snapshot(for config: PickAccount, in context: Context) async -> Entry {
        await load(config, at: Date())
    }

    func timeline(for config: PickAccount, in context: Context) async -> Timeline<Entry> {
        let first = await load(config, at: Date())
        if first.snapshot == nil {
            // Collector down or restarting: show the error once and retry in a minute.
            return Timeline(entries: [first], policy: .after(first.date.addingTimeInterval(60)))
        }
        // Two entries: now, and 15 min on, when every reading here has turned OLD, so the
        // tag still appears if no reload comes. A fresh fetch is requested after 5 minutes;
        // WidgetKit decides when (~5 min 20 s here). Keep this short: each entry is rendered
        // twice, and on a busy Mac one render took up to 20 s. The old 2-hour timeline (24
        // entries) ran past WidgetKit's 45 s limit, macOS stopped reloading for an hour, and
        // its later entries marked signed-in accounts OLD (2026-11-28).
        let stale = Entry(date: first.date.addingTimeInterval(901), snapshot: first.snapshot,
                          message: first.message, accountID: first.accountID)
        return Timeline(entries: [first, stale], policy: .after(first.date.addingTimeInterval(300)))
    }

    private func load(_ config: PickAccount, at date: Date) async -> Entry {
        do {
            return Entry(date: date, snapshot: try await Usage.fetch(), message: nil,
                         accountID: config.account?.id)
        } catch {
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return Entry(date: date, snapshot: nil, message: msg, accountID: config.account?.id)
        }
    }
}

// MARK: - Views

struct UsageWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetContentMargins) private var margins
    let entry: Entry

    private var familyName: String {
        switch family {
        case .systemSmall: return "small"
        case .systemLarge: return "large"
        default:           return "medium"
        }
    }

    private var metrics: Metrics {
        switch family {
        case .systemSmall: return .small
        case .systemLarge: return .large
        default:           return .medium
        }
    }

    var body: some View {
        Group {
            if let snap = entry.snapshot {
                let picked = entry.accountID.flatMap { id in snap.accounts.filter { $0.id == id } }
                if let picked, picked.isEmpty {
                    Message(text: "Account not found. Edit the widget to pick another.")
                } else {
                    UsageBoard(accounts: picked ?? snap.accounts, now: entry.date, m: metrics,
                               title: picked == nil ? "AI USAGE" : picked![0].providerLabel.uppercased(),
                               page: picked == nil ? PageSelection.load(familyName) : 0,
                               family: familyName)
                }
            } else {
                Message(text: entry.message ?? "No data")
            }
        }
        // Small keeps a 10 pt margin instead of the system's ~16 so two full accounts fit.
        .padding(family == .systemSmall ? EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10) : margins)
        .containerBackground(Palette.ink, for: .widget)
        .widgetURL(settingsURL)
    }
}

struct UsageWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "AIUsageWidget", intent: PickAccount.self, provider: Provider()) { entry in
            UsageWidgetView(entry: entry)
        }
        .configurationDisplayName("AI Usage")
        .description("Claude, Codex and Gemini plan usage for every account.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

@main
struct UsageWidgetBundle: WidgetBundle {
    var body: some Widget { UsageWidget() }
}
