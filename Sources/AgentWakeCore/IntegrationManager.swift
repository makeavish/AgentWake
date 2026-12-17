import Foundation

public struct IntegrationInstallLocations: Equatable, Sendable {
    public var claudeSettingsURL: URL
    /// Codex's `hooks.json`, where AgentWake's Codex hooks live.
    public var codexHooksURL: URL
    /// Codex's `config.toml`. Only read to remove what older versions wrote there.
    public var codexConfigURL: URL
    public var adapterPath: String

    public init(
        claudeSettingsURL: URL,
        codexHooksURL: URL? = nil,
        codexConfigURL: URL,
        adapterPath: String
    ) {
        self.claudeSettingsURL = claudeSettingsURL
        self.codexHooksURL = codexHooksURL
            ?? codexConfigURL.deletingLastPathComponent().appendingPathComponent("hooks.json")
        self.codexConfigURL = codexConfigURL
        self.adapterPath = adapterPath
    }

    public static func defaultLocations(fileManager: FileManager = .default) -> IntegrationInstallLocations {
        let home = fileManager.homeDirectoryForCurrentUser
        return IntegrationInstallLocations(
            claudeSettingsURL: home.appendingPathComponent(".claude").appendingPathComponent("settings.json"),
            codexHooksURL: home.appendingPathComponent(".codex").appendingPathComponent("hooks.json"),
            codexConfigURL: home.appendingPathComponent(".codex").appendingPathComponent("config.toml"),
            adapterPath: defaultAdapterPath()
        )
    }

    private static func defaultAdapterPath() -> String {
        if let bundledAdapter = Bundle.main.url(forAuxiliaryExecutable: "AgentWakeHookAdapter") {
            return bundledAdapter.path
        }

        let executableURL = URL(fileURLWithPath: CommandLine.arguments.first ?? "AgentWake")
        return executableURL
            .deletingLastPathComponent()
            .appendingPathComponent("AgentWakeHookAdapter")
            .path
    }
}

/// Whether an installed integration is actually delivering events.
public enum IntegrationDelivery: Equatable, Sendable {
    /// No qualifying event has arrived. Codex requires a work event in this run.
    case awaitingFirstEvent
    case delivering(lastEventAt: Date)
}

public struct IntegrationStatusSnapshot: Equatable, Sendable {
    public var agentID: String
    public var displayName: String
    public var status: IntegrationInstallStatus
    public var autoInstallSuppressed: Bool
    public var settingsFile: String?
    public var failureReason: String?
    /// Nil unless the integration is installed.
    public var delivery: IntegrationDelivery?

    public init(
        agentID: String,
        displayName: String,
        status: IntegrationInstallStatus,
        autoInstallSuppressed: Bool = false,
        settingsFile: String? = nil,
        failureReason: String? = nil,
        delivery: IntegrationDelivery? = nil
    ) {
        self.agentID = agentID
        self.displayName = displayName
        self.status = status
        self.autoInstallSuppressed = autoInstallSuppressed
        self.settingsFile = settingsFile
        self.failureReason = failureReason
        self.delivery = delivery
    }

    /// One line for the user: what state the integration is in and what, if
    /// anything, they need to do.
    public var summary: String {
        switch status {
        case .installed:
            switch delivery {
            case .delivering(let lastEventAt):
                if agentID == AgentKind.codexCLI.rawValue {
                    return "Last work event \(lastEventAt.formatted(date: .abbreviated, time: .shortened))"
                }
                return "Working"
            case .awaitingFirstEvent, nil:
                if agentID == AgentKind.codexCLI.rawValue {
                    return "Waiting for Codex activity. If a task is running, check AgentWake’s approvals in /hooks."
                }
                return "Installed, waiting for the first event from a new session."
            }
        case .notInstalled:
            return "Not installed"
        case .failed:
            return "Failed" + (failureReason.map { ": \($0)" } ?? "")
        case .degraded:
            return "Degraded" + (failureReason.map { ": \($0)" } ?? "")
        case .removed:
            return "Removed"
        }
    }
}

