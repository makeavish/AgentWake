import Foundation

/// An agent process found by scanning, with no hook session attached.
public struct DetectedAgentProcess: Equatable, Sendable {
    public var agent: AgentKind
    public var process: ProcessRef
}

/// Counts and hold state from the same observation, even if a hook arrives
/// while the menu is being assembled.
public struct AgentActivitySnapshot: Equatable, Sendable {
    public var holdState: AgentAggregateHoldState
    public var summary: String
    public var protectableProcessCount: Int
    public var rows: [SessionSummaryRow] = []
    public var recent: [RunEvent] = []
    /// Only populated for the live UI, keyed by local conversation, never PID.
    public var taskPreviews: [UUID: String] = [:]
    /// Codex counts only work signals, never a legacy completion.
    public var lastEventAtByAgent: [AgentKind: Date] = [:]
}

/// A bounded, in-memory summary. Never contains paths, text or session identifiers.
public struct RunEvent: Equatable, Sendable {
    public let agent: AgentKind
    public let time: Date
    public let reason: LeaseCloseReason
}

/// One active session or one otherwise idle agent process.
public struct SessionSummaryRow: Equatable, Sendable {
    public var agent: AgentKind
    public var pid: Int32?
    public var activity: SessionActivity?
    public var isHolding: Bool
    public var since: Date
    public var lastEvent: HookAdapterEventKind?
    public var lastEventAt: Date?
    public var lastCloseReason: LeaseCloseReason?
    public var localID: UUID? = nil
    public var turnStartedAt: Date? = nil
    public var waitingSince: Date? = nil
    public var waitingUntil: Date? = nil

    /// Nil activity means the process was only detected; no hook has reported for it.
    public var stateLabel: String {
        switch activity {
        case .working:
            "keeping awake"
        case .backgroundWork:
            "keeping awake (background work)"
        case .heldWhileOpen:
            "keeping awake while open"
        case .waitingForUser:
            "waiting on you"
        case .waitingReleased:
            "waiting on you (released)"
        case .idle:
            "idle"
        case nil:
            "detected"
        }
    }
}

/// Owns the lease engine and feeds it: hook events from the spool, process
/// exits from the kernel, and periodic checks for turns that went quiet.
public final class AgentMonitor: AppLifecycleComponent {
    public let componentName = "AgentMonitor"
    public var runState: ComponentRunState {
        queue.sync {
            storedRunState
        }
    }

    public let pollInterval: TimeInterval
    /// Events older than this when read are ignored. Guards a relaunch against
    /// replaying a backlog from hours ago.
    public var replayHorizon: TimeInterval = 6 * 60 * 60
    /// Called off the monitor's queue whenever the hold decision may have changed.
    public var onChange: (@Sendable () -> Void)?
    /// Called off the monitor's queue when a hook event for an agent is accepted.
    public var onEventDelivered: (@Sendable (AgentKind, Date) -> Void)?

    public var onVerifiedTurn: (@Sendable (AgentKind, Date, Date) -> Void)?
    private var checks: [AgentKind: TurnCheck] = [:]
    private var lastClosed: [UUID: Date] = [:]
    private var recent: [RunEvent] = []

    public func connectionCheck(_ agent: AgentKind, installedAt: Date) -> ConnectionCheck {
        queue.sync { checks[agent]?.progress(for: installedAt) ?? .waiting }
    }

    private let snapshotProvider: ProcessSnapshotProviding
    private let inspector: ProcessInspecting
    private let spool: EventSpool?
    private var previewPipe: TaskPreviewPipe?
    private let settingsProvider: () -> AgentWakeSettings
    private let engine: LeaseEngine
    private let tracker: ProcessActivityTracker
    private let exitWatcher: ProcessExitWatcher
    private let spoolWatcher: DirectoryWatcher
    private let now: () -> Date
    private let queue: DispatchQueue
    private var timer: DispatchSourceTimer?
    private var storedRunState: ComponentRunState = .stopped
    private var storedScheduledPollInterval: TimeInterval?
    private var storedLastPollAt: Date?
    private var detected: [DetectedAgentProcess] = []
    private var lastReportedHold: AgentAggregateHoldState?

