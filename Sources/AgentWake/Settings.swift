import AgentWakeCore
import ServiceManagement
import SwiftUI

/// Match the system's Settings window toolbar. AppKit owns selection, focus,
/// keyboard handling and overflow on Macs with larger control sizes.
@MainActor
final class PreferencesToolbar: NSObject, NSToolbarDelegate {
    private let toolbar = NSToolbar(identifier: "AgentWake.Settings")
    private let model: WakeModel
    private let identifiers = SettingsPane.allCases.map { NSToolbarItem.Identifier($0.rawValue) }

    init(model: WakeModel, window: MacWindow) {
        self.model = model
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbarStyle = .preference
        window.titleVisibility = .hidden
        window.toolbar = toolbar
        select(model.pane)
    }

    func select(_ pane: SettingsPane) {
        toolbar.selectedItemIdentifier = .init(pane.rawValue)
        model.pane = pane
        model.updateSettings()
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let pane = SettingsPane(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = pane.rawValue
        item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.rawValue)
        item.target = self
        item.action = #selector(pick(_:))
        return item
    }

    @objc private func pick(_ sender: NSToolbarItem) {
        if let pane = SettingsPane(rawValue: sender.itemIdentifier.rawValue) { select(pane) }
    }
}

struct Preferences: View {
    @ObservedObject var model: WakeModel
    @ViewState private var removing: AgentKind?
    @ViewState private var report: String?
    @ViewState private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                switch model.pane {
                case .general: general
                case .agents: agents
                case .lid: LidPreferences(model: model)
                case .support: support
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.vertical, 18)
        }
        .disabled(model.busy)
        .foregroundStyle(Color.ink)
        .background(Color.panel.ignoresSafeArea())
        .alert("Disconnect \(removing?.displayName ?? "agent")?",
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { agent in
            Button("Cancel", role: .cancel) {}
            Button("Disconnect", role: .destructive) { model.disconnect(agent) }
        } message: { agent in
            Text("Remove AgentWake’s hooks from \(agent.displayName) and release its requests. Other hooks and agents stay as they are. Reconnect at any time.")
        }
        .sheet(isPresented: Binding(get: { report != nil }, set: { if !$0 { report = nil } })) {
            VStack(alignment: .leading, spacing: 15) {
                Text("Diagnostic preview").font(.title2.weight(.semibold))
                Text("Only the text below will be copied. Nothing is sent automatically.").foregroundStyle(Color.subtext)
                ScrollView {
                    Text(report ?? "").font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }.background(Color.well, in: RoundedRectangle(cornerRadius: 10))
                HStack {
                    Button("Close") { report = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if copied { Label("Copied", systemImage: "checkmark") }
                    Button("Copy Report") {
                        guard let report else { return }
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(report, forType: .string)
                    }.buttonStyle(SteelKey())
                }
            }
            .padding(22).frame(width: 510, height: 418)
            .foregroundStyle(Color.ink).background(Color.panel)
        }
    }

    private var general: some View {
        Group {
            Instrument(title: "AgentWake", subtitle: "Follow agent work from the moon in your menu bar.", size: 53)
            Surface {
                SettingRow("Open at login", "Start in the menu bar when you sign in.") {
                    Toggle("Open at login", isOn: Binding(
                        get: { model.loginState == .on || model.loginState == .needsApproval },
                        set: model.setLogin
                    )).labelsHidden().toggleStyle(.switch).disabled(model.isolated)
                }
                if model.loginState == .needsApproval || model.loginState == .unknown {
                    Button("Review Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                        .padding(.horizontal, 14).padding(.bottom, 12)
                }
                Divider()
                SettingRow("Notify when input is needed",
                           model.notificationStatus ?? "One local alert when an agent starts waiting for you.") {
                    Toggle("Notify when input is needed", isOn: Binding(
                        get: { model.snapshot.settings.notifyWhenWaiting }, set: { model.notificationToggle($0) }
                    )).labelsHidden().toggleStyle(.switch).disabled(model.isolated)
                }
                Divider()
                SettingRow("Menu bar", "Find AgentWake among your menu bar items.") {
                    Button("Show Moon") { model.route(.showMoon) }
                }
            }
            Surface {
                SettingRow("Welcome", "Try a one-minute sample or revisit setup.") {
                    Button("Show Welcome…") { model.resumeSetup(welcome: true) }
                }
                if model.snapshot.setup != nil {
                    Divider()
                    SettingRow("Setup in progress", "Continue where you left off.") {
                        Button("Continue…") { model.resumeSetup() }
                    }
                }
            }
            Text("With the lid open, your display can turn off while your Mac stays awake.")
                .foregroundStyle(Color.subtext).font(.system(size: 12))
        }
    }

    private var agents: some View {
        Group {
            HStack {
                Text("Agent connections").font(.system(size: 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Check Files") { model.checkFiles() }
            }
            Surface {
                ForEach(AgentKind.allCases) { agent in
                    if agent != AgentKind.allCases.first { Divider() }
                    AgentPreference(model: model, agent: agent, remove: { removing = agent })
                }
            }
            Text("Monitoring pauses just this agent. Disconnect removes its AgentWake hooks. Every repair shows the proposed changes first.")
                .font(.system(size: 12)).foregroundStyle(Color.subtext).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var support: some View {
        let log = model.services.logStore.auditLogURL
        return Group {
            Instrument(title: "Support", subtitle: "AgentWake \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development")", size: 50)
            Surface {
                SettingRow("Diagnostics", "Preview a report without paths, IDs or chat content.") {
                    Button("Preview…") {
                        let snapshot = model.snapshot
                        model.perform("prepare diagnostics") { _ in
                            snapshot.redactedReport(temperature: DirectTemperatureProvider().currentReading())
                        } then: { value in
                            copied = false
                            report = value
                        }
                    }
                }
                Divider()
                SettingRow("Local event log", "Review the original log before sharing it.") {
                    Button("Open") { NSWorkspace.shared.open(log) }
                    Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([log]) }
                }
                Divider()
                SettingRow("Report a problem", "Open the AgentWake issue tracker on GitHub.") {
                    Link("Open Issues ↗", destination: URL(string: "https://github.com/makeavish/AgentWake/issues")!)
                }
            }
            Surface {
                SettingRow("Uninstall AgentWake", "Remove the hooks, login item, helper and app.") {
                    Button("Uninstall…", role: .destructive, action: model.offerUninstall).disabled(model.isolated)
                }
            }
        }
    }
}

struct SettingRow<Actions: View>: View {
    let title: String
    let text: String
    @ViewBuilder var actions: () -> Actions

    init(_ title: String, _ text: String = "", @ViewBuilder actions: @escaping () -> Actions) {
        self.title = title
        self.text = text
        self.actions = actions
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.medium)
                if !text.isEmpty {
                    Text(text).font(.system(size: 12)).foregroundStyle(Color.subtext)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 8, content: actions).fixedSize()
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }
}

private struct AgentPreference: View {
    @ObservedObject var model: WakeModel
    let agent: AgentKind
    var remove: () -> Void

    private var saved: IntegrationState? { model.snapshot.settings.integrationStates[agent.id] }
    private var installed: Bool { saved?.status == .installed }
    private var enabled: Bool {
        model.snapshot.settings.agents.contains { $0.id == agent.id && $0.isEnabled }
    }
    private var status: (title: String, message: String, warning: Bool) {
        guard installed else {
            if saved?.status == .failed || saved?.status == .degraded {
                return ("Needs attention", "Review the file and reconnect this agent.", true)
            }
            return ("Not connected", "Review the local commands before installing them.", false)
        }
        switch model.health[agent] {
        case .edited: return ("Files changed", "Review the commands and paths before reconnecting.", true)
        case .unreadable(let detail): return ("Can’t check", detail, true)
        case .current: break
        case nil: return ("Checking…", "Checking the current commands on this Mac.", false)
        }
        if !enabled { return ("Monitoring off", "The commands are still installed.", false) }
        if agent == .codexCLI {
            guard let last = model.snapshot.lastEvent(for: agent) else {
                return ("Waiting for work", "Run a task in Codex. If it’s already working, check AgentWake in /hooks.", false)
            }
            let time = WakeTime.time(last, relativeTo: model.snapshot.now)
            if saved?.verifiedTurnAt == nil {
                return ("Receiving work", "Last work event at \(time). Finish a task to verify both hooks.", false)
            }
            return ("Connected", "Last work event at \(time).", false)
        }
        if let date = saved?.verifiedTurnAt {
            return ("Connected", "First complete turn \(WakeTime.elapsed(date, at: model.snapshot.now)).", false)
        }
        if case .started = model.verification(agent) {
            return ("Turn open", "Waiting for this task to finish.", false)
        }
        return ("Needs verification", "Check /hooks in \(agent.displayName) and run a short task.", false)
    }

    var body: some View {
        let value = status
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                AgentMark(agent: agent)
                Text(agent.displayName).font(.system(size: 14, weight: .semibold))
                Spacer()
                if value.warning {
                    Label(value.title, systemImage: "exclamationmark.triangle").foregroundStyle(Color.caution)
                } else if installed && enabled && saved?.verifiedTurnAt != nil && model.health[agent] == .current &&
                            (agent != .codexCLI || model.snapshot.lastEvent(for: agent) != nil) {
                    Label(value.title, systemImage: "checkmark.circle.fill")
                } else {
                    Text(value.title).foregroundStyle(Color.subtext)
                }
            }
            Text(value.message).font(.system(size: 12)).foregroundStyle(Color.subtext).fixedSize(horizontal: false, vertical: true)
            if let path = saved?.settingsFile, installed {
                Text(URL(fileURLWithPath: path).compactPath).font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if installed {
                    Toggle("Monitor", isOn: Binding(get: { enabled }, set: { model.setAgent(agent, enabled: $0) }))
                        .toggleStyle(.switch).controlSize(.small)
                        .accessibilityLabel("Monitor \(agent.displayName)")
                }
                Spacer()
                if installed || saved?.status == .failed {
                    Button("Disconnect…", action: remove).accessibilityLabel("Disconnect \(agent.displayName)")
                }
                let action = !installed ? "Connect…" : value.warning ? "Review Repair…" : "Check Setup…"
                Button(action) { model.manage(agent, verify: installed && !value.warning) }
                    .accessibilityLabel("\(agent.displayName) \(action)")
                    .disabled(installed && !enabled && !value.warning)
            }
        }.padding(15)
    }
}
