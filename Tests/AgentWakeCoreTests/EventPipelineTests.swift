import Foundation
import Testing
@testable import AgentWakeCore

/// The path from a hook to a hold decision: spool, monitor, process tracking.
struct EventPipelineTests {
    @Test func spoolDeliversEventsInArrivalOrderAndOnlyOnce() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let spool = EventSpool(directory: directory)

        for kind in [HookAdapterEventKind.turnStarted, .toolStarted, .turnFinished] {
            try spool.write(HookAdapterEvent(agent: .claudeCode, host: "claude-code", event: kind, integrationSessionId: "s"))
            Thread.sleep(forTimeInterval: 0.002)
        }

        #expect(spool.drain().map(\.event) == [.turnStarted, .toolStarted, .turnFinished])
        #expect(spool.drain().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func spoolIgnoresWhatIsNotAnEvent() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let spool = EventSpool(directory: directory)
        try spool.prepare()

        try Data("not json".utf8).write(to: directory.appendingPathComponent("00000000000000000001-bad.json"))
        try Data(repeating: 0x20, count: EventSpool.maxEventBytes + 1)
            .write(to: directory.appendingPathComponent("00000000000000000002-huge.json"))
        try Data("partial".utf8).write(to: directory.appendingPathComponent(".tmp-in-progress"))
        try spool.write(HookAdapterEvent(agent: .codexCLI, host: "codex-cli", event: .turnStarted))

