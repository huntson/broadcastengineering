import SwiftUI
import AppIntents

enum Palette {
    static let paper = Color(red: 0.910, green: 0.929, blue: 0.949)
    static let muted = Color(red: 0.486, green: 0.545, blue: 0.620)
    static let coral = Color(red: 1.000, green: 0.420, blue: 0.353)
    static let amber = Color(red: 0.980, green: 0.741, blue: 0.290)
    static let mint  = Color(red: 0.365, green: 0.800, blue: 0.557)
    static let ink   = Color(red: 0.055, green: 0.071, blue: 0.098)
    static let rule  = Color(red: 0.910, green: 0.929, blue: 0.949).opacity(0.13)
    static let claude = Color(red: 0.851, green: 0.467, blue: 0.341)
    static let codex  = Color(red: 0.698, green: 0.580, blue: 0.980)
    static let gemini = Color(red: 0.349, green: 0.620, blue: 0.980)
    static let remote = Color(red: 0.451, green: 0.620, blue: 0.980)

    static func provider(_ p: String?) -> Color { p == "claude" ? claude : p == "gemini" ? gemini : codex }

    static func level(_ pct: Double) -> Color { pct >= 93 ? coral : pct >= 80 ? amber : mint }
}

/// Layout sizes per widget family.
struct Metrics {
    var name: CGFloat = 11
    var row: CGFloat = 10
    var labelWidth: CGFloat = 70
    var showReset = true
    var showSpark = false
    var showPlan = true
    var showNextReset = false  // a line with the weekly reset, where rows have no countdown
    var lines = 7          // rows that fit: one per account header, window, reset line, or error
    var perPage: Int? = nil  // fixed accounts per page; nil packs in as many as `lines` allows
    var stacked = false      // small: the name gets its own line and is never cut; plan, host
                             // and credits go on a line under the rows
    var keepOldSlot = false  // set per page when any reading on it is old (see AccountList)
    var gap: CGFloat = 3     // between an account's lines (small)
    var dividerPad: CGFloat = 5
    var topPad: CGFloat = 6

    static let small  = Metrics(name: 10, row: 9, labelWidth: 24, showPlan: false, perPage: 2, stacked: true,
                                gap: 1, dividerPad: 4, topPad: 5)
    static let medium = Metrics(lines: 7)
    static let large  = Metrics(name: 12, row: 11, labelWidth: 80, showSpark: true, lines: 18)

    /// One step smaller, for a small page whose two accounts don't fit at full size.
    var tighter: Metrics {
        var t = self
        t.name -= 1; t.row -= 1; t.labelWidth -= 2
        t.gap = 0; t.dividerPad -= 1; t.topPad -= 1
        return t
    }
}

struct Eyebrow: View {
    let left: String
    var right: String = ""
    var body: some View {
        HStack(spacing: 0) {
            Text(left)
            if !right.isEmpty { Spacer(minLength: 6); Text(right) }
        }
        .font(.system(size: 9, weight: .semibold))
        .tracking(1.3)
        .foregroundStyle(Palette.muted)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }
}

struct Sparkline: View {
    let values: [Double]
    var body: some View {
        GeometryReader { g in
            Path { p in
                guard values.count > 1 else {
                    p.move(to: CGPoint(x: 0, y: g.size.height))
                    p.addLine(to: CGPoint(x: g.size.width, y: g.size.height))
                    return
                }
                for (i, v) in values.enumerated() {
                    let pt = CGPoint(x: g.size.width * CGFloat(i) / CGFloat(values.count - 1),
                                     y: g.size.height * (1 - CGFloat(min(max(v, 0), 100)) / 100))
                    i == 0 ? p.move(to: pt) : p.addLine(to: pt)
                }
            }
            .stroke(Palette.paper.opacity(values.count > 1 ? 0.55 : 0.18), lineWidth: 1.2)
        }
        .frame(width: 40, height: 12)
    }
}

struct WindowRow: View {
    let w: LimitWindow
    let history: [Double]
    let now: Date
    let m: Metrics
    var old = false  // the reading is over 15 min old: an OLD tag follows the reset time (not on small)

