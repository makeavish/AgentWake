import Foundation

/// A step of uninstalling that did not complete. Carries what did.
public struct UninstallFailure: Error, LocalizedError, Equatable {
    public var completed: [String]
    public var failedStep: String
    public var reason: String

    public var errorDescription: String? {
        "\(failedStep) failed: \(reason)"
    }
}

/// A helper client for runs that must not reach a real helper, such as the launch smoke test.
public struct DisconnectedLidHelperClient: LidHelperClient {
    public init() {}

    public func send(_ request: LidHelperRequest) throws -> LidHelperResponse {
        throw AgentWakeHelperError.notInstalled
    }
}

/// Builds the app's parts and connects them.
public final class AgentWakeServices: @unchecked Sendable {
    public let paths: AgentWakePaths
    public let sampleRun: SampleRun
    public let agentMonitor: AgentMonitor
    public let controlServer: ControlServerComponent
    public let assertionManager: AssertionManager
    public let integrationManager: IntegrationManager
    public let settingsStore: SettingsStore
    public let logStore: LogStore
    public let closedLidModeController: ClosedLidModeController
    public let closedLidSafetyMonitor: ClosedLidSafetyMonitor
    public let privilegedHelperManager: any AgentWakePrivilegedHelperManaging

    public init(
        agentMonitor: AgentMonitor? = nil,
        controlServer: ControlServerComponent? = nil,
        assertionManager: AssertionManager? = nil,
        integrationManager: IntegrationManager? = nil,
        lidHelperClient: LidHelperClient? = nil,
        privilegedHelperManager: (any AgentWakePrivilegedHelperManaging)? = nil,
        settingsStore: SettingsStore? = nil,
        logStore: LogStore? = nil,
        lidSafetyInputProvider: @escaping (Date) -> LidSafetyInput = ClosedLidSafetyMonitor.systemInput,
        readDisablesleep: @escaping () throws -> Int = PmsetReader.currentDisablesleep,
        paths: AgentWakePaths = .defaultPaths(),
        integrationLocations: IntegrationInstallLocations? = nil
    ) {
        self.paths = paths
        let sample = SampleRun()
        self.sampleRun = sample
        let logStore = logStore ?? LogStore(paths: paths)
        self.logStore = logStore
        let settingsStore = settingsStore ?? SettingsStore(paths: paths, logStore: logStore)
        self.settingsStore = settingsStore

        let integrationManager = integrationManager ?? IntegrationManager(
            settingsStore: settingsStore,
            logStore: logStore,
            installLocations: integrationLocations
        )
        self.integrationManager = integrationManager

        let agentMonitor = agentMonitor ?? AgentMonitor(
            spool: EventSpool(paths: paths),
            settingsProvider: { settingsStore.settings }
        )
        self.agentMonitor = agentMonitor

        let assertionManager = assertionManager ?? AssertionManager(
            holdStateProvider: { agentMonitor.aggregateHoldState }
        )
        self.assertionManager = assertionManager

        let helperClient = lidHelperClient ?? UnixLidHelperClient()
        let helperManager = privilegedHelperManager ?? AgentWakePrivilegedHelperManager(client: helperClient)
        self.privilegedHelperManager = helperManager

        let lidController = ClosedLidModeController(
            paths: paths,
            helper: helperClient,
            helperInstallState: helperManager.automaticInstallState,
            readDisablesleep: readDisablesleep,
            safetyProvider: { settingsStore.settings.safety }
        )
        self.closedLidModeController = lidController

        let safetyMonitor = ClosedLidSafetyMonitor(
            settingsProvider: { settingsStore.settings },
            controller: lidController,
            holdStateProvider: { agentMonitor.aggregateHoldState },
            logStore: logStore,
            inputProvider: lidSafetyInputProvider
        )
        self.closedLidSafetyMonitor = safetyMonitor

        // A change in whether anything is working must reach the power
        // assertion and the lid lease straight away, not at their next timer.
        agentMonitor.onChange = { [weak assertionManager, weak safetyMonitor] in
            assertionManager?.reconcile()
            safetyMonitor?.evaluateSoon()
        }
        agentMonitor.onEventDelivered = { [weak integrationManager] agent, date in
            integrationManager?.noteEventDelivered(agent: agent, at: date)
        }
        agentMonitor.onVerifiedTurn = { [weak integrationManager] agent, installedAt, completedAt in
            integrationManager?.noteVerifiedTurn(agent: agent, installedAt: installedAt, completedAt: completedAt)
        }
        integrationManager.lastEventProvider = { [weak agentMonitor] agent in
            agentMonitor?.lastEventAt(for: agent)
        }

        let enableLidMode: () throws -> String = {
            guard !agentMonitor.aggregateHoldState.isPaused else {
                throw ClosedLidModeError.pmsetFailed("Resume AgentWake before enabling automatic mode.")
            }
            return try Self.enableClosedLidMode(controller: lidController, helperManager: helperManager, safetyMonitor: safetyMonitor)
        }
        let disableLidMode: () throws -> String = {
            try Self.disableClosedLidMode(controller: lidController, helperManager: helperManager, safetyMonitor: safetyMonitor)
        }
        let uninstall: (Bool, Bool, Bool, Date) throws -> [String] = { removeHelper, removeIntegrations, removeSettings, date in
            try Self.uninstall(
                removeHelper: removeHelper,
                removeIntegrations: removeIntegrations,
                removeSettings: removeSettings,
                at: date,
                lidController: lidController,
                helperManager: helperManager,
                integrationManager: integrationManager,
                settingsStore: settingsStore
            )
        }

        self.controlServer = controlServer ?? ControlServerComponent(
            runtimeStore: ControlRuntimeStore(paths: paths),
            router: DefaultControlCommandRouter(statusProvider: {
                if case .running(let seconds) = sample.snapshot {
                    return "AgentWake sample running · \(seconds)s left. Keep the lid open."
                }
                let hold = agentMonitor.aggregateHoldState
                let snapshot = assertionManager.snapshot
                if hold.isPaused || hold.isSafetyCutoffActive {
                    return snapshot.isHolding || lidController.observation.restoring
                        ? "AgentWake paused. Sleep restoration still needs attention." : "AgentWake paused"
                }
                if hold.shouldHold, !snapshot.isHolding {
                    return "AgentWake wants to keep the Mac awake but could not: \(snapshot.lastErrorDescription ?? "unknown error")"
                }
                return snapshot.isHolding ? "AgentWake keeping Mac awake" : "AgentWake running"
            }, listProvider: {
                agentMonitor.sessionListMessage()
            }, pauseHandler: { duration, receivedAt in
                try Self.pause(
                    until: receivedAt.addingTimeInterval(duration), sample: sample, store: settingsStore,
                    monitor: agentMonitor, assertions: assertionManager, safety: safetyMonitor, lid: lidController
                )
            }, releaseNowHandler: { receivedAt in
                sample.finish()
                agentMonitor.releaseHeldSessions(at: receivedAt)
                try settingsStore.stopKeepingMacAwake()
                agentMonitor.poll()
                assertionManager.reconcile()
                lidController.reconcile(shouldHold: false, releaseImmediately: true)
                if sample.snapshot.holding || assertionManager.snapshot.isHolding || lidController.observation.restoring {
                    throw ClosedLidModeError.releaseFailed("Release is unconfirmed. Keep the lid open and check again.")
                }
            }, integrationsListProvider: {
                integrationManager.listMessage()
            }, integrationsStatusProvider: {
                integrationManager.statusMessage()
            }, integrationRemoveHandler: { agentID, receivedAt in
                try integrationManager.removeIntegration(agentID: agentID, at: receivedAt)
            }, integrationEnableAutoHandler: { agentID, _ in
                try integrationManager.enableAutoInstall(agentID: agentID)
            }, integrationEventHandler: { event, receivedAt in
                agentMonitor.applyIntegrationEvent(event, at: receivedAt)
                assertionManager.reconcile()
                return "Integration event accepted: \(event.agent.rawValue) \(event.event.rawValue)"
            }, helperStatusProvider: {
                helperManager.statusMessage()
            }, helperEnableBagModeHandler: { _ in
                try enableLidMode()
            }, helperDisableBagModeHandler: { _ in
                try disableLidMode()
            }, helperRepairHandler: { _ in
                try helperManager.repair()
            }, helperUninstallHandler: { _ in
                // Never remove the helper while it may still be holding lid sleep off.
                _ = try disableLidMode()
                try Self.checkRemoval(lidController)
                return try helperManager.unregister()
            }, closedLidStatusProvider: {
                lidController.statusMessage()
            }, closedLidEnableHandler: { _ in
                try enableLidMode()
            }, closedLidDisableHandler: { _ in
                try disableLidMode()
            }, protectDetectedSessionsHandler: { receivedAt in
                let count = agentMonitor.protectDetectedSessions(at: receivedAt)
                assertionManager.reconcile()
                if count == 0 {
                    return "No additional agent processes to keep awake"
                }
                return "Keeping the Mac awake while \(count) agent process\(count == 1 ? " stays" : "es stay") open"
            }, uninstallHandler: { removeHelper, removeIntegrations, removeSettings, receivedAt in
                try uninstall(removeHelper, removeIntegrations, removeSettings, receivedAt).joined(separator: "; ")
            }, doctorProvider: {
                Self.diagnosticInfo(
                    agentMonitor: agentMonitor,
                    assertionManager: assertionManager,
                    integrationManager: integrationManager,
                    lidController: lidController,
                    helperManager: helperManager,
                    logStore: logStore
                )
            })
        )
    }

