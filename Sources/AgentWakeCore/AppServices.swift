import Foundation

public enum ClosedLidModeSafetyError: Error, Equatable, LocalizedError {
    case blocked(BagModeSafetyDiagnostic)
    case noActiveProtection

    public var errorDescription: String? {
        switch self {
        case .blocked(let diagnostic):
            return [
                diagnostic.title,
                diagnostic.detail,
                diagnostic.recoveryAction
            ]
            .compactMap { $0 }
            .joined(separator: "\n")
        case .noActiveProtection:
            return "Lid-Closed Awake needs active sleep protection. Start or protect an agent session, or use Keep Mac Active, before turning it on."
        }
    }
}

public final class AgentWakeServices: @unchecked Sendable {
    public let agentMonitor: AgentMonitor
    public let controlServer: ControlServerComponent
    public let assertionManager: AssertionManager
    public let integrationManager: IntegrationManager
    public let settingsStore: SettingsStore
    public let logStore: LogStore
    public let closedLidModeController: ClosedLidModeController
    public let closedLidSafetyMonitor: ClosedLidSafetyMonitor
    public let privilegedHelperManager: any AgentWakePrivilegedHelperManaging
    private let temperatureReadingProvider: (Date) -> BagModeTemperatureReading
    private let batteryPercentProvider: () -> Int?
    private let thermalPressureProvider: () -> BagModeAppThermalPressure?
    private let shouldAutoRepairClosedLidHelper: Bool

