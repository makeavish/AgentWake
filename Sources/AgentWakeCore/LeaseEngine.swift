import Foundation

/// Identifies one running process. The start time guards against PID reuse.
public struct ProcessRef: Codable, Hashable, Sendable {
    public var pid: Int32
    public var startTime: Date?

    public init(pid: Int32, startTime: Date? = nil) {
        self.pid = pid
        self.startTime = startTime
    }
}

/// What the app can observe about an agent process without hooks.
/// Used only to decide whether a silent turn has really gone quiet.
public struct ProcessEvidence: Equatable, Sendable {
    /// CPU seconds the process and its descendants used over `windowSeconds`.
    /// Nil until enough samples exist.
    public var cpuSecondsInWindow: Double?
    public var windowSeconds: TimeInterval
    /// Start time of the youngest descendant that is still running. A process
    /// spawned after the last hook event is a tool call still in flight.
    public var newestDescendantStart: Date?

    public init(cpuSecondsInWindow: Double?, windowSeconds: TimeInterval, newestDescendantStart: Date? = nil) {
        self.cpuSecondsInWindow = cpuSecondsInWindow
        self.windowSeconds = windowSeconds
        self.newestDescendantStart = newestDescendantStart
    }
}

public struct LeasePolicy: Equatable, Sendable {
    /// How long a turn that is waiting on the user keeps the Mac awake.
    public var waitingGrace: TimeInterval
    /// A turn with no hook events for this long is closed, but only if the
    /// agent process also looks quiet. Silence alone never closes a turn early.
    public var staleAfter: TimeInterval
    /// Same, for sessions whose agent process is unknown.
    public var staleAfterWithoutEvidence: TimeInterval
    /// Absolute ceiling for a single turn.
    public var maxTurnAge: TimeInterval
    /// Hold after `Stop` when only background shells or monitors are running.
    public var backgroundShellGrace: TimeInterval
    /// Hold after `Stop` when background agents are running.
    public var backgroundAgentCap: TimeInterval
    /// Events without a turn id that arrive this soon after a close are stragglers.
    public var lateEventWindow: TimeInterval
    /// CPU seconds per evidence window below which a process counts as quiet.
    public var quietCPUSeconds: Double
    /// A tool's process starts a moment before the hook that reports it is
    /// stamped. While a tool is outstanding, a child started this close to its
    /// hook counts as that tool.
    public var toolStartSlack: TimeInterval
    public var closedTurnMemory: Int
    /// How long a session with no open work stays listed.
    public var idleSessionRetention: TimeInterval

    public init(
        waitingGrace: TimeInterval = 15 * 60,
        staleAfter: TimeInterval = 30 * 60,
        staleAfterWithoutEvidence: TimeInterval = 2 * 60 * 60,
        maxTurnAge: TimeInterval = 24 * 60 * 60,
        backgroundShellGrace: TimeInterval = 30 * 60,
        backgroundAgentCap: TimeInterval = 6 * 60 * 60,
        lateEventWindow: TimeInterval = 10,
        quietCPUSeconds: Double = 0.5,
        toolStartSlack: TimeInterval = 5,
        closedTurnMemory: Int = 64,
        idleSessionRetention: TimeInterval = 60 * 60
    ) {
        self.waitingGrace = waitingGrace
        self.staleAfter = staleAfter
        self.staleAfterWithoutEvidence = staleAfterWithoutEvidence
        self.maxTurnAge = maxTurnAge
        self.backgroundShellGrace = backgroundShellGrace
        self.backgroundAgentCap = backgroundAgentCap
        self.lateEventWindow = lateEventWindow
        self.quietCPUSeconds = quietCPUSeconds
        self.toolStartSlack = toolStartSlack
        self.closedTurnMemory = closedTurnMemory
        self.idleSessionRetention = idleSessionRetention
    }
}

public enum LeaseCloseReason: String, Codable, Equatable, Sendable {
    case finished
    case failed
    case interrupted
    case idle
    case sessionEnded
    case processExited
    case stale
    case expired
    case releasedByUser
}

public enum TurnLeaseState: Equatable, Sendable {
    case working
    case waitingForUser(since: Date)
}

public struct TurnLease: Equatable, Sendable {
    public var id: String
    public var openedAt: Date
    public var lastActivityAt: Date
    public var state: TurnLeaseState
    /// Tools reported as started and not yet as finished, by tool id, with
    /// when each started. A turn waiting on a tool is not abandoned while the
    /// tool's process is alive, however long ago other activity moved on.
    public var outstandingTools: [String: Date] = [:]
    /// Tools whose finish was read before their start. Start and finish hooks
    /// of a quick tool run at the same time and can land in either order.
    var toolsFinishedFirst: [String] = []
    // Lives exactly as long as the corresponding open turn. No wake decision
    // or event deduplication depends on its presence.
    var taskPreview: TaskPreview?
    var lastSubmissionAt: Date?
    /// A terminal update can end a wait it reported, but not an ask_question tool.
    var waitingForTerminalConfirmation = false

    public var toolOutstandingSince: Date? {
        outstandingTools.values.min()
    }
}

public struct BackgroundHold: Equatable, Sendable {
    public var since: Date
    public var agentTasks: Int
    public var otherTasks: Int
}

public enum SessionLeaseOrigin: String, Codable, Equatable, Sendable {
    case hooks
    case manual
}

