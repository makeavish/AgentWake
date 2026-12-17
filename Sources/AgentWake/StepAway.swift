import AgentWakeCore
import SwiftUI

struct StepAway: View {
    @ObservedObject var model: WakeModel
    @ViewState private var travel = false
    @ViewState private var duration = 90
    @ViewState private var consent = false

    private var state: MenuBarModel { model.snapshot }
    private var limit: Int { state.settings.safety.maxLidClosedHours * 60 }
    private var minutes: Int { min(duration, limit) }
    private var end: Date { state.now.addingTimeInterval(TimeInterval(minutes * 60)) }
    private var pluggedIn: Bool { state.power == .ac }
    private var canRequest: Bool {
        pluggedIn && !state.deskCandidates.isEmpty && state.normalSettingConfirmed &&
            model.helperState == .ready && !state.paused
    }

    private var header: WakeStatus {
        if state.changingLid || state.status.signal == .warning || state.hasVerifiedLid || state.paused || state.lid.automatic {
            return state.status
        }
        return travel ? WakeStatus("Pause before you go", "", .paused) : WakeStatus("Keep the lid open", "", .open)
    }

    private var meta: String {
        var parts = [String]()
        if let time = state.lid.checkedAt, !state.changingLid {
            parts.append("Checked \(WakeTime.time(time, relativeTo: state.now))")
        }
        switch state.power {
        case .ac: parts.append("Plugged in")
        case .battery: parts.append("On battery")
        case .unknown: parts.append("Power unknown")
        }
        return parts.joined(separator: "   ·   ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Instrument(title: header.title, subtitle: "", signal: header.signal, detail: meta, size: 76)
            if !state.canEndMode && !state.paused {
                Picker("Where are you going?", selection: $travel) {
                    Text("Leave on desk").tag(false)
                    Text("Take with me").tag(true)
                }.labelsHidden().pickerStyle(.segmented)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    if state.changingLid {
                        DetailLine(icon: "clock", title: "Keep the lid open",
                                   text: "You can close this window. The check will continue in the menu bar.")
                    } else if state.paused {
                        pauseReport
                    } else if state.canEndMode {
                        modeReport
                    } else if travel {
                        DetailLine(icon: "pause.circle", title: "Pause until you resume",
                                   text: "Release wake requests and stop timers. Automatic mode stays off after you resume. Your agents keep running.")
                        DetailLine(icon: "laptopcomputer", title: "Check the setting",
                                   text: "AgentWake will read the lid sleep setting again. An external display can still affect sleep.")
                    } else {
                        request
                    }
                    let sessions = state.stepAwaySessions
                    if !sessions.isEmpty && !state.paused && (!travel || state.canEndMode) {
                        VStack(spacing: 0) {
                            ForEach(sessions, id: \.row.localID) { session in
                                Divider()
                                SessionRow(session: session, now: state.now)
                            }
                        }
                    }
                }.padding(.trailing, 3).frame(maxWidth: .infinity, alignment: .leading)
            }
            actions
        }
        .padding(.horizontal, 21).padding(.bottom, 20).padding(.top, 43)
        .foregroundStyle(Color.ink).background(Color.panel).ignoresSafeArea()
        .disabled(model.busy)
        .sheet(isPresented: $consent) { HelperConsent(model: model, automatic: false) }
    }

    @ViewBuilder private var request: some View {
        let options = Set([30, 60, 90, 150, 240, limit].filter { $0 <= limit }).sorted()
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("End by \(WakeTime.time(end, relativeTo: state.now))").fontWeight(.semibold)
                Text("For current sessions only").foregroundStyle(Color.subtext).font(.system(size: 12))
            }
            Spacer()
            Picker("Duration", selection: Binding(get: { minutes }, set: { duration = $0 })) {
                ForEach(options, id: \.self) { n in
                    Text(n.isMultiple(of: 60) ? "\(n / 60) hr" : "\(n) min").tag(n)
                }
            }.frame(width: 112).labelsHidden()
        }
        if case .cutoff(let reason) = state.lid.status {
            DetailLine(icon: "exclamationmark.triangle", title: "Last session ended",
                       text: "Closed-lid mode turned off because \(reason.explanation).", warning: true)
        }
        if state.lid.value == 1 || state.lid.value == nil {
            recovery
        } else if !pluggedIn {
            DetailLine(icon: "powerplug", title: "Connect to power",
                       text: "A desk session needs external power. Unplugging ends it.")
        } else if state.deskCandidates.isEmpty {
            DetailLine(icon: "terminal", title: "Waiting for agent work",
                       text: "Start a task in a connected agent. A timer alone can’t start a desk session.")
        } else if model.helperState != .ready {
            DetailLine(icon: "lock", title: "A helper is required",
                       text: "Review what it can change before installing. Installation leaves the lid setting alone.")
        } else {
            DetailLine(icon: "laptopcomputer", title: "Check before closing the lid",
                       text: "Wait for a verified setting. Unplugging, a safety limit or the end of work can end this session sooner.")
        }
    }

    @ViewBuilder private var modeReport: some View {
        if state.hasVerifiedLid {
            if let ends = state.lid.settlingUntil {
                DetailLine(icon: "clock", title: "Restoring by \(WakeTime.time(min(ends, state.lid.deskDeadline ?? .distantFuture), relativeTo: state.now))",
                           text: "No matching work remains. A short delay lets the next turn start.")
            } else if let end = state.lid.deskDeadline {
                DetailLine(icon: "clock", title: "Ends by \(WakeTime.time(end, relativeTo: state.now))",
                           text: "Unplugging or a safety limit can end this request sooner.")
            } else {
                DetailLine(icon: "arrow.triangle.2.circlepath", title: "Automatic mode",
                           text: "Follows agent work, including future sessions. Lid sleep returns about two minutes after work ends.")
            }
        } else if state.lid.status == .armedIdle {
            DetailLine(icon: "arrow.triangle.2.circlepath", title: "Automatic mode is on",
                       text: "New work can disable lid sleep. End automatic mode to start a single desk session.")
        } else {
            recovery
        }
    }

    @ViewBuilder private var pauseReport: some View {
        DetailLine(icon: state.released ? "checkmark.circle" : "exclamationmark.triangle",
                   title: state.released ? "AgentWake released its requests" : "Release unconfirmed",
                   text: "\(state.paused ? "Paused" : "Pausing") · \(state.status.signal == .paused ? state.status.detail : "Check again before travelling")",
                   warning: !state.released)
        Divider()
        if state.normalSettingConfirmed {
            DetailLine(icon: "checkmark.circle", title: "Lid sleep setting on",
                       text: "macOS reported the normal setting. An external display can affect sleep. Check that your Mac sleeps before travelling.")
        } else {
            recovery
        }
    }

    @ViewBuilder private var recovery: some View {
        let text: String = {
            if state.lid.restoring { return "Restoration hasn’t been confirmed. Keep the lid open, then check the setting again." }
            if state.lid.status == .heldByOther { return "AgentWake has no record of changing this setting. Stop any other wake utility, then check again." }
            if state.lid.status == .needsHelper { return "End automatic mode, then check the helper in Settings." }
            return "A recent reading is required. Keep the lid open and check again."
        }()
        DetailLine(icon: "exclamationmark.triangle", title: "Check lid sleep", text: text, warning: true)
        HStack {
            Button("Check Again", action: model.recheck)
            Button("Lid & Safety…") { model.route(.settings(.lid)) }
        }
    }

    @ViewBuilder private var actions: some View {
        if state.changingLid {
            HStack(spacing: 8) {
                Spacer()
                ProgressView().controlSize(.small)
                Text("Checking…").foregroundStyle(Color.subtext)
                Spacer()
            }.frame(height: 31)
        } else if state.paused {
            if state.canEndMode {
                Button { model.endMode() } label: { Text("Retry Restoring Lid Sleep").frame(maxWidth: .infinity) }
                    .buttonStyle(SteelKey())
            } else {
                Button { model.resume() } label: { Text("Resume with Lid Open").frame(maxWidth: .infinity) }
                    .buttonStyle(SteelKey())
            }
        } else if state.canEndMode {
            HStack(spacing: 9) {
                Button(state.lid.restoring ? "Retry Restore" : "End Closed-Lid Mode", action: model.endMode)
                    .buttonStyle(SteelKey(secondary: true))
                Button { model.pause() } label: { Text("Pause AgentWake").frame(maxWidth: .infinity) }.buttonStyle(SteelKey())
            }
            if state.lid.automatic {
                Text("Pausing turns off automatic mode until you turn it on again.")
                    .font(.system(size: 12)).foregroundStyle(Color.subtext).fixedSize(horizontal: false, vertical: true)
            }
        } else if travel {
            Button { model.pause() } label: { Text("Pause AgentWake and Check").frame(maxWidth: .infinity) }
                .buttonStyle(SteelKey())
        } else if pluggedIn, !state.deskCandidates.isEmpty, state.normalSettingConfirmed,
                  let helper = model.helperState, helper != .ready {
            Button { consent = true } label: { Text("Review Helper…").frame(maxWidth: .infinity) }
                .buttonStyle(SteelKey()).disabled(model.isolated)
        } else if !state.normalSettingConfirmed && state.lid.value == 0 {
            Button { model.recheck() } label: { Text("Check Lid Sleep Again").frame(maxWidth: .infinity) }
                .buttonStyle(SteelKey())
        } else {
            Button { model.startDesk(until: end, sessions: state.deskCandidates) } label: {
                Text("Request Closed-Lid Mode").frame(maxWidth: .infinity)
            }.buttonStyle(SteelKey()).disabled(!canRequest)
        }
    }
}