public struct IntegrationPreview: Equatable, Sendable {
    public var agentID: String
    public var displayName: String
    public var settingsFile: String
    public var dryRunDiff: [String]
    public var failureReason: String?

    public init(
        agentID: String,
        displayName: String,
        settingsFile: String,
        dryRunDiff: [String],
        failureReason: String? = nil
    ) {
        self.agentID = agentID
        self.displayName = displayName
        self.settingsFile = settingsFile
        self.dryRunDiff = dryRunDiff
        self.failureReason = failureReason
    }
}

public enum IntegrationManagerError: Error, Equatable, LocalizedError {
    case missingInstallLocations
    case unsupportedAgent(String)

    public var errorDescription: String? {
        switch self {
        case .missingInstallLocations:
            "Integration install locations are not configured."
        case .unsupportedAgent(let agentID):
            "Unsupported integration agent: \(agentID)."
        }
    }
}

public final class IntegrationManager: StubLifecycleComponent, @unchecked Sendable {
    private let settingsStore: SettingsStore?
    private let logStore: LogStore?
    private let fileManager: FileManager
    private let autoInstallOnStart: Bool
    private let installLocations: IntegrationInstallLocations?
    private let homeDirectory: String
    private let now: @Sendable () -> Date
    /// Reports the last qualifying event in this run, dated when the hook ran.
    public var lastEventProvider: (AgentKind) -> Date? = { _ in nil }

    public init(
        settingsStore: SettingsStore? = nil,
        logStore: LogStore? = nil,
        autoInstallOnStart: Bool = false,
        installLocations: IntegrationInstallLocations? = nil,
        fileManager: FileManager = .default,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.settingsStore = settingsStore
        self.logStore = logStore
        self.autoInstallOnStart = autoInstallOnStart
        self.installLocations = installLocations
        self.fileManager = fileManager
        self.homeDirectory = homeDirectory
        self.now = now
        super.init(componentName: "IntegrationManager")
    }

    public override func start() {
        super.start()

        guard autoInstallOnStart else {
            return
        }

        for agentID in autoInstallCandidateAgentIDs() {
            guard settingsStore?.settings.integrationSuppressions[agentID]?.doNotAutoInstall != true else {
                continue
            }

            do {
                try installIntegration(agentID: agentID)
            } catch {
                logStore?.append(
                    kind: .degradedConfidence,
                    metadata: [
                        "status": "integration-auto-install-failed",
                        "agentID": agentID,
                        "failureReason": failureReason(for: error)
                    ]
                )
            }
        }
    }

    public func snapshots() -> [IntegrationStatusSnapshot] {
        let settings = settingsStore?.settings ?? AgentWakeSettings()
        return settings.agents.compactMap { configuration -> IntegrationStatusSnapshot? in
            guard AgentKind(agentID: configuration.id) != nil else {
                return nil
            }

            let state = settings.integrationStates[configuration.id]
            let suppression = settings.integrationSuppressions[configuration.id]
            var delivery: IntegrationDelivery?
            if state?.status == .installed, let agent = AgentKind(agentID: configuration.id) {
                // Earlier releases recorded Codex's completion-only notify as
                // firstEventAt. It cannot verify a single work hook, and Codex
                // can withdraw trust between launches.
                if let lastEventAt = lastEventProvider(agent), lastEventAt >= (state?.updatedAt ?? .distantPast) {
                    delivery = .delivering(lastEventAt: lastEventAt)
                } else if agent != .codexCLI, let verifiedAt = state?.firstEventAt {
                    delivery = .delivering(lastEventAt: verifiedAt)
                } else {
                    delivery = .awaitingFirstEvent
                }
            }
            return IntegrationStatusSnapshot(
                agentID: configuration.id,
                displayName: configuration.displayName,
                status: state?.status ?? .notInstalled,
                autoInstallSuppressed: suppression?.doNotAutoInstall == true,
                settingsFile: state?.settingsFile,
                failureReason: state?.failureReason,
                delivery: delivery
            )
        }
    }

