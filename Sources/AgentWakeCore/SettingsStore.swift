import Foundation

public enum SettingsStoreError: Error, Equatable {
    case unsupportedSchemaVersion(Int)
    case invalidDefaultGraceSeconds(Int)
    case invalidSafetySettings
    case invalidAgentConfiguration(String)
    case duplicateAgentID(String)
}

public final class SettingsStore: StubLifecycleComponent {
    public var settings: AgentWakeSettings {
        settingsQueue.sync {
            storedSettings
        }
    }

    private let paths: AgentWakePaths
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private weak var logStore: LogStore?
    private let settingsQueue = DispatchQueue(label: "wtf.vishal.agentwake.settings-store")
    private var storedSettings: AgentWakeSettings

    public init(
        settings: AgentWakeSettings = AgentWakeSettings(),
        paths: AgentWakePaths = .defaultPaths(),
        fileManager: FileManager = .default,
        logStore: LogStore? = nil
    ) {
        self.storedSettings = settings
        self.paths = paths
        self.fileManager = fileManager
        self.logStore = logStore
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        super.init(componentName: "SettingsStore")
    }

    public override func start() {
        super.start()
        setSettings(loadOrRecover())
    }

    public func save(_ settings: AgentWakeSettings) throws {
        try update(forceWrite: true) { $0 = settings }
    }

    /// Hook callbacks, CLI commands and window actions can arrive at once.
    /// Keep the read, modification and atomic replacement in one transaction.
    public func update(_ change: (inout AgentWakeSettings) throws -> Void) throws {
        try update(forceWrite: false, change)
    }

    private func update(forceWrite: Bool, _ change: (inout AgentWakeSettings) throws -> Void) throws {
        let wrote = try settingsQueue.sync {
            var next = storedSettings
            try change(&next)
            try validate(next)
            guard forceWrite || next != storedSettings || !fileManager.fileExists(atPath: paths.settingsURL.path) else {
                return false
            }
            let data = try encoder.encode(next)
            try AtomicFileWriter.write(data, to: paths.settingsURL, fileManager: fileManager)
            storedSettings = next
            return true
        }
        if wrote { logStore?.append(kind: .settingsSaved, message: "Settings saved") }
    }

    public func recordSetupProgress(_ progress: SetupProgress?) throws {
        try update {
            // Replaying the tutorial or adding an agent from Settings should
            // never put an existing user back into first-run setup.
            $0.setup = $0.hasCompletedOnboarding ? nil : progress
            if progress == nil { $0.hasCompletedOnboarding = true }
        }
    }

    public func exportData() throws -> Data {
        try encoder.encode(SettingsExport(settings: settings))
    }

    public func importData(_ data: Data) throws {
        let imported = try decoder.decode(SettingsExport.self, from: data)
        try update { $0 = imported.applying(to: $0) }
        logStore?.append(kind: .settingsImported, message: "Settings imported")
    }

    public func recordIntegrationState(_ state: IntegrationState) throws {
        try update { next in
            next.integrationStates[state.agentID] = state
            if state.status == .removed, var progress = next.setup,
               progress.selected.contains(where: { $0.id == state.agentID }) {
                progress.selected.removeAll { $0.id == state.agentID }
                next.setup = progress.selected.isEmpty ? nil : progress
                if next.setup == nil { next.hasCompletedOnboarding = true }
            }
        }
    }

    public func recordIntegrationSuppression(agentID: String, reason: String?) throws {
        try update { next in
            next.integrationSuppressions[agentID] = IntegrationSuppression(doNotAutoInstall: true, reason: reason)
        }
    }

    public func clearIntegrationSuppression(agentID: String) throws {
        try update { next in
            next.integrationSuppressions.removeValue(forKey: agentID)
        }
    }

    public func removeSavedSettingsForFreshInstall() throws {
        try settingsQueue.sync {
            if fileManager.fileExists(atPath: paths.settingsURL.path) {
                try fileManager.removeItem(at: paths.settingsURL)
            }
            storedSettings = AgentWakeSettings()
        }
        logStore?.append(
            kind: .settingsSaved,
            message: "Saved settings removed for fresh install"
        )
    }

    public func pauseSleepProtection(until expiresAt: Date? = nil) throws {
        try update { next in
            next.manualOverrides.removeAll { $0.overrideKind == .pauseAll }
            next.manualOverrides.removeAll { $0.overrideKind == .keepAwake }
            next.manualOverrides.append(
                ManualOverride(id: "user-pause", kind: ManualOverrideKind.pauseAll.rawValue, expiresAt: expiresAt)
            )
        }
    }

    public func resumeSleepProtection() throws {
        try update { next in
            next.manualOverrides.removeAll { $0.overrideKind == .pauseAll }
        }
    }

    public func keepMacAwake(until expiresAt: Date? = nil) throws {
        try update { next in
            next.manualOverrides.removeAll { $0.overrideKind == .keepAwake }
            next.manualOverrides.removeAll { $0.overrideKind == .pauseAll }
            next.manualOverrides.append(
                ManualOverride(id: "user-keep-awake", kind: ManualOverrideKind.keepAwake.rawValue, expiresAt: expiresAt)
            )
        }
    }

    public func stopKeepingMacAwake() throws {
        try update { next in
            next.manualOverrides.removeAll { $0.overrideKind == .keepAwake }
        }
    }