    public init(
        snapshotProvider: ProcessSnapshotProviding = LibprocProcessSnapshotProvider(),
        inspector: ProcessInspecting = LibprocProcessInspector(),
        spool: EventSpool? = nil,
        settingsProvider: @escaping () -> AgentWakeSettings = { AgentWakeSettings() },
        engine: LeaseEngine? = nil,
        pollInterval: TimeInterval = 2,
        now: @escaping () -> Date = Date.init,
        queue: DispatchQueue = DispatchQueue(label: "wtf.vishal.agentwake.agent-monitor")
    ) {
        self.snapshotProvider = snapshotProvider
        self.inspector = inspector
        self.spool = spool
        self.settingsProvider = settingsProvider
        self.pollInterval = pollInterval
        self.now = now
        self.queue = queue
        self.engine = engine ?? LeaseEngine()
        self.tracker = ProcessActivityTracker(inspector: inspector)
        self.exitWatcher = ProcessExitWatcher(queue: queue, inspector: inspector)
        self.spoolWatcher = DirectoryWatcher(queue: queue)
    }

    // MARK: - State

    public var sessions: [SessionLease] {
        queue.sync {
            engine.sessions
        }
    }

    public var detectedProcesses: [DetectedAgentProcess] {
        queue.sync {
            detected
        }
    }

    public var aggregateHoldState: AgentAggregateHoldState {
        queue.sync {
            engine.aggregateHoldState(at: now())
        }
    }

    public var scheduledPollInterval: TimeInterval? {
        queue.sync {
            storedScheduledPollInterval
        }
    }

    public var lastPollAt: Date? {
        queue.sync {
            storedLastPollAt
        }
    }

    /// The most recent hook evidence in this run. Codex requires a work event.
    public func lastEventAt(for agent: AgentKind) -> Date? {
        queue.sync {
            engine.lastEventAtByAgent[agent]
        }
    }

    // MARK: - Lifecycle

    public func start() {
        queue.sync {
            guard storedRunState == .stopped else {
                return
            }

            storedRunState = .started
            exitWatcher.onExit = { [weak self] process in
                self?.handleExitOnQueue(process)
            }
            if let spool {
                try? spool.prepare()
                spoolWatcher.start(directory: spool.directory) { [weak self] in
                    self?.drainSpoolOnQueue()
                    self?.reportChangeIfNeededOnQueue()
                }
            }
            pollOnQueue()

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
            storedScheduledPollInterval = pollInterval
            timer.setEventHandler { [weak self] in
                self?.pollOnQueue()
            }
            timer.resume()
            self.timer = timer
        }
    }