    /// Narrow layouts drop the "Week · " prefix from per-model limits.
    private var label: String {
        m.labelWidth < 50 && w.label.hasPrefix("Week · ") ? String(w.label.dropFirst(7)) : w.label
    }

    /// The reported reset, always shown: time left, or how long ago it passed when the
    /// reading predates it.
    private var countdown: String {
        guard let at = w.resets_at else { return "" }
        let left = at - now.timeIntervalSince1970
        if left <= 0 { return agoDuration(-left) }
        return left < 60 ? "<1m" : shortDuration(left)
    }

    var body: some View {
        HStack(spacing: m.stacked ? 4 : 7) {
            Text(label)
                .foregroundStyle(Palette.paper.opacity(0.7))
                .frame(width: m.labelWidth, alignment: .leading)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.rule)
                    Capsule().fill(Palette.level(w.pct))
                        .frame(width: max(3, g.size.width * CGFloat(min(w.pct, 100)) / 100))
                }
            }
            .frame(height: 5)
            Text("\(Int(w.pct.rounded()))%")
                .font(.system(size: m.row, weight: .medium, design: .monospaced))
                .foregroundStyle(Palette.paper)
                .frame(width: m.row * (m.stacked ? 2.6 : 3.3), alignment: .trailing)
            if m.showReset {
                Text(countdown)
                    .font(.system(size: m.row - 1, design: .monospaced))
                    .foregroundStyle(Palette.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(width: m.row * (m.stacked ? 3.9 : 4.4), alignment: .trailing)
            }
            // Small has no room here; its tag goes under the reset time, on the meta line. Fresh
            // rows on a page with an old one keep the slot, empty, so the columns line up.
            if !m.stacked && (old || m.keepOldSlot) {
                OldTag(size: m.row - 2).opacity(old ? 1 : 0)
            }
            if m.showSpark { Sparkline(values: history) }
        }
        .font(.system(size: m.row))
        .frame(height: m.row + (m.stacked ? 3 : 5))
    }
}

/// Marks a reading over 15 min old. A tag, not plain text: "4h 19m old" would read as the age.
struct OldTag: View {
    let size: CGFloat
    var body: some View {
        Text("OLD")
            .font(.system(size: size, weight: .bold))
            .tracking(0.4)
            .foregroundStyle(Palette.amber)
            .padding(.horizontal, 3)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 3).fill(Palette.amber.opacity(0.18)))
            .lineLimit(1)
            .fixedSize()
    }
}

struct AccountBlock: View {
    let a: Account
    let now: Date
    let m: Metrics

    /// Over 15 min since the collector last read this account. Marked by an OLD tag beside the
    /// reset times (under them on small); the age itself isn't shown.
    static func readingIsOld(_ a: Account, _ now: Date) -> Bool {
        a.fetchedAt.map { now.timeIntervalSince($0) > 900 } ?? false
    }
    private var isOld: Bool { Self.readingIsOld(a, now) }

    /// The weekly reset, if still ahead; a passed one stays until the collector's next reading.
    static func nextReset(_ a: Account, _ now: Date) -> LimitWindow? {
        a.windows.first { $0.label == "Week" && ($0.resets_at ?? 0) > now.timeIntervalSince1970 }
    }

    var body: some View {
        if m.stacked { stacked } else { regular }
    }

