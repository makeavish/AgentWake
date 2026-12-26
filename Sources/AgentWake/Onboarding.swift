import AgentWakeCore
import SwiftUI

struct Onboarding: View {
    @ObservedObject var model: WakeModel
    @AccessibilityFocusState private var heading: Bool

    var body: some View {
        Group {
            switch model.screen {
            case .welcome: welcome
            case .choose: choose
            case .review, .verify: ConnectionPage(model: model, heading: $heading)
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
        .onChange(of: model.screen) { _ in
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
                Text("With the lid open, your Mac stays awake\nwhile your local agents work.\nWhen the work ends, it can sleep again.")
                    .font(.system(size: 16)).lineSpacing(3)
                    .foregroundStyle(Color.subtext).multilineTextAlignment(.center)
            }
            Spacer(minLength: 18)
            Button("Choose Agents", action: model.choose)
                .buttonStyle(SteelKey(large: true)).keyboardShortcut(.defaultAction)
                .padding(.bottom, 32)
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
                                Text(instructions(for: agent))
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
            HStack(spacing: 10) {
                Button("Set Up Later") { model.completeSetup() }
                    .buttonStyle(QuietButton())
                    .help("Close setup without editing agent files. Connect later in Settings → Agents.")
                Spacer()
                Button("Review Changes…") { model.review() }
                    .buttonStyle(SteelKey()).keyboardShortcut(.defaultAction).disabled(model.selected.isEmpty)
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        }.padding(.horizontal, 26).padding(.top, 48).padding(.bottom, 22)
    }

    private func instructions(for agent: AgentKind) -> String {
        switch agent {
        case .claudeCode: "Verify the connection in a new local session."
        case .codexCLI: "Review the commands in Codex with /hooks."
        case .antigravityCLI: "Follow tasks in the terminal and local T3 Code profiles."
        case .antigravityDesktop: "Follow local tasks in the Antigravity app. The IDE is excluded."
        }
    }
}