/// What a session is doing, as shown to the user.
public enum SessionActivity: Equatable, Sendable {
    case working
    case waitingForUser
    case waitingReleased
    case backgroundWork
    case heldWhileOpen
    case idle
}

public struct SessionLease: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let agent: AgentKind
    public let sessionID: String
    public var origin: SessionLeaseOrigin
    /// The agent process, once known.
    public var process: ProcessRef?
    /// True once two separate hook runs agreed on `process`.
    public var processConfirmed: Bool
    /// Ancestors common to every hook run so far, nearest first.
    public var candidateAncestry: [ProcessRef]
    public var turns: [String: TurnLease]
    public var subagents: [String: Date]
    public var background: BackgroundHold?
    public var holdWhileOpen: Bool
    public var firstSeenAt: Date
    public var lastEventAt: Date
    public var lastEventKind: HookAdapterEventKind?
    public var lastCloseReason: LeaseCloseReason?
    public var lastCloseAt: Date?
    var closedTurnIDs: [String]
    /// A timeout is an estimate. An explicit Stop is stronger evidence.
    struct TurnClosure: Equatable, Sendable {
        let time: Date
        let reason: LeaseCloseReason
    }
    /// Closed turns that later work may reopen. A turn missing here stays closed.
    var reopenableAfter: [String: TurnClosure] = [:]
    /// The latest hook time seen from this session.
    var newestEventTime: Date?
    /// agy sends synchronous hooks with no turn ID. An older delivery must
    /// never cross a later start or end in the same conversation.
    var antigravityBoundary: Date?
    var antigravityTurn: AntigravityTurn?

    public var hasOpenWork: Bool {
        !turns.isEmpty || !subagents.isEmpty || background != nil || holdWhileOpen
    }
}

/// Decides whether the Mac should be held awake, from agent hook events.
///
/// A turn is a lease. It opens when a turn starts and ends only on a real end
/// signal: the agent says it stopped, failed, was interrupted or went idle, the
/// session ended, or the agent process exited. A lack of events is not an end
/// signal; it only closes a turn after a long window in which the agent process
/// also looked quiet.
///
/// Not thread-safe. The owner serialises access.
public final class LeaseEngine {
    public static let implicitTurnID = "_"

    public var policy: LeasePolicy
    public private(set) var sessions: [SessionLease] = []
    public private(set) var pauseAllExpiresAt: Date?
    public private(set) var manualPauseAllExpiresAt: Date?
    public private(set) var manualSafetyCutoffExpiresAt: Date?
    public private(set) var manualKeepAwakeExpiresAt: Date?
    public private(set) var manualKeepAwakeIsIndefinite = false
    public private(set) var safetyCutoffActive = false
    /// Most recent evidence of hook delivery. Codex needs an actual work
    /// signal because legacy completion notifications can arrive on their own.
    public private(set) var lastEventAtByAgent: [AgentKind: Date] = [:]

    public init(policy: LeasePolicy = LeasePolicy()) {
        self.policy = policy
    }

    // MARK: - Events

    public func apply(_ event: HookAdapterEvent, at now: Date) {
        apply(event, at: now, preview: nil)
    }

    func clearTaskPreviews() {
        for index in sessions.indices {
            for key in sessions[index].turns.keys {
                sessions[index].turns[key]?.taskPreview = nil
            }
        }
    }