    public func listMessage() -> String {
        snapshots()
            .map { snapshot in
                var parts = ["\(snapshot.agentID): \(snapshot.status.rawValue)"]
                switch snapshot.delivery {
                case .awaitingFirstEvent:
                    parts.append("events=none-yet")
                    if snapshot.agentID == AgentKind.codexCLI.rawValue {
                        parts.append("check=/hooks")
                    }
                case .delivering(let lastEventAt):
                    if snapshot.agentID == AgentKind.codexCLI.rawValue {
                        parts.append("events=work-observed lastWorkAt=\(lastEventAt.ISO8601Format())")
                    } else {
                        parts.append("events=arriving")
                    }
                case nil:
                    break
                }
                if snapshot.autoInstallSuppressed {
                    parts.append("suppressed")
                }
                if let settingsFile = snapshot.settingsFile, !settingsFile.isEmpty {
                    parts.append("file=\(redactStatusValue(settingsFile))")
                }
                if let failureReason = snapshot.failureReason, !failureReason.isEmpty {
                    parts.append("reason=\(redactStatusValue(failureReason))")
                }
                return parts.joined(separator: " ")
            }
            .joined(separator: "\n")
    }

    public func statusMessage() -> String {
        let message = listMessage()
        return message.isEmpty ? "No integrations configured" : message
    }

    public func installPreviews() -> [IntegrationPreview] {
        let settings = settingsStore?.settings ?? AgentWakeSettings()
        return settings.agents.compactMap { configuration -> IntegrationPreview? in
            guard let agent = AgentKind(agentID: configuration.id) else {
                return nil
            }

            guard let locations = installLocations else {
                return IntegrationPreview(
                    agentID: configuration.id,
                    displayName: configuration.displayName,
                    settingsFile: "",
                    dryRunDiff: [],
                    failureReason: IntegrationManagerError.missingInstallLocations.localizedDescription
                )
            }

            let primary = primaryURL(for: agent, locations: locations)
            do {
                let steps = try installSteps(for: agent, locations: locations)
                return IntegrationPreview(
                    agentID: configuration.id,
                    displayName: configuration.displayName,
                    settingsFile: primary.path,
                    dryRunDiff: steps.flatMap(\.plan.dryRunDiff)
                )
            } catch {
                return IntegrationPreview(
                    agentID: configuration.id,
                    displayName: configuration.displayName,
                    settingsFile: primary.path,
                    dryRunDiff: [],
                    failureReason: failureReason(for: error)
                )
            }
        }
    }

    /// Only integrations without per-hook approvals remember delivery across launches.
    public func noteEventDelivered(agent: AgentKind, at date: Date) {
        guard agent != .codexCLI, let settingsStore,
              var state = settingsStore.settings.integrationStates[agent.rawValue],
              state.status == .installed,
              state.firstEventAt == nil,
              date >= state.updatedAt else {
            return
        }
        state.firstEventAt = date
        try? settingsStore.recordIntegrationState(state)
    }

    @discardableResult
    public func recordSetup(
        agentID: String,
        status: IntegrationInstallStatus,
        integrationID: String,
        settingsFile: String?,
        failureReason: String? = nil
    ) throws -> String {
        let state = IntegrationState(
            agentID: agentID,
            status: status,
            integrationID: integrationID,
            settingsFile: settingsFile,
            updatedAt: now(),
            failureReason: failureReason
        )
        try settingsStore?.recordIntegrationState(state)
        logStore?.append(
            kind: status == .removed ? .integrationRemoval : .integrationSetup,
            metadata: [
                "agentID": agentID,
                "integrationID": integrationID,
                "failureReason": failureReason ?? "",
                "settingsFile": settingsFile ?? "",
                "status": status.rawValue
            ]
        )
        return "\(agentID): \(status.rawValue)"
    }

