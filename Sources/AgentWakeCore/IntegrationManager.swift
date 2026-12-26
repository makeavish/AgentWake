import CryptoKit
import Foundation

public struct IntegrationInstallLocations: Equatable, Sendable {
    public var claudeSettingsURL: URL
    /// Codex's `hooks.json`, where AgentWake's Codex hooks live.
    public var codexHooksURL: URL
    /// Codex's `config.toml`. Only read to remove what older versions wrote there.
    public var codexConfigURL: URL
    public var geminiHome: URL
    public var antigravityHooksURL: URL { geminiHome.appendingPathComponent("config/hooks.json") }
    public var antigravitySettingsURL: URL { geminiHome.appendingPathComponent("antigravity-cli/settings.json") }
    public var adapterPath: String

    public init(
        claudeSettingsURL: URL,
        codexHooksURL: URL? = nil,
        codexConfigURL: URL,
        geminiHome: URL,
        adapterPath: String
    ) {
        self.claudeSettingsURL = claudeSettingsURL
        self.codexHooksURL = codexHooksURL
            ?? codexConfigURL.deletingLastPathComponent().appendingPathComponent("hooks.json")
        self.codexConfigURL = codexConfigURL
        self.geminiHome = geminiHome
        self.adapterPath = adapterPath
    }