    func apply(_ event: HookAdapterEvent, at now: Date, preview: TaskPreview?) {
        guard event.schemaVersion == 1 || event.schemaVersion == 2 else {
            return
        }

        // When the hook ran, which can be well before it is read here: hooks
        // run in the background, and events wait in the spool while the app is
        // not running.
        let eventTime = min(event.occurredAt ?? now, now)
        let sessionID = sessionIdentifier(for: event)
        let turnID = turnIdentifier(for: event)
        if event.agent.isAntigravity,
           !acceptAntigravity(event, sessionID: sessionID, time: eventTime, now: now) { return }
        // Codex runs PostModelRequest asynchronously. It can be stamped after
        // Stop for the very response that ended the turn. Ignore it before it
        // changes either the hold or the last work time. Model activity still
        // discovers unseen turns and can recover a turn closed by a timeout.
        if event.agent == .codexCLI, event.event == .activity, event.isModelResponse == true,
           event.subagentID == nil, let turnID,
           let index = sessionIndex(agent: event.agent, sessionID: sessionID),
           sessions[index].closedTurnIDs.contains(turnID) {
            switch sessions[index].reopenableAfter[turnID]?.reason {
            case .stale, .expired: break
            default: return
            }
        }
        if event.agent == .claudeCode || (event.event.reportsWork && !event.isAntigravityStatus) {
            lastEventAtByAgent[event.agent] = max(lastEventAtByAgent[event.agent] ?? .distantPast, eventTime)
        }

        switch event.event {
        case .sessionStarted:
            // Diagnostic only. An open CLI is not work.
            let index = ensureSession(agent: event.agent, sessionID: sessionID, at: now)
            noteEvent(event, at: index, now: now)

        case .turnStarted, .agentResumed:
            let index = ensureSession(agent: event.agent, sessionID: sessionID, at: now)
            noteEvent(event, at: index, now: now)
            let key = openOrRefreshTurn(turnID, at: index, now: now, activityAt: eventTime, canOpen: true, isExplicitStart: true)
            if event.event == .turnStarted, let key,
               eventTime >= (sessions[index].turns[key]?.lastSubmissionAt ?? .distantPast) {
                sessions[index].turns[key]?.taskPreview = preview
                sessions[index].turns[key]?.lastSubmissionAt = eventTime
            }

        case .toolStarted, .toolFinishedContinuing, .toolFailedContinuing, .activity:
            let index = ensureSession(agent: event.agent, sessionID: sessionID, at: now)
            noteEvent(event, at: index, now: now)
            if let subagentID = event.subagentID, sessions[index].subagents[subagentID] != nil {
                sessions[index].subagents[subagentID] = eventTime
            }
            // An unseen turn means the app started mid-turn, so it may open one.
            // A subagent's events do not reopen a closed turn: its work is held
            // as a subagent, and nothing would close the turn again.
            let key = openOrRefreshTurn(
                turnID,
                at: index,
                now: now,
                activityAt: eventTime,
                canOpen: true,
                canReopen: event.subagentID == nil,
                isExplicitStart: false
            )
            if let key {
                noteTool(event, in: key, at: index, eventTime: eventTime)
            }

        case .waitingForUser:
            guard let index = sessionIndex(agent: event.agent, sessionID: sessionID) else {
                return
            }
            noteEvent(event, at: index, now: now)
            let key = resolvedOpenTurnKey(turnID, at: index)
            if let key, sessions[index].turns[key] != nil {
                if case .working = sessions[index].turns[key]!.state {
                    sessions[index].turns[key]!.state = .waitingForUser(since: now)
                    sessions[index].turns[key]!.waitingForTerminalConfirmation = event.isAntigravityStatus
                } else if !event.isAntigravityStatus {
                    sessions[index].turns[key]!.waitingForTerminalConfirmation = false
                }
            }

        case .turnFinished, .turnFailed, .turnInterrupted:
            let reason: LeaseCloseReason
            switch event.event {
            case .turnFailed:
                reason = .failed
            case .turnInterrupted:
                reason = .interrupted
            default:
                reason = .finished
            }

            // Find the session by its id, or failing that by the turn it names
            // (Codex's legacy notify reports only a turn).
            let index: Int?
            if event.integrationSessionId?.isEmpty == false {
                // An end event can be the first thing seen from a session. Keep
                // it, so that its start arriving late does not open a hold for
                // work that is already over.
                index = turnID == nil
                    ? sessionIndex(agent: event.agent, sessionID: sessionID)
                    : ensureSession(agent: event.agent, sessionID: sessionID, at: now)
            } else {
                index = turnID.flatMap { sessionIndex(agent: event.agent, holdingTurn: $0) }
            }
            guard let index else {
                return
            }

            if let turnID, sessions[index].closedTurnIDs.contains(turnID) {
                // This turn already ended. Hooks run in the background and can
                // arrive out of order or more than once; a late or repeated end
                // event must not touch whatever turn is running now.
                if event.event == .turnFinished, event.occurredAt != nil,
                   let after = sessions[index].reopenableAfter[turnID], eventTime >= after.time {
                    // A later `Stop` for the same turn. Work stamped before it
                    // is over too, even if that work has yet to arrive.
                    sessions[index].reopenableAfter[turnID] = .init(time: eventTime, reason: .finished)
                    if eventTime >= sessions[index].newestEventTime ?? eventTime {
                        // Nothing newer has been seen from the session, so its
                        // count of background tasks is the current one.
                        sessions[index].newestEventTime = eventTime
                        applyBackgroundReport(event, at: index, now: now)
                    }
                }
                return
            }

            sessions[index].lastEventAt = now
            sessions[index].lastEventKind = event.event
            sessions[index].newestEventTime = max(sessions[index].newestEventTime ?? eventTime, eventTime)
            // Remember a finish seen before its start without turning the
            // sender (possibly an older notify wrapper) into an open agent.
            if event.integrationSessionId?.isEmpty == false,
               sessions[index].hasOpenWork || (event.backgroundAgentTasks ?? 0) > 0 || (event.backgroundOtherTasks ?? 0) > 0 {
                adoptAncestry(from: event, at: index)
            }
            // `Stop` is not always final: another Stop hook, or `/goal`, can send
            // the agent back to work under the same turn id. Work stamped after
            // this `Stop` reopens the turn; a straggler stamped before it does not.
            let finishedAt = event.event == .turnFinished && event.occurredAt != nil ? eventTime : nil
            closeTurn(turnID, at: index, reason: reason, now: now, reopenableAfter: finishedAt)

            if event.event == .turnFinished {
                applyBackgroundReport(event, at: index, now: now)
            } else {
                // An interrupt or failure stops the agent's own helpers too.
                sessions[index].subagents = [:]
                sessions[index].background = nil
            }

        case .sessionIdle:
            guard let index = sessionIndex(agent: event.agent, sessionID: sessionID) else {
                return
            }
            noteEvent(event, at: index, now: now)
            closeEverything(at: index, reason: .idle, now: now, keepManualHold: true)

        case .subagentStarted:
            let index = ensureSession(agent: event.agent, sessionID: sessionID, at: now)
            noteEvent(event, at: index, now: now)
            if let subagentID = event.subagentID {
                sessions[index].subagents[subagentID] = now
            }

        case .subagentFinished:
            guard let index = sessionIndex(agent: event.agent, sessionID: sessionID) else {
                return
            }
            noteEvent(event, at: index, now: now)
            if let subagentID = event.subagentID {
                sessions[index].subagents[subagentID] = nil
            }

        case .sessionFinished:
            guard let index = sessionIndex(agent: event.agent, sessionID: sessionID) else {
                return
            }
            noteEvent(event, at: index, now: now)
            closeEverything(at: index, reason: .sessionEnded, now: now, keepManualHold: false)
            forgetProcess(at: index)
        }
    }