    @discardableResult
    public func installIntegration(agentID: String) throws -> String {
        guard let agent = AgentKind(agentID: agentID) else {
            throw IntegrationManagerError.unsupportedAgent(agentID)
        }
        guard settingsStore?.settings.integrationSuppressions[agentID]?.doNotAutoInstall != true else {
            return "Auto-integration suppressed: \(agentID)"
        }

        do {
            guard let locations = installLocations else {
                throw IntegrationManagerError.missingInstallLocations
            }

            let steps = try installSteps(for: agent, locations: locations)
            let changed = try apply(steps)
            let primary = primaryURL(for: agent, locations: locations)
            let previous = settingsStore?.settings.integrationStates[agentID]
            if !changed, previous?.status == .installed, previous?.settingsFile == primary.path {
                // Nothing was rewritten, so the hooks the agent already knows are untouched.
                return "\(agentID): installed"
            }
            return try recordSetup(
                agentID: agentID,
                status: .installed,
                integrationID: integrationID(for: agentID),
                settingsFile: primary.path
            )
        } catch {
            _ = try? recordSetup(
                agentID: agentID,
                status: .failed,
                integrationID: integrationID(for: agentID),
                settingsFile: installLocations.map { primaryURL(for: agent, locations: $0).path },
                failureReason: failureReason(for: error)
            )
            throw error
        }
    }

    @discardableResult
    public func removeIntegration(agentID: String, at date: Date? = nil) throws -> String {
        guard let agent = AgentKind(agentID: agentID) else {
            throw IntegrationManagerError.unsupportedAgent(agentID)
        }
        let timestamp = date ?? now()
        let primary = installLocations.map { primaryURL(for: agent, locations: $0) }

        try settingsStore?.recordIntegrationSuppression(
            agentID: agentID,
            reason: "removed-by-user"
        )

        if let locations = installLocations {
            do {
                _ = try apply(try removalSteps(for: agent, locations: locations))
            } catch {
                _ = try? recordSetup(
                    agentID: agentID,
                    status: .failed,
                    integrationID: integrationID(for: agentID),
                    settingsFile: primary?.path,
                    failureReason: failureReason(for: error)
                )
                throw error
            }
        }

        let state = IntegrationState(
            agentID: agentID,
            status: .removed,
            integrationID: integrationID(for: agentID),
            settingsFile: primary?.path,
            updatedAt: timestamp
        )
        try settingsStore?.recordIntegrationState(state)
        logStore?.append(
            kind: .integrationRemoval,
            metadata: [
                "agentID": agentID,
                "integrationID": state.integrationID,
                "settingsFile": primary?.path ?? "",
                "status": "removed"
            ]
        )
        return "Integration removed and auto-install suppressed: \(agentID)"
    }

    @discardableResult
    public func removeAllIntegrations(at date: Date? = nil) throws -> String {
        var messages: [String] = []
        var firstError: Error?

        for agent in AgentKind.allCases {
            do {
                messages.append(try removeIntegration(agentID: agent.rawValue, at: date))
            } catch {
                firstError = firstError ?? error
            }
        }

        if let firstError {
            throw firstError
        }

        return messages.joined(separator: "\n")
    }

    @discardableResult
    public func enableAutoInstall(agentID: String) throws -> String {
        guard AgentKind(agentID: agentID) != nil else {
            throw IntegrationManagerError.unsupportedAgent(agentID)
        }

        try settingsStore?.clearIntegrationSuppression(agentID: agentID)
        logStore?.append(
            kind: .integrationSetup,
            metadata: [
                "agentID": agentID,
                "integrationID": integrationID(for: agentID),
                "status": "auto-install-enabled"
            ]
        )

        guard installLocations != nil else {
            return "Auto-integration enabled: \(agentID)"
        }

        let installMessage = try installIntegration(agentID: agentID)
        return "Auto-integration enabled: \(agentID)\n\(installMessage)"
    }

    private func integrationID(for agentID: String) -> String {
        "com.agentwake.integration.\(agentID).v1"
    }

    private func autoInstallCandidateAgentIDs() -> [String] {
        let settings = settingsStore?.settings ?? AgentWakeSettings()
        return settings.agents.compactMap { configuration in
            guard configuration.isEnabled, AgentKind(agentID: configuration.id) != nil else {
                return nil
            }

            return configuration.id
        }
    }

    /// One file to change, with the validated result.
    private struct Step {
        var url: URL
        var currentData: Data
        var plan: IntegrationPatchPlan
    }

