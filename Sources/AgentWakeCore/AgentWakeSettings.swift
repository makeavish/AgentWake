import Darwin
import Foundation

public struct AgentWakeSettings: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2
    public static let defaultGraceSeconds = 60
    public static let legacyDefaultGraceSeconds = 900

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case launchAtLogin
        case defaultGraceSeconds
        case agents
        case customAgents
        case integrationSuppressions
        case integrationStates
        case safety
        case manualOverrides
        case helperOwnership
        case hasCompletedOnboarding
        case setup
        case notifyWhenWaiting
        case showTaskPreviews
    }

    public var schemaVersion: Int
    public var launchAtLogin: Bool
    public var defaultGraceSeconds: Int
    public var agents: [AgentConfiguration]
    public var customAgents: [CustomAgentConfiguration]
    public var integrationSuppressions: [String: IntegrationSuppression]
    public var integrationStates: [String: IntegrationState]
    public var safety: SafetySettings
    public var manualOverrides: [ManualOverride]
    public var helperOwnership: HelperOwnership?
    public var hasCompletedOnboarding: Bool
    public var setup: SetupProgress?
    public var notifyWhenWaiting = false
    public var showTaskPreviews = false

    public init(
        schemaVersion: Int = AgentWakeSettings.currentSchemaVersion,
        launchAtLogin: Bool = false,
        defaultGraceSeconds: Int = AgentWakeSettings.defaultGraceSeconds,
        agents: [AgentConfiguration] = AgentConfiguration.v1Defaults,
        customAgents: [CustomAgentConfiguration] = [],
        integrationSuppressions: [String: IntegrationSuppression] = [:],
        integrationStates: [String: IntegrationState] = [:],
        safety: SafetySettings = SafetySettings(),
        manualOverrides: [ManualOverride] = [],
        helperOwnership: HelperOwnership? = nil,
        hasCompletedOnboarding: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.launchAtLogin = launchAtLogin
        self.defaultGraceSeconds = defaultGraceSeconds
        self.agents = agents
        self.customAgents = customAgents
        self.integrationSuppressions = integrationSuppressions
        self.integrationStates = integrationStates
        self.safety = safety
        self.manualOverrides = manualOverrides
        self.helperOwnership = helperOwnership
        self.hasCompletedOnboarding = hasCompletedOnboarding
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        launchAtLogin = try container.decode(Bool.self, forKey: .launchAtLogin)
        defaultGraceSeconds = try container.decode(Int.self, forKey: .defaultGraceSeconds)
        agents = try container.decode([AgentConfiguration].self, forKey: .agents)
        customAgents = try container.decode([CustomAgentConfiguration].self, forKey: .customAgents)
        integrationSuppressions = try container.decode([String: IntegrationSuppression].self, forKey: .integrationSuppressions)
        integrationStates = try container.decodeIfPresent([String: IntegrationState].self, forKey: .integrationStates) ?? [:]
        safety = try container.decode(SafetySettings.self, forKey: .safety)
        manualOverrides = try container.decode([ManualOverride].self, forKey: .manualOverrides)
        helperOwnership = try container.decodeIfPresent(HelperOwnership.self, forKey: .helperOwnership)
        // A future page or agent must not reset the user's connections,
        // safety limits or other preferences when opening an older build.
        setup = try? container.decodeIfPresent(SetupProgress.self, forKey: .setup)
        notifyWhenWaiting = try container.decodeIfPresent(Bool.self, forKey: .notifyWhenWaiting) ?? false
        showTaskPreviews = (try? container.decode(Bool.self, forKey: .showTaskPreviews)) ?? false
        hasCompletedOnboarding = try container.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? false
        addAntigravityIfMissing()
    }

    /// Offer both connections on upgrade without installing anything or
    /// rewriting settings on launch. Neither connection opts in to the other.
    mutating func addAntigravityIfMissing() {
        for agent in [AgentConfiguration.antigravity, .antigravityDesktop] {
            if !agents.contains(where: { $0.id == agent.id }), !customAgents.contains(where: { $0.id == agent.id }) {
                agents.append(agent)
            }
        }
    }

    /// Hooks must never create, repair or follow a link to a settings file.
    static func forHook(at paths: AgentWakePaths) -> AgentWakeSettings? {
        let fd = open(paths.settingsURL.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_size > 0, info.st_size <= 1_048_576,
              let data = try? file.read(upToCount: Int(info.st_size)), data.count == info.st_size,
              let settings = try? JSONDecoder().decode(AgentWakeSettings.self, from: data) else { return nil }
        return settings
    }

    func monitorsHooks(for agent: AgentKind) -> Bool {
        // The same four global hooks fire for both Antigravity products.
        // Only an explicitly connected product may publish or consume events.
        agents.contains { $0.id == agent.id && $0.isEnabled }
            && integrationSuppressions[agent.id]?.doNotAutoInstall != true
            && (!agent.isAntigravity || integrationStates[agent.id]?.status == .installed)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(launchAtLogin, forKey: .launchAtLogin)
        try container.encode(defaultGraceSeconds, forKey: .defaultGraceSeconds)
        try container.encode(agents, forKey: .agents)
        try container.encode(customAgents, forKey: .customAgents)
        try container.encode(integrationSuppressions, forKey: .integrationSuppressions)
        try container.encode(integrationStates, forKey: .integrationStates)
        try container.encode(safety, forKey: .safety)
        try container.encode(manualOverrides, forKey: .manualOverrides)
        try container.encode(helperOwnership, forKey: .helperOwnership)
        try container.encodeIfPresent(setup, forKey: .setup)
        try container.encode(notifyWhenWaiting, forKey: .notifyWhenWaiting)
        try container.encode(showTaskPreviews, forKey: .showTaskPreviews)
        try container.encode(hasCompletedOnboarding, forKey: .hasCompletedOnboarding)
    }
}

