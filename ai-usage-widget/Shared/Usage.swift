import Foundation

/// The collector (collector/aiusage.py, a LaunchAgent) serves its merged view on
/// loopback. The widget is sandboxed and can't read the keychain or ~/.codex, so
/// this is its only data source.
enum Collector {
    static let url = URL(string: "http://127.0.0.1:8790/usage.json")!
    static let refreshURL = URL(string: "http://127.0.0.1:8790/refresh")!
}

struct UsageFile: Codable {
    let host: String?
    let updated_at: Double?
    let accounts: [String: AccountRecord]
}

struct AccountRecord: Codable {
    let key: String
    let provider: String
    let email: String?
    let plan: String?
    let host: String?
    let fetched_at: Double?
    let error: String?
    let label: String?
    let windows: [LimitWindow]?
    let history: [String: [[Double]]]?
    let credits: Double?
}

struct LimitWindow: Codable, Identifiable {
    var id: String { label }
    let label: String
    let pct: Double
    let resets_at: Double?
}

enum FetchError: LocalizedError {
    case collectorDown
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .collectorDown: return "Collector not running. Run install.sh"
        case .http(let c):   return "Collector returned \(c)"
        }
    }
}

// MARK: - Snapshot

struct Account: Identifiable {
    let id: String
    let provider: String
    let name: String
    let plan: String
    let viaHost: String?
    let fetchedAt: Date?
    let error: String?
    let windows: [LimitWindow]
    let history: [String: [Double]]
    var credits: Int? = nil  // Codex credit balance, when the account has credits

    var providerLabel: String { provider == "claude" ? "Claude" : provider == "gemini" ? "Gemini" : "Codex" }
}

struct Snapshot {
    let accounts: [Account]
    let fetchedAt: Date
}

enum Usage {
    static func fetch() async throws -> Snapshot {
        var req = URLRequest(url: Collector.url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 8
        let data: Data, resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            throw FetchError.collectorDown
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw FetchError.http(code) }
        let file = try JSONDecoder().decode(UsageFile.self, from: data)
        let accounts = file.accounts.values.map { r -> Account in
            let label = (r.label?.isEmpty == false) ? r.label! : (r.email ?? r.key)
            return Account(
                id: r.key, provider: r.provider, name: label, plan: prettyPlan(r.plan ?? ""),
                viaHost: (r.host != nil && r.host != file.host) ? r.host : nil,
                fetchedAt: r.fetched_at.map { Date(timeIntervalSince1970: $0) },
                error: r.error, windows: r.windows ?? [],
                history: (r.history ?? [:]).mapValues { $0.compactMap { $0.count > 1 ? $0[1] : nil } },
                credits: r.credits.map { Int($0.rounded()) })
        }
        .sorted { ($0.provider, $0.name) < ($1.provider, $1.name) }
        return Snapshot(accounts: accounts, fetchedAt: Date())
    }

    /// "default_claude_max_20x" / "Max 20x" / "pro" → "Max 20x" / "Pro"
    static func prettyPlan(_ raw: String) -> String {
        let s = raw.replacingOccurrences(of: "default_claude_", with: "")
            .replacingOccurrences(of: "_", with: " ")
        return s.prefix(1).uppercased() + s.dropFirst()
    }
}

/// "2d 9h", "4h 12m", "38m"
func shortDuration(_ secs: Double) -> String {
    let s = Int(max(0, secs))
    let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    if d > 0 { return "\(d)d \(h)h" }
    if h > 0 { return "\(h)h \(m)m" }
    return "\(m)m"
}

/// "8h ago", "2d ago", "<1m ago": the largest unit only, so it fits a countdown's slot on small.
func agoDuration(_ secs: Double) -> String {
    let s = Int(max(0, secs))
    if s < 60 { return "<1m ago" }
    let d = s / 86400, h = s / 3600, m = s / 60
    return d > 0 ? "\(d)d ago" : h > 0 ? "\(h)h ago" : "\(m)m ago"
}
