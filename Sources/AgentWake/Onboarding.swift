import AgentWakeCore
import SwiftUI

struct Onboarding: View {
    @ObservedObject var model: WakeModel
    @AccessibilityFocusState private var heading: Bool
    @ViewState private var sawAgentPicker = false

    var body: some View {
        Group {
            switch model.screen {
            case .welcome: welcome
            case .sample: SamplePage(model: model, heading: $heading)
            case .choose: choose
            case .review, .verify: ConnectionPage(model: model, heading: $heading)
            case .manual: manual
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.panel)
        .foregroundStyle(Color.ink)
        .disabled(model.busy)
        .overlay(alignment: .topTrailing) {
            if model.busy { ProgressView().controlSize(.small).padding(12).accessibilityLabel("Working") }
        }
        .ignoresSafeArea()
        .onAppear { heading = true }
        .onChange(of: model.screen) { screen in
            if screen == .welcome { sawAgentPicker = false }
            heading = false
            DispatchQueue.main.async { heading = true }
        }
    }

    private var welcome: some View {
        VStack(spacing: 0) {
            NightSky()
            Spacer(minLength: 6)
            VStack(spacing: 10) {
                Text("Let your agents finish.")
                    .font(.system(size: 33, weight: .semibold)).tracking(-0.9)
                    .accessibilityAddTraits(.isHeader).accessibilityFocused($heading)
                Text("With the lid open, your Mac stays awake\nwhile Claude Code or Codex works.\nWhen the work ends, it can sleep again.")
                    .font(.system(size: 16)).lineSpacing(3)
                    .foregroundStyle(Color.subtext).multilineTextAlignment(.center)
            }
            Spacer(minLength: 18)
            VStack(spacing: 7) {
                if model.snapshot.paused {
                    Button("Continue to Setup", action: model.choose)
                        .buttonStyle(SteelKey(large: true)).keyboardShortcut(.defaultAction)
                    Text("Resume AgentWake to try the sample.").foregroundStyle(Color.subtext).frame(height: 26)
                } else {
                    Button("Try a Sample Run", action: model.sample)
                        .buttonStyle(SteelKey(large: true)).keyboardShortcut(.defaultAction)
                        .accessibilityHint("Prevents idle sleep for one minute with your lid open. Leaves agent files untouched.")
                    Button("Skip to Setup", action: model.choose).buttonStyle(QuietButton())
                }
            }.padding(.bottom, 23)
        }
    }

    private var choose: some View {
        VStack(alignment: .leading, spacing: 18) {
            Instrument(title: "Choose your agents",
                       subtitle: "AgentWake can follow local sessions automatically. Review the changes before you connect.")
                .accessibilityFocused($heading)
            Surface {
                ForEach(AgentKind.allCases) { agent in
                    if agent != AgentKind.allCases.first { Divider() }
                    Toggle(isOn: Binding(get: { model.selected.contains(agent) },
                                         set: { model.select(agent, enabled: $0) })) {
                        HStack(spacing: 12) {
                            AgentMark(agent: agent)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(agent.displayName).font(.system(size: 14, weight: .semibold))
                                Text(agent == .claudeCode
                                     ? "Verify the connection in a new local session."
                                     : "Review the commands in Codex with /hooks.")
                                    .foregroundStyle(Color.subtext).font(.system(size: 12))
                            }
                            Spacer()
                            if model.snapshot.settings.integrationStates[agent.id]?.status == .installed {
                                Text("Installed").font(.caption).foregroundStyle(Color.subtext)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .toggleStyle(.checkbox)
                    .padding(.horizontal, 16).frame(minHeight: 68)
                }
            }
            Surface { LoginItemRow(model: model, onboarding: true) }
                .onAppear { sawAgentPicker = true }
            HStack(spacing: 10) {
                Button { model.sample() } label: { Label("Try for 1 Minute", systemImage: "timer") }
                    .buttonStyle(QuietButton()).disabled(model.snapshot.paused)
                Spacer()
                Button("Use Manually", action: model.useManually).buttonStyle(SteelKey(secondary: true))
                Button("Review Changes…") { model.review() }
                    .buttonStyle(SteelKey()).keyboardShortcut(.defaultAction).disabled(model.selected.isEmpty)
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        }.padding(.horizontal, 26).padding(.top, 48).padding(.bottom, 22)
    }

    private var manual: some View {
        VStack(spacing: 16) {
            MoonTile(signal: .idle, size: 76)
            Text("You’re ready to use timers.").font(.system(size: 26, weight: .semibold)).tracking(-0.6)
                .accessibilityAddTraits(.isHeader).accessibilityFocused($heading)
            Text("Choose the moon in the menu bar, then Keep Awake For.\nKeep the lid open while the timer runs.")
                .multilineTextAlignment(.center).font(.system(size: 15)).foregroundStyle(Color.subtext).lineSpacing(3)
            Text("You can connect agents later in Settings. Existing connections stay as they are.")
                .multilineTextAlignment(.center).foregroundStyle(Color.subtext).frame(width: 380)
            // The sample can lead directly to timers without the agent picker.
            if !sawAgentPicker {
                Surface { LoginItemRow(model: model, onboarding: true) }.frame(width: 460)
            }
            Button("Done") { model.completeSetup() }.buttonStyle(SteelKey(large: true)).keyboardShortcut(.defaultAction)
            Button("Back to Agents", action: model.choose).buttonStyle(QuietButton())
        }.padding(.top, 24)
    }
}

private struct SamplePage: View {
    @ObservedObject var model: WakeModel
    let heading: AccessibilityFocusState<Bool>.Binding
    private var state: SampleRun.State { model.snapshot.sample }
    private var otherWork: Bool { model.snapshot.assertions.isHolding || model.snapshot.canEndMode }
    private var running: Bool { if case .running = state { true } else { false } }
    private var failed: Bool { state == .declined || state == .releaseUnconfirmed }
    private var signal: MoonSignal { failed ? .warning : (running ? .open : .idle) }

    private var title: String {
        switch state {
        case .running: "Keeping your Mac awake"
        case .declined: "Couldn’t start the sample"
        case .releaseUnconfirmed: "Release unconfirmed"
        default: otherWork ? "The sample ended" : "Your Mac can sleep again"
        }
    }

    private var detail: String {
        switch state {
        case .running: "Keep the lid open. Your display can turn off\nwhile the sample runs for up to a minute."
        case .declined: "macOS didn’t grant the request. Try again\nor continue to setup without a sample."
        case .releaseUnconfirmed: "The sample has a one-minute system limit.\nTry ending it again."
        default: otherWork ? "Your existing requests are still active.\nThe sample left them alone."
            : "AgentWake released the sample request.\nIt does the same when the last agent finishes."
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 5) {
                HStack(spacing: 13) {
                    Spacer()
                    Image(nsImage: MenuSymbol.image(signal)).frame(width: 36, height: 29)
                        .background(Color.primary.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                    Image(systemName: "battery.100percent")
                    Image(systemName: "wifi")
                    Image(systemName: "magnifyingglass")
                    Text(model.snapshot.now, style: .time).fontWeight(.medium)
                }
                .padding(.horizontal, 14).frame(width: 382, height: 29)
                .background(Color.recess, in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
                Surface {
                    HStack(spacing: 10) {
                        MoonTile(signal: signal, size: 38)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(running ? "Idle sleep prevented" : failed ? "Check the request" : "Sample finished")
                                .font(.system(size: 14, weight: .semibold))
                            Text("Lid open · One-minute sample").foregroundStyle(Color.subtext)
                        }
                    }.padding(13)
                    Divider()
                    HStack {
                        Label("Sample run", systemImage: "terminal")
                        Spacer()
                        if case .running(let seconds) = state {
                            Text(WakeTime.countdown(seconds)).monospacedDigit().fontWeight(.semibold)
                                .accessibilityLabel("\(seconds) seconds remaining")
                        } else if failed {
                            Text("Check").foregroundStyle(Color.caution)
                        } else {
                            Label("Ended", systemImage: "checkmark").foregroundStyle(Color.subtext)
                        }
                    }.padding(.horizontal, 15).padding(.vertical, 10)
                }.frame(width: 298).shadow(color: .black.opacity(0.09), radius: 7, y: 4)
            }.frame(height: 218).padding(.top, 12)
            VStack(spacing: 13) {
                Text(title).font(.system(size: 28, weight: .semibold)).tracking(-0.75)
                    .accessibilityAddTraits(.isHeader).accessibilityFocused(heading)
                Text(detail).multilineTextAlignment(.center).font(.system(size: 16)).lineSpacing(4)
                    .foregroundStyle(Color.subtext)
            }
            Spacer(minLength: 14)
            VStack(spacing: 7) {
                if running || failed {
                    Button(state == .declined ? "Try Again" : "Finish Sample") {
                        if state == .declined { model.sample() } else { model.finishSample() }
                    }.buttonStyle(SteelKey(large: true)).keyboardShortcut(.defaultAction)
                    Button(running ? "Stop and Go to Setup" : "Continue to Setup", action: model.leaveSample)
                        .buttonStyle(QuietButton()).disabled(state == .releaseUnconfirmed)
                } else {
                    Button("Continue to Setup", action: model.leaveSample)
                        .buttonStyle(SteelKey(large: true)).keyboardShortcut(.defaultAction)
                    Button("Use Manually", action: model.useManually).buttonStyle(QuietButton())
                }
            }.padding(.bottom, 23)
        }
    }
}
