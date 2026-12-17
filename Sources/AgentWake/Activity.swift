import AgentWakeCore
import SwiftUI

struct SessionRow: View {
    let session: SessionLine
    let now: Date
    var expanded = false

    var body: some View {
        let row = session.row
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 11) {
                AgentMark(agent: row.agent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.name).fontWeight(.semibold)
                    Text(session.detail).foregroundStyle(Color.subtext).font(.system(size: 12)).monospacedDigit()
                }
                Spacer()
                if let last = row.lastEventAt {
                    Text("Seen \(WakeTime.elapsed(last, at: now))")
                        .font(.system(size: 12)).foregroundStyle(Color.subtext).monospacedDigit()
                }
            }
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    if let preview = session.taskPreview {
                        Text(verbatim: preview).foregroundStyle(Color.ink)
                            .privacySensitive().padding(.bottom, 3)
                    }
                    if let start = row.turnStartedAt {
                        Text("Turn started \(WakeTime.time(start, relativeTo: now)).")
                    }
                    if let wait = row.waitingSince, let end = row.waitingUntil {
                        Text("Waiting since \(WakeTime.time(wait, relativeTo: now)). Return to the \(row.agent.displayName) session that requested input.")
                        Text(end <= now
                             ? "The 15-minute grace period ended. Other work can still keep your Mac awake."
                             : "The 15-minute grace period ends at \(WakeTime.time(end, relativeTo: now)).")
                    }
                }.font(.system(size: 12)).foregroundStyle(Color.subtext).padding(.leading, 36)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 11).accessibilityElement(children: .combine)
    }
}

struct Activity: View {
    @ObservedObject var model: WakeModel

    var body: some View {
        let state = model.snapshot
        VStack(alignment: .leading, spacing: 16) {
            Instrument(title: model.lastRun ? "Last run" : state.status.title,
                       subtitle: model.lastRun ? "Recent session events since AgentWake opened." : state.status.detail,
                       signal: model.lastRun ? .idle : state.status.signal)
            ScrollView {
                if model.lastRun {
                    Surface {
                        ForEach(Array(state.activity.recent.enumerated()), id: \.offset) { index, event in
                            if index > 0 { Divider() }
                            HStack(spacing: 11) {
                                AgentMark(agent: event.agent)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(event.agent.displayName).fontWeight(.semibold)
                                    Text(event.reason.summary).font(.system(size: 12)).foregroundStyle(Color.subtext)
                                }
                                Spacer()
                                Text(WakeTime.time(event.time, relativeTo: state.now))
                                    .monospacedDigit().foregroundStyle(Color.subtext)
                            }.padding(13).accessibilityElement(children: .combine)
                        }
                    }
                } else if state.sessions.isEmpty {
                    DetailLine(icon: "moon", title: "No active tasks",
                               text: "There’s no agent work to show. Start a new turn in a connected agent.")
                        .padding(.vertical, 14)
                } else {
                    Surface {
                        ForEach(state.sessions, id: \.row.localID) { session in
                            if state.sessions.first != session { Divider() }
                            SessionRow(session: session, now: state.now, expanded: true).padding(.horizontal, 14)
                        }
                    }
                }
            }
            HStack {
                if state.activity.recent.isEmpty {
                    Button { model.route(.settings(.agents)) } label: {
                        Label("Agent Settings…", systemImage: "gearshape")
                    }
                    .help("Connect an agent or check whether its hooks are working.")
                } else {
                    Button { model.lastRun.toggle() } label: {
                        if model.lastRun {
                            Label("Show Activity", systemImage: "chevron.backward")
                        } else {
                            Label("Show Last Run", systemImage: "clock.arrow.circlepath")
                        }
                    }
                    .help(state.help(for: model.lastRun ? .activity : .lastRun))
                }
                Spacer()
                Button("Step Away…") { model.route(.stepAway) }
                    .help(state.help(for: .stepAway))
            }
            .buttonStyle(.bordered).controlSize(.large)
        }
        .padding(.horizontal, 22).padding(.top, 47).padding(.bottom, 20)
        .foregroundStyle(Color.ink).background(Color.panel).ignoresSafeArea()
    }
}

private extension LeaseCloseReason {
    var summary: String {
        switch self {
        case .finished: "Turn ended"
        case .failed: "Agent reported a failure"
        case .interrupted: "Turn interrupted"
        case .idle: "Agent went idle"
        case .sessionEnded: "Session ended"
        case .processExited: "Agent process exited"
        case .stale: "No recent activity"
        case .expired: "Time limit reached"
        case .releasedByUser: "Released manually"
        }
    }
}
