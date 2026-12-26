import Foundation
import Testing
@testable import AgentWakeCore

/// What the hook adapter and the config patchers promise to the outside world.
struct IntegrationContractTests {
    // MARK: - Adapter

    @Test func claudePayloadIsReducedToIdentifiersOnly() throws {
        let event = try #require(
            try HookAdapterMapper.claudeCodeEvent(
                from: fixtureData("adapters/claude-pre-tool-use", extension: "json"),
                context: claudeContext()
            )
        )
        let encoded = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)

        #expect(event.event == .toolStarted)
        #expect(event.integrationSessionId == "contract-session")
        for sensitive in ["secret prompt", "npm test", "private-project", "transcript", "tool_input", "Bash"] {
            #expect(!encoded.contains(sensitive), "reduced event leaked \(sensitive)")
        }
    }

    @Test func claudeEventsMapToTurnLifecycle() throws {
        func kind(_ json: String) throws -> HookAdapterEventKind? {
            try HookAdapterMapper.claudeCodeEvent(from: Data(json.utf8), context: claudeContext())?.event
        }

        #expect(try kind(#"{"hook_event_name":"SessionStart","session_id":"s"}"#) == .sessionStarted)
        #expect(try kind(#"{"hook_event_name":"UserPromptSubmit","session_id":"s","prompt_id":"p"}"#) == .turnStarted)
        #expect(try kind(#"{"hook_event_name":"PostToolUseFailure","session_id":"s"}"#) == .toolFailedContinuing)
        #expect(try kind(#"{"hook_event_name":"PermissionRequest","session_id":"s"}"#) == .waitingForUser)
        #expect(try kind(#"{"hook_event_name":"Notification","session_id":"s","notification_type":"permission_prompt"}"#) == .waitingForUser)
        #expect(try kind(#"{"hook_event_name":"Notification","session_id":"s","notification_type":"idle_prompt"}"#) == .sessionIdle)
        #expect(try kind(#"{"hook_event_name":"Notification","session_id":"s","notification_type":"auth_success"}"#) == nil)
        #expect(try kind(#"{"hook_event_name":"SubagentStart","session_id":"s","agent_id":"a"}"#) == .subagentStarted)
        #expect(try kind(#"{"hook_event_name":"SubagentStop","session_id":"s","agent_id":"a"}"#) == .subagentFinished)
        #expect(try kind(#"{"hook_event_name":"Stop","session_id":"s"}"#) == .turnFinished)
        #expect(try kind(#"{"hook_event_name":"StopFailure","session_id":"s","error":"rate_limit"}"#) == .turnFailed)
        #expect(try kind(#"{"hook_event_name":"SessionEnd","session_id":"s"}"#) == .sessionFinished)
        #expect(try kind(#"{"hook_event_name":"PreCompact","session_id":"s"}"#) == nil)
    }

    @Test func claudeTurnAndSubagentIdentifiersAreKept() throws {
        let event = try #require(
            try HookAdapterMapper.claudeCodeEvent(
                from: Data(#"{"hook_event_name":"PreToolUse","session_id":"s","prompt_id":"p-1","agent_id":"agent-7","tool_use_id":"t"}"#.utf8),
                context: claudeContext(ancestry: [ProcessRef(pid: 500), ProcessRef(pid: 400)])
            )
        )
        #expect(event.turnID == "p-1")
        #expect(event.subagentID == "agent-7")
        #expect(event.toolID == "t")
        #expect(event.ancestry == [ProcessRef(pid: 500), ProcessRef(pid: 400)])
        #expect(event.occurredAt != nil)
    }

    @Test func claudeStopReportsBackgroundWorkByKind() throws {
        let payload = #"""
        {"hook_event_name":"Stop","session_id":"s","prompt_id":"p",
         "background_tasks":[
           {"id":"1","type":"subagent","status":"running","description":"private description"},
           {"id":"2","type":"shell","status":"running"},
           {"id":"3","type":"workflow","status":"running"}]}
        """#
        let event = try #require(try HookAdapterMapper.claudeCodeEvent(from: Data(payload.utf8), context: claudeContext()))
        #expect(event.backgroundAgentTasks == 2)
        #expect(event.backgroundOtherTasks == 1)
        #expect(!String(decoding: try JSONEncoder().encode(event), as: UTF8.self).contains("private description"))

        let quiet = try #require(
            try HookAdapterMapper.claudeCodeEvent(
                from: Data(#"{"hook_event_name":"Stop","session_id":"s","background_tasks":[]}"#.utf8),
                context: claudeContext()
            )
        )
        #expect(quiet.backgroundAgentTasks == 0)
        #expect(quiet.backgroundOtherTasks == 0)
    }

    @Test func claudeToolEventsGetStableReplayIdentifiers() throws {
        let payload = Data(#"{"hook_event_name":"PreToolUse","session_id":"s","tool_use_id":"tool-1"}"#.utf8)
        let first = try #require(try HookAdapterMapper.claudeCodeEvent(from: payload, context: claudeContext(fallbackID: "a")))
        let second = try #require(try HookAdapterMapper.claudeCodeEvent(from: payload, context: claudeContext(fallbackID: "b")))
        #expect(first.eventID == second.eventID)
    }

    @Test func codexHooksKeepSessionAndTurnSeparate() throws {
        let event = try #require(
            try HookAdapterMapper.codexHookEvent(
                from: fixtureData("adapters/codex-stop", extension: "json"),
                context: codexContext()
            )
        )
        let encoded = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)

        #expect(event.event == .turnFinished)
        #expect(event.integrationSessionId == "codex-session-1")
        #expect(event.turnID == "codex-turn-1")
        for sensitive in ["private-codex-project", "assistant message", "gpt-5.5", "sessions/session.jsonl"] {
            #expect(!encoded.contains(sensitive), "reduced event leaked \(sensitive)")
        }
    }

    @Test func codexEventsMapToTurnLifecycle() throws {
        func kind(_ name: String) throws -> HookAdapterEventKind? {
            try HookAdapterMapper.codexHookEvent(
                from: Data(#"{"hook_event_name":"\#(name)","session_id":"s","turn_id":"t"}"#.utf8),
                context: codexContext()
            )?.event
        }

        #expect(try kind("SessionStart") == .sessionStarted)
        #expect(try kind("UserPromptSubmit") == .turnStarted)
        #expect(try kind("PreToolUse") == .toolStarted)
        #expect(try kind("PostToolUse") == .toolFinishedContinuing)
        #expect(try kind("PermissionRequest") == .waitingForUser)
        #expect(try kind("PostModelRequest") == .activity)
        #expect(try kind("Stop") == .turnFinished)
        #expect(try kind("Interrupt") == .turnInterrupted)
        #expect(try kind("SessionEnd") == .sessionFinished)
        #expect(try kind("PreCompact") == nil)
    }

    @Test func codexModelHooksRetainTheirMeaningAcrossTheSpool() throws {
        let engine = LeaseEngine()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func send(_ name: String, at offset: TimeInterval) throws {
            var event = try #require(try HookAdapterMapper.codexHookEvent(
                from: Data(#"{"hook_event_name":"\#(name)","session_id":"s","turn_id":"t"}"#.utf8),
                context: codexContext()
            ))
            event.occurredAt = start.addingTimeInterval(offset)
            let data = try JSONEncoder().encode(event)
            let decoded = try JSONDecoder().decode(HookAdapterEvent.self, from: data)
            #expect((decoded.isModelResponse == true) == (name == "PostModelRequest"))
            engine.apply(decoded, at: start.addingTimeInterval(offset))
        }
        try send("Stop", at: 0)
        try send("PostModelRequest", at: 0.25)
        #expect(!engine.aggregateHoldState(at: start.addingTimeInterval(1)).shouldHold)
        try send("PreModelRequest", at: 2)
        #expect(engine.aggregateHoldState(at: start.addingTimeInterval(3)).shouldHold)
        try send("PostModelRequest", at: 4)
        #expect(engine.sessions.first?.turns["t"]?.lastActivityAt == start.addingTimeInterval(4))
        try send("Stop", at: 5)
        #expect(!engine.aggregateHoldState(at: start.addingTimeInterval(6)).shouldHold)
    }

    @Test func codexRawEventIdentifierIsNotPassedThrough() throws {
        let event = try #require(
            try HookAdapterMapper.codexHookEvent(
                from: Data(#"{"hook_event_name":"PreToolUse","event_id":"raw-sensitive-event-id","session_id":"s","turn_id":"t"}"#.utf8),
                context: codexContext()
            )
        )
        #expect(event.eventID.hasPrefix("codex-"))
        #expect(!event.eventID.contains("raw-sensitive-event-id"))
    }

    @Test func legacyCodexNotifyReportsOnlyCompletion() throws {
        let done = try #require(
            try HookAdapterMapper.codexNotifyEvent(
                from: #"{"type":"agent-turn-complete","turn-id":"turn-9","last-assistant-message":"private"}"#,
                context: codexContext()
            )
        )
        #expect(done.event == .turnFinished)
        #expect(done.turnID == "turn-9")
        #expect(done.integrationSessionId == nil)
        #expect(try HookAdapterMapper.codexNotifyEvent(from: #"{"type":"something-else"}"#, context: codexContext()) == nil)
    }

    @Test func adapterWritesToSpoolAndNeverFails() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let spool = EventSpool(directory: directory.appendingPathComponent("events"))

        let runner = HookAdapterRunner(spool: spool)
        let ok = runner.runClaudeCodeHook(
            stdin: Data(#"{"hook_event_name":"UserPromptSubmit","session_id":"s","prompt_id":"p"}"#.utf8),
            context: claudeContext()
        )
        #expect(ok == HookAdapterRunResult())
        #expect(spool.drain().map(\.event) == [.turnStarted])

        // Garbage in, and a delivery path that throws: still a clean exit and no output.
        let failing = HookAdapterRunner { _ in throw CocoaError(.fileWriteNoPermission) }
        #expect(failing.runClaudeCodeHook(stdin: Data("not json".utf8), context: claudeContext()) == HookAdapterRunResult())
        #expect(failing.runCodexHook(stdin: Data(#"{"hook_event_name":"Stop"}"#.utf8), context: codexContext()) == HookAdapterRunResult())
        #expect(failing.runCodexNotify(payload: "{", context: codexContext()) == HookAdapterRunResult())
    }

    @Test func adapterForwardsNotifyWithoutOwningItsOutput() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("forwarded")
        let script = directory.appendingPathComponent("notifier.sh")
        // The notifier prints before it does its work, which used to kill it.
        try "#!/bin/sh\necho started\nsleep 0.2\necho \"$2\" > '\(marker.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        _ = HookAdapterRunner { _ in }.runCodexNotify(
            payload: #"{"type":"agent-turn-complete","turn-id":"t"}"#,
            context: codexContext(),
            forwardNotifyCommand: [script.path, "arg"]
        )

        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        let written = try String(contentsOf: marker, encoding: .utf8)
        #expect(written.contains("agent-turn-complete"))
    }

    @Test(arguments: AgentKind.allCases)
    func realAdapterVerifiesOnlyTheConnectedAgent(_ agent: AgentKind) async throws {
        let adapter = try #require(builtAdapterURL())
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AgentWakePaths(applicationSupportDirectory: directory)
        let settings = SettingsStore(paths: paths)
        let locations = IntegrationInstallLocations(
            claudeSettingsURL: directory.appendingPathComponent("claude/settings.json"),
            codexConfigURL: directory.appendingPathComponent("codex/config.toml"),
            geminiHome: directory.appendingPathComponent(".gemini"),
            adapterPath: adapter.path
        )
        let monitor = AgentMonitor(snapshotProvider: NoProcesses(), spool: EventSpool(paths: paths),
                                   settingsProvider: { settings.settings })
        let services = AgentWakeServices(agentMonitor: monitor, settingsStore: settings,
                                         paths: paths, integrationLocations: locations)
        let review = try services.integrationManager.review(agent)
        try services.integrationManager.connect([review])
        let start = agent.isAntigravity ? "PreInvocation" : "UserPromptSubmit"
        for event in [start, "Stop"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", review.command]
            process.environment = [AgentWakePaths.overrideEnvironmentKey: directory.path]
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let payload: String
            if agent.isAntigravity {
                let product = agent == .antigravityDesktop ? "antigravity" : "antigravity-cli"
                let id = "28ac2011-ebff-4c50-9f84-f068385ef9dc"
                payload = #"{"hookEventName":"\#(event)","conversationId":"\#(id)","transcriptPath":"/test/.gemini/\#(product)/brain/\#(id)/.system_generated/logs/transcript.jsonl","invocationNum":0,"fullyIdle":true,"terminationReason":"NO_TOOL_CALL"}"#
            } else {
                payload = #"{"hook_event_name":"\#(event)","session_id":"first-run","prompt_id":"1","turn_id":"1"}"#
            }
            try input.fileHandleForWriting.write(contentsOf: Data(payload.utf8))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0 && data.isEmpty)
            monitor.poll()
            if event == start {
                #expect(settings.settings.integrationStates[agent.id]?.verifiedTurnAt == nil)
                #expect(monitor.aggregateHoldState.shouldHold)
            }
        }
        for _ in 0..<100 where settings.settings.integrationStates[agent.id]?.verifiedTurnAt == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!monitor.aggregateHoldState.shouldHold)
        let restored = SettingsStore(paths: paths)
        restored.start()
        defer { restored.stop() }
        #expect(restored.settings.integrationStates[agent.id]?.verifiedTurnAt != nil)
        #expect(restored.settings.integrationStates.count == 1)
        withExtendedLifetime(services) {}
    }

    @Test func theRealAdapterBinaryCarriesATurnFromHookToHold() throws {
        // Runs the built adapter the way an agent would: payload on stdin, no
        // arguments beyond the installed command line. Everything lands in a
        // scratch directory.
        let adapter = try #require(builtAdapterURL(), "the adapter binary was not built next to the tests")
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        func runHook(_ payload: String) throws -> (status: Int32, output: Data, seconds: TimeInterval) {
            let process = Process()
            process.executableURL = adapter
            process.arguments = ["--mode", "claude-hook", "--agent", "claude-code", "--host", "claude-code",
                                 "--owner-marker", ClaudeCodeConfigPatcher.manifest.ownerMarker]
            process.environment = [AgentWakePaths.overrideEnvironmentKey: directory.path]
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = output
            let started = Date()
            try process.run()
            input.fileHandleForWriting.write(Data(payload.utf8))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, data, Date().timeIntervalSince(started))
        }

        let paths = AgentWakePaths(applicationSupportDirectory: directory)
        let monitor = AgentMonitor(snapshotProvider: NoProcesses(), spool: EventSpool(paths: paths))

        let prompt = try runHook(#"{"hook_event_name":"UserPromptSubmit","session_id":"e2e","prompt_id":"turn-1","prompt":"secret"}"#)
        #expect(prompt.status == 0)
        #expect(prompt.output.isEmpty, "a hook must print nothing, or the agent may treat it as a decision")
        #expect(prompt.seconds < 2)
        _ = try runHook(#"{"hook_event_name":"PreToolUse","session_id":"e2e","prompt_id":"turn-1","tool_name":"Bash"}"#)

        let spooled = try FileManager.default.contentsOfDirectory(atPath: paths.eventSpoolDirectory.path)
        #expect(spooled.count == 2)
        for name in spooled {
            let text = try String(contentsOf: paths.eventSpoolDirectory.appendingPathComponent(name), encoding: .utf8)
            #expect(!text.contains("secret") && !text.contains("Bash"))
        }

        monitor.poll()
        #expect(monitor.aggregateHoldState.shouldHold)
        // The adapter reported its real ancestors, so the monitor is watching this test process.
        #expect(monitor.sessions.first?.process?.pid == ProcessInfo.processInfo.processIdentifier)
        #expect(monitor.sessions.first?.processConfirmed == true)

        _ = try runHook(#"{"hook_event_name":"Stop","session_id":"e2e","prompt_id":"turn-1","background_tasks":[]}"#)
        monitor.poll()
        #expect(!monitor.aggregateHoldState.shouldHold)

        // Unknown events, bad input and an unwritable data directory all exit cleanly.
        #expect(try runHook(#"{"hook_event_name":"SomethingNew","session_id":"e2e"}"#).status == 0)
        #expect(try runHook("not json at all").status == 0)
    }

    // MARK: - Claude settings.json

    @Test func claudeInstallPreservesTheUsersFile() throws {
        let original = #"""
        {
          "model": "opus",
          "env": {"RATIO": 0.1, "URL": "https://example.com/a/b"},
          "hooks": {
            "PreToolUse": [
              {"matcher": "Bash", "hooks": [{"type": "command", "command": "/usr/local/bin/user-security-hook"}]}
            ]
          },
          "zLast": true,
          "aFirst": 1.50
        }
        """#
        let patcher = ClaudeCodeConfigPatcher()
        let plan = try patcher.installPlan(currentData: Data(original.utf8), adapterPath: adapterPath)
        let text = String(decoding: plan.patchedData, as: UTF8.self)
        try patcher.validate(plan.patchedData)

        #expect(text.contains("/usr/local/bin/user-security-hook"))
        #expect(text.contains("\"RATIO\": 0.1,"), "numbers keep their exact text")
        #expect(text.contains("\"aFirst\": 1.50"))
        #expect(text.contains("https://example.com/a/b"), "slashes are not escaped")
        let order = ["\"model\"", "\"env\"", "\"hooks\"", "\"zLast\"", "\"aFirst\""].map { text.range(of: $0)!.lowerBound }
        #expect(order == order.sorted(), "top-level keys keep their order")

        for event in HookAdapterMapper.claudeHookEventNames {
            #expect(text.contains("\"\(event)\""))
        }
        #expect(text.contains("\"async\": true"))
        #expect(text.contains("\"timeout\": 10"))
    }

    @Test func claudeInstallIsIdempotentAndRemovalIsExact() throws {
        let patcher = ClaudeCodeConfigPatcher()
        let original = try fixtureData("config-patchers/claude-settings", extension: "json")
        let once = try patcher.installPlan(currentData: original, adapterPath: adapterPath)
        let twice = try patcher.installPlan(currentData: once.patchedData, adapterPath: adapterPath)
        #expect(once.patchedData == twice.patchedData)
        #expect(!twice.backupRequired, "an unchanged file needs no backup")

        let removed = try patcher.removalPlan(currentData: once.patchedData)
        #expect(try OrderedJSON.parse(removed.patchedData) == OrderedJSON.parse(original))
        #expect(!String(decoding: removed.patchedData, as: UTF8.self).contains(ClaudeCodeConfigPatcher.manifest.ownerMarker))

        let untouched = try patcher.removalPlan(currentData: original)
        #expect(untouched.patchedData == original)
    }

    @Test func claudeInstallRefusesAFileItCannotParse() throws {
        #expect(throws: IntegrationPatcherError.invalidJSON) {
            try ClaudeCodeConfigPatcher().installPlan(currentData: Data("{ not json".utf8), adapterPath: adapterPath)
        }
        #expect(throws: IntegrationPatcherError.invalidJSON) {
            try ClaudeCodeConfigPatcher().installPlan(currentData: Data(#"{"hooks": []}"#.utf8), adapterPath: adapterPath)
        }
    }

    // MARK: - Codex hooks.json

    @Test func codexHooksInstallIntoAnEmptyOrExistingFile() throws {
        let patcher = CodexHooksPatcher()
        let fresh = try patcher.installPlan(currentData: Data(), adapterPath: adapterPath)
        let text = String(decoding: fresh.patchedData, as: UTF8.self)
        try patcher.validate(fresh.patchedData)
        for event in HookAdapterMapper.codexHookEventNames {
            #expect(text.contains("\"\(event)\""))
        }
        #expect(text.contains("--mode codex-hook"))
        #expect(!fresh.backupRequired)

        let existing = #"{"description": "mine", "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "/usr/local/bin/mine"}]}]}}"#
        let merged = try patcher.installPlan(currentData: Data(existing.utf8), adapterPath: adapterPath)
        let mergedText = String(decoding: merged.patchedData, as: UTF8.self)
        #expect(mergedText.contains("/usr/local/bin/mine"))
        #expect(mergedText.contains("\"description\": \"mine\""))

        let again = try patcher.installPlan(currentData: merged.patchedData, adapterPath: adapterPath)
        #expect(again.patchedData == merged.patchedData, "the command must not change between installs, or Codex asks for trust again")

        let removed = try patcher.removalPlan(currentData: merged.patchedData)
        #expect(try OrderedJSON.parse(removed.patchedData) == OrderedJSON.parse(Data(existing.utf8)))
        let removedFresh = try patcher.removalPlan(currentData: fresh.patchedData)
        #expect(removedFresh.patchedData.isEmpty, "a file that held only our hooks is deleted")
    }

    // MARK: - Legacy Codex config.toml cleanup

    @Test func legacyBlockRemovalRestoresNotifyAndNothingElseMoves() throws {
        let config = """
        # user config
        model = "gpt-5.5"

        # BEGIN com.agentwake.integration.codex-cli.v1
        # AgentWake owns this top-level Codex notify fallback.
        # agentwake-previous-notify-base64: \(Data(#"notify = ["/usr/local/bin/notify-user", "Codex"]"#.utf8).base64EncodedString())
        notify = ["/Applications/AgentWake.app/Contents/MacOS/AgentWakeHookAdapter", "--mode", "codex-notify"]
        # END com.agentwake.integration.codex-cli.v1

        developer_instructions = \"\"\"
        name = one



        name = two
        \"\"\"

        [profiles.work]
        model = "gpt-5.4"

        # BEGIN com.agentwake.integration.codex-cli.v1
        [[hooks.Stop]]
        [[hooks.Stop.hooks]]
        type = "command"
        command = "x"
        # END com.agentwake.integration.codex-cli.v1

        """
        let patcher = CodexConfigPatcher()
        let plan = try patcher.removalPlan(currentData: Data(config.utf8))
        let text = String(decoding: plan.patchedData, as: UTF8.self)
        try patcher.validate(plan.patchedData)

        #expect(text.contains(#"notify = ["/usr/local/bin/notify-user", "Codex"]"#))
        #expect(!text.contains("AgentWakeHookAdapter"))
        #expect(!text.contains("[[hooks.Stop]]"))
        #expect(text.contains("name = one\n\n\n\nname = two"), "blank lines inside the user's strings are untouched")
        #expect(text.contains("[profiles.work]\nmodel = \"gpt-5.4\""))
        #expect(plan.backupRequired)
    }

    @Test func legacyBlockRemovalNeverDefinesNotifyTwice() throws {
        let recorded = Data(#"notify = ["/usr/local/bin/old"]"#.utf8).base64EncodedString()
        for external in [#"notify = ["/other/tool"]"#, #""notify" = ["/other/tool"]"#, #"'notify' = ["/other/tool"]"#] {
            let config = """
            # BEGIN com.agentwake.integration.codex-cli.v1
            # agentwake-previous-notify-base64: \(recorded)
            # END com.agentwake.integration.codex-cli.v1
            \(external)
            """
            let text = String(decoding: try CodexConfigPatcher().removalPlan(currentData: Data(config.utf8)).patchedData, as: UTF8.self)
            #expect(!text.contains("/usr/local/bin/old"), "restoring beside \(external) would duplicate the key")
            #expect(text.contains("/other/tool"))
        }
    }

    @Test func legacyBlockRemovalRestoresAnotherToolsWrapperEvenIfItForwardsToAgentWake() throws {
        // Seen on a real config: another tool wrapped AgentWake's notify, then
        // AgentWake 0.3 wrapped that tool's. Removing AgentWake's wrapper must
        // put the other tool's command back, not switch it off.
        let other = #"notify = ["/x/Sky", "turn-ended", "--previous-notify", "[\"\\/Applications\\/AgentWake.app\\/Contents\\/MacOS\\/AgentWakeHookAdapter\",\"--mode\",\"codex-notify\"]"]"#
        let config = """
        # BEGIN com.agentwake.integration.codex-cli.v1
        # agentwake-previous-notify-base64: \(Data(other.utf8).base64EncodedString())
        notify = ["/Applications/AgentWake.app/Contents/MacOS/AgentWakeHookAdapter", "--mode", "codex-notify"]
        # END com.agentwake.integration.codex-cli.v1
        model = "x"
        """
        let text = String(decoding: try CodexConfigPatcher().removalPlan(currentData: Data(config.utf8)).patchedData, as: UTF8.self)
        #expect(text.contains(other))
        #expect(text.components(separatedBy: "notify =").count == 2, "exactly one notify line")
        #expect(text.contains("model = \"x\""))
    }

    @Test func legacyBlockRemovalDoesNotRestoreAgentWakesOwnWrapper() throws {
        let own = #"notify = ["/Applications/AgentWake.app/Contents/MacOS/AgentWakeHookAdapter", "--mode", "codex-notify", "--forward-notify", "abc"]"#
        let config = """
        # BEGIN com.agentwake.integration.codex-cli.v1
        # agentwake-previous-notify-base64: \(Data(own.utf8).base64EncodedString())
        # END com.agentwake.integration.codex-cli.v1
        model = "x"
        """
        let text = String(decoding: try CodexConfigPatcher().removalPlan(currentData: Data(config.utf8)).patchedData, as: UTF8.self)
        #expect(!text.contains("notify"))
        #expect(text.contains("model = \"x\""))
    }

    @Test func configWithoutLegacyBlockIsLeftByteForByte() throws {
        let original = try fixtureData("config-patchers/codex-config", extension: "toml")
        let plan = try CodexConfigPatcher().removalPlan(currentData: original)
        #expect(plan.patchedData == original)
        #expect(!plan.backupRequired)
    }

    // MARK: - Writing

    @Test func writerFollowsSymlinksAndKeepsThreeBackups() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let dotfiles = directory.appendingPathComponent("dotfiles")
        let home = directory.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let real = dotfiles.appendingPathComponent("settings.json")
        let link = home.appendingPathComponent("settings.json")
        try Data(#"{"model": "opus"}"#.utf8).write(to: real)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: real.path)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let patcher = ClaudeCodeConfigPatcher()
        for round in 0..<6 {
            let current = try Data(contentsOf: link)
            var plan = try patcher.installPlan(currentData: current, adapterPath: "\(adapterPath)-\(round)")
            plan.backupRequired = true
            try IntegrationConfigWriter.write(plan, to: link)
        }

        let attributes = try FileManager.default.attributesOfItem(atPath: link.path)
        #expect(attributes[.type] as? FileAttributeType == .typeSymbolicLink, "the link itself survives")
        #expect(String(decoding: try Data(contentsOf: real), as: UTF8.self).contains("AgentWakeHookAdapter"))
        let mode = (try FileManager.default.attributesOfItem(atPath: real.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600, "the file keeps its permissions")
        let backups = try FileManager.default.contentsOfDirectory(atPath: dotfiles.path).filter { $0.contains("agentwake-backup") }
        #expect(backups.count == IntegrationConfigWriter.backupsToKeep)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path) == ["settings.json"])
    }

    @Test func removingTheOnlyHooksFromASymlinkedFileKeepsTheLink() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let dotfiles = directory.appendingPathComponent("dotfiles")
        let home = directory.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        // Dotfile managers often store the file under another name.
        let real = dotfiles.appendingPathComponent("codex-hooks")
        let link = home.appendingPathComponent("hooks.json")
        try Data("{}".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let patcher = CodexHooksPatcher()
        try IntegrationConfigWriter.write(
            try patcher.installPlan(currentData: try Data(contentsOf: link), adapterPath: adapterPath),
            to: link
        )
        try IntegrationConfigWriter.write(try patcher.removalPlan(currentData: try Data(contentsOf: link)), to: link)

        #expect(FileManager.default.fileExists(atPath: real.path), "the file the link points at is kept")
        #expect(String(decoding: try Data(contentsOf: real), as: UTF8.self) == "{}\n", "still a JSON document")

        try IntegrationConfigWriter.write(
            try patcher.installPlan(currentData: try Data(contentsOf: link), adapterPath: adapterPath),
            to: link
        )
        let attributes = try FileManager.default.attributesOfItem(atPath: link.path)
        #expect(attributes[.type] as? FileAttributeType == .typeSymbolicLink, "the link survives a reinstall")
        #expect(String(decoding: try Data(contentsOf: real), as: UTF8.self).contains("AgentWakeHookAdapter"))
    }

    @Test func cleaningASymlinkedTomlThatHeldOnlyOurBlockLeavesValidToml() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let dotfiles = directory.appendingPathComponent("dotfiles")
        let home = directory.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let real = dotfiles.appendingPathComponent("config.toml")
        let link = home.appendingPathComponent("config.toml")
        let legacy = """
        # BEGIN com.agentwake.integration.codex-cli.v1
        [[hooks.Stop]]
        [[hooks.Stop.hooks]]
        type = "command"
        command = "old"
        # END com.agentwake.integration.codex-cli.v1
        """
        try Data(legacy.utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let patcher = CodexConfigPatcher()
        let plan = try patcher.removalPlan(currentData: try Data(contentsOf: link))
        try IntegrationConfigWriter.write(plan, to: link)

        let attributes = try FileManager.default.attributesOfItem(atPath: link.path)
        #expect(attributes[.type] as? FileAttributeType == .typeSymbolicLink)
        let left = String(decoding: try Data(contentsOf: real), as: UTF8.self)
        #expect(left.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "an empty file is valid TOML; `{}` is not")
    }

    @Test func managerInstallsCodexHooksAndCleansUpLegacyBlock() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AgentWakePaths(applicationSupportDirectory: directory.appendingPathComponent("support"))
        let codex = directory.appendingPathComponent(".codex")
        let claude = directory.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        let legacy = """
        model = "gpt-5.5"
        # BEGIN com.agentwake.integration.codex-cli.v1
        [[hooks.Stop]]
        [[hooks.Stop.hooks]]
        type = "command"
        command = "old"
        # END com.agentwake.integration.codex-cli.v1
        """
        try Data(legacy.utf8).write(to: codex.appendingPathComponent("config.toml"))

        let settingsStore = SettingsStore(paths: paths)
        let installedAt = Date()
        let manager = IntegrationManager(
            settingsStore: settingsStore,
            installLocations: IntegrationInstallLocations(
                claudeSettingsURL: claude.appendingPathComponent("settings.json"),
                codexConfigURL: codex.appendingPathComponent("config.toml"),
                geminiHome: directory.appendingPathComponent(".gemini"),
                adapterPath: adapterPath
            ),
            now: { installedAt }
        )

        try manager.installIntegration(agentID: "codex-cli")
        let hooks = String(decoding: try Data(contentsOf: codex.appendingPathComponent("hooks.json")), as: UTF8.self)
        let toml = String(decoding: try Data(contentsOf: codex.appendingPathComponent("config.toml")), as: UTF8.self)
        #expect(hooks.contains("--mode codex-hook"))
        #expect(!toml.contains("agentwake"))
        #expect(toml.contains("model = \"gpt-5.5\""))

        // Installed is not the same as working: Codex has to be told to trust the hooks.
        var snapshot = try #require(manager.snapshots().first { $0.agentID == "codex-cli" })
        #expect(snapshot.delivery == .awaitingFirstEvent)
        #expect(snapshot.summary.contains("/hooks"))

        // Older versions saved a successful delivery even for a legacy notify.
        var old = try #require(settingsStore.settings.integrationStates["codex-cli"])
        old.firstEventAt = installedAt.addingTimeInterval(1)
        try settingsStore.recordIntegrationState(old)
        #expect(manager.snapshots().first { $0.agentID == "codex-cli" }?.delivery == .awaitingFirstEvent)
        #expect(manager.statusMessage().contains("codex-cli: installed events=none-yet"))
        #expect(manager.statusMessage().contains("/hooks"))
        manager.lastEventProvider = { _ in installedAt.addingTimeInterval(-1) }
        #expect(manager.snapshots().first { $0.agentID == "codex-cli" }?.delivery == .awaitingFirstEvent)

        let workTime = installedAt.addingTimeInterval(5)
        manager.lastEventProvider = { $0 == .codexCLI ? workTime : nil }
        snapshot = try #require(manager.snapshots().first { $0.agentID == "codex-cli" })
        #expect(snapshot.delivery == .delivering(lastEventAt: workTime))
        #expect(snapshot.summary.contains("Last work event"))
        #expect(manager.statusMessage().contains("codex-cli: installed events=work-observed"))

        // A second install changes nothing on disk and keeps the verified state.
        let before = try Data(contentsOf: codex.appendingPathComponent("hooks.json"))
        try manager.installIntegration(agentID: "codex-cli")
        #expect(try Data(contentsOf: codex.appendingPathComponent("hooks.json")) == before)
        #expect(manager.snapshots().first { $0.agentID == "codex-cli" }?.delivery == .delivering(lastEventAt: workTime))

        try manager.removeIntegration(agentID: "codex-cli")
        #expect(!FileManager.default.fileExists(atPath: codex.appendingPathComponent("hooks.json").path))
    }
}

private let adapterPath = "/Applications/AgentWake.app/Contents/MacOS/AgentWakeHookAdapter"

private func claudeContext(ancestry: [ProcessRef] = [], fallbackID: String = "fallback") -> HookAdapterContext {
    HookAdapterContext(
        agent: .claudeCode,
        host: "claude-code",
        processID: 101,
        ancestry: ancestry,
        cwdHashSalt: "contract-salt",
        eventIDProvider: { fallbackID }
    )
}

private func codexContext() -> HookAdapterContext {
    HookAdapterContext(agent: .codexCLI, host: "codex-cli", processID: 102, cwdHashSalt: "contract-salt")
}

private func fixtureData(_ name: String, extension ext: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

private struct NoProcesses: ProcessSnapshotProviding {
    func snapshots() throws -> [ProcessSnapshot] {
        []
    }
}

/// The adapter binary sits next to the test bundle in the build products.
private func builtAdapterURL() -> URL? {
    var directory = Bundle.module.bundleURL
    for _ in 0..<6 {
        directory.deleteLastPathComponent()
        let candidate = directory.appendingPathComponent("AgentWakeHookAdapter")
        if FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
    }
    return nil
}

private func temporaryDirectory() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("agentwake-contract-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
