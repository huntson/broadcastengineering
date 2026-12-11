import SwiftUI
import WidgetKit
import AppKit

/// The container app exists only to host the widget extension. Once a token is
/// stored it never shows a window: launching it just kicks the widget to
/// refresh and quits. Delete settings.json in the group container to get the
/// setup window back.
@main
struct GitHubSpendApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("GitHub Spend", id: "setup") {
            SetupView()
                .onAppear {
                    if AppDelegate.isConfigured { NSApp.keyWindow?.close() }
                }
        }
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static var isConfigured: Bool {
        guard let s = Settings.load() else { return false }
        return !s.account.isEmpty && !s.token.isEmpty
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        guard AppDelegate.isConfigured else { return }
        NSApp.setActivationPolicy(.accessory)          // no Dock icon, no window
        WidgetCenter.shared.reloadAllTimelines()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { NSApp.terminate(nil) }
    }
}

struct SetupView: View {
    @State private var account = ""
    @State private var token = ""
    @State private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("GitHub Spend").font(.system(size: 17, weight: .semibold))
            Text("Add the widget from the desktop: right-click, Edit Widgets, search GitHub Spend.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Account").font(.system(size: 11))
                    TextField("github username", text: $account).frame(width: 250)
                }
                GridRow {
                    Text("Token").font(.system(size: 11))
                    SecureField("fine-grained PAT, Plan: read", text: $token).frame(width: 250)
                }
            }

            HStack(spacing: 10) {
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
                Text(status).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 390)
        .onAppear { if let s = Settings.load() { account = s.account; token = s.token } }
    }

    private func save() {
        Settings(account: account.trimmingCharacters(in: .whitespaces),
                 token: token.trimmingCharacters(in: .whitespaces)).save()
        status = "Saved"
        Task {
            do { _ = try await Billing.fetch(); status = "Saved" }
            catch { status = (error as? LocalizedError)?.errorDescription ?? "Failed" }
            WidgetCenter.shared.reloadAllTimelines()
        }
    }
}
