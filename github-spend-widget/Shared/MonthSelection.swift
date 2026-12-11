import Foundation
import AppIntents

/// How many months back the widget is showing. 0 = current month.
enum MonthSelection {
    static let maxBack = 23
    private static var url: URL { AppGroup.container.appendingPathComponent("month.json") }

    static func load() -> Int {
        guard let d = try? Data(contentsOf: url),
              let v = try? JSONDecoder().decode(Int.self, from: d) else { return 0 }
        return clamp(v)
    }

    static func save(_ v: Int) {
        try? JSONEncoder().encode(clamp(v)).write(to: url, options: .atomic)
    }

    static func clamp(_ v: Int) -> Int { min(max(v, 0), maxBack) }
}

struct ShiftMonth: AppIntent {
    static var title: LocalizedStringResource = "Change month"
    static var isDiscoverable: Bool = false

    @Parameter(title: "Delta") var delta: Int

    init() {}
    init(delta: Int) { self.delta = delta }

    func perform() async throws -> some IntentResult {
        MonthSelection.save(MonthSelection.load() + delta)
        return .result()
    }
}
