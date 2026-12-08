import SwiftUI
import WidgetKit
import AppKit

/// The container app hosts the widget extension and is the settings window. Every
/// setting lives in the collector, which the app talks to on loopback
/// (`/config`); the app is sandboxed and never touches the collector's files.
@main
struct AIUsageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("AI Usage", id: "settings") {
            SettingsView()
                .onOpenURL { _ in NSApp.activate(ignoringOtherApps: true) }  // from the widget's gear
        }
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    func applicationDidFinishLaunching(_ note: Notification) {
        WidgetCenter.shared.reloadAllTimelines()
        // install.sh on a reinstall: reload the widget and quit without showing settings.
        if CommandLine.arguments.contains("--reload-only") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApp.terminate(nil) }
        }
    }
}

// MARK: - Collector settings API

struct PeerStatus: Decodable {
    let ok: Bool
    let error: String?
    let host: String?
    let accounts: Int?
}

struct ConfigAccount: Decodable, Identifiable {
    var id: String { key }
    let key: String
    let provider: String?
    let email: String?
    let host: String?
    let label: String?
}

/// Phone feed: the collector publishes this Mac's accounts to MQTT (Home Assistant).
struct MQTTSettings: Codable, Equatable {
    var enabled: Bool
    var url: String
    var username: String
    var password: String
    var access_id: String
    var access_secret: String

    static let empty = MQTTSettings(enabled: false, url: "", username: "", password: "",
                                    access_id: "", access_secret: "")

    var asDict: [String: Any] {
        ["enabled": enabled, "url": url, "username": username, "password": password,
         "access_id": access_id, "access_secret": access_secret]
    }
}

struct MQTTStatus: Decodable {
    let state: String          // off | connecting | connected | error | unavailable
    let error: String?
    let published_at: Double?
    let device: String?
}

struct EditableConfig: Codable {
    var interval_seconds: Int
    var serve: Bool
    var peer_key: String
    var peers: [String]
    var labels: [String: String]
    var hidden: [String]
    var mqtt: MQTTSettings?    // nil from a collector older than the phone feed
}

struct ConfigState: Decodable {
    let host: String
    let port: Int
    let addresses: [String]
    let config: EditableConfig
    let peer_status: [String: PeerStatus]
    let accounts: [ConfigAccount]
    let mqtt_status: MQTTStatus?
}

@MainActor
final class Settings: ObservableObject {
    @Published var state: ConfigState?
    @Published var problem: String?
    @Published var keyDraft = ""
    @Published var mqttDraft = MQTTSettings.empty
    @Published var labelDrafts: [String: String] = [:]
    private var loadedOnce = false
    private let url = URL(string: "http://127.0.0.1:8790/config")!

    func load() async {
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 5
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            apply(try JSONDecoder().decode(ConfigState.self, from: data))
        } catch {
            state = nil
            problem = "Collector not running. Run install.sh in the ai-usage-widget folder."
        }
    }

    /// Sends a partial config. The collector saves it and runs a cycle right away.
    func save(_ changes: [String: Any]) async {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: changes)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if (resp as? HTTPURLResponse)?.statusCode == 200 {
                apply(try JSONDecoder().decode(ConfigState.self, from: data))
                if changes["mqtt"] != nil, let saved = state?.config.mqtt {
                    mqttDraft = saved  // the collector trims what it stores
                }
            } else {
                let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"]
                problem = "Not saved: \(msg as? String ?? "collector refused it")"
            }
        } catch {
            problem = "Not saved: collector not reachable"
        }
        // Give the cycle a moment, then redraw the widgets with the result.
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        WidgetCenter.shared.reloadAllTimelines()
        await load()
    }

    private func apply(_ s: ConfigState) {
        state = s
        problem = nil
        if !loadedOnce {
            keyDraft = s.config.peer_key
            mqttDraft = s.config.mqtt ?? .empty
            loadedOnce = true
        }
        for a in s.accounts where labelDrafts[a.key] == nil {
            labelDrafts[a.key] = s.config.labels[a.key] ?? ""
        }
    }
}