struct HelperConsent: View {
    @ObservedObject var model: WakeModel
    let automatic: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let safety = model.snapshot.settings.safety
        VStack(alignment: .leading, spacing: 16) {
            Instrument(title: automatic ? "Turn on automatic mode?" : "Install the lid helper?",
                       subtitle: automatic ? "Applies to this and future agent sessions, including after a restart."
                       : "You’ll choose when to start a desk session.", size: 48)
            DetailLine(icon: "lock", title: "Administrator access",
                       text: "The helper runs as a system service until removed in Lid & Safety. macOS may ask for approval. Other programs running as your user can also request a temporary lid setting change.")
            DetailLine(icon: "powerplug", title: "Keep your Mac ventilated",
                       text: automatic
                       ? "Leave it on a hard surface with airflow. Automatic mode can work on battery down to \(safety.batteryFloorPercent)%."
                       : "Leave it plugged in on a hard surface with airflow. A desk session ends when external power is lost.")
            DetailLine(icon: "clock", title: "Time and temperature limits",
                       text: "Closed-lid mode turns off at \(safety.maxLidClosedHours) hr, critical thermal pressure or sustained verified heat above the cutoff. A setting check can’t guarantee what the Mac will do.")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(SteelKey(secondary: true))
                Button(automatic ? "Turn On Automatic Mode" : "Install Helper") {
                    dismiss()
                    if automatic { model.enableAutomatic() } else { model.changeHelper(remove: false) }
                }.buttonStyle(SteelKey())
            }
        }
        .padding(24).frame(width: 466).fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(Color.ink).background(Color.panel)
    }
}