    public var lifecycleComponents: [any AppLifecycleComponent] {
        [
            logStore,
            settingsStore,
            agentMonitor,
            controlServer,
            assertionManager,
            closedLidSafetyMonitor,
            integrationManager
        ]
    }

    public func startAll() {
        lifecycleComponents.forEach { $0.start() }
        logStore.append(kind: .appStarted, message: "AgentWake started")
    }

    public func stopAll() {
        sampleRun.finish()
        logStore.append(kind: .appStopped, message: "AgentWake stopped")
        closedLidSafetyMonitor.stop()
        do {
            try closedLidModeController.shutdown()
        } catch {
            // The helper restores lid sleep by itself once this app stops
            // renewing, so this is a delay, not a stuck setting. Say so plainly.
            logStore.append(
                kind: .helperChange,
                message: "Lid sleep was not restored at quit; the helper restores it when its lease lapses",
                metadata: ["operation": "shutdown-restore-failed", "error": error.localizedDescription]
            )
        }
        lifecycleComponents.reversed().forEach { $0.stop() }
    }

    /// Puts lid sleep back if AgentWake 0.3 left it disabled. Shows one
    /// administrator prompt when there is something to restore. Call at launch,
    /// before the 0.3 helper is removed.
    public func restoreLidSleepLeftByOlderVersion() {
        do {
            let restored = try Self.restoreLidSleepLeftByOlderVersion(
                controller: closedLidModeController,
                helperManager: privilegedHelperManager
            )
            if restored {
                logStore.append(
                    kind: .helperChange,
                    message: "Restored lid sleep that an earlier version left disabled",
                    metadata: ["operation": "legacy-restore"]
                )
            }
        } catch {
            logStore.append(
                kind: .helperChange,
                message: "Lid sleep left disabled by an earlier version was not restored",
                metadata: ["operation": "legacy-restore-failed", "error": error.localizedDescription]
            )
        }
    }