// MARK: - Views

struct SettingsView: View {
    @StateObject private var model = Settings()
    @State private var newPeer = ""
    private let tick = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            if let p = model.problem {
                Section { Text(p).foregroundStyle(.red) }
            }
            if let s = model.state {
                thisMac(s)
                otherMacs(s)
                phone(s)
                accounts(s)
            } else if model.problem == nil {
                Section { Text("Connecting to collector…").foregroundStyle(.secondary) }
            }
            Section {
                Text("Add the widget: right-click the desktop, Edit Widgets, search AI Usage.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(minHeight: 660)
        .task { await model.load() }
        .onReceive(tick) { _ in Task { await model.load() } }
    }

    @ViewBuilder
    private func thisMac(_ s: ConfigState) -> some View {
        Section("This Mac") {
            LabeledContent("Name", value: s.host)
            LabeledContent("Address") {
                Text(s.addresses.isEmpty ? "no network" : s.addresses.joined(separator: ", "))
                    .textSelection(.enabled)
            }
            Toggle("Let other Macs show this Mac's accounts", isOn: Binding(
                get: { s.config.serve },
                set: { v in Task { await model.save(["serve": v]) } }))
            HStack {
                SecureField("Shared key (optional)", text: $model.keyDraft)
                    .onSubmit { Task { await model.save(["peer_key": model.keyDraft]) } }
                Button("Save Key") { Task { await model.save(["peer_key": model.keyDraft]) } }
                    .disabled(model.keyDraft == s.config.peer_key)
            }
            Text("If you set a key, enter the same key on every Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("Check usage every", selection: Binding(
                get: { s.config.interval_seconds },
                set: { v in Task { await model.save(["interval_seconds": v]) } })) {
                ForEach([180, 300, 600, 900], id: \.self) { Text("\($0 / 60) minutes").tag($0) }
                if ![180, 300, 600, 900].contains(s.config.interval_seconds) {
                    Text("\(s.config.interval_seconds) seconds").tag(s.config.interval_seconds)
                }
            }
        }
    }

