import AgentWakeCore
import ServiceManagement
import SwiftUI

private struct SettingsHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value += nextValue() }
}

private extension View {
    func measureSettingsHeight() -> some View {
        background(GeometryReader { geometry in
            Color.clear.preference(key: SettingsHeight.self, value: geometry.size.height)
        })
    }
}

struct Preferences: View {
    @ObservedObject var model: WakeModel
    let fitContent: @MainActor (CGFloat) -> Void
    @ViewState private var removing: AgentKind?
    @ViewState private var report: String?
    @ViewState private var copied = false

    // A preference-style NSToolbar centers the traffic lights in the entire
    // toolbar on recent macOS. Leave the title bar to AppKit and put the
    // pane selector in the content area, above the scrolling portion.
    static func window(for model: WakeModel) -> MacWindow {
        let window = MacWindow(title: "AgentWake Settings", size: .init(width: 548, height: 410),
                               fullSizeContent: false) { window in
            Preferences(model: model) { [weak window] height in
                guard let window, height > 0 else { return }
                let top = window.frame.maxY
                let bounds = window.screen?.visibleFrame
                let ideal = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: window.frame.width, height: ceil(height)))
                let target = min(ideal.height, (bounds?.height ?? 664) - 24, 640)
                guard abs(window.frame.height - target) >= 1 else { return }
                var frame = window.frame
                frame.origin.y = top - target
                frame.size.height = target
                if let bounds { frame.origin.y = max(frame.origin.y, bounds.minY) }
                window.setFrame(frame, display: true)
            }
        }
        window.backgroundColor = NSColor(Color.panel)
        return window
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Settings pane", selection: $model.pane) {
                ForEach(SettingsPane.allCases) { pane in Text(pane.rawValue).tag(pane) }
            }
            .labelsHidden().pickerStyle(.segmented)
            .padding(.horizontal, 24).padding(.top, 6).padding(.bottom, 2)
            .measureSettingsHeight()
            .onChange(of: model.pane) { _ in model.updateSettings() }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch model.pane {
                    case .general: general
                    case .agents: agents
                    case .lid: LidPreferences(model: model)
                    case .support: support
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22).padding(.top, 17).padding(.bottom, 21)
                .measureSettingsHeight()
            }
            .id(model.pane)
        }
        .onPreferenceChange(SettingsHeight.self) { height in
            // Resize after the layout pass. Keep the top edge and tabs still.
            Task { @MainActor in fitContent(height) }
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
            Text(agent.isAntigravity
                 ? "Release requests from \(agent.displayName). Shared hooks stay in place while another Antigravity connection uses them."
                 : "Remove AgentWake’s hooks from \(agent.displayName) and release its requests. Other hooks and agents stay as they are. Reconnect at any time.")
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
            Instrument(title: "AgentWake", subtitle: "See what’s keeping your Mac awake in the menu bar.", size: 46)
            Surface {
                LoginItemRow(model: model)
                Divider()
                SettingRow("Notify when input is needed",
                           model.notificationStatus ?? "One local alert when an agent starts waiting for you.") {
                    Toggle("Notify when input is needed", isOn: Binding(
                        get: { model.snapshot.settings.notifyWhenWaiting }, set: { model.notificationToggle($0) }
                    )).labelsHidden().toggleStyle(.switch).disabled(model.isolated)
                }
                Divider()
                SettingRow("Show task previews",
                           "Show up to 60 characters of your latest message in the menu and Activity. Visible during screen sharing.") {
                    Toggle("Show task previews", isOn: Binding(
                        get: { model.snapshot.settings.showTaskPreviews }, set: { model.setTaskPreviews($0) }
                    )).labelsHidden().toggleStyle(.switch)
                        .help("Starts with your next message. Previews disappear when the turn ends or you turn this off.")
                }
                Divider()
                SettingRow("Menu bar icon", "Highlight the moon in the menu bar.") {
                    Button("Show Icon") { model.route(.showMoon) }
                }
            }
            Surface {
                SettingRow("Welcome", "Revisit setup and choose your agents.") {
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
            Text("Turn off monitoring to pause one agent. Disconnect removes hooks that no other connection uses.")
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

/// One system-backed choice in setup and Settings. Only a direct toggle
/// registers the app, independently of agent file approvals.
struct LoginItemRow: View {
    @ObservedObject var model: WakeModel
    var onboarding = false

    private var explanation: String {
        switch model.loginState {
        case .needsApproval: "Allow AgentWake in Login Items to finish turning this on."
        case .unknown: "Check Login Items to see whether AgentWake will open."
        case .off where onboarding: "Recommended so AgentWake is ready when you sign in."
        case .off, .on: "Start in the menu bar when you sign in."
        }
    }

    var body: some View {
        SettingRow("Open at login", explanation) {
            if model.loginState == .needsApproval || model.loginState == .unknown {
                Button("Review Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    .disabled(model.isolated)
            }
            Toggle("Open at login", isOn: Binding(
                get: { model.loginState == .on || model.loginState == .needsApproval },
                set: { model.setLogin($0) }
            ))
            .labelsHidden().toggleStyle(.switch)
            .accessibilityHint(explanation)
            .disabled(model.isolated || model.loginState == .unknown)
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
            return ("Task in progress", "Waiting for this task to finish.", false)
        }
        if agent == .antigravityCLI {
            return ("Needs verification", "Finish a short task in the CLI or T3 Code. Use Check Files after adding a T3 profile.", false)
        }
        if agent == .antigravityDesktop {
            return ("Needs verification", "Finish a short task in a new local conversation in the Antigravity app.", false)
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