    public func pause(until: Date?) throws {
        try Self.pause(
            until: until, sample: sampleRun, store: settingsStore, monitor: agentMonitor,
            assertions: assertionManager, safety: closedLidSafetyMonitor, lid: closedLidModeController
        )
    }

    private static func pause(
        until: Date?, sample: SampleRun, store: SettingsStore, monitor: AgentMonitor,
        assertions: AssertionManager, safety: ClosedLidSafetyMonitor, lid: ClosedLidModeController
    ) throws {
        let result = sample.finish()
        try store.pauseSleepProtection(until: until)
        monitor.poll()
        assertions.reconcile()
        // The monitor disarms both types of closed-lid request. Even a timed
        // pause must never re-arm the privileged mode on expiry.
        safety.evaluateNow()
        lid.checkNow()
        if assertions.snapshot.isHolding || result.holding || lid.observation.restoring {
            throw ClosedLidModeError.releaseFailed("A request still needs attention. Keep the lid open and check again.")
        }
    }

    public func resumeWithLidOpen() throws {
        guard !closedLidModeController.isArmed, !closedLidModeController.observation.restoring else {
            throw ClosedLidModeError.pmsetFailed("End closed-lid mode and check the setting before resuming.")
        }
        try settingsStore.resumeSleepProtection()
        agentMonitor.clearPauseAll()
        agentMonitor.poll()
        assertionManager.reconcile()
        closedLidSafetyMonitor.evaluateSoon()
    }

    public func beginDeskSession(until deadline: Date, sessions: Set<UUID>) throws {
        guard privilegedHelperManager.installState() == .ready else {
            throw ClosedLidModeError.helperNeeded(.outdated)
        }
        let current = agentMonitor.deskSessions.intersection(sessions)
        guard !current.isEmpty, assertionManager.snapshot.isHolding else {
            throw ClosedLidModeError.pmsetFailed("Start a task in a connected agent and try again.")
        }
        try closedLidModeController.startDeskSession(until: deadline, sessions: current)
        closedLidSafetyMonitor.evaluateNow()
        guard closedLidModeController.observation.verifiedHold(at: Date()) else {
            throw ClosedLidModeError.pmsetFailed(closedLidModeController.statusMessage())
        }
    }