    public static func defaultLocations(
        fileManager: FileManager = .default, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> IntegrationInstallLocations {
        func directory(_ key: String, _ fallback: String) -> URL {
            if let path = environment[key], path.hasPrefix("/") {
                return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            }
            return fileManager.homeDirectoryForCurrentUser.appendingPathComponent(fallback)
        }
        let claude = directory("CLAUDE_CONFIG_DIR", ".claude")
        let codex = directory("CODEX_HOME", ".codex")
        return IntegrationInstallLocations(
            claudeSettingsURL: claude.appendingPathComponent("settings.json"),
            codexHooksURL: codex.appendingPathComponent("hooks.json"),
            codexConfigURL: codex.appendingPathComponent("config.toml"),
            geminiHome: fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".gemini"),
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

/// A review never exposes the rest of a potentially sensitive configuration.
public struct IntegrationFileReview: Equatable, Sendable {
    public let url: URL
    public let target: URL
    public let exists: Bool
    public let changes: Bool
    public let backup: Bool
    public let summary: [String]
    fileprivate let fingerprint: Data
}

public struct IntegrationReview: Equatable, Identifiable, Sendable {
    public let agent: AgentKind
    public let files: [IntegrationFileReview]
    public let command: String
    public let definitions: String
    public let eventCount: Int
    public var id: AgentKind { agent }
    public var needsChanges: Bool { files.contains(where: \.changes) }
}

public enum IntegrationManagerError: Error, Equatable, LocalizedError {
    case hookNameInUse
    case missingInstallLocations
    case fileChanged
    case missingAdapter
    case brokenLink(String)
    case unsupportedAgent(String)

    public var errorDescription: String? {
        switch self {
        case .hookNameInUse:
            "Another command uses the AgentWake group in Antigravity’s hooks.json. Check that group before connecting."
        case .fileChanged:
            "A file or its destination changed after review. Check the new preview before connecting."
        case .missingAdapter:
            "Move AgentWake to Applications and open it from there before connecting an agent."
        case .brokenLink(let file):
            "The link for \(file) has no readable destination. Fix the link and try again."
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
    private let writeLock = NSRecursiveLock()
    private let installLocations: IntegrationInstallLocations?
    private let homeDirectory: String
    private let now: @Sendable () -> Date
    /// Reports the last qualifying event in this run, dated when the hook ran.
    public var lastEventProvider: (AgentKind) -> Date? = { _ in nil }

    public init(
        settingsStore: SettingsStore? = nil,
        logStore: LogStore? = nil,
        installLocations: IntegrationInstallLocations? = nil,
        fileManager: FileManager = .default,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.settingsStore = settingsStore
        self.logStore = logStore
        self.installLocations = installLocations
        self.fileManager = fileManager
        self.homeDirectory = homeDirectory
        self.now = now
        super.init(componentName: "IntegrationManager")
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

    /// A login item and a Terminal launch can have different environments.
    /// Until the user disconnects, check, repair and remove the commands at
    /// the location the user actually approved, with the current app adapter.
    private var connectionLocations: IntegrationInstallLocations? {
        guard var locations = installLocations else { return nil }
        let connections = settingsStore?.settings.integrationStates ?? [:]
        for agent in AgentKind.allCases {
            guard let state = connections[agent.id], state.status == .installed || state.status == .failed,
                  let path = state.settingsFile, path.hasPrefix("/") else { continue }
            let file = URL(fileURLWithPath: path)
            switch agent {
            case .claudeCode where file.lastPathComponent == "settings.json":
                locations.claudeSettingsURL = file
            case .codexCLI where file.lastPathComponent == "hooks.json" || file.lastPathComponent == "config.toml":
                let home = file.deletingLastPathComponent()
                locations.codexHooksURL = home.appendingPathComponent("hooks.json")
                locations.codexConfigURL = home.appendingPathComponent("config.toml")
            case .antigravityCLI where file.path.hasSuffix("/config/hooks.json"),
                 .antigravityDesktop where file.path.hasSuffix("/config/hooks.json"):
                locations.geminiHome = file.deletingLastPathComponent().deletingLastPathComponent()
            default: break
            }
        }
        return locations
    }

    public func review(_ agent: AgentKind) throws -> IntegrationReview {
        guard let locations = connectionLocations else { throw IntegrationManagerError.missingInstallLocations }
        let steps = try installSteps(for: agent, locations: locations)
        let command: String
        let definitions: Data
        let count: Int
        switch agent {
        case .claudeCode:
            command = ClaudeCodeConfigPatcher.command(adapterPath: locations.adapterPath)
            definitions = try ClaudeCodeConfigPatcher().installPlan(currentData: Data(), adapterPath: locations.adapterPath).patchedData
            count = HookAdapterMapper.claudeHookEventNames.count
        case .codexCLI:
            command = CodexHooksPatcher.command(adapterPath: locations.adapterPath)
            definitions = try CodexHooksPatcher().installPlan(currentData: Data(), adapterPath: locations.adapterPath).patchedData
            count = HookAdapterMapper.codexHookEventNames.count
        case .antigravityCLI, .antigravityDesktop:
            let config = AntigravityConfig(adapterPath: locations.adapterPath)
            command = config.command
            let status = steps.first { $0.url == locations.antigravitySettingsURL }
            let includesStatus = try config.hasStatusCommand(in: status?.plan.patchedData ?? Data())
            definitions = Data(config.definitions(includeStatus: includesStatus).utf8)
            count = AntigravityConfig.events.count
        }
        return IntegrationReview(
            agent: agent, files: try steps.map { try $0.review() }, command: command,
            definitions: String(decoding: definitions, as: UTF8.self), eventCount: count
        )
    }

    /// Check the whole selection before the first write. Recheck the actual target
    /// at replacement time too, including when ~/.codex is itself a symlink.
    public func connect(_ approved: [IntegrationReview]) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let locations = connectionLocations else { throw IntegrationManagerError.missingInstallLocations }
        guard fileManager.isExecutableFile(atPath: locations.adapterPath),
              !locations.adapterPath.contains("/AppTranslocation/"),
              !locations.adapterPath.hasPrefix("/Volumes/") else {
            throw IntegrationManagerError.missingAdapter
        }
        guard Set(approved.map(\.agent)).count == approved.count else { throw IntegrationManagerError.fileChanged }
        let cli = approved.first { $0.agent == .antigravityCLI }
        let desktop = approved.first { $0.agent == .antigravityDesktop }
        var targets = Set<URL>()
        var installs: [IntegrationReview] = []
        for item in approved {
            guard try review(item.agent) == item else { throw IntegrationManagerError.fileChanged }
            // Desktop's entire edit is the CLI's first file. Apply that edit
            // once, in either selection order. No other shared target is safe.
            if item.agent == .antigravityDesktop, let cli {
                guard item.files.count == 1, item.files.first == cli.files.first,
                      item.command == cli.command else { throw IntegrationManagerError.fileChanged }
                continue
            }
            for file in item.files where !targets.insert(file.target).inserted {
                throw IntegrationManagerError.fileChanged
            }
            installs.append(item)
        }
        for item in installs {
            let steps = try installSteps(for: item.agent, locations: locations)
            guard try steps.map({ try $0.review() }) == item.files else { throw IntegrationManagerError.fileChanged }
            _ = try apply(steps, approved: item.files)
            var connections = [item]
            if item.agent == .antigravityCLI, let desktop { connections.append(desktop) }
            let primary = primaryURL(for: item.agent, locations: locations)
            try settingsStore?.update { settings in
                for connection in connections {
                    let id = connection.agent.id
                    settings.integrationSuppressions[id] = nil
                    if let index = settings.agents.firstIndex(where: { $0.id == id }) {
                        settings.agents[index].isEnabled = true
                    }
                    if connection.needsChanges || settings.integrationStates[id]?.status != .installed
                        || settings.integrationStates[id]?.settingsFile != primary.path {
                        settings.integrationStates[id] = IntegrationState(
                            agentID: id, status: .installed, integrationID: integrationID(for: id),
                            settingsFile: primary.path, updatedAt: now()
                        )
                    }
                }
            }
            for connection in connections {
                logStore?.append(kind: .integrationSetup, metadata: ["agentID": connection.agent.id, "status": "installed"])
            }
        }
    }

    public func noteEventDelivered(agent: AgentKind, at date: Date) {
        guard agent != .codexCLI, settingsStore?.settings.integrationStates[agent.id]?.firstEventAt == nil else { return }
        try? settingsStore?.update { settings in
            guard var state = settings.integrationStates[agent.id], state.status == .installed,
                  state.firstEventAt == nil, date >= state.updatedAt else { return }
            state.firstEventAt = date
            settings.integrationStates[agent.id] = state
        }
    }

    func noteVerifiedTurn(agent: AgentKind, installedAt: Date, completedAt: Date) {
        try? settingsStore?.update { settings in
            guard var state = settings.integrationStates[agent.id], state.status == .installed,
                  state.updatedAt == installedAt, state.verifiedTurnAt == nil else { return }
            state.verifiedTurnAt = completedAt
            settings.integrationStates[agent.id] = state
        }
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
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let agent = AgentKind(agentID: agentID) else {
            throw IntegrationManagerError.unsupportedAgent(agentID)
        }
        guard settingsStore?.settings.integrationSuppressions[agentID]?.doNotAutoInstall != true else {
            return "Auto-integration suppressed: \(agentID)"
        }

        do {
            guard let locations = connectionLocations else {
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
                settingsFile: connectionLocations.map { primaryURL(for: agent, locations: $0).path },
                failureReason: failureReason(for: error)
            )
            throw error
        }
    }

    @discardableResult
    public func removeIntegration(agentID: String, at date: Date? = nil) throws -> String {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let agent = AgentKind(agentID: agentID) else {
            throw IntegrationManagerError.unsupportedAgent(agentID)
        }
        let timestamp = date ?? now()
        let paths = connectionLocations
        let primary = paths.map { primaryURL(for: agent, locations: $0) }

        try settingsStore?.recordIntegrationSuppression(
            agentID: agentID,
            reason: "removed-by-user"
        )

        if let locations = paths {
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
        writeLock.lock()
        defer { writeLock.unlock() }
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

    /// One file to change, with the validated result.
    private struct Step {
        var url: URL
        var currentData: Data
        var plan: IntegrationPatchPlan

        /// An agent may reformat its configuration between runs. Comparing
        /// JSON values keeps whitespace alone from becoming a repair request.
        var hasEdits: Bool {
            guard plan.patchedData != currentData else { return false }
            if url.pathExtension == "json",
               let original = try? JSONSerialization.jsonObject(with: currentData) as? NSDictionary,
               let patched = try? JSONSerialization.jsonObject(with: plan.patchedData) as? NSDictionary {
                return !original.isEqual(patched)
            }
            return true
        }

        func review() throws -> IntegrationFileReview {
            let exists = FileManager.default.fileExists(atPath: url.path)
            var base = url
            var tail: [String] = []
            while !FileManager.default.fileExists(atPath: base.path), base.path != "/" {
                if (try? FileManager.default.destinationOfSymbolicLink(atPath: base.path)) != nil {
                    throw IntegrationManagerError.brokenLink(base.lastPathComponent)
                }
                tail.append(base.lastPathComponent)
                base.deleteLastPathComponent()
            }
            var target = base.resolvingSymlinksInPath()
            for component in tail.reversed() { target.appendPathComponent(component) }
            return IntegrationFileReview(
                url: url, target: target, exists: exists, changes: hasEdits,
                backup: hasEdits && plan.backupRequired, summary: plan.dryRunDiff, fingerprint: Data(SHA256.hash(data: currentData))
            )
        }
    }

    private func primaryURL(for agent: AgentKind, locations: IntegrationInstallLocations) -> URL {
        switch agent {
        case .claudeCode:
            locations.claudeSettingsURL
        case .codexCLI:
            locations.codexHooksURL
        case .antigravityCLI, .antigravityDesktop:
            locations.antigravityHooksURL
        }
    }

    private func antigravitySteps(_ operation: IntegrationPatchOperation, for agent: AgentKind,
                                  at locations: IntegrationInstallLocations) throws -> [Step] {
        let config = AntigravityConfig(adapterPath: locations.adapterPath)
        let other: AgentKind = agent == .antigravityCLI ? .antigravityDesktop : .antigravityCLI
        var files: [URL] = []
        if operation == .install || settingsStore?.settings.integrationStates[other.id]?.status != .installed {
            files.append(locations.antigravityHooksURL)
        }
        if agent == .antigravityCLI {
            files.append(locations.antigravitySettingsURL)
            let profiles = try AntigravityTurn.t3Profiles(beside: locations.geminiHome, removing: operation == .remove)
            files += profiles.map { $0.appendingPathComponent("config/hooks.json") }
        }
        return try files.map { url in
            let data = try readConfigDataIfPresent(at: url)
            var plan = try config.plan(operation, data: data, status: url == locations.antigravitySettingsURL)
            if url != locations.antigravityHooksURL && url != locations.antigravitySettingsURL {
                plan.dryRunDiff = ["Track Antigravity in T3 Code. Check the active task’s local status for approvals and cancellations."]
            }
            return Step(url: url, currentData: data, plan: plan)
        }
    }

    private func installSteps(for agent: AgentKind, locations: IntegrationInstallLocations) throws -> [Step] {
        switch agent {
        case .antigravityCLI, .antigravityDesktop:
            return try antigravitySteps(.install, for: agent, at: locations)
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
        case .antigravityCLI, .antigravityDesktop:
            return try antigravitySteps(.remove, for: agent, at: locations)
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
    private func apply(_ steps: [Step], approved: [IntegrationFileReview]? = nil) throws -> Bool {
        var changed = false
        for (index, step) in steps.enumerated() where step.hasEdits {
            let expected = try approved?[index] ?? step.review()
            try IntegrationConfigWriter.write(step.plan, to: step.url, fileManager: fileManager) {
                guard try step.review().target == expected.target,
                      self.fileManager.fileExists(atPath: step.url.path) == expected.exists,
                      try self.readConfigDataIfPresent(at: step.url) == step.currentData else {
                    throw IntegrationManagerError.fileChanged
                }
            }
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