    private func primaryURL(for agent: AgentKind, locations: IntegrationInstallLocations) -> URL {
        switch agent {
        case .claudeCode:
            locations.claudeSettingsURL
        case .codexCLI:
            locations.codexHooksURL
        }
    }

    private func installSteps(for agent: AgentKind, locations: IntegrationInstallLocations) throws -> [Step] {
        switch agent {
        case .claudeCode:
            let current = try readConfigDataIfPresent(at: locations.claudeSettingsURL)
            let plan = try ClaudeCodeConfigPatcher().installPlan(currentData: current, adapterPath: locations.adapterPath)
            try ClaudeCodeConfigPatcher().validate(plan.patchedData)
            return [Step(url: locations.claudeSettingsURL, currentData: current, plan: plan)]

        case .codexCLI:
            // Write hooks.json first, then drop what older versions left in
            // config.toml. If the second step fails, Codex may run the hook
            // twice for a while, which is harmless; the reverse order could
            // leave it with no hooks at all.
            let hooksData = try readConfigDataIfPresent(at: locations.codexHooksURL)
            let hooksPlan = try CodexHooksPatcher().installPlan(currentData: hooksData, adapterPath: locations.adapterPath)
            try CodexHooksPatcher().validate(hooksPlan.patchedData)
            var steps = [Step(url: locations.codexHooksURL, currentData: hooksData, plan: hooksPlan)]
            if let legacy = try legacyCodexCleanupStep(locations: locations) {
                steps.append(legacy)
            }
            return steps
        }
    }

    private func removalSteps(for agent: AgentKind, locations: IntegrationInstallLocations) throws -> [Step] {
        switch agent {
        case .claudeCode:
            guard fileManager.fileExists(atPath: locations.claudeSettingsURL.path) else {
                return []
            }
            let current = try Data(contentsOf: locations.claudeSettingsURL)
            let plan = try ClaudeCodeConfigPatcher().removalPlan(currentData: current)
            return [Step(url: locations.claudeSettingsURL, currentData: current, plan: plan)]

        case .codexCLI:
            var steps: [Step] = []
            if fileManager.fileExists(atPath: locations.codexHooksURL.path) {
                let current = try Data(contentsOf: locations.codexHooksURL)
                let plan = try CodexHooksPatcher().removalPlan(currentData: current)
                steps.append(Step(url: locations.codexHooksURL, currentData: current, plan: plan))
            }
            if let legacy = try legacyCodexCleanupStep(locations: locations) {
                steps.append(legacy)
            }
            return steps
        }
    }

    private func legacyCodexCleanupStep(locations: IntegrationInstallLocations) throws -> Step? {
        guard fileManager.fileExists(atPath: locations.codexConfigURL.path) else {
            return nil
        }
        let current = try Data(contentsOf: locations.codexConfigURL)
        let patcher = CodexConfigPatcher()
        guard patcher.containsOwnedBlock(current) else {
            return nil
        }
        let plan = try patcher.removalPlan(currentData: current)
        try patcher.validate(plan.patchedData)
        return Step(url: locations.codexConfigURL, currentData: current, plan: plan)
    }

    /// Writes each step whose content differs. Returns whether anything was written.
    private func apply(_ steps: [Step]) throws -> Bool {
        var changed = false
        for step in steps where step.plan.patchedData != step.currentData {
            try IntegrationConfigWriter.write(step.plan, to: step.url, fileManager: fileManager)
            changed = true
        }
        return changed
    }

    private func readConfigDataIfPresent(at url: URL) throws -> Data {
        guard fileManager.fileExists(atPath: url.path) else {
            return Data()
        }

        return try Data(contentsOf: url)
    }

    private func failureReason(for error: Error) -> String {
        if let localized = (error as? LocalizedError)?.errorDescription, !localized.isEmpty {
            return localized
        }

        return String(describing: error)
    }

    private func redactStatusValue(_ value: String) -> String {
        PrivacyRedactor.redact(value, homeDirectory: homeDirectory)
    }
}