    public func removeLidHelper() throws {
        _ = try disableClosedLidMode()
        try Self.checkRemoval(closedLidModeController)
        _ = try privilegedHelperManager.unregister()
    }

    private static func checkRemoval(_ controller: ClosedLidModeController) throws {
        let state = controller.observation
        // Only block removal if we may still owe a restore. An unrelated
        // utility can disable lid sleep even on a Mac without our helper.
        guard !state.restoring, !controller.isAgentWakeOwnedEnabled(), !controller.isArmed else {
            throw ClosedLidModeError.releaseFailed("End AgentWake’s request before removing the helper.")
        }
    }

    /// Turns Lid-Closed Awake on, installing or updating the helper first if needed.
    @discardableResult
    public func enableClosedLidMode() throws -> String {
        guard !agentMonitor.aggregateHoldState.isPaused else {
            throw ClosedLidModeError.pmsetFailed("Resume AgentWake before enabling automatic mode.")
        }
        return try Self.enableClosedLidMode(
            controller: closedLidModeController,
            helperManager: privilegedHelperManager,
            safetyMonitor: closedLidSafetyMonitor
        )
    }

    @discardableResult
    public func disableClosedLidMode() throws -> String {
        try Self.disableClosedLidMode(
            controller: closedLidModeController,
            helperManager: privilegedHelperManager,
            safetyMonitor: closedLidSafetyMonitor
        )
    }

    /// Removes what AgentWake installed. Stops at the first step that fails, so
    /// the app is never thrown away while it is still needed to undo something.
    @discardableResult
    public func uninstall(
        removeHelper: Bool = true,
        removeIntegrations: Bool = true,
        removeSettings: Bool,
        at date: Date = Date()
    ) throws -> [String] {
        try Self.uninstall(
            removeHelper: removeHelper,
            removeIntegrations: removeIntegrations,
            removeSettings: removeSettings,
            at: date,
            lidController: closedLidModeController,
            helperManager: privilegedHelperManager,
            integrationManager: integrationManager,
            settingsStore: settingsStore
        )
    }

    public func diagnosticInfo() -> String {
        Self.diagnosticInfo(
            agentMonitor: agentMonitor,
            assertionManager: assertionManager,
            integrationManager: integrationManager,
            lidController: closedLidModeController,
            helperManager: privilegedHelperManager,
            logStore: logStore
        )
    }

    // MARK: - Shared steps

    /// AgentWake 0.3 changed the lid setting itself. If it died while its
    /// closed-lid mode was on, lid sleep stayed disabled and only 0.3's record
    /// says so. This version would read that as another tool's setting and
    /// leave it alone, so it is put back first. Returns whether anything was
    /// restored.
    @discardableResult
    static func restoreLidSleepLeftByOlderVersion(
        controller: ClosedLidModeController,
        helperManager: any AgentWakePrivilegedHelperManaging
    ) throws -> Bool {
        guard let value = controller.lidSleepLeftDisabledByOlderVersion() else {
            return false
        }
        try helperManager.restoreLidSleep(to: value)
        guard PmsetReader.verifyWrite({ controller.lidSleepLeftDisabledByOlderVersion() == nil }) else {
            throw ClosedLidModeError.releaseFailed("lid sleep is still disabled. Run: sudo pmset disablesleep \(value)")
        }
        return true
    }

    private static func disableClosedLidMode(
        controller: ClosedLidModeController,
        helperManager: any AgentWakePrivilegedHelperManaging,
        safetyMonitor: ClosedLidSafetyMonitor
    ) throws -> String {
        try restoreLidSleepLeftByOlderVersion(controller: controller, helperManager: helperManager)
        let message = try controller.disarm()
        safetyMonitor.evaluateSoon()
        return message
    }

    private static func enableClosedLidMode(
        controller: ClosedLidModeController,
        helperManager: any AgentWakePrivilegedHelperManaging,
        safetyMonitor: ClosedLidSafetyMonitor
    ) throws -> String {
        try restoreLidSleepLeftByOlderVersion(controller: controller, helperManager: helperManager)
        // Install the helper if it is missing, and replace it if it is not the
        // build this app ships.
        if helperManager.automaticInstallState() != .ready {
            _ = try helperManager.repair()
        }
        _ = try controller.arm()
        // Take effect now if something is already working, and report the real outcome.
        safetyMonitor.evaluateNow()
        return controller.statusMessage()
    }