    /// Call when a watched process has exited.
    public func processExited(_ process: ProcessRef, at now: Date, isAlive: (ProcessRef) -> Bool = { _ in false }) {
        for index in sessions.indices where sessions[index].process == process {
            if sessions[index].processConfirmed || !sessions[index].hasOpenWork || sessions[index].origin == .manual {
                closeEverything(at: index, reason: .processExited, now: now, keepManualHold: false)
                forgetProcess(at: index)
                continue
            }

            // During work the first guess can be a short-lived wrapper. After
            // the work ends, a surviving host is not evidence of an open agent.
            let remaining = sessions[index].candidateAncestry.filter { $0 != process }
            sessions[index].candidateAncestry = remaining
            if let next = remaining.first(where: isAlive) {
                sessions[index].process = next
            } else {
                closeEverything(at: index, reason: .processExited, now: now, keepManualHold: false)
                forgetProcess(at: index)
            }
        }
    }

    /// The agent is gone, so its ancestors say nothing about what runs this
    /// session next. Kept, a resume from the same shell would share only the
    /// shell with them, and the shell would be taken for the agent.
    private func forgetProcess(at index: Int) {
        sessions[index].process = nil
        sessions[index].processConfirmed = false
        sessions[index].candidateAncestry = []
    }

    // MARK: - Manual controls

    /// Holds the Mac awake for as long as `process` runs, regardless of hooks.
    @discardableResult
    public func holdWhileOpen(agent: AgentKind, process: ProcessRef, at now: Date) -> Bool {
        // Several conversations can share a process. Ending any one of them
        // must not end the user's explicit process-lifetime hold.
        if let index = sessions.firstIndex(where: { $0.origin == .manual && $0.process == process }) {
            guard !sessions[index].holdWhileOpen else {
                return false
            }
            sessions[index].holdWhileOpen = true
            return true
        }

        sessions.append(
            SessionLease(
                id: UUID(),
                agent: agent,
                sessionID: "process:\(process.pid)",
                origin: .manual,
                process: process,
                processConfirmed: true,
                candidateAncestry: [process],
                turns: [:],
                subagents: [:],
                background: nil,
                holdWhileOpen: true,
                firstSeenAt: now,
                lastEventAt: now,
                lastEventKind: nil,
                lastCloseReason: nil,
                lastCloseAt: nil,
                closedTurnIDs: []
            )
        )
        return true
    }

    /// Ends every hold now. New turns hold again; the turns released here do not.
    public func releaseAll(at now: Date) {
        for index in sessions.indices {
            closeEverything(at: index, reason: .releasedByUser, now: now, keepManualHold: false)
        }
    }

    /// Disconnected hooks won't send stops. A separate, explicit hold on
    /// the process still ends on exit unless the entire agent is disabled.
    func stopMonitoring(_ agent: AgentKind, includingManualHolds: Bool = true) {
        sessions.removeAll { $0.agent == agent && (includingManualHolds || $0.origin == .hooks) }
        lastEventAtByAgent[agent] = nil
    }

    func releaseProcessHolds(at now: Date) {
        for index in sessions.indices where sessions[index].holdWhileOpen {
            sessions[index].holdWhileOpen = false
            if !sessions[index].hasOpenWork {
                sessions[index].lastCloseAt = now
                sessions[index].lastCloseReason = .releasedByUser
            }
        }
    }

    public func pauseAll(until expiresAt: Date?) {
        pauseAllExpiresAt = expiresAt ?? .distantFuture
    }

    public func clearPauseAll() {
        pauseAllExpiresAt = nil
    }

    public func setSafetyCutoffActive(_ isActive: Bool) {
        safetyCutoffActive = isActive
    }

    public func applyManualOverrides(_ overrides: [ManualOverride], at now: Date) {
        let activeOverrides = overrides.filter { $0.isActive(at: now) }
        manualPauseAllExpiresAt = activeOverrides
            .filter { $0.overrideKind == .pauseAll }
            .map { $0.expiresAt ?? .distantFuture }
            .max()
        manualSafetyCutoffExpiresAt = activeOverrides
            .filter { $0.overrideKind == .safetyCutoff }
            .map { $0.expiresAt ?? .distantFuture }
            .max()

        let keepAwakeOverrides = activeOverrides.filter { $0.overrideKind == .keepAwake }
        manualKeepAwakeIsIndefinite = keepAwakeOverrides.contains { $0.expiresAt == nil }
        manualKeepAwakeExpiresAt = manualKeepAwakeIsIndefinite
            ? nil
            : keepAwakeOverrides.compactMap(\.expiresAt).max()
    }

    // MARK: - Time