    public func setLaunchAtLogin(_ isEnabled: Bool) throws {
        try update { next in
            next.launchAtLogin = isEnabled
        }
    }

    public func setSafety(_ safety: SafetySettings) throws {
        try update { next in
            next.safety = safety
        }
    }

    public func setAgentEnabled(agentID: String, isEnabled: Bool) throws {
        try update { next in
            guard let index = next.agents.firstIndex(where: { $0.id == agentID }) else {
                throw SettingsStoreError.invalidAgentConfiguration(agentID)
            }

            next.agents[index].isEnabled = isEnabled
        }
    }

    public func loadOrRecover() -> AgentWakeSettings {
        do {
            return try load()
        } catch is DecodingError {
            return recoverCorruptSettings()
        } catch SettingsStoreError.unsupportedSchemaVersion(let version) {
            logStore?.append(
                kind: .degradedConfidence,
                metadata: [
                    "status": "unsupported-settings-schema",
                    "errorCode": "schema-\(version)"
                ]
            )
            return settings
        } catch {
            logStore?.append(
                kind: .degradedConfidence,
                metadata: [
                    "status": "settings-load-failed",
                    "errorCode": "io"
                ]
            )
            return settings
        }
    }

    public func load() throws -> AgentWakeSettings {
        guard fileManager.fileExists(atPath: paths.settingsURL.path) else {
            let defaults = AgentWakeSettings()
            try save(defaults)
            return defaults
        }

        let data = try Data(contentsOf: paths.settingsURL)
        let loaded = try decoder.decode(AgentWakeSettings.self, from: data)
        let migrated = migrateIfNeeded(loaded)
        try validate(migrated)
        if migrated != loaded {
            try save(migrated)
        }
        return migrated
    }

    private func migrateIfNeeded(_ settings: AgentWakeSettings) -> AgentWakeSettings {
        guard settings.schemaVersion < AgentWakeSettings.currentSchemaVersion else {
            return settings
        }

        var migrated = settings
        if migrated.schemaVersion == 1,
           migrated.defaultGraceSeconds == AgentWakeSettings.legacyDefaultGraceSeconds {
            migrated.defaultGraceSeconds = AgentWakeSettings.defaultGraceSeconds
        }
        migrated.schemaVersion = AgentWakeSettings.currentSchemaVersion
        return migrated
    }

    private func validate(_ settings: AgentWakeSettings) throws {
        guard settings.schemaVersion == AgentWakeSettings.currentSchemaVersion else {
            throw SettingsStoreError.unsupportedSchemaVersion(settings.schemaVersion)
        }

        guard (60...86_400).contains(settings.defaultGraceSeconds) else {
            throw SettingsStoreError.invalidDefaultGraceSeconds(settings.defaultGraceSeconds)
        }

        guard (0...100).contains(settings.safety.batteryFloorPercent),
              (0...120).contains(settings.safety.temperatureWarningCelsius),
              (1...125).contains(settings.safety.temperatureCutoffCelsius),
              settings.safety.temperatureWarningCelsius < settings.safety.temperatureCutoffCelsius
        else {
            throw SettingsStoreError.invalidSafetySettings
        }

        var seenAgentIDs = Set<String>()
        for agent in settings.agents {
            try validateAgentID(agent.id)
            guard !agent.executableNames.isEmpty else {
                throw SettingsStoreError.invalidAgentConfiguration(agent.id)
            }
            guard seenAgentIDs.insert(agent.id).inserted else {
                throw SettingsStoreError.duplicateAgentID(agent.id)
            }
        }

        for agent in settings.customAgents {
            try validateAgentID(agent.id)
            guard !agent.executablePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SettingsStoreError.invalidAgentConfiguration(agent.id)
            }
            guard seenAgentIDs.insert(agent.id).inserted else {
                throw SettingsStoreError.duplicateAgentID(agent.id)
            }
        }

        for (agentID, state) in settings.integrationStates {
            try validateAgentID(agentID)
            guard state.agentID == agentID else {
                throw SettingsStoreError.invalidAgentConfiguration(agentID)
            }
        }
    }

    private func validateAgentID(_ id: String) throws {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SettingsStoreError.invalidAgentConfiguration(id)
        }
    }

    private func recoverCorruptSettings() -> AgentWakeSettings {
        let recoveredSettings = AgentWakeSettings()
        let corruptURL = moveCorruptSettingsAside()

        do {
            try save(recoveredSettings)
        } catch {
            setSettings(recoveredSettings)
        }

        logStore?.append(
            kind: .settingsRecoveredFromCorruption,
            metadata: [
                "settingsFile": paths.settingsURL.path,
                "corruptSettingsFile": corruptURL?.path ?? "missing"
            ]
        )

        return recoveredSettings
    }

    private func moveCorruptSettingsAside() -> URL? {
        guard fileManager.fileExists(atPath: paths.settingsURL.path) else {
            return nil
        }

        let recoveredURL = paths.settingsURL
            .deletingLastPathComponent()
            .appendingPathComponent("settings.corrupt.\(Int(Date().timeIntervalSince1970)).\(UUID().uuidString).json")

        do {
            try fileManager.moveItem(at: paths.settingsURL, to: recoveredURL)
            return recoveredURL
        } catch {
            return nil
        }
    }

    private func setSettings(_ settings: AgentWakeSettings) {
        settingsQueue.sync {
            storedSettings = settings
        }
    }
}
