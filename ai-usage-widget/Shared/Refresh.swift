import AppIntents
import Foundation
import SwiftUI

/// The ↻ button. Asks the collector for a cycle now and waits for it (up to ~25 s), so the
/// widget's reload right after the tap shows the result. Tapping again and again costs no
/// extra API calls: the collector doesn't re-poll an account read in the last 2 minutes,
/// or one waiting out a 429, so those taps just redraw from its latest numbers.
struct RefreshNow: AppIntent {
    static var title: LocalizedStringResource = "Refresh"
    static var isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        var req = URLRequest(url: Collector.refreshURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        _ = try? await URLSession.shared.data(for: req)  // collector down: the reload says so
        return .result()
    }
}

struct RefreshButton: View {
    var body: some View {
        Button(intent: RefreshNow()) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Palette.muted)
                .frame(width: 14, height: 12)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