        #expect(spool.drain().map(\.agent) == [.codexCLI])
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(left == [".tmp-in-progress"], "a write still in progress is left alone; bad files are cleared")
    }

    @Test func spoolStopsAcceptingWhenNobodyIsReading() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let spool = EventSpool(directory: directory)
        try spool.prepare()
        for index in 0..<EventSpool.maxPendingEvents {
            FileManager.default.createFile(atPath: directory.appendingPathComponent("\(index).json").path, contents: nil)
        }
        try spool.write(HookAdapterEvent(agent: .claudeCode, host: "claude-code", event: .turnStarted))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == EventSpool.maxPendingEvents)
    }

    @Test func monitorTurnsSpooledEventsIntoAHoldAndReleasesOnExit() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let spool = EventSpool(directory: directory)
        let inspector = FakeInspector()
        // This test process stands in for the agent, so the PID is real and
        // stays alive; only the inspector's view of it changes.
        let agent = ProcessRef(pid: ProcessInfo.processInfo.processIdentifier, startTime: Date(timeIntervalSince1970: 1000))
        inspector.setAlive([agent])
        let clock = Clock(Date(timeIntervalSince1970: 2000))
        let monitor = AgentMonitor(
            snapshotProvider: EmptySnapshots(),
            inspector: inspector,
            spool: spool,
            now: { clock.now }
        )

        try spool.write(event(.turnStarted, ancestry: [agent]))
        try spool.write(event(.toolStarted, ancestry: [agent]))
        monitor.poll()
        #expect(monitor.aggregateHoldState.shouldHold)
        #expect(monitor.lastEventAt(for: .claudeCode) == clock.now)
        #expect(monitor.sessionSummaryMessage() == "1 session kept awake")

        // The agent is killed. No Stop ever arrives.
        inspector.setAlive([])
        clock.advance(2)
        monitor.poll()
        #expect(!monitor.aggregateHoldState.shouldHold)
    }

    @Test func monitorIgnoresABacklogFromLongAgoAndDisabledAgents() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let spool = EventSpool(directory: directory)
        let clock = Clock(Date(timeIntervalSince1970: 100_000))
        var settings = AgentWakeSettings()
        settings.agents = settings.agents.map { configuration in
            var next = configuration
            next.isEnabled = configuration.id != "codex-cli"
            return next
        }
        let monitor = AgentMonitor(
            snapshotProvider: EmptySnapshots(),
            inspector: FakeInspector(),
            spool: spool,
            settingsProvider: { settings },
            now: { clock.now }
        )

        var stale = event(.turnStarted, ancestry: [])
        stale.occurredAt = clock.now.addingTimeInterval(-7 * 3600)
        try spool.write(stale)
        var disabled = event(.turnStarted, ancestry: [])
        disabled.agent = .codexCLI
        disabled.occurredAt = clock.now
        try spool.write(disabled)
        monitor.poll()
        #expect(!monitor.aggregateHoldState.shouldHold)
    }

    @Test func monitorOffersToHoldOpenAgentsThatAreNotWorking() throws {
        let inspector = FakeInspector()
        let idle = ProcessRef(pid: ProcessInfo.processInfo.processIdentifier, startTime: Date(timeIntervalSince1970: 10))
        inspector.setAlive([idle])
        let clock = Clock(Date(timeIntervalSince1970: 2000))
        let monitor = AgentMonitor(
            snapshotProvider: FixedSnapshots([
                ProcessSnapshot(pid: idle.pid, parentPID: 1, processName: "claude", executablePath: "/opt/bin/claude", processStartTime: idle.startTime)
            ]),
            inspector: inspector,
            now: { clock.now }
        )
        monitor.poll()
        #expect(monitor.protectableDetectedSessionCount == 1)
        #expect(monitor.sessionSummaryMessage() == "1 agent process open · No work detected")

        #expect(monitor.protectDetectedSessions(at: clock.now) == 1)
        #expect(monitor.aggregateHoldState.shouldHold)
        #expect(monitor.protectableDetectedSessionCount == 0)

        inspector.setAlive([])
        monitor.poll()
        #expect(!monitor.aggregateHoldState.shouldHold)
    }

    @Test func disconnectingHooksKeepsAnExplicitProcessHoldUntilExit() {
        let inspector = FakeInspector()
        let process = ProcessRef(pid: getpid(), startTime: Date(timeIntervalSince1970: 100))
        inspector.setAlive([process])
        var settings = AgentWakeSettings()
        settings.integrationSuppressions[AgentKind.codexCLI.id] = .init(doNotAutoInstall: true, reason: "removed-by-user")
        let disconnected = settings
        let monitor = AgentMonitor(
            snapshotProvider: FixedSnapshots([
                ProcessSnapshot(pid: process.pid, parentPID: 1, processName: "codex", executablePath: "/opt/bin/codex", processStartTime: process.startTime)
            ]),
            inspector: inspector,
            settingsProvider: { disconnected }
        )
        monitor.poll()
        #expect(monitor.protectDetectedSessions(at: Date()) == 1)
        monitor.poll()
        #expect(monitor.aggregateHoldState.shouldHold)
        #expect(monitor.aggregateHoldState.deskSessionIDs.isEmpty)
        inspector.setAlive([])
        monitor.poll()
        #expect(!monitor.aggregateHoldState.shouldHold)
    }

    @Test func codexCompletionsDoNotVerifyWorkOrCreateOpenProcesses() throws {
        let inspector = FakeInspector()
        let host = ProcessRef(pid: ProcessInfo.processInfo.processIdentifier)
        inspector.setAlive([host])
        let monitor = AgentMonitor(snapshotProvider: EmptySnapshots(), inspector: inspector)
        let context = HookAdapterContext(agent: .codexCLI, host: "codex-cli", processID: host.pid, ancestry: [host])
        let now = Date()
        for index in 0..<5 {
            let event = try #require(try HookAdapterMapper.codexNotifyEvent(
                from: #"{"type":"agent-turn-complete","thread-id":"s\#(index)","turn-id":"t\#(index)"}"#,
                context: context
            ))
            monitor.applyIntegrationEvent(event, at: now)
        }
        #expect(monitor.lastEventAt(for: .codexCLI) == nil)
        #expect(monitor.activitySnapshot().lastEventAtByAgent[.codexCLI] == nil)
        #expect(monitor.summaryRows().isEmpty)
        #expect(monitor.protectableDetectedSessionCount == 0)
        #expect(monitor.protectDetectedSessions(at: now) == 0)
        #expect(!monitor.aggregateHoldState.shouldHold)
        #expect(monitor.sessions.count == 5, "remember closed turns so late starts stay closed")
    }

    @Test func codexOnlyVerifiesWorkSignalsAndUsesTheOriginalEventTime() {
        let monitor = AgentMonitor(snapshotProvider: EmptySnapshots(), inspector: FakeInspector())
        let now = Date()
        for kind in [HookAdapterEventKind.sessionStarted, .turnFinished, .turnInterrupted, .sessionFinished] {
            monitor.applyIntegrationEvent(HookAdapterEvent(
                agent: .codexCLI, host: "codex-cli", event: kind, integrationSessionId: "s", turnID: "old"
            ), at: now)
        }
        #expect(monitor.lastEventAt(for: .codexCLI) == nil)
        #expect(monitor.activitySnapshot().lastEventAtByAgent[.codexCLI] == nil)
        #expect(monitor.summaryRows().isEmpty)
        let workTime = now.addingTimeInterval(-30)
        var work = HookAdapterEvent(
            agent: .codexCLI, host: "codex-cli", event: .toolStarted,
            integrationSessionId: "s", turnID: "new", occurredAt: workTime
        )
        monitor.applyIntegrationEvent(work, at: now)
        #expect(monitor.lastEventAt(for: .codexCLI) == workTime)
        #expect(monitor.activitySnapshot().lastEventAtByAgent[.codexCLI] == workTime)
        #expect(monitor.sessionSummaryMessage() == "1 session kept awake")
        work.occurredAt = workTime.addingTimeInterval(-10)
        monitor.applyIntegrationEvent(work, at: now)
        work.event = .turnFinished
        work.occurredAt = now
        monitor.applyIntegrationEvent(work, at: now)
        #expect(monitor.lastEventAt(for: .codexCLI) == workTime)
        #expect(monitor.activitySnapshot().lastEventAtByAgent[.codexCLI] == workTime)
        #expect(!monitor.aggregateHoldState.shouldHold)
        #expect(monitor.summaryRows().isEmpty)
    }

    @Test func sharedCodexProcessCountsOnceWhenIdleAndKeepsIndependentActiveTurns() {
        let inspector = FakeInspector()
        let agent = ProcessRef(pid: ProcessInfo.processInfo.processIdentifier)
        inspector.setAlive([agent])
        let now = Date()
        let monitor = AgentMonitor(
            snapshotProvider: FixedSnapshots([ProcessSnapshot(pid: agent.pid, processName: "codex")]),
            inspector: inspector
        )
        monitor.poll()
        func send(_ kind: HookAdapterEventKind, _ session: String) {
            monitor.applyIntegrationEvent(HookAdapterEvent(
                agent: .codexCLI, host: "codex-cli", event: kind,
                integrationSessionId: session, turnID: session, ancestry: [agent]
            ), at: now)
        }
        for index in 0..<5 {
            send(.turnStarted, "idle-\(index)")
            send(.turnFinished, "idle-\(index)")
        }
        #expect(monitor.summaryRows().count == 1)
        #expect(monitor.sessionSummaryMessage() == "1 agent process open · No work detected")
        #expect(monitor.protectableDetectedSessionCount == 1)

        send(.turnStarted, "a")
        send(.turnStarted, "b")
        #expect(monitor.sessionSummaryMessage() == "2 sessions kept awake")
        #expect(monitor.summaryRows().count == 2)
        #expect(monitor.protectableDetectedSessionCount == 0)
        #expect(monitor.protectDetectedSessions(at: now) == 0, "an earlier idle record cannot mask an active thread")
        send(.turnFinished, "a")
        #expect(monitor.sessionSummaryMessage() == "1 session kept awake")
        #expect(monitor.aggregateHoldState.shouldHold)
        send(.turnFinished, "b")
        #expect(!monitor.aggregateHoldState.shouldHold)
        #expect(monitor.protectDetectedSessions(at: now) == 1)
        send(.sessionFinished, "idle-0")
        #expect(monitor.aggregateHoldState.shouldHold, "the manual hold belongs to the process")
        #expect(monitor.protectableDetectedSessionCount == 0)
        #expect(monitor.summaryRows().count == 1)
        inspector.setAlive([])
        monitor.poll()
        #expect(!monitor.aggregateHoldState.shouldHold)
    }

    @Test func menuAndActionAgreeWithThreeProcessesAndFiveCompletedThreads() {
        let inspector = FakeInspector()
        let host = ProcessRef(pid: ProcessInfo.processInfo.processIdentifier)
        inspector.setAlive([host])
        let processes = [host.pid, 100002, 100003].map { ProcessSnapshot(pid: $0, processName: "codex") }
        let monitor = AgentMonitor(snapshotProvider: FixedSnapshots(processes), inspector: inspector)
        let now = Date()
        monitor.poll()
        for index in 0..<5 {
            // Pre-upgrade completion records still carry the host's PID.
            monitor.applyIntegrationEvent(HookAdapterEvent(
                agent: .codexCLI, host: "codex-cli", event: .turnFinished, pid: host.pid,
                integrationSessionId: "s\(index)", turnID: "t\(index)"
            ), at: now)
        }
        let idle = monitor.activitySnapshot()
        #expect(idle.summary == "3 agent processes open · No work detected")
        #expect(idle.protectableProcessCount == 3)
        #expect(monitor.summaryRows().count == 3)
        #expect(!idle.holdState.shouldHold)

        monitor.applyIntegrationEvent(HookAdapterEvent(
            agent: .codexCLI, host: "codex-cli", event: .turnStarted, pid: host.pid,
            integrationSessionId: "active", turnID: "new"
        ), at: now)
        let working = monitor.activitySnapshot()
        #expect(working.summary == "1 session kept awake · 2 other processes open")
        #expect(working.protectableProcessCount == 2)
        #expect(working.holdState.heldSessionIDs.count == 1)
    }

    @Test func activityTrackerNeedsAFullWindowBeforeCallingAProcessQuiet() {
        let inspector = FakeInspector()
        let agent = ProcessRef(pid: 500, startTime: Date(timeIntervalSince1970: 1000))
        inspector.setAlive([agent])
        inspector.setCPU(10, for: 500)
        let tracker = ProcessActivityTracker(inspector: inspector, window: 300, sampleInterval: 15)
        let start = Date(timeIntervalSince1970: 5000)

        tracker.sample([agent], at: start)
        #expect(tracker.evidence(for: agent, at: start)?.cpuSecondsInWindow == nil, "one sample says nothing")

        for step in 1...20 {
            tracker.sample([agent], at: start.addingTimeInterval(Double(step) * 15))
        }
        #expect(tracker.evidence(for: agent, at: start.addingTimeInterval(300))?.cpuSecondsInWindow == 0)

        inspector.setCPU(12.5, for: 500)
        tracker.sample([agent], at: start.addingTimeInterval(315))
        #expect(tracker.evidence(for: agent, at: start.addingTimeInterval(315))?.cpuSecondsInWindow == 2.5)

        inspector.setAlive([])
        #expect(tracker.evidence(for: agent, at: start.addingTimeInterval(330)) == nil)
    }

    @Test func hookAncestrySkipsShellsToReachTheAgent() {
        let inspector = FakeInspector()
        // hook(900) < sh(800) < zsh(700) < claude(600) < Terminal(500) < launchd(1)
        inspector.setTree([
            (900, 800, "AgentWakeHookAdapter"), (800, 700, "sh"), (700, 600, "-zsh"),
            (600, 500, "2.1.337"), (500, 1, "Terminal")
        ])
        let chain = ProcessAncestry.agentCandidates(forHookProcess: 900, inspector: inspector)
        #expect(chain.map(\.pid) == [600, 500], "the agent is found whatever its binary is called")
    }

    @Test func libprocInspectorDescribesThisProcess() {
        let inspector = LibprocProcessInspector()
        let pid = ProcessInfo.processInfo.processIdentifier
        let me = inspector.reference(for: pid)
        #expect(me?.startTime != nil)
        #expect(inspector.isAlive(ProcessRef(pid: pid, startTime: me?.startTime)))
        #expect(!inspector.isAlive(ProcessRef(pid: pid, startTime: Date(timeIntervalSince1970: 1))), "same pid, different start: a different process")
        #expect((inspector.cpuSeconds(of: pid) ?? -1) >= 0)
        #expect(inspector.parentPID(of: pid) != nil)
        #expect(!ProcessAncestry.ancestors(of: pid, inspector: inspector).isEmpty)
    }

    @Test func exitWatcherReportsARealProcessExiting() throws {
        let queue = DispatchQueue(label: "test.exit-watcher")
        let inspector = LibprocProcessInspector()
        let watcher = ProcessExitWatcher(queue: queue, inspector: inspector)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
            }
        }

        let reference = try #require(inspector.reference(for: process.processIdentifier))
        let exited = DispatchSemaphore(value: 0)
        queue.sync {
            watcher.onExit = { gone in
                if gone == reference {
                    exited.signal()
                }
            }
            #expect(watcher.setWatched([reference]).isEmpty)
        }

        process.terminate()
        #expect(exited.wait(timeout: .now() + 5) == .success)
        queue.sync {
            #expect(watcher.setWatched([reference]) == [reference], "a process that is already gone is reported straight away")
            watcher.stop()
        }
    }
}

