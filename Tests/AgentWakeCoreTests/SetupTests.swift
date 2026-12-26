import Foundation
import SQLite3
import Testing
@testable import AgentWakeCore

private struct Sandbox {
    let root: URL
    let paths: AgentWakePaths
    let store: SettingsStore
    let locations: IntegrationInstallLocations
    let manager: IntegrationManager

    init(adapter: String? = nil) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("aw-setup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        paths = AgentWakePaths(applicationSupportDirectory: root.appendingPathComponent("app"))
        store = SettingsStore(paths: paths)
        let testAdapter = root.appendingPathComponent("AgentWakeHookAdapter")
        try FileManager.default.createSymbolicLink(atPath: testAdapter.path, withDestinationPath: "/usr/bin/true")
        locations = IntegrationInstallLocations(
            claudeSettingsURL: root.appendingPathComponent("claude/settings.json"),
            codexConfigURL: root.appendingPathComponent("codex/config.toml"),
            geminiHome: root.appendingPathComponent(".gemini"),
            adapterPath: adapter ?? testAdapter.path
        )
        manager = IntegrationManager(settingsStore: store, installLocations: locations)
    }

    func write(_ content: String, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

struct SetupTests {
    @Test func aFreshLaunchAndReviewAreReadOnlyForAllAgents() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        s.store.start()
        s.manager.start()
        #expect(!s.store.settings.hasCompletedOnboarding)
        #expect(!s.store.settings.notifyWhenWaiting)
        for agent in AgentKind.allCases {
            let review = try s.manager.review(agent)
            #expect(review.needsChanges)
            #expect(review.files.allSatisfy { !$0.exists && !$0.backup && $0.changes })
            #expect(review.definitions.contains(agent.isAntigravity ? "PreInvocation" : "UserPromptSubmit"))
            #expect(review.definitions.contains("Stop"))
            #expect(review.command.contains("--mode"))
            #expect(!FileManager.default.fileExists(atPath: review.files[0].url.deletingLastPathComponent().path))
        }
        #expect(s.store.settings.integrationStates.isEmpty)
    }

    @Test func selectingJustOneAgentLeavesTheOtherAgentUntouchedOnRelaunch() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let claude = s.locations.claudeSettingsURL
        let codex = s.locations.codexHooksURL
        try s.write(#"{"secret":"must stay local"}"#, at: claude)
        try s.write("deliberately invalid", at: codex)
        let review = try s.manager.review(.claudeCode)
        #expect(!String(describing: review).contains("must stay local"))
        #expect(review.files[0].backup)
        try s.manager.connect([review])
        let after = try String(contentsOf: claude, encoding: .utf8)
        #expect(after.contains("must stay local"))
        #expect(after.contains(ClaudeCodeConfigPatcher.manifest.ownerMarker))
        let backups = try FileManager.default.contentsOfDirectory(at: claude.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains("agentwake-backup") }
        #expect(backups.count == 1)
        #expect(try String(contentsOf: backups[0], encoding: .utf8).contains("must stay local"))
        #expect(try !s.manager.review(.claudeCode).needsChanges)
        #expect(try String(contentsOf: codex, encoding: .utf8) == "deliberately invalid")
        try s.store.recordSetupProgress(nil)
        try s.write("{}", at: claude)
        let relaunched = SettingsStore(paths: s.paths)
        relaunched.start()
        let manager = IntegrationManager(settingsStore: relaunched, installLocations: s.locations)
        manager.start()
        #expect(relaunched.settings.hasCompletedOnboarding)
        #expect(try manager.review(.claudeCode).needsChanges)
        #expect(try String(contentsOf: claude, encoding: .utf8) == "{}")
        #expect(try String(contentsOf: codex, encoding: .utf8) == "deliberately invalid")
    }

    @Test func driftOnTheSecondAgentStopsTheWholePreflight() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let reviews = try AgentKind.allCases.map(s.manager.review)
        try s.write(#"{"extra":true}"#, at: s.locations.codexHooksURL)
        #expect(throws: IntegrationManagerError.fileChanged) { try s.manager.connect(reviews) }
        #expect(!FileManager.default.fileExists(atPath: s.locations.claudeSettingsURL.path))
        #expect(try String(contentsOf: s.locations.codexHooksURL, encoding: .utf8) == #"{"extra":true}"#)
        #expect(s.store.settings.integrationStates.isEmpty)
    }

    @Test func retargetingAnIdenticalLinkedFileRequiresAnotherReview() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let url = s.locations.claudeSettingsURL
        let first = s.root.appendingPathComponent("first.json")
        let second = s.root.appendingPathComponent("second.json")
        try s.write("{}", at: first)
        try s.write("{}", at: second)
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: url, withDestinationURL: first)
        let review = try s.manager.review(.claudeCode)
        #expect(review.files[0].target == first.resolvingSymlinksInPath())
        try fm.removeItem(at: url)
        try fm.createSymbolicLink(at: url, withDestinationURL: second)
        #expect(throws: IntegrationManagerError.fileChanged) { try s.manager.connect([review]) }
        #expect(try String(contentsOf: second, encoding: .utf8) == "{}")
        try s.manager.connect([s.manager.review(.claudeCode)])
        #expect(try fm.destinationOfSymbolicLink(atPath: url.path) == second.path)
        #expect(try String(contentsOf: first, encoding: .utf8) == "{}")
        #expect(try String(contentsOf: second, encoding: .utf8).contains(ClaudeCodeConfigPatcher.manifest.ownerMarker))
    }

    @Test func brokenLinksAndMissingAdaptersAreNeverOverwritten() throws {
        let s = try Sandbox(adapter: "/nonexistent/AgentWakeHookAdapter")
        defer { s.cleanup() }
        let url = s.locations.claudeSettingsURL
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: url, withDestinationURL: s.root.appendingPathComponent("missing"))
        #expect(throws: IntegrationManagerError.brokenLink("settings.json")) { try s.manager.review(.claudeCode) }
        let codex = try s.manager.review(.codexCLI)
        #expect(throws: IntegrationManagerError.missingAdapter) { try s.manager.connect([codex]) }
        #expect(!fm.fileExists(atPath: s.locations.codexHooksURL.path))
    }

    @Test func explicitReconnectIsTheOnlyWayToRemoveSuppression() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.manager.connect(AgentKind.allCases.map(s.manager.review))
        try s.manager.removeIntegration(agentID: AgentKind.codexCLI.id)
        let before = try Data(contentsOf: s.locations.claudeSettingsURL)
        s.manager.start()
        let fresh = try s.manager.review(.codexCLI)
        #expect(fresh.needsChanges)
        #expect(s.store.settings.integrationSuppressions[AgentKind.codexCLI.id]?.doNotAutoInstall == true)
        try s.manager.connect([fresh])
        #expect(s.store.settings.integrationSuppressions[AgentKind.codexCLI.id] == nil)
        #expect(try Data(contentsOf: s.locations.claudeSettingsURL) == before)
    }

    @Test func resumeStoresOnlyPageAndChoicesAndRetainsLocalPreferences() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        s.store.start()
        try s.store.update { $0.notifyWhenWaiting = true }
        let before = try s.store.exportData()
        try s.store.recordSetupProgress(.init(.review, selected: [.codexCLI, .codexCLI]))
        try s.store.importData(before)
        let next = SettingsStore(paths: s.paths)
        next.start()
        #expect(next.settings.setup == .init(.review, selected: [.codexCLI]))
        #expect(next.settings.notifyWhenWaiting)
        #expect(!next.settings.hasCompletedOnboarding)
        let data = try String(contentsOf: s.paths.settingsURL, encoding: .utf8)
        #expect(!data.contains("definitions") && !data.contains("fingerprint"))
        try next.recordSetupProgress(nil)
        #expect(try next.load().hasCompletedOnboarding)
        #expect(try next.load().setup == nil)
    }

    @Test func legacyTimersPageResumesOnTheAgentPickerWithoutChangingPreferences() throws {
        let original = AgentWakeSettings(launchAtLogin: true, hasCompletedOnboarding: false)
        var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        saved["setup"] = ["page": "manual", "selected": [AgentKind.codexCLI.rawValue]]
        let loaded = try JSONDecoder().decode(AgentWakeSettings.self, from: JSONSerialization.data(withJSONObject: saved))
        #expect(loaded.setup == .init(.choose, selected: [.codexCLI]))
        #expect(loaded.launchAtLogin && !loaded.hasCompletedOnboarding)
        #expect(loaded.integrationStates == original.integrationStates)
        #expect(try JSONDecoder().decode(AgentWakeSettings.self, from: JSONEncoder().encode(loaded)) == loaded)
    }

    @Test func openingAndFinishingSetupPreserveTheLoginChoice() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        s.store.start()
        try s.store.recordSetupProgress(.init(.choose))
        #expect(try !s.store.load().launchAtLogin)
        try s.store.setLaunchAtLogin(true)
        try s.store.recordSetupProgress(.init(.review, selected: [.codexCLI]))
        let resumed = SettingsStore(paths: s.paths)
        resumed.start()
        #expect(resumed.settings.launchAtLogin)
        try resumed.recordSetupProgress(nil)
        #expect(try resumed.load().launchAtLogin)
        try resumed.setLaunchAtLogin(false)
        try resumed.recordSetupProgress(.init(.welcome))
        try resumed.recordSetupProgress(nil)
        #expect(try !resumed.load().launchAtLogin)
    }

    @Test func existingSettingsMigrateWithoutOptingIntoAnythingNew() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let existing = AgentWakeSettings(launchAtLogin: true, hasCompletedOnboarding: true)
        let data = try JSONEncoder().encode(existing)
        var raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        raw.removeValue(forKey: "notifyWhenWaiting")
        raw.removeValue(forKey: "setup")
        raw["agents"] = try #require(raw["agents"] as? [[String: Any]]).filter {
            !($0["id"] as? String ?? "").hasPrefix("antigravity-")
        }
        let legacy = try JSONSerialization.data(withJSONObject: raw)
        try s.write(String(decoding: legacy, as: UTF8.self), at: s.paths.settingsURL)
        s.store.start()
        #expect(s.store.settings == existing)
        #expect(try Data(contentsOf: s.paths.settingsURL) == legacy)
    }

    @Test func existingCLIUsersMustConnectDesktopSeparately() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.manager.connect([s.manager.review(.antigravityCLI)])
        var oldSettings = s.store.settings
        oldSettings.agents.removeAll { $0.id == AgentKind.antigravityDesktop.id }
        let data = try JSONEncoder().encode(oldSettings)
        try data.write(to: s.paths.settingsURL)
        let upgraded = try #require(AgentWakeSettings.forHook(at: s.paths))
        #expect(upgraded.monitorsHooks(for: .antigravityCLI))
        #expect(!upgraded.monitorsHooks(for: .antigravityDesktop))
        #expect(upgraded.agents.contains { $0.id == AgentKind.antigravityDesktop.id })
        #expect(try Data(contentsOf: s.paths.settingsURL) == data)
    }

    @Test func antigravityReviewsAndRemovesOnlyItsOwnCommands() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let hooks = s.locations.antigravityHooksURL
        let settings = s.locations.antigravitySettingsURL
        let original = #"{"linter":{"Stop":[{"command":"other-tool"}]}}"#
        let preferences = #"{"precision":123456789012345678901,"model":"private-model"}"#
        try s.write(original, at: hooks)
        try s.write(preferences, at: settings)
        let review = try s.manager.review(.antigravityCLI)
        #expect(!review.definitions.contains("private-model"))
        #expect(review.files.filter(\.backup).count == 2)
        try s.manager.connect([review])
        #expect(try !s.manager.review(.antigravityCLI).needsChanges)
        let group = try #require(OrderedJSON.parse(Data(contentsOf: hooks))["AgentWake"])
        #expect(group["Stop"]?.elements?.first?["command"] == .string(review.command))
        #expect(group["PreToolUse"]?.elements?.first?["hooks"]?.elements?.first?["command"] == .string(review.command))
        #expect(!review.definitions.contains("async"))
        let line = try #require(OrderedJSON.parse(Data(contentsOf: settings))["statusLine"])
        #expect(line["stack_with_default"] == .bool(true))
        try s.manager.removeIntegration(agentID: AgentKind.antigravityCLI.id)
        #expect(try OrderedJSON.parse(Data(contentsOf: hooks)) == OrderedJSON.parse(Data(original.utf8)))
        #expect(try OrderedJSON.parse(Data(contentsOf: settings)) == OrderedJSON.parse(Data(preferences.utf8)))
    }

    @Test(arguments: [AgentKind.antigravityDesktop, .antigravityCLI])
    func disconnectingOneAntigravityProductPreservesTheOther(_ first: AgentKind) throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let hooks = s.locations.antigravityHooksURL
        let other: AgentKind = first == .antigravityCLI ? .antigravityDesktop : .antigravityCLI
        let original = #"{"linter":{"Stop":[{"command":"keep"}]}}"#
        try s.write(original, at: hooks)
        let reviews = try [first, other].map(s.manager.review)
        try s.manager.connect(reviews)
        let shared = try Data(contentsOf: hooks)
        #expect(String(decoding: shared, as: UTF8.self).components(separatedBy: "--mode antigravity-hook").count == 5)
        let backups = try FileManager.default.contentsOfDirectory(atPath: hooks.deletingLastPathComponent().path)
        #expect(backups.filter { $0.contains("agentwake-backup") }.count == 1)
        try s.manager.removeIntegration(agentID: first.id)
        #expect(try Data(contentsOf: hooks) == shared)
        #expect(try !s.manager.review(other).needsChanges)
        #expect(s.store.settings.monitorsHooks(for: other))
        #expect(!s.store.settings.monitorsHooks(for: first))
        let preferences = try OrderedJSON.parse(Data(contentsOf: s.locations.antigravitySettingsURL))
        #expect((preferences["statusLine"] != nil) == (other == .antigravityCLI))
        try s.manager.removeIntegration(agentID: other.id)
        #expect(try OrderedJSON.parse(Data(contentsOf: hooks)) == OrderedJSON.parse(Data(original.utf8)))
    }

    @Test func sharedHookOnlyPublishesWorkForTheConnectedProduct() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let desktop = try s.manager.review(.antigravityDesktop)
        #expect(desktop.files.map(\.url) == [s.locations.antigravityHooksURL])
        #expect(!desktop.definitions.contains("statusLine"))
        try s.manager.connect([desktop])
        #expect(!FileManager.default.fileExists(atPath: s.locations.antigravitySettingsURL.path))
        let spool = EventSpool(paths: s.paths)
        let runner = HookAdapterRunner(spool: spool)
        let context = HookAdapterContext(agent: .antigravityCLI, host: "antigravity-cli")
        let id = UUID().uuidString.lowercased()
        func publish() -> [AgentKind] {
            for product in ["antigravity", "antigravity-cli", "antigravity-ide"] {
                let payload = #"{"hookEventName":"PreInvocation","conversationId":"\#(id)","transcriptPath":"/test/.gemini/\#(product)/brain/\#(id)/logs/t","invocationNum":0}"#
                _ = runner.runAntigravityHook(stdin: Data(payload.utf8), context: context)
            }
            return spool.drain().map(\.agent)
        }
        #expect(publish() == [.antigravityDesktop])
        try s.manager.connect([s.manager.review(.antigravityCLI)])
        #expect(Set(publish()) == [.antigravityCLI, .antigravityDesktop])
        try s.store.setAgentEnabled(agentID: AgentKind.antigravityDesktop.id, isEnabled: false)
        #expect(publish() == [.antigravityCLI])
        try s.manager.removeIntegration(agentID: AgentKind.antigravityDesktop.id)
        #expect(publish() == [.antigravityCLI])
        try s.manager.removeIntegration(agentID: AgentKind.antigravityCLI.id)
        #expect(publish().isEmpty)
    }

    @Test func existingAntigravityConnectionCanAddAndRemoveT3Profiles() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let original = try s.manager.review(.antigravityCLI)
        try s.manager.connect([original])
        let providers = s.root.appendingPathComponent(".t3/userdata/providers/antigravity")
        let profile = providers.appendingPathComponent(String(repeating: "b", count: 64))
        let hooks = profile.appendingPathComponent("config/hooks.json")
        let other = #"{"Other":{"Stop":[{"command":"keep-me"}]}}"#
        try s.write(other, at: hooks)
        try s.write("", at: profile.appendingPathComponent("antigravity-acp/installation_id"))
        let stale = try s.manager.review(.antigravityCLI)
        let second = providers.appendingPathComponent(String(repeating: "a", count: 64))
        try s.write("", at: second.appendingPathComponent("antigravity-acp/installation_id"))
        let linked = providers.appendingPathComponent(String(repeating: "c", count: 64))
        try s.write("", at: linked.appendingPathComponent("antigravity-acp/installation_id"))
        try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent("config"),
                                                   withDestinationURL: s.root)
        #expect(throws: IntegrationManagerError.fileChanged) { try s.manager.connect([stale]) }
        let repair = try s.manager.review(.antigravityCLI)
        #expect(repair.files.filter(\.changes).map(\.url) == [second.appendingPathComponent("config/hooks.json"), hooks])
        #expect(try String(contentsOf: hooks, encoding: .utf8) == other)
        try s.manager.connect([repair])
        #expect(try !s.manager.review(.antigravityCLI).needsChanges)
        #expect(try OrderedJSON.parse(Data(contentsOf: hooks))["AgentWake"]?["Stop"]?.elements?.first?["command"] == .string(repair.command))
        try FileManager.default.removeItem(at: second.appendingPathComponent("antigravity-acp"))
        try s.manager.removeIntegration(agentID: AgentKind.antigravityCLI.id)
        #expect(try OrderedJSON.parse(Data(contentsOf: hooks)) == OrderedJSON.parse(Data(other.utf8)))
        #expect(!FileManager.default.fileExists(atPath: second.appendingPathComponent("config/hooks.json").path))
    }

    @Test func desktopCancellationNeedsAFullyIdleRowForThisPrompt() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.manager.connect([s.manager.review(.antigravityDesktop)])
        let installed = try #require(s.store.settings.integrationStates[AgentKind.antigravityDesktop.id]?.updatedAt)
        let dir = s.locations.geminiHome.appendingPathComponent("antigravity")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        let spool = EventSpool(paths: s.paths)
        var clock = installed.addingTimeInterval(1)
        let monitor = AgentMonitor(spool: spool, settingsProvider: { s.store.settings }, now: { clock })
        func start(_ steps: Int) throws {
            let context = HookAdapterContext(agent: .antigravityCLI, host: "antigravity-cli", processID: getpid(),
                                             now: { [clock] in clock })
            let input = #"{"hookEventName":"PreInvocation","conversationId":"\#(id)","transcriptPath":"\#(dir.path)/brain/\#(id)/logs/t","invocationNum":0,"initialNumSteps":\#(steps)}"#
            try spool.write(#require(try HookAdapterMapper.antigravityEvent(from: Data(input.utf8), context: context)))
            monitor.poll()
        }
        try start(5)
        #expect(monitor.aggregateHoldState.shouldHold)
        clock.addTimeInterval(monitor.pollInterval)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(dir.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
        func execute(_ sql: String) throws {
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
            monitor.poll()
        }
        // Desktop 2.43.1 doesn't have ACP's has_waiting_steps column.
        try execute("""
            CREATE TABLE conversation_summaries(conversation_id TEXT PRIMARY KEY, app_data_dir TEXT,
                step_count INTEGER, status TEXT, not_fully_idle NUMERIC);
            INSERT INTO conversation_summaries VALUES('\(id)', 'antigravity', 4, 'CASCADE_RUN_STATUS_IDLE', 0);
            """)
        #expect(monitor.aggregateHoldState.shouldHold)
        try execute("UPDATE conversation_summaries SET step_count=7, app_data_dir='antigravity-ide'")
        #expect(monitor.aggregateHoldState.shouldHold)
        try execute("UPDATE conversation_summaries SET app_data_dir='antigravity', status='CASCADE_RUN_STATUS_CANCELING', not_fully_idle=1")
        #expect(monitor.aggregateHoldState.shouldHold)
        try execute("UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE'")
        #expect(monitor.aggregateHoldState.shouldHold)
        try execute("UPDATE conversation_summaries SET not_fully_idle=0")
        #expect(!monitor.aggregateHoldState.shouldHold)
        #expect(monitor.connectionCheck(.antigravityDesktop, installedAt: installed) == .waiting)
        // A restart can reuse the exact step count of the previous idle row.
        clock.addTimeInterval(1)
        try start(7)
        #expect(monitor.aggregateHoldState.shouldHold)
        clock.addTimeInterval(monitor.pollInterval / 2)
        monitor.poll()
        #expect(monitor.aggregateHoldState.shouldHold)
        #expect(monitor.connectionCheck(.antigravityDesktop, installedAt: installed) == .started(otherStop: false))
        clock.addTimeInterval(monitor.pollInterval)
        try execute("UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_RUNNING', not_fully_idle=1")
        #expect(monitor.aggregateHoldState.shouldHold)
        // Cancelling before the first response can also leave the count unchanged.
        try execute("UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE', not_fully_idle=0")
        #expect(!monitor.aggregateHoldState.shouldHold)
        #expect(monitor.connectionCheck(.antigravityDesktop, installedAt: installed) == .waiting)
    }

    @Test func t3CancellationAndPermissionWaitsFollowOnlyTheCurrentTurn() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let profile = s.root.appendingPathComponent(".t3/userdata/providers/antigravity/" + String(repeating: "a", count: 64))
        let acp = profile.appendingPathComponent("antigravity-acp")
        try FileManager.default.createDirectory(at: acp, withIntermediateDirectories: true)
        try s.manager.connect([s.manager.review(.antigravityCLI)])
        let id = UUID().uuidString.lowercased()
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(acp.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
        func execute(_ sql: String) throws {
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        try execute("""
            CREATE TABLE conversation_summaries(conversation_id TEXT PRIMARY KEY, app_data_dir, step_count,
                status, not_fully_idle, has_waiting_steps);
            INSERT INTO conversation_summaries VALUES('\(id)', 'antigravity-acp', 3, 'CASCADE_RUN_STATUS_IDLE', 0, 0);
            """)
        let spool = EventSpool(paths: s.paths)
        let monitor = AgentMonitor(spool: spool, settingsProvider: { s.store.settings })
        let installation = try #require(s.store.settings.integrationStates[AgentKind.antigravityCLI.id]?.updatedAt)
        let context = HookAdapterContext(agent: .antigravityCLI, host: "antigravity-cli", processID: getpid())
        func start(steps: Int) throws -> HookAdapterEvent {
            let input = #"{"hookEventName":"PreInvocation","conversationId":"\#(id)","transcriptPath":"\#(acp.path)/brain/\#(id)/logs/t","invocationNum":0,"initialNumSteps":\#(steps)}"#
            return try #require(try HookAdapterMapper.antigravityEvent(from: Data(input.utf8), context: context))
        }
        try spool.write(start(steps: 4))
        monitor.poll()
        #expect(monitor.aggregateHoldState.shouldHold) // The preceding turn's idle row is stale.
        #expect(monitor.connectionCheck(.antigravityCLI, installedAt: installation) == .started(otherStop: false))
        try execute("UPDATE conversation_summaries SET step_count=5, status='CASCADE_RUN_STATUS_RUNNING', not_fully_idle=1, has_waiting_steps=1")
        monitor.poll()
        #expect(monitor.sessions.first?.turns.values.first?.waitingForTerminalConfirmation == true)
        try execute("UPDATE conversation_summaries SET has_waiting_steps=0")
        monitor.poll()
        #expect(monitor.sessions.first?.lastEventKind == .agentResumed)
        try execute("UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE', has_waiting_steps=0")
        monitor.poll()
        #expect(monitor.aggregateHoldState.shouldHold)
        // A follow-up hook can be stamped before the idle poll but published after it.
        let followUp = try start(steps: 6)
        try execute("UPDATE conversation_summaries SET not_fully_idle=0")
        monitor.poll()
        #expect(!monitor.aggregateHoldState.shouldHold)
        #expect(monitor.sessions.first?.lastCloseReason == .idle)
        #expect(monitor.sessions.first?.antigravityTurn == nil)
        #expect(monitor.connectionCheck(.antigravityCLI, installedAt: installation) == .waiting)
        try spool.write(followUp)
        monitor.poll()
        #expect(monitor.aggregateHoldState.shouldHold)
        #expect(monitor.sessions.first?.antigravityTurn?.minimumSteps == 6)
        // A final Stop being published when the row goes idle must still verify.
        try execute("UPDATE conversation_summaries SET step_count=7")
        let finish = Date()
        let stop = HookAdapterEvent(agent: .antigravityCLI, host: context.host, event: .turnFinished,
                                    pid: getpid(), integrationSessionId: id, backgroundOtherTasks: 0, occurredAt: finish)
        try spool.write(stop, beforePublish: { _ in monitor.poll() })
        monitor.poll()
        #expect(monitor.sessions.first?.lastCloseReason == .finished)
        #expect(monitor.connectionCheck(.antigravityCLI, installedAt: installation) == .verified(finish))
    }

    @Test func antigravityNeverReplacesCustomCommandsEvenAfterReview() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let settings = s.locations.antigravitySettingsURL
        let old = try s.manager.review(.antigravityCLI)
        let custom = #"{"statusLine":{"command":"'/my/status.sh' && \#(old.command)"}}"#
        try s.write(custom, at: settings)
        #expect(throws: IntegrationManagerError.fileChanged) { try s.manager.connect([old]) }
        #expect(!FileManager.default.fileExists(atPath: s.locations.antigravityHooksURL.path))
        let new = try s.manager.review(.antigravityCLI)
        #expect(!new.definitions.contains("statusLine"))
        try s.manager.connect([new])
        try s.manager.removeIntegration(agentID: AgentKind.antigravityCLI.id)
        #expect(try String(contentsOf: settings, encoding: .utf8) == custom)
        #expect(!FileManager.default.fileExists(atPath: s.locations.antigravityHooksURL.path))
        try s.write(#"{"AgentWake":{"Stop":[{"command":"unrelated"}]}}"#, at: s.locations.antigravityHooksURL)
        #expect(throws: IntegrationManagerError.hookNameInUse) { try s.manager.review(.antigravityCLI) }
        try s.manager.removeIntegration(agentID: AgentKind.antigravityCLI.id)
        #expect(try String(contentsOf: s.locations.antigravityHooksURL, encoding: .utf8).contains("unrelated"))
    }

    @Test func removingTheLastSelectedAgentFinishesSetupAndLaterChangesStayPerAgent() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.manager.connect(AgentKind.allCases.map(s.manager.review))
        try s.store.recordSetupProgress(.init(.verify, selected: AgentKind.allCases))
        try s.manager.removeIntegration(agentID: AgentKind.claudeCode.id)
        #expect(s.store.settings.setup == .init(.verify, selected: [.codexCLI, .antigravityCLI, .antigravityDesktop]))
        try s.manager.removeIntegration(agentID: AgentKind.antigravityDesktop.id)
        try s.manager.removeIntegration(agentID: AgentKind.antigravityCLI.id)
        #expect(s.store.settings.setup == .init(.verify, selected: [.codexCLI]))
        try s.manager.removeIntegration(agentID: AgentKind.codexCLI.id)
        #expect(s.store.settings.setup == nil && s.store.settings.hasCompletedOnboarding)
        try s.manager.connect([s.manager.review(.codexCLI)])
        try s.store.recordSetupProgress(.init(.verify, selected: [.codexCLI]))
        #expect(s.store.settings.setup == nil && s.store.settings.hasCompletedOnboarding)
        #expect(s.store.settings.integrationStates[AgentKind.codexCLI.id]?.verifiedTurnAt == nil)
        try s.manager.removeIntegration(agentID: AgentKind.codexCLI.id)
        #expect(try s.store.load().setup == nil)
    }

    @Test func newerSetupPagesOrAgentsCannotWipeSettings() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.manager.connect([s.manager.review(.claudeCode)])
        try s.store.update { $0.safety.maxLidClosedHours = 4; $0.notifyWhenWaiting = true }
        let original = s.store.settings
        var raw = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        for page in ["futurePage", "verify"] {
            raw["setup"] = ["page": page, "selected": ["future-agent"]] as [String: Any]
            let data = try JSONSerialization.data(withJSONObject: raw)
            try data.write(to: s.paths.settingsURL)
            #expect(try s.store.load() == original)
            #expect(try Data(contentsOf: s.paths.settingsURL) == data)
        }
    }

    @Test func launchingFromFinderDoesNotMoveAPreviouslyApprovedConnection() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.manager.connect(AgentKind.allCases.map(s.manager.review))
        var defaults = s.locations
        defaults.claudeSettingsURL = s.root.appendingPathComponent("default/claude/settings.json")
        defaults.codexHooksURL = s.root.appendingPathComponent("default/codex/hooks.json")
        defaults.codexConfigURL = s.root.appendingPathComponent("default/codex/config.toml")
        defaults.geminiHome = s.root.appendingPathComponent("default/.gemini")
        let finder = IntegrationManager(settingsStore: s.store, installLocations: defaults)
        for agent in AgentKind.allCases {
            let review = try finder.review(agent)
            #expect(!review.needsChanges)
            #expect(try review == s.manager.review(agent))
            try finder.removeIntegration(agentID: agent.id)
            let expected = switch agent {
            case .claudeCode: defaults.claudeSettingsURL
            case .codexCLI: defaults.codexHooksURL
            case .antigravityCLI: s.locations.antigravityHooksURL // Desktop still uses the shared file.
            case .antigravityDesktop: defaults.antigravityHooksURL
            }
            #expect(try finder.review(agent).files.first?.url == expected)
            #expect(try s.manager.review(agent).needsChanges)
        }
        #expect(!FileManager.default.fileExists(atPath: s.root.appendingPathComponent("default").path))
    }

    @Test func respectsOnlyAbsoluteCustomHomes() {
        let paths = IntegrationInstallLocations.defaultLocations(environment: [
            "CLAUDE_CONFIG_DIR": "/scratch/claude", "CODEX_HOME": "/scratch/codex"
        ])
        #expect(paths.claudeSettingsURL.path == "/scratch/claude/settings.json")
        #expect(paths.codexHooksURL.path == "/scratch/codex/hooks.json")
        #expect(paths.codexConfigURL.path == "/scratch/codex/config.toml")
        #expect(IntegrationInstallLocations.defaultLocations(environment: ["CODEX_HOME": "../relative"])
            .codexHooksURL.path.hasSuffix("/.codex/hooks.json"))
    }
}