    /// Expires waits, long-quiet turns and old sessions.
    /// `evidence` returns nil when nothing is known about a process.
    public func refresh(at now: Date, evidence: (ProcessRef) -> ProcessEvidence? = { _ in nil }) {
        if let pauseAllExpiresAt, pauseAllExpiresAt <= now {
            self.pauseAllExpiresAt = nil
        }
        if let manualPauseAllExpiresAt, manualPauseAllExpiresAt <= now {
            self.manualPauseAllExpiresAt = nil
        }
        if let manualSafetyCutoffExpiresAt, manualSafetyCutoffExpiresAt <= now {
            self.manualSafetyCutoffExpiresAt = nil
        }
        if let manualKeepAwakeExpiresAt, manualKeepAwakeExpiresAt <= now {
            self.manualKeepAwakeExpiresAt = nil
            manualKeepAwakeIsIndefinite = false
        }

        for index in sessions.indices {
            let processEvidence = sessions[index].process.flatMap(evidence)

            for (key, turn) in sessions[index].turns {
                if now.timeIntervalSince(turn.openedAt) >= policy.maxTurnAge {
                    closeTurnKey(key, at: index, reason: .expired, now: now)
                    continue
                }

                // agy starts child processes to repaint the terminal even
                // while a question remains unanswered. It reports approvals.
                if !sessions[index].agent.isAntigravity, case .waitingForUser(let since) = turn.state,
                   let newestStart = processEvidence?.newestDescendantStart,
                   newestStart > since {
                    // The user answered and the tool is running. No hook reports
                    // that until the tool finishes.
                    sessions[index].turns[key]!.state = .working
                    sessions[index].turns[key]!.lastActivityAt = now
                    continue
                }

                let silence = now.timeIntervalSince(turn.lastActivityAt)
                switch isQuiet(processEvidence, since: turn.lastActivityAt, toolSince: turn.toolOutstandingSince) {
                case .some(true):
                    if silence >= policy.staleAfter {
                        closeTurnKey(key, at: index, reason: .stale, now: now)
                    }
                case .some(false):
                    break
                case .none:
                    if silence >= policy.staleAfterWithoutEvidence {
                        closeTurnKey(key, at: index, reason: .stale, now: now)
                    }
                }
            }

            for (subagentID, lastActivity) in sessions[index].subagents {
                let silence = now.timeIntervalSince(lastActivity)
                // A subagent's last event may be the start of a tool it is still running.
                let quiet = isQuiet(processEvidence, since: lastActivity, toolSince: lastActivity)
                let limit = quiet == true ? policy.staleAfter : policy.staleAfterWithoutEvidence
                if quiet != false, silence >= limit {
                    sessions[index].subagents[subagentID] = nil
                }
            }

            if let background = sessions[index].background {
                let age = now.timeIntervalSince(background.since)
                let limit = background.agentTasks > 0 ? policy.backgroundAgentCap : policy.backgroundShellGrace
                if age >= limit {
                    sessions[index].background = nil
                    sessions[index].lastCloseReason = .expired
                    sessions[index].lastCloseAt = now
                }
            }
        }

        sessions.removeAll { session in
            guard !session.hasOpenWork else {
                return false
            }
            // Keep a finished session briefly so its closed turns are remembered
            // and a straggling event cannot reopen them.
            let retention = session.process == nil ? min(policy.idleSessionRetention, 5 * 60) : policy.idleSessionRetention
            return now.timeIntervalSince(max(session.lastEventAt, session.lastCloseAt ?? session.lastEventAt)) >= retention
        }
    }

    // MARK: - Reading state

    public func contributesToHold(_ session: SessionLease, at now: Date) -> Bool {
        session.holdWhileOpen || hasCurrentWork(session, at: now)
    }

    private func hasCurrentWork(_ session: SessionLease, at now: Date) -> Bool {
        if session.background != nil || !session.subagents.isEmpty {
            return true
        }
        return session.turns.values.contains { turn in
            switch turn.state {
            case .working:
                return true
            case .waitingForUser(let since):
                return now.timeIntervalSince(since) < policy.waitingGrace
            }
        }
    }

    public func activity(of session: SessionLease, at now: Date) -> SessionActivity {
        if session.turns.values.contains(where: { $0.state == .working }) || !session.subagents.isEmpty {
            return .working
        }
        if session.background != nil {
            return .backgroundWork
        }
        if session.holdWhileOpen {
            return .heldWhileOpen
        }
        let waits = session.turns.values.compactMap { turn -> Date? in
            if case .waitingForUser(let since) = turn.state {
                return since
            }
            return nil
        }
        if let latest = waits.max() {
            return now.timeIntervalSince(latest) < policy.waitingGrace ? .waitingForUser : .waitingReleased
        }
        return .idle
    }