public struct AgentConfiguration: Codable, Equatable, Sendable {
    public let id: String
    public var displayName: String
    public var executableNames: [String]
    public var isEnabled: Bool

    public init(
        id: String,
        displayName: String,
        executableNames: [String],
        isEnabled: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.executableNames = executableNames
        self.isEnabled = isEnabled
    }

    static let antigravity = AgentConfiguration(
        id: AgentKind.antigravityCLI.id, displayName: AgentKind.antigravityCLI.displayName, executableNames: ["agy"]
    )
    static let antigravityDesktop = AgentConfiguration(
        id: AgentKind.antigravityDesktop.id, displayName: AgentKind.antigravityDesktop.displayName,
        executableNames: ["language_server"]
    )

    public static let v1Defaults = [
        AgentConfiguration(
            id: "claude-code",
            displayName: "Claude Code",
            executableNames: ["claude", "claude-code"]
        ),
        AgentConfiguration(
            id: "codex-cli",
            displayName: "Codex CLI",
            executableNames: ["codex"]
        ),
        antigravity,
        antigravityDesktop
    ]
}

public struct CustomAgentConfiguration: Codable, Equatable, Sendable {
    public var id: String
    public var displayName: String
    public var executablePath: String
    public var matchArguments: [String]
    public var isEnabled: Bool

    public init(
        id: String,
        displayName: String,
        executablePath: String,
        matchArguments: [String] = [],
        isEnabled: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.executablePath = executablePath
        self.matchArguments = matchArguments
        self.isEnabled = isEnabled
    }
}

public struct IntegrationSuppression: Codable, Equatable, Sendable {
    public var doNotAutoInstall: Bool
    public var reason: String?

    public init(doNotAutoInstall: Bool = true, reason: String? = nil) {
        self.doNotAutoInstall = doNotAutoInstall
        self.reason = reason
    }
}

public enum IntegrationInstallStatus: String, Codable, Equatable, Sendable {
    case notInstalled
    case installed
    case failed
    case degraded
    case removed
}

public struct IntegrationState: Codable, Equatable, Sendable {
    public var agentID: String
    public var status: IntegrationInstallStatus
    public var integrationID: String
    public var settingsFile: String?
    public var patcherVersion: Int
    public var updatedAt: Date
    public var failureReason: String?
    /// When a hook first delivered an event after this install. Nil until then.
    public var firstEventAt: Date?
    /// Historical setup proof only. This never substitutes for fresh work activity.
    public var verifiedTurnAt: Date?

    public init(
        agentID: String,
        status: IntegrationInstallStatus,
        integrationID: String,
        settingsFile: String? = nil,
        patcherVersion: Int = 2,
        updatedAt: Date = Date(),
        failureReason: String? = nil,
        firstEventAt: Date? = nil
    ) {
        self.agentID = agentID
        self.status = status
        self.integrationID = integrationID
        self.settingsFile = settingsFile
        self.patcherVersion = patcherVersion
        self.updatedAt = updatedAt
        self.failureReason = failureReason
        self.firstEventAt = firstEventAt
    }
}