    /// Small: badge + full name, the rows, plan · host · credits, then any error.
    private var stacked: some View {
        VStack(alignment: .leading, spacing: m.gap) {
            HStack(spacing: 4) {
                ProviderBadge(provider: a.provider, compact: true, size: m.row - 2)
                Text(a.name)
                    .font(.system(size: m.name, weight: .semibold))
                    .foregroundStyle(Palette.paper)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)  // shrinks to fit instead of cutting the name
            }
            .frame(height: m.name + 3)
            ForEach(a.windows) { w in
                WindowRow(w: w, history: a.history[w.label] ?? [], now: now, m: m, old: isOld)
            }
            if meta != nil || isOld {
                HStack(alignment: .top, spacing: 4) {
                    if let meta {
                        meta
                            .font(.system(size: m.row - 1))
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                    }
                    Spacer(minLength: 0)
                    if isOld { OldTag(size: m.row - 2) }  // right under the reset times
                }
            }
            if let e = a.error {
                Text(Self.compactError(e))
                    .font(.system(size: m.row - 1))
                    .foregroundStyle(Palette.coral)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
            }
        }
    }

    /// "Max 20x · ⌁ studio-mini · 15,529 credits"; nil when there's nothing to say.
    private var meta: Text? {
        var parts: [Text] = []
        if !a.plan.isEmpty { parts.append(Text(a.plan).foregroundStyle(Palette.muted)) }
        if let via = a.viaHost {
            parts.append(Text("\(Image(systemName: "network")) \(via)").foregroundStyle(Palette.remote))
        }
        if let c = a.credits { parts.append(Text("\(c.formatted()) credits").foregroundStyle(Palette.muted)) }
        guard let first = parts.first else { return nil }
        return parts.dropFirst().reduce(first) { $0 + Text(" · ").foregroundStyle(Palette.muted) + $1 }
    }

    /// The collector's revoked message in fewer words, so it fits one line on small.
    static func compactError(_ e: String) -> String {
        e.hasPrefix("login revoked") ? "Login revoked: log in again" : e
    }

    private var regular: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                ProviderBadge(provider: a.provider, compact: !m.showPlan, size: m.row - 2)
                Text(a.name)
                    .font(.system(size: m.name, weight: .semibold))
                    .foregroundStyle(Palette.paper)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if m.showPlan {
                    Text(a.plan)
                        .font(.system(size: m.row - 1))
                        .foregroundStyle(Palette.muted)
                        .lineLimit(1)
                        .layoutPriority(-1)
                }
                Spacer(minLength: 4)
                if let via = a.viaHost {
                    RemoteTag(host: via, compact: !m.showPlan, size: m.row - 1)
                }
            }
            ForEach(a.windows) { w in
                WindowRow(w: w, history: a.history[w.label] ?? [], now: now, m: m, old: isOld)
            }
            if m.showNextReset, let w = Self.nextReset(a, now), let at = w.resets_at {
                let left = at - now.timeIntervalSince1970
                Text("\(w.label) resets in \(left < 60 ? "<1m" : shortDuration(left))")
                    .font(.system(size: m.row - 1))
                    .foregroundStyle(Palette.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            if let e = a.error {
                Text(e)
                    .font(.system(size: m.row - 1))
                    .foregroundStyle(Palette.coral)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    static func lines(_ a: Account, _ m: Metrics, _ now: Date) -> Int {
        1 + a.windows.count + (a.error == nil ? 0 : 1) + (m.showNextReset && nextReset(a, now) != nil ? 1 : 0)
    }
}

/// Opens the AI Usage settings window (the app handles aiusage://settings).
let settingsURL = URL(string: "aiusage://settings")!

struct GearLink: View {
    var body: some View {
        Link(destination: settingsURL) {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 9))
                .foregroundStyle(Palette.muted)
                .frame(width: 14, height: 12)
                .contentShape(Rectangle())
        }
    }
}

/// Names an account's service: "CLAUDE" / "CODEX" / "GEMINI", or "CL" / "CX" / "GM" when compact.
struct ProviderBadge: View {
    let provider: String?
    let compact: Bool
    let size: CGFloat
    var body: some View {
        let names: (String, String) = provider == "claude" ? ("CL", "CLAUDE")
            : provider == "gemini" ? ("GM", "GEMINI") : ("CX", "CODEX")
        Text(compact ? names.0 : names.1)
            .font(.system(size: size, weight: .bold))
            .tracking(0.6)
            .foregroundStyle(Palette.provider(provider))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 3).fill(Palette.provider(provider).opacity(0.18)))
            .lineLimit(1)
            .fixedSize()
    }
}

/// Marks an account whose numbers came from another Mac's collector.
struct RemoteTag: View {
    let host: String
    let compact: Bool
    let size: CGFloat
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "network")
            if !compact { Text(host) }
        }
        .font(.system(size: size, weight: .medium))
        .foregroundStyle(Palette.remote)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(Capsule().fill(Palette.remote.opacity(0.15)))
        .lineLimit(1)
        .fixedSize()
    }
}