struct TurnCheckTests {
    private let installed = Date(timeIntervalSince1970: 1_800_000_000)
    private func event(_ kind: HookAdapterEventKind, session: String = "s", turn: String? = "t",
                       offset: Double = 3, pid: Int32? = 23) -> HookAdapterEvent {
        HookAdapterEvent(agent: .codexCLI, host: "codex-cli", event: kind, pid: pid, integrationSessionId: session,
                         turnID: turn, occurredAt: installed.addingTimeInterval(offset))
    }

    @Test func requiresBothMatchingSignalsFromTheSameInstallation() {
        var check = TurnCheck()
        let now = installed.addingTimeInterval(10)
        func accept(_ e: HookAdapterEvent) -> Bool { check.accept(e, installedAt: installed, now: now) }
        #expect(!accept(event(.sessionStarted)))
        #expect(!accept(event(.turnFinished)))
        #expect(!accept(event(.turnStarted, offset: -1)))
        #expect(!accept(event(.turnStarted, offset: 15)))
        #expect(!accept(event(.toolStarted)))
        #expect(check.progress(for: installed) == .waiting)
        #expect(!accept(event(.turnStarted)))
        #expect(!accept(event(.turnFinished, pid: nil)))
        #expect(!accept(event(.turnFinished, session: "another")))
        #expect(!accept(event(.turnFinished, turn: "another")))
        #expect(!accept(event(.turnFinished, offset: 2)))
        #expect(check.progress(for: installed) == .started(otherStop: true))
        var subagent = event(.turnFinished)
        subagent.subagentID = "other"
        #expect(!accept(subagent))
        #expect(accept(event(.turnFinished, offset: 5)))
        #expect(check.progress(for: installed) == .verified(installed.addingTimeInterval(5)))
        #expect(check.progress(for: now) == .waiting)
        let afterReinstall = check.accept(event(.turnFinished), installedAt: now, now: now)
        #expect(!afterReinstall)
        #expect(check.lastCompletedAt == nil)
    }

