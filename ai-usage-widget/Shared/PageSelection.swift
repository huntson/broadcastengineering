import Foundation
import AppIntents
import WidgetKit

/// Which page each widget size shows. Stored in the widget extension's own
/// defaults: the paging buttons' intent and the widget view both run there.
/// Shared by all widgets of the same size.
enum PageSelection {
    static func key(_ family: String) -> String { "page." + family }

    static func load(_ family: String) -> Int {
        UserDefaults.standard.integer(forKey: key(family))
    }

    static func save(_ value: Int, _ family: String) {
        UserDefaults.standard.set(max(0, value), forKey: key(family))
    }
}

/// The ‹ › buttons pass the page to show, not a step, so a stored page past the
/// end (after accounts went away) is fixed by a single tap.
struct ShowPage: AppIntent {
    static var title: LocalizedStringResource = "Show page"
    static var isDiscoverable = false

    @Parameter(title: "Page") var page: Int
    @Parameter(title: "Family") var family: String

    init() {}
    init(page: Int, family: String) {
        self.page = page
        self.family = family
    }

    func perform() async throws -> some IntentResult {
        PageSelection.save(page, family)
        return .result()
    }
}