    @ViewBuilder
    private func otherMacs(_ s: ConfigState) -> some View {
        Section("Other Macs") {
            ForEach(s.config.peers, id: \.self) { peer in
                HStack(alignment: .firstTextBaseline) {
                    let st = s.peer_status[peer]
                    Circle()
                        .fill(st == nil ? Color.gray : (st!.ok ? Color.green : Color.red))
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(peer).textSelection(.enabled)
                        Group {
                            if let st, st.ok {
                                Text("\(st.host ?? "connected") · \(st.accounts ?? 0) account\(st.accounts == 1 ? "" : "s")")
                            } else if let st {
                                Text(st.error ?? "failed")
                            } else {
                                Text("checking…")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(st?.ok == false ? Color.red : Color.secondary)
                    }
                    Spacer()
                    Button("Remove") {
                        Task { await model.save(["peers": s.config.peers.filter { $0 != peer }]) }
                    }
                }
            }
            HStack {
                TextField("IP address or name of another Mac", text: $newPeer)
                    .onSubmit(addPeer)
                Button("Add", action: addPeer)
                    .disabled(newPeer.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Text("The other Mac needs AI Usage installed with sharing turned on.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func phone(_ s: ConfigState) -> some View {
        Section("Phone (MQTT → Home Assistant)") {
            if let saved = s.config.mqtt {
                Toggle("Send this Mac's accounts", isOn: $model.mqttDraft.enabled)
                TextField("Broker", text: $model.mqttDraft.url,
                          prompt: Text("mqtt://homeassistant.local:1883 or wss://…"))
                TextField("Username", text: $model.mqttDraft.username,
                          prompt: Text("this Mac's MQTT login"))
                SecureField("Password", text: $model.mqttDraft.password)
                TextField("Access client ID", text: $model.mqttDraft.access_id,
                          prompt: Text("optional: Cloudflare service token"))
                SecureField("Access client secret", text: $model.mqttDraft.access_secret,
                            prompt: Text("optional"))
                HStack {
                    mqttStatus(s.mqtt_status)
                    Spacer()
                    Button("Save") { Task { await model.save(["mqtt": model.mqttDraft.asDict]) } }
                        .disabled(model.mqttDraft == saved)
                }
                Text("Sends every account the widget shows, other Macs' too, as usage numbers only. Turn this on for one Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Run install.sh to update the collector; this one can't send to a phone.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func mqttStatus(_ st: MQTTStatus?) -> some View {
        let state = st?.state ?? "off"
        let color: Color = ["connected": .green, "connecting": .orange, "off": .gray][state] ?? .red
        var text: String
        switch state {
        case "connected":
            text = "Connected as \(st?.device ?? "?")"
            if let p = st?.published_at {
                text += " · sent \(shortDuration(Date().timeIntervalSince1970 - p)) ago"
            }
        case "connecting":
            text = "Connecting…" + (st?.error.map { " (\($0))" } ?? "")
        case "off":
            text = "Off"
        default:
            text = st?.error ?? "Error"
        }
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text)
                .font(.caption)
                .foregroundStyle(state == "error" || state == "unavailable" ? Color.red : Color.secondary)
                .textSelection(.enabled)
        }
    }

    private func addPeer() {
        guard let s = model.state else { return }
        let p = newPeer.trimmingCharacters(in: .whitespaces)
        guard !p.isEmpty, !s.config.peers.contains(p) else { return }
        newPeer = ""
        Task { await model.save(["peers": s.config.peers + [p]]) }
    }

    @ViewBuilder
    private func accounts(_ s: ConfigState) -> some View {
        Section("Accounts") {
            if s.accounts.isEmpty {
                Text("None yet. Log into Claude Code, Codex or Antigravity on this Mac, or add another Mac.")
                    .foregroundStyle(.secondary)
            }
            ForEach(s.accounts.sorted { ($0.provider ?? "", $0.email ?? "") < ($1.provider ?? "", $1.email ?? "") }) { a in
                HStack {
                    ProviderBadge(provider: a.provider, compact: false, size: 9)
                        .frame(width: 52, alignment: .leading)
                    VStack(alignment: .leading, spacing: 2) {
                        TextField(a.email ?? a.key, text: Binding(
                            get: { model.labelDrafts[a.key] ?? "" },
                            set: { model.labelDrafts[a.key] = $0 }))
                            .textFieldStyle(.plain)
                            .onSubmit { saveLabels(s) }
                        Text(caption(a, s))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("Show", isOn: Binding(
                        get: { !s.config.hidden.contains(a.key) },
                        set: { show in
                            let hidden = show ? s.config.hidden.filter { $0 != a.key }
                                              : s.config.hidden + [a.key]
                            Task { await model.save(["hidden": hidden]) }
                        }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            }
            if !s.accounts.isEmpty {
                Text("Type a name over an account to rename it on the widget, then press Return.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func caption(_ a: ConfigAccount, _ s: ConfigState) -> String {
        let who = (a.provider == "claude" ? "Claude" : a.provider == "gemini" ? "Gemini" : "Codex") + (a.email.map { " · \($0)" } ?? "")
        if let h = a.host, h != s.host { return who + " · from \(h)" }
        return who
    }

    private func saveLabels(_ s: ConfigState) {
        var labels = s.config.labels
        for (k, v) in model.labelDrafts {
            let t = v.trimmingCharacters(in: .whitespaces)
            labels[k] = t.isEmpty ? nil : t
        }
        Task { await model.save(["labels": labels]) }
    }
}