    public func aggregateHoldState(at now: Date) -> AgentAggregateHoldState {
        let isManualSafetyCutoffActive = manualSafetyCutoffExpiresAt.map { $0 > now } ?? false
        if safetyCutoffActive || isManualSafetyCutoffActive {
            return AgentAggregateHoldState(shouldHold: false, heldSessionIDs: [], isSafetyCutoffActive: true)
        }

        let isPaused = pauseAllExpiresAt.map { $0 > now } ?? false
        let isManuallyPaused = manualPauseAllExpiresAt.map { $0 > now } ?? false
        if isPaused || isManuallyPaused {
            return AgentAggregateHoldState(shouldHold: false, heldSessionIDs: [], isPaused: true)
        }

        let held = sessions.filter { contributesToHold($0, at: now) }
        let heldSessionIDs = held.map(\.id)
        let deskIDs = Set(held.filter { $0.origin == .hooks && hasCurrentWork($0, at: now) }.map(\.id))
        let isKeepingAwake = manualKeepAwakeIsIndefinite || (manualKeepAwakeExpiresAt.map { $0 > now } ?? false)
        if isKeepingAwake {
            return AgentAggregateHoldState(
                shouldHold: true,
                heldSessionIDs: heldSessionIDs,
                deskSessionIDs: deskIDs,
                isManuallyKeepingAwake: true,
                manualKeepAwakeExpiresAt: manualKeepAwakeIsIndefinite ? nil : manualKeepAwakeExpiresAt
            )
        }

        return AgentAggregateHoldState(shouldHold: !heldSessionIDs.isEmpty, heldSessionIDs: heldSessionIDs, deskSessionIDs: deskIDs)
    }

    /// Processes whose exit should be reported through `processExited`.
    public var watchedProcesses: Set<ProcessRef> {
        Set(sessions.compactMap(\.process))
    }

    // MARK: - Internals

    private func acceptAntigravity(_ event: HookAdapterEvent, sessionID: String, time: Date, now: Date) -> Bool {
        let existing = sessionIndex(agent: event.agent, sessionID: sessionID)
        // Terminal and database status can only update work opened by native hooks.
        if event.isAntigravityStatus {
            guard let i = existing, sessions[i].hasOpenWork,
                  time >= sessions[i].newestEventTime ?? .distantPast else { return false }
            switch event.event {
            case .agentResumed:
                guard let turn = sessions[i].turns.values.first, case .waitingForUser = turn.state,
                      turn.waitingForTerminalConfirmation else { return false }
            case .sessionIdle where sessions[i].antigravityTurn != nil:
                // The database describes the last observed hook. The poll time
                // can be later than the next prompt's still-unpublished hook.
                sessions[i].antigravityBoundary = sessions[i].newestEventTime
                return true
            case .waitingForUser, .sessionIdle: break
            default: return false
            }
        }
        // A background command can finish after cancellation or Stop.
        // Only a following PreInvocation can report a new turn.
        switch event.event {
        case .toolFinishedContinuing, .waitingForUser:
            guard let existing, !sessions[existing].turns.isEmpty else { return false }
        case .subagentFinished where existing == nil: return false
        default: break
        }
        let index = existing ?? ensureSession(agent: event.agent, sessionID: sessionID, at: now)
        // A released turn can still report background work or a child.
        // Only a later top-level prompt can start holding again.
        if !sessions[index].hasOpenWork, sessions[index].lastCloseReason == .releasedByUser {
            guard event.event == .turnStarted, time > sessions[index].lastCloseAt ?? .distantPast else { return false }
        }
        if let boundary = sessions[index].antigravityBoundary, time <= boundary { return false }
        if !sessions[index].hasOpenWork || event.event == .turnStarted || event.antigravityTurn != nil {
            sessions[index].antigravityTurn = event.antigravityTurn
        }
        switch event.event {
        case .turnStarted, .turnFinished, .turnFailed, .turnInterrupted, .sessionIdle:
            sessions[index].antigravityBoundary = time
        default: break
        }
        return true
    }

    private func sessionIdentifier(for event: HookAdapterEvent) -> String {
        if let sessionID = event.integrationSessionId, !sessionID.isEmpty {
            return sessionID
        }
        if let process = event.ancestry?.first {
            return "process:\(process.pid)"
        }
        if let pid = event.pid {
            return "process:\(pid)"
        }
        return "unknown"
    }

    private func turnIdentifier(for event: HookAdapterEvent) -> String? {
        // Each invocation zero is a fresh turn, even after a missing Stop.
        // Subsequent unnamed tool and end events use the one open turn.
        if event.agent.isAntigravity, event.event == .turnStarted { return event.eventID }
        guard let turnID = event.turnID, !turnID.isEmpty else {
            return nil
        }
        return turnID
    }

    private func sessionIndex(agent: AgentKind, sessionID: String) -> Int? {
        sessions.firstIndex { $0.agent == agent && $0.sessionID == sessionID && $0.origin == .hooks }
    }

    private func sessionIndex(agent: AgentKind, holdingTurn turnID: String) -> Int? {
        sessions.firstIndex { $0.agent == agent && $0.origin == .hooks && $0.turns[turnID] != nil }
    }

    private func ensureSession(agent: AgentKind, sessionID: String, at now: Date) -> Int {
        if let index = sessionIndex(agent: agent, sessionID: sessionID) {
            return index
        }

        sessions.append(
            SessionLease(
                id: UUID(),
                agent: agent,
                sessionID: sessionID,
                origin: .hooks,
                process: nil,
                processConfirmed: false,
                candidateAncestry: [],
                turns: [:],
                subagents: [:],
                background: nil,
                holdWhileOpen: false,
                firstSeenAt: now,
                lastEventAt: now,
                lastEventKind: nil,
                lastCloseReason: nil,
                lastCloseAt: nil,
                closedTurnIDs: []
            )
        )
        return sessions.index(before: sessions.endIndex)
    }

