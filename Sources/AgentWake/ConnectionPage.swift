import AgentWakeCore
import SwiftUI

struct ConnectionPage: View {
    @ObservedObject var model: WakeModel
    let heading: AccessibilityFocusState<Bool>.Binding
    @ViewState private var expanded: Set<AgentKind> = []
    @ViewState private var privacy = false
    private var verifying: Bool { model.screen == .verify }
    private var firstSetup: Bool { !model.snapshot.settings.hasCompletedOnboarding }
    private var multiple: Bool { model.selected.count > 1 }
    private var complete: Bool {
        verifying && !model.selected.isEmpty && model.selected.allSatisfy { agent in
            if case .verified = model.verification(agent) { return true }
            return false
        }
    }
    private var name: String { multiple ? "\(model.selected.count) agents" : model.selected.first?.displayName ?? "agent" }
    private var title: String {
        if !verifying { return "Connect \(name)?" }
        if !complete { return "Check a full turn" }
        return "\(name) connected"
    }
    private var introduction: String {
        if complete { return "AgentWake saw a task start and finish in \(multiple ? "each agent" : name)." }
        if verifying { return "The commands are installed. Run a short task in each agent and let it finish." }
        return "These commands run locally when your agents send events. Check each file before connecting."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Instrument(title: title, subtitle: introduction, size: complete ? 60 : 47)
                .accessibilityFocused(heading)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Surface {
                        ForEach(model.reviews) { review in
                            if review.id != model.reviews.first?.id { Divider() }
                            agentCard(review).padding(.horizontal, 14).padding(.vertical, 12)
                        }
                    }
                    if verifying {
                        let revisit = firstSetup ? "Resume this check from the moon in the menu bar." : "Check again in Settings → Agents."
                        Text(complete ? "Look for the moon in the menu bar to see when your Mac is being kept awake."
                             : "\(revisit) Approve only entries that match the commands shown here.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .foregroundStyle(Color.subtext).font(.system(size: 12))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 3).padding(.bottom, 5)
            }
            if !verifying {
                Text("Hooks receive the full event. AgentWake never saves prompts or tool input and output. Optional task previews stay in memory.")
                    .font(.system(size: 12)).foregroundStyle(Color.subtext)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: 8) {
                if !verifying {
                    Button("What stays on this Mac?") { privacy = true }
                        .buttonStyle(QuietButton())
                        .popover(isPresented: $privacy) {
                            Text("Event type and time, agent and host, session and process IDs, task counts and a salted folder hash. Disconnect an agent in Settings to remove hooks that no other connection uses.")
                                .frame(width: 264, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(16)
                        }
                }
                Spacer()
                if complete {
                    Button("Done") { model.completeSetup() }.buttonStyle(SteelKey()).keyboardShortcut(.defaultAction)
                } else if verifying {
                    Button("Troubleshoot…") { model.route(.settings(.agents)) }.buttonStyle(QuietButton())
                    if firstSetup {
                        Button("Don’t Remind Me") { model.completeSetup() }
                            .buttonStyle(QuietButton())
                            .help("Leave the hooks installed. You can verify them later in Settings → Agents.")
                    }
                    Button(firstSetup ? "Finish Later" : "Close") { model.completeSetup(later: true) }
                        .buttonStyle(SteelKey(secondary: true))
                } else {
                    Button("Back", action: model.choose).buttonStyle(SteelKey(secondary: true))
                    Button("Connect \(name)", action: model.connect)
                        .buttonStyle(SteelKey())
                }
            }
        }
        .padding(.horizontal, 24).padding(.top, 45).padding(.bottom, 21)
        .onChange(of: verifying) { _ in expanded = []; privacy = false }
    }

    @ViewBuilder private func agentCard(_ review: IntegrationReview) -> some View {
        let agent = review.agent
        let progress = model.verification(agent)
        let verified = verifying && { if case .verified = progress { true } else { false } }()
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 9) {
                AgentMark(agent: agent)
                Text(agent.displayName).font(.system(size: 14, weight: .semibold))
                Spacer()
                if verified {
                    Label("Connected", systemImage: "checkmark").fontWeight(.medium)
                }
            }.foregroundStyle(Color.ink)
            if verifying {
                if !verified {
                    switch progress {
                    case .started(let otherStop):
                        Text(otherStop ? "A different turn ended. Waiting for the matching Stop." : "Start received. Waiting for this task to finish.")
                            .foregroundStyle(Color.ink).fontWeight(.medium)
                    case .waiting where agent == .antigravityCLI:
                        Text("Run a short task in the Antigravity CLI or a connected T3 Code profile. Let the reply finish.")
                            .fixedSize(horizontal: false, vertical: true)
                    case .waiting where agent == .antigravityDesktop:
                        Text("In Antigravity, choose This Computer. Ask a short question in a new conversation and let the reply finish.")
                            .fixedSize(horizontal: false, vertical: true)
                    default:
                        Text(agent == .codexCLI
                             ? "Open /hooks in Codex. Check and trust each matching entry, including UserPromptSubmit and Stop. Run a short task."
                             : "Open a new local \(agent.displayName) session. Check AgentWake in /hooks, then run a short task.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                ForEach(review.files, id: \.url) { file in
                    fileChange(file, review: review)
                }
                if agent == .antigravityDesktop {
                    Text("To detect cancellations, AgentWake reads the active conversation’s status from Antigravity’s local database.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !verified {
                DisclosureGroup(isExpanded: Binding(
                    get: { expanded.contains(agent) },
                    set: { if $0 { expanded.insert(agent) } else { expanded.remove(agent) } }
                )) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(review.command).font(.system(size: 11, design: .monospaced)).foregroundStyle(Color.ink)
                        Text(review.definitions).font(.system(size: 11, design: .monospaced))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .padding(9).background(Color.recess, in: RoundedRectangle(cornerRadius: 7))
                } label: {
                    Text("\(verifying ? "Compare" : "Preview") \(agent.displayName) commands")
                        .fontWeight(.medium).foregroundStyle(Color.ink)
                }
            }
        }
    }

    private func fileChange(_ file: IntegrationFileReview, review: IntegrationReview) -> some View {
        let verb = !file.changes ? "Keep" : file.exists ? "Update" : "Create"
        let legacy = file.url.pathExtension == "toml"
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verb).fontWeight(.medium)
                Text(file.url.compactPath).font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if file.url.path != file.target.path {
                Text("Linked to \(file.target.compactPath)").textSelection(.enabled)
            }
            if review.agent.isAntigravity {
                Text(file.summary.joined(separator: " "))
            } else if !file.changes {
                Text("The commands already match. No edits needed.")
            } else if legacy {
                Text("Remove AgentWake’s old block and restore the previous notify command.")
            } else {
                Text("Install commands for \(review.eventCount) event types.")
            }
            if file.backup { Text("Back up first. Keep the latest three copies beside the file.") }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