    @Test func unnamedStopMatchesOnlyOneUninterruptedStartInTheSameSession() {
        var check = TurnCheck()
        let now = installed.addingTimeInterval(10)
        func accept(_ kind: HookAdapterEventKind, _ turn: String?, session: String = "s") -> Bool {
            var e = event(kind, session: session, turn: turn)
            e.agent = .claudeCode
            return check.accept(e, installedAt: installed, now: now)
        }
        #expect(!accept(.turnStarted, "p"))
        #expect(!accept(.turnFinished, nil, session: "other"))
        #expect(!accept(.turnStarted, "second"))
        #expect(!accept(.turnFinished, nil))
        #expect(!accept(.turnInterrupted, nil))
        #expect(!accept(.turnFinished, "p"))
        #expect(!accept(.turnStarted, "new"))
        #expect(accept(.turnFinished, nil))
    }

    @Test func anonymousTurnsMatchWithinASessionButInterruptedWorkDoesNotCount() {
        for end in [HookAdapterEventKind.turnInterrupted, .turnFailed, .sessionIdle, .sessionFinished] {
            var check = TurnCheck()
            let now = installed.addingTimeInterval(10)
            func accept(_ kind: HookAdapterEventKind) -> Bool {
                check.accept(event(kind, turn: nil), installedAt: installed, now: now)
            }
            #expect(!accept(.turnStarted))
            #expect(!accept(end))
            #expect(!accept(.turnFinished))
            #expect(!accept(.turnStarted))
            #expect(accept(.turnFinished))
        }
    }