    public func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            spoolWatcher.stop()
            previewPipe = nil
            engine.clearTaskPreviews()
            exitWatcher.stop()
            storedScheduledPollInterval = nil
            storedRunState = .stopped
        }
    }

    public func poll() {
        queue.sync {
            pollOnQueue()
        }
    }

    public func refreshTaskPreviews() {
        queue.sync { updatePreviewsOnQueue(settingsProvider()) }
    }

    private func updatePreviewsOnQueue(_ settings: AgentWakeSettings) {
        guard storedRunState == .started, settings.showTaskPreviews, let paths = spool?.paths else {
            if previewPipe != nil {
                previewPipe = nil
                engine.clearTaskPreviews()
            }
            return
        }
        if previewPipe == nil { previewPipe = TaskPreviewPipe(paths: paths) }
    }

    // MARK: - Controls

    public func pauseAll(until expiresAt: Date?) {
        queue.sync {
            engine.pauseAll(until: expiresAt)
        }
    }

    public func clearPauseAll() {
        queue.sync {
            engine.clearPauseAll()
        }
    }

    public func setSafetyCutoffActive(_ isActive: Bool) {
        queue.sync {
            engine.setSafetyCutoffActive(isActive)
        }
    }

    /// A desk session follows only conversations that were contributing when
    /// requested. A manual timer or a whole-process hold cannot opt an agent in.
    public var deskSessions: Set<UUID> {
        aggregateHoldState.deskSessionIDs
    }

    /// Agent processes that are running but not currently keeping the Mac awake.
    public var protectableDetectedSessionCount: Int {
        activitySnapshot().protectableProcessCount
    }

    /// Holds the Mac awake for as long as each visible agent process stays open.
    @discardableResult
    public func protectDetectedSessions(at now: Date) -> Int {
        queue.sync {
            pollOnQueue()
            var count = 0
            for candidate in activityOnQueue(at: now).protectable
            where engine.holdWhileOpen(agent: candidate.agent, process: candidate.process, at: now) {
                count += 1
            }
            syncWatchersOnQueue(at: now)
            return count
        }
    }

    public func releaseHeldSessions(at now: Date) {
        queue.sync {
            engine.releaseAll(at: now)
            reportChangeIfNeededOnQueue()
        }
    }

    public func applyIntegrationEvent(_ event: HookAdapterEvent, at now: Date) {
        queue.sync {
            applyOnQueue(event, at: now)
            syncWatchersOnQueue(at: now)
            reportChangeIfNeededOnQueue()
        }
    }

    // MARK: - Work on the queue

    private func pollOnQueue() {
        let timestamp = now()
        storedLastPollAt = timestamp
        let settings = settingsProvider()
        updatePreviewsOnQueue(settings)
        engine.applyManualOverrides(settings.manualOverrides, at: timestamp)
        if engine.aggregateHoldState(at: timestamp).isPaused {
            engine.releaseProcessHolds(at: timestamp)
        }
        for agent in AgentKind.allCases where !settings.monitorsHooks(for: agent) {
            let enabled = settings.agents.contains { $0.id == agent.id && $0.isEnabled }
            engine.stopMonitoring(agent, includingManualHolds: !enabled)
            checks[agent] = nil
        }
        drainSpoolOnQueue()
        checkAntigravityStatus(settings)

        if let snapshots = try? snapshotProvider.snapshots() {
            detected = AgentProcessDetector(settings: settings)
                .observations(in: snapshots)
                .map { observation in
                    DetectedAgentProcess(
                        agent: observation.agent,
                        process: ProcessRef(
                            pid: observation.snapshot.pid,
                            startTime: observation.snapshot.processStartTime
                        )
                    )
                }
        }

        syncWatchersOnQueue(at: timestamp)
        let watched = engine.watchedProcesses
        tracker.sample(watched, at: timestamp)
        engine.refresh(at: timestamp) { [tracker] process in
            tracker.evidence(for: process, at: timestamp)
        }
        reportChangeIfNeededOnQueue()
    }

    private func checkAntigravityStatus(_ settings: AgentWakeSettings) {
        for session in engine.sessions where session.agent.isAntigravity && session.hasOpenWork {
            guard let turn = session.antigravityTurn, settings.monitorsHooks(for: session.agent),
                  let file = settings.integrationStates[session.agent.id]?.settingsFile,
                  file.hasPrefix("/"), file.hasSuffix("/config/hooks.json") else { continue }
            // Desktop can resume at the previous idle row's exact step count.
            // Let the database catch up before trusting it. A quick cancel
            // can also end at that same count, so we can't require a new step.
            if session.agent == .antigravityDesktop,
               now().timeIntervalSince(session.lastEventAt) < pollInterval { continue }
            let home = URL(fileURLWithPath: file).deletingLastPathComponent().deletingLastPathComponent()
            guard let kind = turn.status(for: session.agent, in: home, conversation: session.sessionID) else { continue }
            // Let a Stop or a new prompt arriving during this poll go first.
            // Only a native Stop can verify the connection.
            if kind == .sessionIdle, spool?.hasPendingDelivery == true { continue }
            let timestamp = now()
            let event = HookAdapterEvent(agent: session.agent, host: "antigravity-status", event: kind,
                                         integrationSessionId: session.sessionID, occurredAt: timestamp)
            applyOnQueue(event, at: timestamp, fromHook: true)
        }
    }

    private func drainSpoolOnQueue() {
        guard let spool else {
            return
        }
        let deliveries = spool.drainNamed()
        // A hook can publish during the drain. Use a timestamp that includes
        // every delivered event, so quick successive hooks stay ordered.
        let timestamp = now()
        previewPipe?.collect()
        for (name, event) in deliveries {
            let preview = previewPipe?.take(name)
            if let occurredAt = event.occurredAt, timestamp.timeIntervalSince(occurredAt) > replayHorizon {
                continue
            }
            applyOnQueue(event, at: timestamp, fromHook: true, preview: preview)
        }
        syncWatchersOnQueue(at: timestamp)
    }

    private func applyOnQueue(_ event: HookAdapterEvent, at timestamp: Date, fromHook: Bool = false,
                              preview: TaskPreview? = nil) {
        let settings = settingsProvider()
        guard settings.monitorsHooks(for: event.agent) else { return }
        let agent = event.agent
        if fromHook, let state = settings.integrationStates[agent.id], state.status == .installed,
           checks[agent, default: TurnCheck()].accept(event, installedAt: state.updatedAt, now: timestamp),
           state.verifiedTurnAt == nil, let onVerifiedTurn {
            DispatchQueue.global(qos: .utility).async {
                onVerifiedTurn(agent, state.updatedAt, event.occurredAt ?? timestamp)
            }
        }
        let previous = engine.lastEventAtByAgent[agent]
        engine.apply(event, at: timestamp, preview: settings.showTaskPreviews ? preview : nil)
        if let onEventDelivered, let delivered = engine.lastEventAtByAgent[agent], delivered != previous {
            DispatchQueue.global(qos: .utility).async {
                onEventDelivered(agent, delivered)
            }
        }
    }

    private func syncWatchersOnQueue(at timestamp: Date) {
        // A process can already be gone by the time its first event is read.
        var gone = exitWatcher.setWatched(engine.watchedProcesses)
        var guardCount = 0
        while !gone.isEmpty, guardCount < 8 {
            for process in gone {
                engine.processExited(process, at: timestamp, isAlive: inspector.isAlive)
            }
            gone = exitWatcher.setWatched(engine.watchedProcesses)
            guardCount += 1
        }
    }

    private func handleExitOnQueue(_ process: ProcessRef) {
        let timestamp = now()
        engine.processExited(process, at: timestamp, isAlive: inspector.isAlive)
        syncWatchersOnQueue(at: timestamp)
        reportChangeIfNeededOnQueue()
    }

    private func reportChangeIfNeededOnQueue() {
        rememberFinishedWork()
        let hold = engine.aggregateHoldState(at: now())
        guard hold != lastReportedHold else {
            return
        }
        lastReportedHold = hold
        if let onChange {
            DispatchQueue.global(qos: .userInitiated).async(execute: onChange)
        }
    }

    private func rememberFinishedWork() {
        var observed: [UUID: Date] = [:]
        for session in engine.sessions where session.origin == .hooks {
            guard let date = session.lastCloseAt, let reason = session.lastCloseReason else { continue }
            observed[session.id] = date
            guard lastClosed[session.id] != date else { continue }
            recent.append(RunEvent(agent: session.agent, time: date, reason: reason))
        }
        lastClosed = observed
        if recent.count > 20 { recent.removeFirst(recent.count - 20) }
    }

    // MARK: - Text for the menu, Settings and CLI

    public func summaryRows() -> [SessionSummaryRow] {
        queue.sync {
            activityOnQueue(at: now()).rows
        }
    }

    /// The engine retains finished turns to reject late events. Only open work
    /// gets a row per conversation. Otherwise show one row per live process.
    private func activityOnQueue(at timestamp: Date) -> (rows: [SessionSummaryRow], protectable: [DetectedAgentProcess]) {
        let open = engine.sessions.filter(\.hasOpenWork)
        let openPIDs = Set(open.compactMap { $0.process?.pid })
        var idle: [Int32: SessionLease] = [:]
        for session in engine.sessions where !session.hasOpenWork {
            guard let pid = session.process?.pid, !openPIDs.contains(pid) else { continue }
            if let previous = idle[pid], previous.lastEventAt >= session.lastEventAt { continue }
            idle[pid] = session
        }

        var rows: [SessionSummaryRow] = []
        var processes: [Int32: DetectedAgentProcess] = [:]
        for session in open + idle.values {
            if let process = session.process {
                processes[process.pid] = DetectedAgentProcess(agent: session.agent, process: process)
            }
            let waitingSince = session.turns.values.compactMap { turn -> Date? in
                if case .waitingForUser(let since) = turn.state { return since }
                return nil
            }.max()
            rows.append(
                SessionSummaryRow(
                    agent: session.agent,
                    pid: session.process?.pid,
                    activity: engine.activity(of: session, at: timestamp),
                    isHolding: engine.contributesToHold(session, at: timestamp),
                    since: session.firstSeenAt,
                    lastEvent: session.lastEventKind,
                    lastEventAt: session.lastEventAt,
                    lastCloseReason: session.lastCloseReason,
                    localID: session.id,
                    turnStartedAt: session.turns.values.map(\.openedAt).min(),
                    waitingSince: waitingSince,
                    waitingUntil: waitingSince?.addingTimeInterval(engine.policy.waitingGrace)
                )
            )
        }

        for process in detected where processes[process.process.pid] == nil {
            processes[process.process.pid] = process
            rows.append(
                SessionSummaryRow(
                    agent: process.agent,
                    pid: process.process.pid,
                    activity: nil,
                    isHolding: false,
                    since: process.process.startTime ?? timestamp
                )
            )
        }

        // A single held conversation covers the process, regardless of the
        // order in which its other conversations were first observed.
        for row in rows where row.isHolding {
            if let pid = row.pid { processes[pid] = nil }
        }
        rows.sort { lhs, rhs in
            if lhs.agent.displayName == rhs.agent.displayName {
                return lhs.since < rhs.since
            }
            return lhs.agent.displayName < rhs.agent.displayName
        }
        return (rows, Array(processes.values))
    }

    public func activitySnapshot(includingTaskPreviews: Bool = false) -> AgentActivitySnapshot {
        queue.sync {
            let timestamp = now()
            let activity = activityOnQueue(at: timestamp)
            var previews: [UUID: String] = [:]
            if includingTaskPreviews, previewPipe != nil, settingsProvider().showTaskPreviews {
                for session in engine.sessions where session.turns.count == 1 {
                    previews[session.id] = session.turns.values.first?.taskPreview?.text
                }
            }
            return AgentActivitySnapshot(
                holdState: engine.aggregateHoldState(at: timestamp),
                summary: summary(for: activity.rows, availableProcesses: activity.protectable.count),
                protectableProcessCount: activity.protectable.count,
                rows: activity.rows,
                recent: recent.sorted { $0.time > $1.time },
                taskPreviews: previews,
                lastEventAtByAgent: engine.lastEventAtByAgent
            )
        }
    }

    public func sessionSummaryMessage() -> String {
        activitySnapshot().summary
    }

    private func summary(for rows: [SessionSummaryRow], availableProcesses: Int) -> String {
        guard !rows.isEmpty else { return "No agents detected" }

        let manual = rows.filter { $0.activity == .heldWhileOpen }.count
        let held = rows.filter(\.isHolding).count - manual
        let waiting = rows.filter { $0.activity == .waitingForUser || $0.activity == .waitingReleased }.count
        var parts: [String] = []
        if held > 0 {
            parts.append("\(countLabel(held, singular: "session", plural: "sessions")) kept awake")
        }
        if manual > 0 {
            parts.append("\(countLabel(manual, singular: "process", plural: "processes")) kept awake while open")
        }
        if availableProcesses > 0 {
            let label = held + manual > 0 ? "other process" : "agent process"
            parts.append("\(countLabel(availableProcesses, singular: label, plural: label + "es")) open")
        }
        if waiting > 0 {
            parts.append("\(waiting) waiting on you")
        } else if held == 0 && manual == 0 {
            parts.append("No work detected")
        }
        return parts.joined(separator: " · ")
    }

    public func sessionListMessage() -> String {
        let rows = summaryRows()
        guard !rows.isEmpty else {
            return "No sessions"
        }

        return rows.map { row in
            var parts = ["\(row.agent.displayName): \(row.stateLabel)"]
            if let pid = row.pid {
                parts.append("pid=\(pid)")
            }
            if let lastEvent = row.lastEvent {
                parts.append("lastEvent=\(lastEvent.rawValue)")
            }
            if let reason = row.lastCloseReason, !row.isHolding {
                parts.append("lastRelease=\(reason.rawValue)")
            }
            return parts.joined(separator: " ")
        }
        .joined(separator: "\n")
    }

    public func sessionOverviewMessage() -> String {
        let rows = summaryRows()
        guard !rows.isEmpty else {
            return "No sessions"
        }

        let grouped = Dictionary(grouping: rows, by: \.agent)
        return grouped.keys.sorted { $0.displayName < $1.displayName }.map { agent in
            let states = Dictionary(grouping: grouped[agent] ?? [], by: \.stateLabel)
            let labels = states.keys.sorted().map { label in
                let count = states[label]?.count ?? 0
                return count == 1 ? label : "\(count) \(label)"
            }
            return "\(agent.displayName): \(labels.joined(separator: ", "))"
        }
        .joined(separator: "\n")
    }

    public func sessionDetailMessage() -> String {
        let rows = summaryRows()
        guard !rows.isEmpty else {
            return "No sessions"
        }

        let timestamp = now()
        let grouped = Dictionary(grouping: rows, by: \.agent)
        return grouped.keys.sorted { $0.displayName < $1.displayName }.map { agent in
            let agentRows = grouped[agent] ?? []
            let header = "\(agent.displayName) (\(agentRows.count))"
            let lines = agentRows.map { row in
                let pid = row.pid.map(String.init) ?? "-"
                let event = row.lastEvent.flatMap { kind in
                    row.lastEventAt.map { "\(relativeTime(from: $0, to: timestamp)) ago (\(kind.rawValue))" }
                } ?? "no hook events yet"
                return "  \(pid)  \(row.stateLabel)  \(event)"
            }
            return ([header] + lines).joined(separator: "\n")
        }
        .joined(separator: "\n")
    }

    private func countLabel(_ count: Int, singular: String, plural: String) -> String {
        "\(count) \(count == 1 ? singular : plural)"
    }

    private func relativeTime(from date: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 {
            return "\(seconds)s"
        }
        let minutes = seconds / 60
        if minutes < 60 {
            return "\(minutes)m"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours)h"
        }
        return "\(hours / 24)d"
    }
}
