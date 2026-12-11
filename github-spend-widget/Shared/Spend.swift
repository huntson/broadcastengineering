import Foundation
import os

enum AppGroup {
    /// "<team ID>.<bundle ID prefix>.githubspend". Config.xcconfig builds it from the values
    /// in Local.xcconfig and writes it into both Info.plists and both entitlements files.
    static let id: String = {
        let v = Bundle.main.object(forInfoDictionaryKey: "GitHubSpendAppGroup") as? String ?? ""
        guard !v.isEmpty, !v.hasPrefix("."), !v.contains("$(") else {
            preconditionFailure("GitHubSpendAppGroup is missing from Info.plist: set DEVELOPMENT_TEAM in Local.xcconfig and rebuild")
        }
        return v
    }()

    /// Unified-log subsystem: the app group without its team ID, e.g. "com.example.githubspend".
    static var logSubsystem: String { String(id.drop(while: { $0 != "." }).dropFirst()) }

    static var container: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
            ?? FileManager.default.temporaryDirectory
    }
    static var settingsURL: URL { container.appendingPathComponent("settings.json") }
}

struct Settings: Codable {
    var account: String
    var token: String

    static func load() -> Settings? {
        guard let d = try? Data(contentsOf: AppGroup.settingsURL) else { return nil }
        return try? JSONDecoder().decode(Settings.self, from: d)
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(self).write(to: AppGroup.settingsURL, options: .atomic)
    }
}

// MARK: - API

struct UsageResponse: Decodable { let usageItems: [UsageItem]? }

struct UsageItem: Decodable {
    let date: String?
    let product: String?
    let sku: String?
    let grossAmount: Double?
    let discountAmount: Double?
    let netAmount: Double?
    let repositoryName: String?
}

enum FetchError: LocalizedError {
    case notConfigured
    case unreachable(Error)     // no answer from GitHub at all: offline, DNS, timeout
    case forbidden
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Open GitHub Spend to add your token"
        case .unreachable(let e): return (e as? LocalizedError)?.errorDescription ?? e.localizedDescription
        case .forbidden:     return "Token needs Plan: read"
        case .http(let c):   return "GitHub returned \(c)"
        }
    }
}

// MARK: - Snapshot

struct ProductLine: Identifiable, Codable {
    var id: String { name }
    let name: String
    let amount: Double
}

struct Snapshot: Codable {
    let total: Double            // net — what you actually owe
    let products: [ProductLine]
    let monthLabel: String
    let monthsAgo: Int
    let fetchedAt: Date
}

// MARK: - Month

/// The calendar month `monthsAgo` back from `now`, and the widget's label for it:
/// "OCTOBER" in the current year, "DEC 2025" before it.
struct BillingMonth {
    let year: Int
    let month: Int
    let label: String

    init(monthsAgo: Int, now: Date = Date()) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let target = cal.date(byAdding: .month, value: -monthsAgo, to: now) ?? now
        year = cal.component(.year, from: target)
        month = cal.component(.month, from: target)

        let mf = DateFormatter()
        // Year only matters once you have scrolled out of the current one.
        mf.dateFormat = year == cal.component(.year, from: now) ? "MMMM" : "MMM yyyy"
        label = mf.string(from: target).uppercased()
    }
}

// MARK: - Saved snapshots

/// The last numbers fetched for each month, one file per month in the app group,
/// so the widget can keep showing them while GitHub can't be reached.
enum SavedSnapshots {
    private static var folder: URL {
        AppGroup.container.appendingPathComponent("Snapshots", isDirectory: true)
    }

    private static func url(for m: BillingMonth) -> URL {
        folder.appendingPathComponent(String(format: "%04d-%02d.json", m.year, m.month))
    }

    static func save(_ snap: Snapshot, for m: BillingMonth) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(snap).write(to: url(for: m), options: .atomic)
    }

    static func load(for m: BillingMonth) -> Snapshot? {
        guard let d = try? Data(contentsOf: url(for: m)) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: d)
    }
}

// MARK: - Fetch

enum Billing {
    private static let log = Logger(subsystem: AppGroup.logSubsystem, category: "billing")

    /// Like `fetch`, but when GitHub can't be reached at all (offline, DNS, timeout)
    /// it returns the last numbers saved for that month instead of throwing.
    /// Anything GitHub does answer, such as a rejected token, is still thrown.
    static func fetchOrSaved(monthsAgo: Int = 0) async throws -> Snapshot {
        do {
            return try await fetch(monthsAgo: monthsAgo)
        } catch FetchError.unreachable(let cause) {
            let m = BillingMonth(monthsAgo: monthsAgo)
            let why = "\((cause as NSError).domain) \((cause as NSError).code)"
            guard let saved = SavedSnapshots.load(for: m) else {
                log.notice("GitHub unreachable (\(why, privacy: .public)); nothing saved for \(m.label, privacy: .public)")
                throw FetchError.unreachable(cause)
            }
            log.notice("GitHub unreachable (\(why, privacy: .public)); showing \(m.label, privacy: .public) as saved at \(saved.fetchedAt.formatted(date: .abbreviated, time: .standard), privacy: .public)")
            // Label and chevrons follow today's date, not the day it was saved.
            return Snapshot(total: saved.total, products: saved.products, monthLabel: m.label,
                            monthsAgo: monthsAgo, fetchedAt: saved.fetchedAt)
        }
    }

    static func fetch(monthsAgo: Int = 0) async throws -> Snapshot {
        guard let s = Settings.load(), !s.account.isEmpty, !s.token.isEmpty else {
            throw FetchError.notConfigured
        }

        let now = Date()
        let m = BillingMonth(monthsAgo: monthsAgo, now: now)

        var comps = URLComponents(string:
            "https://api.github.com/users/\(s.account)/settings/billing/usage")!
        comps.queryItems = [
            .init(name: "year", value: String(m.year)),
            .init(name: "month", value: String(m.month)),
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(s.token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("github-spend-widget", forHTTPHeaderField: "User-Agent")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 30

        let answer: (Data, URLResponse)
        do {
            answer = try await URLSession.shared.data(for: req)
        } catch {
            throw FetchError.unreachable(error)
        }
        let (data, resp) = answer
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        // GitHub answers 404, not 403, when the token lacks billing access.
        if code == 403 || code == 404 { throw FetchError.forbidden }
        guard code == 200 else { throw FetchError.http(code) }

        let items = (try JSONDecoder().decode(UsageResponse.self, from: data)).usageItems ?? []

        var byProduct: [String: Double] = [:]
        for i in items {
            let net = i.netAmount ?? 0
            guard net != 0 else { continue }
            byProduct[prettify(i.product ?? "Other"), default: 0] += net
        }
        let products = byProduct
            .map { ProductLine(name: $0.key, amount: $0.value) }
            .sorted { $0.amount > $1.amount }

        let snap = Snapshot(total: byProduct.values.reduce(0, +), products: products,
                            monthLabel: m.label, monthsAgo: monthsAgo, fetchedAt: now)
        do {
            try SavedSnapshots.save(snap, for: m)
            log.notice("Saved \(m.label, privacy: .public)")
        } catch {
            log.error("Couldn't save \(m.label, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        return snap
    }

    /// GitHub returns products as lowercase slugs: "actions", "git_lfs", "copilot".
    private static func prettify(_ raw: String) -> String {
        if raw == "git_lfs" { return "Git LFS" }
        return raw.replacingOccurrences(of: "_", with: " ")
            .split(separator: " ")
            .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
            .joined(separator: " ")
    }
}
