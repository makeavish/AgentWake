import Foundation

/// Shared by the menu bar, settings and their accessibility descriptions.
public enum MoonSignal: String, Sendable {
    case idle, armed, open, checking, verified, paused, warning
}

public struct WakeStatus: Equatable, Sendable {
    public let title: String
    public let detail: String
    public let signal: MoonSignal

    public init(_ title: String, _ detail: String, _ signal: MoonSignal) {
        self.title = title
        self.detail = detail
        self.signal = signal
    }

    public var accessibilityLabel: String { "AgentWake status: \(title). \(detail)" }
}

public struct SessionLine: Equatable, Sendable {
    public let name: String
    public let detail: String
    public let row: SessionSummaryRow
    public let taskPreview: String?

    public var needsInput: Bool { row.waitingSince != nil }
}

public enum MenuAction: Equatable, Sendable {
    case finishSetup, finishSample, activity, lastRun, deskSession, checkLid, endMode, stopTimer, timers
    case pause, resume, repair(AgentKind), settings, quit
}

public struct MenuEntry: Equatable, Sendable {
    public let action: MenuAction
    public let title: String
    public let enabled: Bool

    init(_ action: MenuAction, _ title: String, enabled: Bool = true) {
        self.action = action
        self.title = title
        self.enabled = enabled
    }
}