private func event(_ kind: HookAdapterEventKind, ancestry: [ProcessRef]) -> HookAdapterEvent {
    HookAdapterEvent(
        agent: .claudeCode,
        host: "claude-code",
        event: kind,
        integrationSessionId: "session",
        turnID: "turn",
        ancestry: ancestry
    )
}

private func temporaryDirectory() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("agentwake-pipeline-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) {
        self.value = value
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        value = value.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private struct EmptySnapshots: ProcessSnapshotProviding {
    func snapshots() throws -> [ProcessSnapshot] {
        []
    }
}

private struct FixedSnapshots: ProcessSnapshotProviding {
    var values: [ProcessSnapshot]

    init(_ values: [ProcessSnapshot]) {
        self.values = values
    }

    func snapshots() throws -> [ProcessSnapshot] {
        values
    }
}

private final class FakeInspector: ProcessInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var alive: [Int32: ProcessRef] = [:]
    private var parents: [Int32: Int32] = [:]
    private var names: [Int32: String] = [:]
    private var cpu: [Int32: Double] = [:]

    func setAlive(_ processes: [ProcessRef]) {
        lock.lock()
        alive = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0) })
        lock.unlock()
    }

    func setTree(_ rows: [(pid: Int32, parent: Int32, name: String)]) {
        lock.lock()
        for row in rows {
            alive[row.pid] = ProcessRef(pid: row.pid, startTime: Date(timeIntervalSince1970: TimeInterval(row.pid)))
            parents[row.pid] = row.parent
            names[row.pid] = row.name
        }
        lock.unlock()
    }

    func setCPU(_ seconds: Double, for pid: Int32) {
        lock.lock()
        cpu[pid] = seconds
        lock.unlock()
    }

    func reference(for pid: Int32) -> ProcessRef? {
        lock.lock()
        defer { lock.unlock() }
        return alive[pid]
    }

    func parentPID(of pid: Int32) -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        return parents[pid]
    }

    func name(of pid: Int32) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return names[pid]
    }

    func childPIDs(of pid: Int32) -> [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return parents.filter { $0.value == pid }.map(\.key).sorted()
    }

    func cpuSeconds(of pid: Int32) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return cpu[pid]
    }
}