    private func noteEvent(_ event: HookAdapterEvent, at index: Int, now: Date) {
        let eventTime = min(event.occurredAt ?? now, now)
        // A database poll has no hook timestamp of its own.
        if !event.isAntigravityStatus || sessions[index].antigravityTurn == nil {
            sessions[index].newestEventTime = max(sessions[index].newestEventTime ?? eventTime, eventTime)
        }
        sessions[index].lastEventAt = now
        sessions[index].lastEventKind = event.event
        adoptAncestry(from: event, at: index)
    }

    /// Works out which ancestor of the hook is the agent, without knowing its name.
    /// Each hook run has its own shell or wrapper; the agent is the nearest
    /// ancestor that every run shares.
    private func adoptAncestry(from event: HookAdapterEvent, at index: Int) {
        var ancestry = event.ancestry ?? []
        if ancestry.isEmpty, let pid = event.pid {
            ancestry = [ProcessRef(pid: pid, startTime: event.processStartTime)]
        }
        guard !ancestry.isEmpty else {
            return
        }

        if sessions[index].candidateAncestry.isEmpty {
            sessions[index].candidateAncestry = ancestry
            sessions[index].process = ancestry.first
            sessions[index].processConfirmed = false
            return
        }

        let common = sessions[index].candidateAncestry.filter { candidate in
            ancestry.contains { matches($0, candidate) }
        }
        guard let nearest = common.first else {
            // A different process tree is now reporting this session, for example
            // after a resume in a new terminal. Start again from this run.
            sessions[index].candidateAncestry = ancestry
            sessions[index].process = ancestry.first
            sessions[index].processConfirmed = false
            return
        }

        sessions[index].candidateAncestry = common
        sessions[index].process = nearest
        sessions[index].processConfirmed = true
    }

    private func matches(_ lhs: ProcessRef, _ rhs: ProcessRef) -> Bool {
        guard lhs.pid == rhs.pid else {
            return false
        }
        guard let lhsStart = lhs.startTime, let rhsStart = rhs.startTime else {
            return true
        }
        return abs(lhsStart.timeIntervalSince(rhsStart)) < 1
    }

    /// Returns the key of the turn that was opened or refreshed, if any.
    @discardableResult
    private func openOrRefreshTurn(
        _ turnID: String?,
        at index: Int,
        now: Date,
        activityAt: Date,
        canOpen: Bool,
        canReopen: Bool = true,
        isExplicitStart: Bool
    ) -> String? {
        if let turnID {
            if let turn = sessions[index].turns[turnID] {
                sessions[index].turns[turnID]!.lastActivityAt = max(turn.lastActivityAt, activityAt)
                sessions[index].turns[turnID]!.state = .working
                return turnID
            }
            guard canOpen else {
                return nil
            }
            if sessions[index].closedTurnIDs.contains(turnID) {
                guard canReopen, let after = sessions[index].reopenableAfter[turnID], activityAt > after.time else {
                    return nil
                }
                sessions[index].closedTurnIDs.removeAll { $0 == turnID }
                sessions[index].reopenableAfter[turnID] = nil
            }
            if isExplicitStart {
                // A session runs one turn at a time. A new prompt means any turn
                // still open never got its end signal, for example after Esc.
                for key in Array(sessions[index].turns.keys) {
                    closeTurnKey(key, at: index, reason: .interrupted, now: now)
                }
                sessions[index].background = nil
            } else {
                // The turn was opened before its id was known.
                sessions[index].turns[Self.implicitTurnID] = nil
            }
            sessions[index].turns[turnID] = TurnLease(
                id: turnID,
                openedAt: activityAt,
                lastActivityAt: activityAt,
                state: .working
            )
            return turnID
        }

        // No turn id: fall back to one implicit turn per session.
        if let openKey = sessions[index].turns.keys.sorted().first {
            sessions[index].turns[openKey]!.lastActivityAt = max(sessions[index].turns[openKey]!.lastActivityAt, activityAt)
            sessions[index].turns[openKey]!.state = .working
            return openKey
        }
        guard canOpen else {
            return nil
        }
        if !isExplicitStart, !sessions[index].agent.isAntigravity,
           let lastCloseAt = sessions[index].lastCloseAt,
           now.timeIntervalSince(lastCloseAt) < policy.lateEventWindow {
            return nil
        }
        if !isExplicitStart, sessions[index].lastCloseReason == .releasedByUser {
            return nil
        }
        sessions[index].turns[Self.implicitTurnID] = TurnLease(
            id: Self.implicitTurnID,
            openedAt: activityAt,
            lastActivityAt: activityAt,
            state: .working
        )
        if isExplicitStart {
            sessions[index].background = nil
        }
        return Self.implicitTurnID
    }