    private static func uninstall(
        removeHelper: Bool,
        removeIntegrations: Bool,
        removeSettings: Bool,
        at date: Date,
        lidController: ClosedLidModeController,
        helperManager: any AgentWakePrivilegedHelperManaging,
        integrationManager: IntegrationManager,
        settingsStore: SettingsStore
    ) throws -> [String] {
        var completed: [String] = []

        func step(_ name: String, _ body: () throws -> String) throws {
            do {
                completed.append(try body())
            } catch {
                throw UninstallFailure(
                    completed: completed,
                    failedStep: name,
                    reason: (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                )
            }
        }

        // Lid sleep first: everything after this removes the means to restore it.
        try step("Restoring lid sleep") {
            try restoreLidSleepLeftByOlderVersion(controller: lidController, helperManager: helperManager)
            _ = try lidController.disarm()
            if removeHelper { try checkRemoval(lidController) }
            return lidController.observation.value == 0 ? "Lid sleep restored" : lidController.statusMessage()
        }

        if removeIntegrations {
            try step("Removing agent hooks") {
                _ = try integrationManager.removeAllIntegrations(at: date)
                return "Agent hooks removed"
            }
        } else {
            completed.append("Agent hooks left in place")
        }

        if removeHelper {
            try step("Removing the helper") {
                try helperManager.unregister()
            }
        } else {
            completed.append("Helper left in place")
        }

        if removeSettings {
            try step("Removing saved settings") {
                try settingsStore.removeSavedSettingsForFreshInstall()
                return "Saved settings removed"
            }
        } else {
            completed.append("Saved settings kept")
        }

        return completed
    }

    private static func diagnosticInfo(
        agentMonitor: AgentMonitor,
        assertionManager: AssertionManager,
        integrationManager: IntegrationManager,
        lidController: ClosedLidModeController,
        helperManager: any AgentWakePrivilegedHelperManaging,
        logStore: LogStore
    ) -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
        let integrations = integrationManager.snapshots()
            .map { "\($0.displayName): \($0.summary)" }
            .joined(separator: "\n")
        let events = logStore.events.suffix(50).map { event in
            let metadata = event.metadata
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            return "\(event.timestamp) \(event.kind.rawValue) \(metadata)"
        }
        .joined(separator: "\n")

        let assertions = assertionManager.snapshot
        let power: String
        if assertions.isHolding {
            power = "Holding: " + assertions.heldAssertions.map { $0.type.iopmAssertionType }.joined(separator: ", ")
        } else if assertions.desiredShouldHold {
            power = "Wanted but NOT held: \(assertions.lastErrorDescription ?? "unknown error")"
        } else {
            power = "Not holding"
        }

        return """
        AgentWake Diagnostic Info
        Version: \(version) (\(build))
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)

        Status:
        \(agentMonitor.sessionSummaryMessage())

        Sleep assertion:
        \(power)

        Sessions:
        \(agentMonitor.sessionListMessage())

        Lid-Closed Awake:
        \(lidController.statusMessage())
        \(helperManager.statusMessage())

        Temperature (advisory):
        \(temperatureStatusMessage())

        Integrations:
        \(integrations.isEmpty ? "No integration status" : integrations)

        pmset:
        \(runDiagnosticProcess("/usr/bin/pmset", arguments: ["-g"]))

        Last audit events:
        \(events.isEmpty ? "No audit events" : events)
        """
    }

    private static func temperatureStatusMessage() -> String {
        let status = DirectTemperatureProvider().currentStatus()
        let detail = "source=\(status.source) samples=\(status.sampleCount) scaleVerified=\(status.scaleVerifiedCount)/\(status.sampleCount)"
        switch status.reading {
        case .sample(let sample):
            let trust = sample.isScaleVerified ? "verified, used for the temperature cutoff" : "unverified, shown for information only"
            return "\(Int(sample.celsius.rounded())) C (\(trust)) \(detail)"
        case .unavailable:
            return "unavailable \(detail)"
        case .parseFailed:
            return "could not be parsed \(detail)"
        case .unsupportedHardware:
            return "not supported on this Mac \(detail)"
        case .timedOut:
            return "timed out \(detail)"
        }
    }

    private static func runDiagnosticProcess(_ executable: String, arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        do {
            try process.run()
        } catch {
            return error.localizedDescription
        }
        let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
