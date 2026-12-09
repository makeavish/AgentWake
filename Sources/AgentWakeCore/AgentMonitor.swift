import Foundation

/// An agent process found by scanning, with no hook session attached.
public struct DetectedAgentProcess: Equatable, Sendable {
    public var agent: AgentKind
    public var process: ProcessRef
}

/// One row of the session list shown to the user.
public struct SessionSummaryRow: Equatable, Sendable {
    public var agent: AgentKind
    public var pid: Int32?
    public var activity: SessionActivity?
    public var isHolding: Bool
    public var since: Date
    public var lastEvent: HookAdapterEventKind?
    public var lastEventAt: Date?
    public var lastCloseReason: LeaseCloseReason?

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

    private let snapshotProvider: ProcessSnapshotProviding
    private let inspector: ProcessInspecting
    private let spool: EventSpool?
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

    /// When a hook last delivered an event for `agent`, if ever in this run.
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

    /// Agent processes that are running but not currently keeping the Mac awake.
    public var protectableDetectedSessionCount: Int {
        queue.sync {
            protectableProcessesOnQueue(at: now()).count
        }
    }

    /// Holds the Mac awake for as long as each visible agent process stays open.
    @discardableResult
    public func protectDetectedSessions(at now: Date) -> Int {
        queue.sync {
            pollOnQueue()
            var count = 0
            for candidate in protectableProcessesOnQueue(at: now)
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
        }
    }

    public func applyIntegrationEvent(_ event: HookAdapterEvent, at now: Date) {
        queue.sync {
            applyOnQueue(event, at: now)
            syncWatchersOnQueue(at: now)
        }
    }

    // MARK: - Work on the queue

    private func pollOnQueue() {
        let timestamp = now()
        storedLastPollAt = timestamp
        let settings = settingsProvider()
        engine.applyManualOverrides(settings.manualOverrides, at: timestamp)

        drainSpoolOnQueue()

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

    private func drainSpoolOnQueue() {
        guard let spool else {
            return
        }
        let timestamp = now()
        for event in spool.drain() {
            if let occurredAt = event.occurredAt, timestamp.timeIntervalSince(occurredAt) > replayHorizon {
                continue
            }
            applyOnQueue(event, at: timestamp)
        }
        syncWatchersOnQueue(at: timestamp)
    }

    private func applyOnQueue(_ event: HookAdapterEvent, at timestamp: Date) {
        let settings = settingsProvider()
        guard settings.agents.contains(where: { $0.id == event.agent.rawValue && $0.isEnabled }) else {
            return
        }
        engine.apply(event, at: timestamp)
        if let onEventDelivered {
            let agent = event.agent
            DispatchQueue.global(qos: .utility).async {
                onEventDelivered(agent, timestamp)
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
        let hold = engine.aggregateHoldState(at: now())
        guard hold != lastReportedHold else {
            return
        }
        lastReportedHold = hold
        if let onChange {
            DispatchQueue.global(qos: .userInitiated).async(execute: onChange)
        }
    }

    private func protectableProcessesOnQueue(at timestamp: Date) -> [DetectedAgentProcess] {
        var candidates: [DetectedAgentProcess] = []
        var seen = Set<Int32>()

        for session in engine.sessions {
            guard let process = session.process, seen.insert(process.pid).inserted else {
                continue
            }
            if !session.holdWhileOpen, !engine.contributesToHold(session, at: timestamp) {
                candidates.append(DetectedAgentProcess(agent: session.agent, process: process))
            }
        }

        for process in detected where seen.insert(process.process.pid).inserted {
            candidates.append(process)
        }
        return candidates
    }

    // MARK: - Text for the menu, Settings and CLI

    public func summaryRows() -> [SessionSummaryRow] {
        queue.sync {
            rowsOnQueue(at: now())
        }
    }

    private func rowsOnQueue(at timestamp: Date) -> [SessionSummaryRow] {
        var rows: [SessionSummaryRow] = []
        var seen = Set<Int32>()

        for session in engine.sessions {
            if let pid = session.process?.pid {
                seen.insert(pid)
            }
            rows.append(
                SessionSummaryRow(
                    agent: session.agent,
                    pid: session.process?.pid,
                    activity: engine.activity(of: session, at: timestamp),
                    isHolding: engine.contributesToHold(session, at: timestamp),
                    since: session.firstSeenAt,
                    lastEvent: session.lastEventKind,
                    lastEventAt: session.lastEventAt,
                    lastCloseReason: session.lastCloseReason
                )
            )
        }

        for process in detected where seen.insert(process.process.pid).inserted {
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

        return rows.sorted { lhs, rhs in
            if lhs.agent.displayName == rhs.agent.displayName {
                return lhs.since < rhs.since
            }
            return lhs.agent.displayName < rhs.agent.displayName
        }
    }

    public func sessionSummaryMessage() -> String {
        let rows = summaryRows()
        guard !rows.isEmpty else {
            return "No sessions running"
        }

        let held = rows.filter(\.isHolding).count
        let waiting = rows.filter { $0.activity == .waitingForUser || $0.activity == .waitingReleased }.count
        let other = rows.count - held
        var parts: [String] = []
        if held > 0 {
            parts.append("\(countLabel(held, singular: "session", plural: "sessions")) kept awake")
        }
        if other > 0 {
            parts.append(held == 0
                ? "\(countLabel(other, singular: "session", plural: "sessions")) open, none working"
                : "\(other) not working")
        }
        if waiting > 0 {
            parts.append("\(waiting) waiting on you")
        }
        return parts.joined(separator: "; ")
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