    @Test func completionCannotLeakAcrossReconnectOrUndoAnOptOut() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        let agent = AgentKind.codexCLI
        try s.manager.connect([s.manager.review(agent)])
        let first = try #require(s.store.settings.integrationStates[agent.id]?.updatedAt)
        try s.manager.removeIntegration(agentID: agent.id)
        try s.manager.connect([s.manager.review(agent)])
        s.manager.noteVerifiedTurn(agent: agent, installedAt: first, completedAt: Date())
        #expect(s.store.settings.integrationStates[agent.id]?.verifiedTurnAt == nil)
        try s.manager.removeIntegration(agentID: agent.id)
        s.manager.noteVerifiedTurn(agent: agent, installedAt: first, completedAt: Date())
        #expect(s.store.settings.integrationStates[agent.id]?.status == .removed)
        #expect(s.store.settings.integrationSuppressions[agent.id]?.doNotAutoInstall == true)
    }

    @Test func onlyRealSpoolDeliveryVerifiesAndDisablingOneAgentReleasesOnlyItsWork() throws {
        let s = try Sandbox()
        defer { s.cleanup() }
        try s.manager.connect(AgentKind.allCases.map(s.manager.review))
        let agent = AgentKind.codexCLI
        let start = try #require(s.store.settings.integrationStates[agent.id]?.updatedAt)
        let spool = EventSpool(paths: s.paths)
        let monitor = AgentMonitor(spool: spool, settingsProvider: { s.store.settings })
        func send(_ agent: AgentKind, _ kind: HookAdapterEventKind, _ session: String, fromSpool: Bool = true) throws {
            let e = HookAdapterEvent(agent: agent, host: agent.id, event: kind, pid: getpid(), integrationSessionId: session,
                                     turnID: "id", ancestry: [.init(pid: getpid())], occurredAt: Date())
            if fromSpool { try spool.write(e); monitor.poll() } else { monitor.applyIntegrationEvent(e, at: Date()) }
        }
        try send(agent, .turnStarted, "cli", fromSpool: false)
        try send(agent, .turnFinished, "cli", fromSpool: false)
        #expect(monitor.connectionCheck(agent, installedAt: start) == .waiting)
        try send(agent, .turnStarted, "one")
        try send(.claudeCode, .turnStarted, "two")
        #expect(monitor.connectionCheck(agent, installedAt: start) == .started(otherStop: false))
        #expect(monitor.deskSessions.count == 2)
        try s.store.setAgentEnabled(agentID: "claude-code", isEnabled: false)
        monitor.poll()
        #expect(monitor.deskSessions.count == 1)
        try send(agent, .turnFinished, "one")
        guard case .verified = monitor.connectionCheck(agent, installedAt: start) else {
            Issue.record("A matched spooled turn must verify")
            return
        }
        #expect(monitor.deskSessions.isEmpty)
        #expect(monitor.activitySnapshot().recent.first?.reason == .finished)
    }
}