    /// Pairs a tool's start with its finish by tool id, in whichever order the
    /// two hooks are read. Without an id, one unnamed tool is tracked.
    private func noteTool(_ event: HookAdapterEvent, in key: String, at index: Int, eventTime: Date) {
        guard var turn = sessions[index].turns[key] else {
            return
        }
        let toolID = event.toolID ?? ""
        switch event.event {
        case .toolStarted:
            if let early = turn.toolsFinishedFirst.firstIndex(of: toolID) {
                turn.toolsFinishedFirst.remove(at: early)
            } else {
                turn.outstandingTools[toolID] = eventTime
            }
        case .toolFinishedContinuing, .toolFailedContinuing:
            if turn.outstandingTools.removeValue(forKey: toolID) == nil, event.toolID != nil {
                turn.toolsFinishedFirst.append(toolID)
                if turn.toolsFinishedFirst.count > 32 {
                    turn.toolsFinishedFirst.removeFirst()
                }
            }
        default:
            break
        }
        sessions[index].turns[key] = turn
    }

    private func resolvedOpenTurnKey(_ turnID: String?, at index: Int) -> String? {
        if let turnID, sessions[index].turns[turnID] != nil {
            return turnID
        }
        if turnID == nil {
            return sessions[index].turns.keys.sorted().first
        }
        return nil
    }

    /// An end event that names a turn closes that turn, plus the unnamed turn
    /// if one was opened before its id was known. An end event with no turn id
    /// closes everything the session has open.
    private func closeTurn(
        _ turnID: String?,
        at index: Int,
        reason: LeaseCloseReason,
        now: Date,
        reopenableAfter: Date? = nil
    ) {
        let keys: [String]
        if let turnID {
            rememberClosed(turnID, at: index)
            sessions[index].reopenableAfter[turnID] = reopenableAfter.map { .init(time: $0, reason: reason) }
            keys = [turnID, Self.implicitTurnID]
        } else {
            keys = Array(sessions[index].turns.keys)
        }
        for key in keys {
            closeTurnKey(key, at: index, reason: reason, now: now)
        }
        sessions[index].lastCloseReason = reason
        sessions[index].lastCloseAt = now
    }

    private func closeTurnKey(_ key: String, at index: Int, reason: LeaseCloseReason, now: Date) {
        guard sessions[index].turns[key] != nil else {
            return
        }
        sessions[index].turns[key] = nil
        if key != Self.implicitTurnID {
            rememberClosed(key, at: index)
            if reason == .stale || reason == .expired {
                // Closed on a guess that the turn was abandoned. A later event
                // from it proves otherwise.
                sessions[index].reopenableAfter[key] = .init(time: now, reason: reason)
            }
        }
        sessions[index].lastCloseReason = reason
        sessions[index].lastCloseAt = now
    }

    private func closeEverything(at index: Int, reason: LeaseCloseReason, now: Date, keepManualHold: Bool) {
        let hadWork = sessions[index].hasOpenWork
        for key in Array(sessions[index].turns.keys) {
            closeTurnKey(key, at: index, reason: reason, now: now)
        }
        sessions[index].subagents = [:]
        sessions[index].background = nil
        sessions[index].antigravityTurn = nil
        // The whole session ended or was released; nothing from it reopens.
        sessions[index].reopenableAfter = [:]
        if !keepManualHold {
            sessions[index].holdWhileOpen = false
        }
        if hadWork {
            sessions[index].lastCloseReason = reason
            sessions[index].lastCloseAt = now
        }
    }

    private func rememberClosed(_ turnID: String, at index: Int) {
        guard !sessions[index].closedTurnIDs.contains(turnID) else {
            return
        }
        sessions[index].closedTurnIDs.append(turnID)
        let overflow = sessions[index].closedTurnIDs.count - policy.closedTurnMemory
        if overflow > 0 {
            for forgotten in sessions[index].closedTurnIDs.prefix(overflow) {
                sessions[index].reopenableAfter[forgotten] = nil
            }
            sessions[index].closedTurnIDs.removeFirst(overflow)
        }
    }

    /// `Stop` can report work still running in the background. The turn is over,
    /// but the session is not done.
    private func applyBackgroundReport(_ event: HookAdapterEvent, at index: Int, now: Date) {
        let agentTasks = event.backgroundAgentTasks ?? 0
        let otherTasks = event.backgroundOtherTasks ?? 0
        guard event.backgroundAgentTasks != nil || event.backgroundOtherTasks != nil else {
            return
        }

        if agentTasks == 0 && (!event.agent.isAntigravity || event.backgroundAgentTasks != nil) {
            // The agent's own count is authoritative; drop subagents we missed the end of.
            sessions[index].subagents = [:]
        }

        if agentTasks == 0, otherTasks == 0 {
            sessions[index].background = nil
            return
        }

        let since = sessions[index].background?.since ?? now
        sessions[index].background = BackgroundHold(since: since, agentTasks: agentTasks, otherTasks: otherTasks)
    }

    /// Nil when there is not enough evidence to say either way.
    private func isQuiet(_ evidence: ProcessEvidence?, since lastActivityAt: Date, toolSince: Date? = nil) -> Bool? {
        guard let evidence else {
            return nil
        }
        // A child started after the last event is a running tool. So is one
        // started since the oldest tool still outstanding, give or take the
        // moment between a tool starting and its hook being stamped.
        var threshold = lastActivityAt
        if let toolSince {
            threshold = min(threshold, toolSince.addingTimeInterval(-policy.toolStartSlack))
        }
        if let newestDescendantStart = evidence.newestDescendantStart, newestDescendantStart > threshold {
            return false
        }
        guard let cpuSeconds = evidence.cpuSecondsInWindow else {
            return nil
        }
        return cpuSeconds < policy.quietCPUSeconds
    }
}