public struct SafetySettings: Codable, Equatable, Sendable {
    public var temperatureWarningCelsius: Int
    public var temperatureCutoffCelsius: Int
    public var batteryFloorPercent: Int
    /// The longest Lid-Closed Awake stays on before turning itself off.
    public var maxLidClosedHours: Int

    public static let maxLidClosedHoursRange = 1...24

    private enum CodingKeys: String, CodingKey {
        case temperatureWarningCelsius
        case temperatureCutoffCelsius
        case batteryFloorPercent
        case maxLidClosedHours
    }

    public init(
        temperatureWarningCelsius: Int = 85,
        temperatureCutoffCelsius: Int = 95,
        batteryFloorPercent: Int = 15,
        maxLidClosedHours: Int = 12
    ) {
        self.temperatureWarningCelsius = temperatureWarningCelsius
        self.temperatureCutoffCelsius = temperatureCutoffCelsius
        self.batteryFloorPercent = batteryFloorPercent
        self.maxLidClosedHours = maxLidClosedHours
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        temperatureWarningCelsius = try container.decodeIfPresent(Int.self, forKey: .temperatureWarningCelsius) ?? 85
        temperatureCutoffCelsius = try container.decodeIfPresent(Int.self, forKey: .temperatureCutoffCelsius) ?? 95
        batteryFloorPercent = try container.decodeIfPresent(Int.self, forKey: .batteryFloorPercent) ?? 15
        let hours = try container.decodeIfPresent(Int.self, forKey: .maxLidClosedHours) ?? 12
        maxLidClosedHours = min(max(hours, Self.maxLidClosedHoursRange.lowerBound), Self.maxLidClosedHoursRange.upperBound)
    }
}

public struct ManualOverride: Codable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var expiresAt: Date?

    public init(id: String, kind: String, expiresAt: Date? = nil) {
        self.id = id
        self.kind = kind
        self.expiresAt = expiresAt
    }

    public var overrideKind: ManualOverrideKind? {
        ManualOverrideKind(rawValue: kind)
    }

    public func isActive(at now: Date) -> Bool {
        expiresAt.map { $0 > now } ?? true
    }
}

public enum ManualOverrideKind: String, Codable, Equatable, Sendable {
    case pauseAll
    case safetyCutoff
    case keepAwake
}

public struct HelperOwnership: Codable, Equatable, Sendable {
    public var owner: String
    public var installedAt: Date

    public init(owner: String, installedAt: Date) {
        self.owner = owner
        self.installedAt = installedAt
    }
}

public struct SettingsExport: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var launchAtLogin: Bool
    public var defaultGraceSeconds: Int
    public var agents: [AgentConfiguration]
    public var integrationSuppressions: [String: IntegrationSuppression]
    public var safety: SafetySettings

    public init(settings: AgentWakeSettings) {
        schemaVersion = settings.schemaVersion
        launchAtLogin = settings.launchAtLogin
        defaultGraceSeconds = settings.defaultGraceSeconds
        agents = settings.agents
        integrationSuppressions = settings.integrationSuppressions
        safety = settings.safety
    }

    public func applying(to settings: AgentWakeSettings) -> AgentWakeSettings {
        let migratedDefaultGraceSeconds =
            schemaVersion == 1 && defaultGraceSeconds == AgentWakeSettings.legacyDefaultGraceSeconds
            ? AgentWakeSettings.defaultGraceSeconds
            : defaultGraceSeconds

        var result = AgentWakeSettings(
            schemaVersion: AgentWakeSettings.currentSchemaVersion,
            launchAtLogin: launchAtLogin,
            defaultGraceSeconds: migratedDefaultGraceSeconds,
            agents: agents,
            customAgents: settings.customAgents,
            integrationSuppressions: integrationSuppressions,
            integrationStates: settings.integrationStates,
            safety: safety,
            manualOverrides: settings.manualOverrides,
            helperOwnership: settings.helperOwnership,
            hasCompletedOnboarding: settings.hasCompletedOnboarding
        )
        result.setup = settings.setup
        result.addAntigravityIfMissing()
        result.notifyWhenWaiting = settings.notifyWhenWaiting
        result.showTaskPreviews = settings.showTaskPreviews
        return result
    }
}