public enum WakeTime {
    public static func time(_ date: Date, relativeTo now: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDate(date, inSameDayAs: now) { return time }
        if let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now),
           Calendar.current.isDate(date, inSameDayAs: tomorrow) { return "\(time) tomorrow" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    public static func elapsed(_ date: Date, at now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        switch minutes {
        case 0: return "just now"
        case 1..<60: return "\(minutes) min ago"
        case 60..<1440: return "\(minutes / 60) hr ago"
        default: return date.formatted(date: .abbreviated, time: .shortened)
        }
    }

    public static func countdown(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

public struct MenuBarModel: Equatable, Sendable {
    public var activity: AgentActivitySnapshot
    public var lid: LidObservation
    public var settings: AgentWakeSettings
    public var assertions: AssertionManagerSnapshot
    public var sample: SampleRun.State
    public var power: PowerSource
    public var now: Date
    public var changingLid: Bool
    public var busy: Bool

    public init(
        activity: AgentActivitySnapshot, lid: LidObservation, settings: AgentWakeSettings,
        assertions: AssertionManagerSnapshot, sample: SampleRun.State, power: PowerSource,
        now: Date, changingLid: Bool = false, busy: Bool = false
    ) {
        self.activity = activity
        self.lid = lid
        self.settings = settings
        self.assertions = assertions
        self.sample = sample
        self.power = power
        self.now = now
        self.changingLid = changingLid
        self.busy = busy
    }

    public var hold: AgentAggregateHoldState { activity.holdState }
    public var paused: Bool { hold.isPaused || hold.isSafetyCutoffActive }
    public var canEndMode: Bool { lid.automatic || lid.deskDeadline != nil || lid.restoring }
    public var hasVerifiedLid: Bool {
        !changingLid && !paused && lid.verifiedHold(at: now) &&
            (lid.deskDeadline == nil || power == .ac)
    }
    public var normalSettingConfirmed: Bool {
        guard !canEndMode, !changingLid, lid.value == 0, let checked = lid.checkedAt else { return false }
        return checked <= now && now.timeIntervalSince(checked) <= 30
    }
    public var released: Bool {
        !canEndMode && !assertions.isHolding && !hold.shouldHold && !sample.holding
    }
    public var setup: SetupProgress? {
        settings.setup ?? (settings.hasCompletedOnboarding ? nil : SetupProgress(.welcome))
    }

    // A completed test can survive a restart. Codex can revoke hook trust
    // in between, so show current delivery independently of that history.
    public func lastEvent(for agent: AgentKind) -> Date? {
        guard let saved = settings.integrationStates[agent.id], saved.status == .installed,
              settings.agents.contains(where: { $0.id == agent.id && $0.isEnabled }),
              settings.integrationSuppressions[agent.id]?.doNotAutoInstall != true,
              let date = activity.lastEventAtByAgent[agent], date >= saved.updatedAt else { return nil }
        return date
    }

    public var waitingForCodexWork: Bool {
        let id = AgentKind.codexCLI.id
        return settings.integrationStates[id]?.status == .installed &&
            settings.agents.contains { $0.id == id && $0.isEnabled } &&
            settings.integrationSuppressions[id]?.doNotAutoInstall != true && lastEvent(for: .codexCLI) == nil
    }

    public var sessions: [SessionLine] {
        let rows = activity.rows.filter { $0.activity != nil && $0.activity != .idle }
        let counts = Dictionary(grouping: rows, by: \.agent)
        var indices: [AgentKind: Int] = [:]
        return rows.map { row in
            indices[row.agent, default: 0] += 1
            var name = row.agent.displayName
            if (counts[row.agent]?.count ?? 0) > 1 { name += " \(indices[row.agent] ?? 1)" }
            let detail: String
            if let end = row.waitingUntil {
                let minutes = Int(ceil(end.timeIntervalSince(now) / 60))
                detail = paused ? "Needs input" : minutes > 0
                    ? "Needs input · \(minutes) min left" : "Needs input · grace ended"
            } else {
                switch row.activity {
                case .working: detail = "Working"
                case .waitingForUser: detail = "Needs input"
                case .waitingReleased: detail = "Waiting · released"
                case .backgroundWork: detail = "Background work"
                case .heldWhileOpen: detail = "Held while open"
                default: detail = "Idle"
                }
            }
            let preview = settings.showTaskPreviews ? row.localID.flatMap { activity.taskPreviews[$0] } : nil
            return SessionLine(name: name, detail: detail, row: row, taskPreview: preview)
        }
    }

    public var deskCandidates: Set<UUID> {
        guard !paused, assertions.isHolding else { return [] }
        let eligible = hold.deskSessionIDs
        return Set(activity.rows.compactMap { row in
            guard row.activity != .heldWhileOpen, let id = row.localID, eligible.contains(id) else { return nil }
            return id
        })
    }

    /// Opening the duration picker is separate from starting the session.
    /// The latter requires a fresh readback and the approved helper.
    public var canOfferDeskSession: Bool {
        guard !canEndMode, !paused, !changingLid, power == .ac, !deskCandidates.isEmpty else { return false }
        switch lid.status {
        case .off, .cutoff: return true
        default: return false
        }
    }

    /// A new conversation cannot extend an existing desk session.
    public var deskSessionRows: [SessionLine] {
        let covered = lid.deskDeadline == nil ? deskCandidates : lid.deskSessions.intersection(hold.deskSessionIDs)
        return sessions.filter { $0.row.localID.map(covered.contains) == true }
    }

    /// The pane reports the setting separately from open-lid wake requests.
    public var lidStatus: WakeStatus {
        if changingLid || canEndMode { return status }
        switch lid.status {
        case .off, .cutoff: break
        default: return status
        }
        if paused && !released {
            return WakeStatus("Release unconfirmed", "Keep the lid open and check again", .warning)
        }
        guard normalSettingConfirmed, let checked = lid.checkedAt else {
            return WakeStatus("Check lid sleep", "Keep the lid open until the setting is confirmed", .checking)
        }
        let time = WakeTime.time(checked, relativeTo: now)
        let detail = paused ? "Checked \(time) · Wake requests released" : "Checked \(time)"
        return WakeStatus("Lid sleep is on", detail, paused ? .paused : .idle)
    }

    public var status: WakeStatus {
        if changingLid { return WakeStatus("Checking lid sleep…", "Keep the lid open", .checking) }
        if lid.restoring { return WakeStatus("Restore unconfirmed", "Keep the lid open · Check again", .warning) }
        if sample == .releaseUnconfirmed || (!hold.shouldHold && !assertions.desiredShouldHold && assertions.isHolding) {
            return WakeStatus("Release unconfirmed", "Check the current requests", .warning)
        }
        switch lid.status {
        case .heldByOther: return WakeStatus("Lid sleep disabled", "Owner unknown · Setting left alone", .warning)
        case .unknown: return WakeStatus("Lid setting unknown", "Keep the lid open · Check again", .warning)
        case .needsHelper: return WakeStatus("Helper needs attention", "Keep the lid open · Check Settings", .warning)
        case .active:
            guard hasVerifiedLid else {
                return WakeStatus("Check lid sleep again", "Keep the lid open", .warning)
            }
            let mode: String
            if let end = lid.settlingUntil {
                mode = "Releasing by \(WakeTime.time(min(end, lid.deskDeadline ?? .distantFuture), relativeTo: now))"
            } else if let end = lid.deskDeadline {
                mode = "Desk session · until \(WakeTime.time(end, relativeTo: now))"
            } else {
                mode = sessions.contains(where: \.needsInput) ? "Automatic mode · Input needed" : "Automatic mode"
            }
            return WakeStatus("Lid sleep is off", mode, .verified)
        case .off, .armedIdle, .cutoff:
            break
        }
        if paused {
            let end = settings.manualOverrides.first { $0.overrideKind == .pauseAll && $0.isActive(at: now) }?.expiresAt
            let detail = end.map { "Until \(WakeTime.time($0, relativeTo: now))" } ?? "Until you resume"
            return WakeStatus("AgentWake paused", detail, .paused)
        }
        if case .cutoff(let reason) = lid.status {
            return WakeStatus("Closed-lid mode ended", "Keep the lid open · \(reason.shortName)", .warning)
        }
        if case .running(let seconds) = sample {
            return WakeStatus("Idle sleep prevented", "Sample · \(WakeTime.countdown(seconds)) left · Lid open", .open)
        }
        if hold.shouldHold {
            guard assertions.isHolding else {
                if assertions.lastErrorDescription != nil {
                    return WakeStatus("Couldn’t prevent sleep", "macOS declined the request", .warning)
                }
                return WakeStatus("Requesting idle wake…", "Keep the lid open", .checking)
            }
            if lid.automatic && !hold.heldSessionIDs.isEmpty {
                return WakeStatus("Checking lid sleep…", "Keep the lid open", .checking)
            }
            let detail = hold.isManuallyKeepingAwake
                ? hold.manualKeepAwakeExpiresAt.map { "Until \(WakeTime.time($0, relativeTo: now))" } ?? "Until stopped"
                : "\(hold.heldSessionIDs.count) active \(hold.heldSessionIDs.count == 1 ? "session" : "sessions")"
            return WakeStatus("Idle sleep prevented", "Lid open · \(detail)", .open)
        }
        if lid.automatic { return WakeStatus("Automatic mode ready", "Waiting for agent work", .armed) }
        if sessions.contains(where: \.needsInput) { return WakeStatus("Waiting for input", "Idle sleep allowed", .idle) }
        if setup != nil { return WakeStatus("Setup in progress", "Continue from this menu", .idle) }
        return WakeStatus("AgentWake is idle", "No active sleep requests", .idle)
    }

    /// Fold a single ordinary task into the heading. Safety and recovery
    /// messages, deadlines and requests for input always take precedence.
    public var menuHeader: (status: WakeStatus, rows: [SessionLine]) {
        let current = status
        let rows = sessions
        guard rows.count == 1, let task = rows.first, task.row.activity == .working,
              task.row.isHolding, !task.needsInput, assertions.isHolding, hold.shouldHold,
              !hold.isManuallyKeepingAwake, !sample.holding, lid.settlingUntil == nil,
              lid.deskDeadline == nil, current.signal == .verified || current.signal == .open
        else { return (current, rows) }

        let agent = task.row.agent == .codexCLI ? "Codex" : task.name
        let detail = current.signal == .verified ? "Lid sleep is off · Automatic" : "Keep the lid open"
        return (WakeStatus("Awake for \(agent)", detail, current.signal), [])
    }

    public var pauseNote: String? {
        lid.automatic ? "Automatic mode stays off after you resume" : nil
    }

    public func help(for action: MenuAction) -> String {
        switch action {
        case .deskSession:
            return "Choose how long to keep this plugged-in Mac awake with the lid closed for current tasks."
        case .checkLid:
            return "Check the lid sleep setting and see the result in Lid & Safety."
        case .endMode:
            return lid.restoring
                ? "Try to restore lid sleep again. Keep the lid open until the check succeeds."
                : "Restore lid sleep. AgentWake can still keep your Mac awake with the lid open."
        case .timers:
            return "Keep your Mac awake with the lid open, even when agents are idle."
        case .stopTimer:
            return "End the manual timer. Active agents can still keep your Mac awake."
        case .pause:
            return lid.automatic
                ? "Stop timers and turn off automatic mode. Your agents keep running."
                : "Release wake requests and stop timers. Your agents keep running."
        case .resume:
            return "Resume keeping your Mac awake for agent work. Automatic mode stays off."
        case .activity:
            return "See which agents are working or waiting for your input."
        case .lastRun:
            return "See when recent tasks ended and why."
        case .finishSample:
            return "End the one-minute sample and release its wake request."
        case .finishSetup:
            return "Continue setting up AgentWake where you left off."
        case .repair(let agent):
            return "Review the connection to \(agent.displayName) and check its hook settings."
        case .settings:
            return "Manage agent connections, notifications, and lid settings."
        case .quit:
            return "Release AgentWake’s wake requests and quit. Your agents keep running."
        }
    }

    public var controls: [MenuEntry] {
        var items = [MenuEntry]()
        func add(_ action: MenuAction, _ title: String, enabled: Bool = true) {
            items.append(MenuEntry(action, title, enabled: enabled && !busy))
        }
        if sample.holding { add(.finishSample, "Finish Sample") }
        if let setup { add(.finishSetup, setup.menuTitle(in: settings)) }
        for agent in AgentKind.allCases {
            let state = settings.integrationStates[agent.id]
            if state?.status == .failed || state?.status == .degraded {
                add(.repair(agent), "Check \(agent.displayName) Setup…")
            }
        }
        if canOfferDeskSession {
            add(.deskSession, "Start Desk Session…")
        } else if !lid.restoring && (paused || lid.needsAttention || (lid.status == .active && !hasVerifiedLid)) {
            add(.checkLid, "Check Lid Sleep…", enabled: !changingLid)
        }
        if canEndMode { add(.endMode, lid.restoring ? "Retry Restoring Lid Sleep" : "End Closed-Lid Mode", enabled: !changingLid) }
        if paused {
            add(.resume, "Resume with Lid Open", enabled: !canEndMode)
        } else {
            if hold.isManuallyKeepingAwake { add(.stopTimer, "Stop Manual Timer") }
            add(.timers, "Keep Awake For")
            add(.pause, "Pause AgentWake")
        }
        return items
    }

    public var footer: [MenuEntry] {
        var result = [MenuEntry]()
        if !sessions.isEmpty { result.append(MenuEntry(.activity, "Show Activity…")) }
        if !activity.recent.isEmpty { result.append(MenuEntry(.lastRun, "Show Last Run…")) }
        result.append(MenuEntry(.settings, "Settings…"))
        result.append(MenuEntry(.quit, "Quit AgentWake", enabled: !busy))
        return result
    }
}

public extension LidCutoffReason {
    var shortName: String {
        switch self {
        case .battery: "Battery limit"
        case .externalPower: "Power disconnected"
        case .temperature: "Temperature limit"
        case .thermalPressure: "Critical thermal pressure"
        case .timeLimit: "Time limit"
        }
    }
}
