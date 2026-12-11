import SwiftUI
import AppIntents

enum Palette {
    static let paper = Color(red: 0.910, green: 0.929, blue: 0.949)
    static let muted = Color(red: 0.486, green: 0.545, blue: 0.620)
    static let coral = Color(red: 1.000, green: 0.420, blue: 0.353)
    static let ink   = Color(red: 0.055, green: 0.071, blue: 0.098)
    static let rule  = Color(red: 0.910, green: 0.929, blue: 0.949).opacity(0.13)
}

func moneyDigits(_ v: Double) -> String {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    f.minimumFractionDigits = 2
    f.maximumFractionDigits = 2
    f.usesGroupingSeparator = true
    return f.string(from: NSNumber(value: v)) ?? "0.00"
}
func money(_ v: Double) -> String { "$" + moneyDigits(v) }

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

struct MonthStepper: View {
    let snap: Snapshot

    var body: some View {
        HStack(spacing: 5) {
            Button(intent: ShiftMonth(delta: 1)) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(snap.monthsAgo >= MonthSelection.maxBack
                                     ? Palette.muted.opacity(0.3) : Palette.muted)
            }
            .buttonStyle(.plain)

            Text(snap.monthLabel)
                .font(.system(size: 9, weight: .semibold))
                .tracking(1.3)
                .foregroundStyle(Palette.muted)
                .lineLimit(1)

            Button(intent: ShiftMonth(delta: -1)) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(snap.monthsAgo == 0
                                     ? Palette.muted.opacity(0.3) : Palette.muted)
            }
            .buttonStyle(.plain)
            .disabled(snap.monthsAgo == 0)
        }
    }
}

struct Total: View {
    let value: Double
    var size: CGFloat = 34
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text("$")
                .font(.system(size: size * 0.55, weight: .medium, design: .monospaced))
                .foregroundStyle(Palette.muted)
            Text(moneyDigits(value))
                .font(.system(size: size, weight: .medium, design: .monospaced))
                .tracking(-1.2)
                .foregroundStyle(Palette.paper)
                .minimumScaleFactor(0.6)
                .lineLimit(1)
        }
    }
}

struct ProductRows: View {
    let products: [ProductLine]
    var size: CGFloat = 12
    var body: some View {
        VStack(spacing: size * 0.55) {
            ForEach(products) { p in
                HStack(spacing: 0) {
                    Text(p.name)
                        .font(.system(size: size))
                        .foregroundStyle(Palette.paper.opacity(0.86))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(money(p.amount))
                        .font(.system(size: size, weight: .medium, design: .monospaced))
                        .foregroundStyle(Palette.paper)
                }
            }
        }
    }
}

struct Message: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Eyebrow(left: "GITHUB SPEND")
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.coral)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct Empty: View {
    var body: some View {
        Text("No metered usage")
            .font(.system(size: 11))
            .foregroundStyle(Palette.muted)
    }
}

struct SmallSpend: View {
    let snap: Snapshot
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow(left: "GITHUB", right: snap.monthLabel)
            Total(value: snap.total, size: 32).padding(.top, 4)
            if snap.total > 0 {
                Rectangle().fill(Palette.rule).frame(height: 1).padding(.vertical, 9)
                ProductRows(products: Array(snap.products.prefix(3)), size: 11)
            } else {
                Empty().padding(.top, 5)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct MediumSpend: View {
    let snap: Snapshot
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text("GITHUB SPEND")
                    .font(.system(size: 9, weight: .semibold))
                    .tracking(1.3)
                    .foregroundStyle(Palette.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer(minLength: 8)
                MonthStepper(snap: snap)
            }
            Total(value: snap.total, size: 40).padding(.top, 5)
            if snap.total > 0 {
                Rectangle().fill(Palette.rule).frame(height: 1).padding(.vertical, 10)
                ProductRows(products: Array(snap.products.prefix(3)), size: 12)
            } else {
                Empty().padding(.top, 6)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct LargeSpend: View {
    let snap: Snapshot
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text("GITHUB SPEND")
                    .font(.system(size: 9, weight: .semibold))
                    .tracking(1.3)
                    .foregroundStyle(Palette.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer(minLength: 8)
                MonthStepper(snap: snap)
            }
            Total(value: snap.total, size: 46).padding(.top, 6)
            if snap.total > 0 {
                Rectangle().fill(Palette.rule).frame(height: 1).padding(.vertical, 13)
                ProductRows(products: snap.products, size: 13)
            } else {
                Empty().padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