struct Message: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 0) {
                Eyebrow(left: "AI USAGE")
                Spacer(minLength: 6)
                RefreshButton()
                GearLink().padding(.leading, 4)
            }
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.coral)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// ‹ 1/2 › — page / pages; steps a whole page at a time, so no account shows on two pages.
/// Shown only when not everything fits.
struct AccountStepper: View {
    let page: Int
    let pages: Int
    let family: String

    var body: some View {
        HStack(spacing: 5) {
            Button(intent: ShowPage(page: page - 1, family: family)) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(page == 0 ? Palette.muted.opacity(0.3) : Palette.muted)
                    .frame(width: 14, height: 12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(page == 0)

            Text("\(page + 1)/\(pages)")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(Palette.muted)
                .lineLimit(1)
                .fixedSize()  // never truncate to "1…"; the title gives way instead

            Button(intent: ShowPage(page: page + 1, family: family)) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(page + 1 >= pages ? Palette.muted.opacity(0.3) : Palette.muted)
                    .frame(width: 14, height: 12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(page + 1 >= pages)
        }
    }
}

/// One page's accounts, separated by rules.
struct AccountList: View {
    let accounts: [Account]
    let now: Date
    let m: Metrics

    /// A page with an old reading keeps the OLD slot on every row, so bars and times line up.
    private var pageMetrics: Metrics {
        var t = m
        t.keepOldSlot = accounts.contains { AccountBlock.readingIsOld($0, now) }
        return t
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(accounts.enumerated()), id: \.element.id) { i, a in
                if i > 0 { Rectangle().fill(Palette.rule).frame(height: 1).padding(.vertical, m.dividerPad) }
                AccountBlock(a: a, now: now, m: pageMetrics)
            }
        }
        .padding(.top, m.topPad)
    }
}

/// The widget body for any family: one page of accounts, with ‹ › paging when they
/// don't all fit. `family` nil disables paging.
struct UsageBoard: View {
    let accounts: [Account]
    let now: Date
    let m: Metrics
    let title: String
    var page = 0
    var family: String? = nil

    var body: some View {
        let pages = Self.pages(accounts, m, now)
        let p = min(max(0, page), max(0, pages.count - 1))
        let shown = pages.isEmpty ? [] : pages[p]
        let paged = pages.count > 1
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Eyebrow(left: title)
                if paged, let family {
                    Spacer(minLength: 6)
                    AccountStepper(page: p, pages: pages.count, family: family)
                } else if paged {
                    Spacer(minLength: 6)
                    Eyebrow(left: "+\(accounts.count - shown.count) MORE")
                }
                if family != nil {
                    if !paged { Spacer(minLength: 6) }
                    RefreshButton().padding(.leading, 4)
                    GearLink().padding(.leading, 4)
                }
            }
            if accounts.isEmpty {
                Text("No accounts yet. Log into Claude Code, Codex or Antigravity.")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.muted)
                    .padding(.top, 6)
            }
            Group {
                if m.perPage != nil {
                    // Small always shows its two accounts whole: a page that doesn't fit steps down in size.
                    ViewThatFits(in: .vertical) {
                        AccountList(accounts: shown, now: now, m: m)
                        AccountList(accounts: shown, now: now, m: m.tighter)
                        AccountList(accounts: shown, now: now, m: m.tighter.tighter)
                    }
                } else {
                    AccountList(accounts: shown, now: now, m: m)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // A page flip swaps the whole board at once. WidgetKit's default would fade the
        // accounts and blur the changed text, adding a visible lag after each tap.
        .id(p)
        .transition(.identity)
        .animation(nil, value: p)
    }

    /// Splits the accounts into pages so paging never shows an account twice: `perPage`
    /// each when set (small), otherwise as many as fit. An account too tall to fit still gets a page.
    static func pages(_ accounts: [Account], _ m: Metrics, _ now: Date) -> [[Account]] {
        if let n = m.perPage {
            return stride(from: 0, to: accounts.count, by: n).map { Array(accounts[$0..<min($0 + n, accounts.count)]) }
        }
        var pages: [[Account]] = []
        var used = 0
        for a in accounts {
            let n = AccountBlock.lines(a, m, now)
            if !pages.isEmpty && used + n <= m.lines {
                pages[pages.count - 1].append(a)
                used += n
            } else {
                pages.append([a])
                used = n
            }
        }
        return pages
    }
}