    public init(
        agentMonitor: AgentMonitor? = nil,
        controlServer: ControlServerComponent? = nil,
        assertionManager: AssertionManager? = nil,
        integrationManager: IntegrationManager? = nil,
        closedLidModeController: ClosedLidModeController? = nil,
        closedLidModeCommandRunner: ClosedLidModeCommandRunning? = nil,
        privilegedHelperManager: (any AgentWakePrivilegedHelperManaging)? = nil,
        settingsStore: SettingsStore? = nil,
        logStore: LogStore? = nil,
        temperatureReadingProvider: @escaping (Date) -> BagModeTemperatureReading = { timestamp in
            DirectTemperatureProvider().currentReading(capturedAt: timestamp)
        },
        batteryPercentProvider: @escaping () -> Int? = PowerSourceReader.currentBatteryPercent,
        thermalPressureProvider: @escaping () -> BagModeAppThermalPressure? = ClosedLidSafetyMonitor.currentThermalPressure,
        paths: AgentWakePaths = .defaultPaths(),
        autoInstallIntegrations: Bool = false
    ) {
        self.temperatureReadingProvider = temperatureReadingProvider
        self.batteryPercentProvider = batteryPercentProvider
        self.thermalPressureProvider = thermalPressureProvider
        let resolvedLogStore = logStore ?? LogStore(paths: paths)
        self.logStore = resolvedLogStore
        let resolvedSettingsStore = settingsStore ?? SettingsStore(paths: paths, logStore: resolvedLogStore)
        self.settingsStore = resolvedSettingsStore
        let resolvedIntegrationManager = integrationManager ?? IntegrationManager(
            settingsStore: resolvedSettingsStore,
            logStore: resolvedLogStore,
            autoInstallOnStart: autoInstallIntegrations,
            installLocations: autoInstallIntegrations ? .defaultLocations() : nil
        )
        self.integrationManager = resolvedIntegrationManager
        let helperClient = AgentWakePrivilegedHelperClient(paths: paths)
        let helperManager = privilegedHelperManager ?? AgentWakePrivilegedHelperManager(client: helperClient)
        self.privilegedHelperManager = helperManager
        let shouldAutoRegisterHelper = closedLidModeController == nil
        self.shouldAutoRepairClosedLidHelper = shouldAutoRegisterHelper
        let resolvedClosedLidModeController = closedLidModeController ?? ClosedLidModeController(
            paths: paths,
            commandRunner: closedLidModeCommandRunner ?? HelperBackedClosedLidModeCommandRunner(helperClient: helperClient)
        )
        self.closedLidModeController = resolvedClosedLidModeController
        let resolvedAgentMonitor = agentMonitor ?? AgentMonitor(settingsProvider: { resolvedSettingsStore.settings })
        self.agentMonitor = resolvedAgentMonitor
        let resolvedAssertionManager = assertionManager ?? AssertionManager(
            holdStateProvider: {
                resolvedAgentMonitor.aggregateHoldState
            }
        )
        self.assertionManager = resolvedAssertionManager
        let resolvedClosedLidSafetyMonitor = ClosedLidSafetyMonitor(
            settingsProvider: { resolvedSettingsStore.settings },
            closedLidModeController: resolvedClosedLidModeController,
            agentMonitor: resolvedAgentMonitor,
            assertionManager: resolvedAssertionManager,
            logStore: resolvedLogStore,
            temperatureReadingProvider: temperatureReadingProvider,
            batteryPercentProvider: batteryPercentProvider,
            thermalPressureProvider: thermalPressureProvider
        )
        self.closedLidSafetyMonitor = resolvedClosedLidSafetyMonitor
        let closedLidEnableWithSafetyCheck: (Date) throws -> String = { receivedAt in
            try Self.validateHasActiveSleepProtection(resolvedAgentMonitor.aggregateHoldState)
            try Self.validateCanArmClosedLidMode(
                settings: resolvedSettingsStore.settings.safety,
                temperature: temperatureReadingProvider(receivedAt),
                batteryPercent: batteryPercentProvider(),
                thermalPressure: thermalPressureProvider(),
                at: receivedAt
            )
            if shouldAutoRegisterHelper {
                let helperStatus = try helperManager.repair()
                try Self.validateClosedLidHelperReady(helperStatus)
            }
            let message = try resolvedClosedLidModeController.enable()
            resolvedClosedLidSafetyMonitor.evaluateNow()
            return message
        }
        self.controlServer = controlServer ?? ControlServerComponent(
            runtimeStore: ControlRuntimeStore(paths: paths),
            router: DefaultControlCommandRouter(statusProvider: {
                resolvedAgentMonitor.aggregateHoldState.shouldHold ? "AgentWake keeping Mac awake" : "AgentWake running"
            }, listProvider: {
                resolvedAgentMonitor.sessionListMessage()
            }, pauseHandler: { duration, receivedAt in
                resolvedAgentMonitor.pauseAll(until: receivedAt.addingTimeInterval(duration))
                resolvedAssertionManager.reconcile()
            }, releaseNowHandler: { receivedAt in
                resolvedAgentMonitor.releaseHeldSessions(at: receivedAt)
                resolvedAssertionManager.reconcile()
            }, integrationsListProvider: {
                resolvedIntegrationManager.listMessage()
            }, integrationsStatusProvider: {
                resolvedIntegrationManager.statusMessage()
            }, integrationRemoveHandler: { agentID, receivedAt in
                try resolvedIntegrationManager.removeIntegration(agentID: agentID, at: receivedAt)
            }, integrationEnableAutoHandler: { agentID, _ in
                try resolvedIntegrationManager.enableAutoInstall(agentID: agentID)
            }, integrationEventHandler: { event, receivedAt in
                resolvedAgentMonitor.applyIntegrationEvent(event, at: receivedAt)
                resolvedAssertionManager.reconcile()
                return "Integration event accepted: \(event.agent.rawValue) \(event.event.rawValue)"
            }, helperStatusProvider: {
                helperManager.statusMessage()
            }, helperEnableBagModeHandler: { receivedAt in
                try closedLidEnableWithSafetyCheck(receivedAt)
            }, helperDisableBagModeHandler: { _ in
                try resolvedClosedLidModeController.disable()
            }, helperRepairHandler: { _ in
                try helperManager.repair()
            }, helperUninstallHandler: { _ in
                if resolvedClosedLidModeController.isAgentWakeOwnedEnabled() {
                    _ = try resolvedClosedLidModeController.disable()
                }
                return try helperManager.unregister()
            }, closedLidStatusProvider: {
                resolvedClosedLidModeController.statusMessage()
            }, closedLidEnableHandler: { receivedAt in
                try closedLidEnableWithSafetyCheck(receivedAt)
            }, closedLidDisableHandler: { _ in
                try resolvedClosedLidModeController.disable()
            }, protectDetectedSessionsHandler: { receivedAt in
                let protectedCount = resolvedAgentMonitor.protectDetectedSessions(at: receivedAt)
                resolvedAssertionManager.reconcile()
                if protectedCount == 0 {
                    return "No detected sessions to protect"
                }
                return "Keeping \(protectedCount) detected session\(protectedCount == 1 ? "" : "s") awake until the process exits"
            }, uninstallHandler: { removeHelper, removeIntegrations, removeSettings, receivedAt in
                var outcomes = ["Uninstall requested"]
                if removeIntegrations {
                    try resolvedIntegrationManager.removeAllIntegrations(at: receivedAt)
                    outcomes.append("integrations removed")
                } else {
                    outcomes.append("integrations unchanged")
                }

                if removeHelper {
                    if resolvedClosedLidModeController.isAgentWakeOwnedEnabled() {
                        _ = try resolvedClosedLidModeController.disable()
                    }
                    outcomes.append(try helperManager.unregister())
                } else {
                    outcomes.append("helper unchanged")
                }

                if removeSettings {
                    try resolvedSettingsStore.removeSavedSettingsForFreshInstall()
                    outcomes.append("saved settings removed")
                } else {
                    outcomes.append("saved settings kept")
                }

                return outcomes.joined(separator: "; ")
            }, doctorProvider: {
                AgentWakeServices.diagnosticInfo(
                    agentMonitor: resolvedAgentMonitor,
                    integrationManager: resolvedIntegrationManager,
                    closedLidModeController: resolvedClosedLidModeController,
                    logStore: resolvedLogStore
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
        logStore.append(kind: .appStopped, message: "AgentWake stopped")
        if closedLidModeController.isAgentWakeOwnedEnabled() {
            do {
                let message = try closedLidModeController.disable()
                logStore.append(
                    kind: .helperChange,
                    message: "Closed-Lid Mode restored during shutdown",
                    metadata: [
                        "operation": "shutdown-restore",
                        "result": message
                    ]
                )
            } catch {
                logStore.append(
                    kind: .helperChange,
                    message: "Closed-Lid Mode shutdown restore failed",
                    metadata: [
                        "operation": "shutdown-restore",
                        "error": error.localizedDescription
                    ]
                )
            }
        }
        lifecycleComponents.reversed().forEach { $0.stop() }
    }

    public func enableClosedLidMode(at timestamp: Date = Date()) throws -> String {
        try Self.validateHasActiveSleepProtection(agentMonitor.aggregateHoldState)
        try Self.validateCanArmClosedLidMode(
            settings: settingsStore.settings.safety,
            temperature: temperatureReadingProvider(timestamp),
            batteryPercent: batteryPercentProvider(),
            thermalPressure: thermalPressureProvider(),
            at: timestamp
        )
        try repairClosedLidHelperIfNeeded()
        let message = try closedLidModeController.enable()
        closedLidSafetyMonitor.evaluateNow()
        return message
    }

    public func diagnosticInfo() -> String {
        Self.diagnosticInfo(
            agentMonitor: agentMonitor,
            integrationManager: integrationManager,
            closedLidModeController: closedLidModeController,
            logStore: logStore
        )
    }

    private static func diagnosticInfo(
        agentMonitor: AgentMonitor,
        integrationManager: IntegrationManager,
        closedLidModeController: ClosedLidModeController,
        logStore: LogStore
    ) -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
        let integrations = integrationManager.snapshots()
            .map { "\($0.displayName): \($0.status.displayTitle)" }
            .joined(separator: "\n")
        let events = logStore.events.suffix(50).map { event in
            let metadata = event.metadata
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            return "\(event.timestamp) \(event.kind.rawValue) \(metadata)"
        }
        .joined(separator: "\n")

        return """
        AgentWake Diagnostic Info
        Version: \(version) (\(build))
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)

        Status:
        \(agentMonitor.sessionSummaryMessage())

        Sessions:
        \(agentMonitor.sessionListMessage())

        Lid-Closed Awake:
        \(closedLidModeController.statusMessage())

        Direct temperature:
        \(directTemperatureStatusMessage())

        Integrations:
        \(integrations.isEmpty ? "No integration status" : integrations)

        pmset:
        \(runDiagnosticProcess("/usr/bin/pmset", arguments: ["-g"]))

        Last audit events:
        \(events.isEmpty ? "No audit events" : events)
        """
    }

    private static func runDiagnosticProcess(_ executable: String, arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return error.localizedDescription
        }
        let output = String(data: outputPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let error = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return output.isEmpty ? error : output
    }

    private static func validateHasActiveSleepProtection(_ holdState: AgentAggregateHoldState) throws {
        guard holdState.shouldHold else {
            throw ClosedLidModeSafetyError.noActiveProtection
        }
    }

    private func repairClosedLidHelperIfNeeded() throws {
        guard shouldAutoRepairClosedLidHelper else {
            return
        }

        let helperStatus = try privilegedHelperManager.repair()
        try Self.validateClosedLidHelperReady(helperStatus)
    }

    private static func validateClosedLidHelperReady(_ helperStatus: String) throws {
        let normalized = helperStatus.localizedLowercase
        guard !normalized.contains("requires approval"),
              !normalized.contains("approval required") else {
            throw ClosedLidModeError.authorizationFailed(helperStatus)
        }
    }

    private static func validateCanArmClosedLidMode(
        settings: SafetySettings,
        temperature: BagModeTemperatureReading,
        batteryPercent: Int?,
        thermalPressure: BagModeAppThermalPressure?,
        at timestamp: Date
    ) throws {
        let decision = BagModeSafetyPolicy(settings: settings).evaluate(
            input: BagModeSafetyInput(
                temperature: temperature,
                appThermalPressure: thermalPressure,
                batteryPercent: batteryPercent,
                now: timestamp
            ),
            isBagModeArmed: false
        )

        guard decision.canArmBagMode else {
            let diagnostic = BagModeSafetyDiagnostic.userFacing(for: decision) ?? BagModeSafetyDiagnostic(
                title: "Closed-Lid Mode unavailable",
                detail: "AgentWake could not confirm that Closed-Lid Mode is safe to use right now.",
                recoveryAction: "Try again after the safety state refreshes."
            )
            throw ClosedLidModeSafetyError.blocked(diagnostic)
        }
    }

    private static func directTemperatureStatusMessage() -> String {
        let status = DirectTemperatureProvider().currentStatus()
        let sampleDetail = "source=\(status.source) samples=\(status.sampleCount) scaleVerified=\(status.scaleVerifiedCount)/\(status.sampleCount)"
        switch status.reading {
        case .sample(let sample):
            let signal = sample.coversClosedBagRisk ? "temperatureSignal=usable" : "temperatureSignal=sample-only"
            return "\(Int(sample.celsius.rounded())) C \(sampleDetail) \(signal)"
        case .unavailable:
            return "temperature provider unavailable \(sampleDetail) apiFailures=\(status.apiFailureCount)"
        case .permissionDenied:
            return "temperature provider permission denied \(sampleDetail)"
        case .parseFailed:
            return "temperature provider parse failed \(sampleDetail) invalidSamples=\(status.invalidSampleCount)"
        case .helperCrashed:
            return "temperature helper crashed \(sampleDetail)"
        case .unsupportedHardware:
            return "temperature provider unsupported on this Mac \(sampleDetail)"
        case .timedOut:
            return "temperature provider timed out \(sampleDetail)"
        }
    }
}
