import AgentWakeCore
import SwiftUI

struct LidPreferences: View {
    @ObservedObject var model: WakeModel
    @ViewState private var confirmAutomatic = false
    @ViewState private var install = false
    @ViewState private var remove = false
    @ViewState private var advanced = false
    private var snapshot: MenuBarModel { model.snapshot }
    private var safety: SafetySettings { snapshot.settings.safety }

    private var helperDetail: String {
        switch model.helperState {
        case nil: "Checking…"
        case .ready: "Installed. Runs as an administrator until removed."
        case .notInstalled: "Optional. Open-lid use works without a helper."
        case .outdated: "Update for desk sessions. End closed-lid mode before updating."
        case .unreachable(let detail): "Can’t reach the helper. \(detail)"
        }
    }

    private var automaticDescription: String {
        if snapshot.lid.restoring { return "Restore lid sleep before enabling automatic mode." }
        if snapshot.paused { return "Resume AgentWake before enabling automatic mode." }
        if snapshot.lid.deskDeadline != nil { return "End the desk session to turn on automatic mode." }
        return "Follow agent work across sessions, even after AgentWake reopens."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            let reading = snapshot.lidStatus
            HStack(spacing: 10) {
                MoonTile(signal: reading.signal, size: 42)
                VStack(alignment: .leading, spacing: 3) {
                    Text(reading.title).font(.system(size: 15, weight: .semibold))
                    Text(reading.detail).font(.system(size: 12)).foregroundStyle(Color.subtext)
                }
                Spacer()
                Button("Check Lid Sleep", action: model.recheck)
                    .help(snapshot.help(for: .checkLid))
            }
            if snapshot.paused && snapshot.normalSettingConfirmed && snapshot.released {
                Text("An external display can affect sleep. Check that your Mac sleeps before travelling.")
                    .font(.system(size: 12)).foregroundStyle(Color.subtext)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Surface {
                SettingRow("Automatic mode", automaticDescription) {
                    Toggle("Automatic mode", isOn: Binding(
                        get: { snapshot.lid.automatic },
                        set: { if $0 { confirmAutomatic = true } else { model.endMode() } }
                    ))
                    .labelsHidden().toggleStyle(.switch)
                    .disabled(!snapshot.lid.automatic && (snapshot.paused || snapshot.canEndMode || model.isolated))
                }
                if !snapshot.lid.automatic && !snapshot.paused && !snapshot.lid.restoring {
                    Divider()
                    SettingRow("Desk session", deskDescription) {
                        if snapshot.lid.deskDeadline != nil {
                            Button("Details…") { model.route(.deskSession) }
                        } else {
                            Button("Start…") { model.route(.deskSession) }
                                .disabled(!snapshot.canOfferDeskSession)
                                .help(snapshot.help(for: .deskSession))
                        }
                    }
                }
                Divider()
                SettingRow("Lid helper", helperDetail) {
                    if model.helperState != .ready {
                        Button(model.helperState == .notInstalled ? "Install…" : "Update…") { install = true }
                            .disabled(snapshot.canEndMode || model.helperState == nil || model.isolated)
                    }
                    if model.helperState != nil && model.helperState != .notInstalled {
                        Button("Remove…") { remove = true }.disabled(model.isolated)
                    }
                }
            }
            if snapshot.lid.needsAttention || reading.signal == .warning {
                Surface {
                    SettingRow("Lid sleep", recovery) {
                        if snapshot.canEndMode {
                            Button(snapshot.lid.restoring ? "Retry Restore" : "Turn Off", action: model.endMode)
                        }
                    }
                }
            }
            Surface {
                limit("Maximum time", unit: "hr", path: \.maxLidClosedHours, range: SafetySettings.maxLidClosedHoursRange)
                Divider()
                limit("Battery floor", unit: "%", path: \.batteryFloorPercent, range: 5...80)
                Divider()
                DisclosureGroup("Temperature limits", isExpanded: $advanced) {
                    limit("Warning", unit: "°C", path: \.temperatureWarningCelsius,
                          range: 0...max(0, min(120, safety.temperatureCutoffCelsius - 1)))
                    limit("Cutoff", unit: "°C", path: \.temperatureCutoffCelsius,
                          range: max(1, min(125, safety.temperatureWarningCelsius + 1))...125)
                    Text("Temperature limits require a verified sensor. The diagnostic preview reports availability.")
                        .font(.system(size: 12)).foregroundStyle(Color.subtext).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
            }
            Text("Critical thermal pressure always ends closed-lid mode. The time limit applies to the next session. Desk sessions also end if external power is lost.")
                .font(.system(size: 12)).foregroundStyle(Color.subtext).fixedSize(horizontal: false, vertical: true)
        }
        .sheet(isPresented: $confirmAutomatic) { HelperConsent(model: model, automatic: true) }
        .sheet(isPresented: $install) { HelperConsent(model: model, automatic: false) }
        .alert("Remove the lid helper?", isPresented: $remove) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { model.changeHelper(remove: true) }
        } message: {
            Text("End closed-lid mode, check the setting, then remove the system service. macOS may ask for administrator approval.")
        }
    }

    private var deskDescription: String {
        if let end = snapshot.lid.deskDeadline {
            return "Ends by \(WakeTime.time(end, relativeTo: snapshot.now)) or when you unplug."
        }
        if snapshot.power != .ac { return "Plug in your Mac to start a one-time session." }
        if snapshot.deskCandidates.isEmpty { return "Start a task in a connected agent to use this mode." }
        if !snapshot.canOfferDeskSession { return "Check the lid setting before starting a session." }
        return "Set a time limit for current tasks with the lid closed."
    }

    private var recovery: String {
        if snapshot.lid.restoring { return "Keep the lid open. Retry restoring the setting before removing the helper." }
        switch snapshot.lid.status {
        case .cutoff(let reason): return "Turned off because \(reason.explanation). Check again before starting another session."
        case .heldByOther: return "The setting was already disabled. Check other wake utilities or contact your Mac administrator."
        case .unknown:
            if snapshot.lid.automatic {
                return "Keep the lid open. Turn off automatic mode and check for a helper update before trying again."
            }
            return "Keep the lid open. Check the setting again before starting a session."
        case .needsHelper: return "Turn off automatic mode before updating the helper."
        default: return "Keep the lid open until the setting is confirmed."
        }
    }

    private func limit(_ label: String, unit: String, path: WritableKeyPath<SafetySettings, Int>,
                       range: ClosedRange<Int>) -> some View {
        SettingRow(label) {
            let value = safety[keyPath: path]
            Text("\(value) \(unit)").monospacedDigit().foregroundStyle(Color.subtext)
            Stepper(label, value: Binding(get: { value }, set: { amount in
                var next = model.snapshot.settings.safety
                next[keyPath: path] = amount
                model.setSafety(next)
            }), in: range).labelsHidden().accessibilityValue("\(value) \(unit)")
        }
    }
}
