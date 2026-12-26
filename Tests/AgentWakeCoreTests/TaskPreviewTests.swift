import Darwin
import Foundation
import Testing
@testable import AgentWakeCore

struct TaskPreviewTests {
    @Test func onlyTheFirstLineIsShownWithABoundedUnicodeSafeLength() {
        #expect(TaskPreview("  \n Fix  the\t\u{202E}menu\u{0} \nsecret next line")?.text == "Fix the menu…")
        #expect(TaskPreview(" \r\n\t ") == nil)
        #expect(TaskPreview("Review 👩🏽‍💻 and 🇮🇳")?.text == "Review 👩🏽‍💻 and 🇮🇳")
        #expect(TaskPreview(String(repeating: "a", count: 60))?.text.count == 60)
        let clipped = TaskPreview(String(repeating: "🙃", count: 62))
        #expect(clipped?.text == String(repeating: "🙃", count: 59) + "…")
        #expect((TaskPreview(String(repeating: "👩🏽‍💻", count: 60))?.text.utf8.count ?? 900) <= 387)
    }

    @Test func permissionIsLocalAndNeverComesFromAnImport() throws {
        let h = try Harness()
        let data = try h.store.exportData()
        #expect(!h.store.settings.showTaskPreviews)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["showTaskPreviews"] == nil)
        object["showTaskPreviews"] = true
        try h.store.importData(JSONSerialization.data(withJSONObject: object))
        #expect(!h.store.settings.showTaskPreviews)
        try h.enable(true)
        try h.store.importData(data)
        #expect(h.store.settings.showTaskPreviews)
        var raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: h.paths.settingsURL)) as? [String: Any])
        for value: Any? in [nil, "true"] {
            raw["showTaskPreviews"] = value
            let previous = try JSONDecoder().decode(AgentWakeSettings.self, from: JSONSerialization.data(withJSONObject: raw))
            #expect(!previous.showTaskPreviews)
        }
    }

    @Test func disabledAndOfflineEventsStillHoldButCannotBeRecoveredAsPreviews() throws {
        let h = try Harness()
        h.monitor.start()
        try h.hook("UserPromptSubmit", prompt: "private while disabled")
        #expect(h.monitor.aggregateHoldState.shouldHold)
        #expect(h.live.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.paths.taskPreviewPipeURL.path))
        try h.enable(true)
        #expect(h.live.isEmpty)
        h.monitor.stop()
        #expect(!FileManager.default.fileExists(atPath: h.paths.taskPreviewPipeURL.path))
        try h.hook("UserPromptSubmit", turn: "next", prompt: "private while offline", poll: false)
        let files = try FileManager.default.contentsOfDirectory(at: h.paths.eventSpoolDirectory, includingPropertiesForKeys: nil)
        #expect(files.count == 1)
        let bytes = try Data(contentsOf: #require(files.first))
        #expect(!String(decoding: bytes, as: UTF8.self).contains("private"))
        h.monitor.start()
        #expect(h.live.isEmpty)
        #expect(h.monitor.aggregateHoldState.shouldHold)
    }

    @Test func distinctTasksOnOneProcessAreMatchedToTheRightTurnAndDiscardedOnStop() throws {
        let h = try Harness()
        try h.enable(true)
        h.monitor.start()
        try h.hook("UserPromptSubmit", session: "one", prompt: "Fix the menu")
        try h.hook("UserPromptSubmit", session: "two", prompt: "Review the guide")
        let one = try #require(h.monitor.sessions.first { $0.sessionID == "one" }?.id)
        let two = try #require(h.monitor.sessions.first { $0.sessionID == "two" }?.id)
        #expect(h.live == [one: "Fix the menu", two: "Review the guide"])
        #expect(h.monitor.aggregateHoldState.heldSessionIDs.count == 2)
        try h.hook("PreToolUse", session: "one", prompt: "private tool")
        #expect(h.live[one] == "Fix the menu")
        try h.hook("UserPromptSubmit", session: "one", turn: "next", prompt: "Test the menu")
        try h.hook("Stop", session: "one")
        #expect(h.live == [one: "Test the menu", two: "Review the guide"])
        try h.hook("Stop", session: "two")
        try h.hook("PostModelRequest", session: "two")
        #expect(h.live == [one: "Test the menu"])
        #expect(h.monitor.aggregateHoldState.heldSessionIDs.count == 1)
        #expect(h.monitor.activitySnapshot().taskPreviews.isEmpty)
        for text in [h.monitor.sessionListMessage(), h.monitor.sessionDetailMessage(),
                     h.monitor.sessionOverviewMessage(), h.monitor.sessionSummaryMessage()] {
            #expect(!text.contains("Test the menu"))
        }
        try h.hook("Stop", session: "one", turn: "next")
        #expect(h.live.isEmpty)
        #expect(!h.monitor.aggregateHoldState.shouldHold)
        #expect(!h.monitor.activitySnapshot().recent.isEmpty)
    }

    @Test func claudeWithoutPromptIDsReplacesTheExcerptAndClearsItAsSoonAsDisabled() throws {
        let h = try Harness()
        try h.enable(true)
        h.monitor.start()
        try h.hook("UserPromptSubmit", agent: .claudeCode, turn: nil, prompt: "Check speech")
        #expect(Array(h.live.values) == ["Check speech"])
        try h.hook("UserPromptSubmit", agent: .claudeCode, turn: nil, prompt: "Check rendering")
        #expect(Array(h.live.values) == ["Check rendering"])
        try h.hook("PermissionRequest", agent: .claudeCode, turn: nil)
        #expect(Array(h.live.values) == ["Check rendering"])
        try h.enable(false)
        #expect(h.live.isEmpty)
        #expect(h.monitor.aggregateHoldState.shouldHold)
        try h.enable(true)
        #expect(h.live.isEmpty)
        try h.hook("UserPromptSubmit", agent: .claudeCode, turn: nil, prompt: "Another task")
        #expect(h.live.count == 1)
        try h.hook("UserPromptSubmit", agent: .claudeCode, turn: nil, prompt: nil)
        #expect(h.live.isEmpty)
    }

    @Test func adapterOnlySendsOptedInTextOverAPrivateLivePipeAndNeverInEventFiles() throws {
        let h = try Harness()
        let pipe = try #require(TaskPreviewPipe(paths: h.paths))
        let attrs = try FileManager.default.attributesOfItem(atPath: h.paths.taskPreviewPipeURL.path)
        var info = stat()
        #expect(lstat(h.paths.taskPreviewPipeURL.path, &info) == 0)
        #expect((info.st_mode & S_IFMT) == S_IFIFO)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        for enabled in [false, true] {
            try h.enable(enabled)
            try h.hook("UserPromptSubmit", prompt: "private test", poll: false)
            let file = try #require(FileManager.default.contentsOfDirectory(
                at: h.paths.eventSpoolDirectory, includingPropertiesForKeys: nil).first)
            let data = try Data(contentsOf: file)
            #expect(!String(decoding: data, as: UTF8.self).contains("private"))
            #expect(try JSONDecoder().decode(HookAdapterEvent.self, from: data).event == .turnStarted)
            pipe.collect()
            #expect(pipe.take(file.lastPathComponent)?.text == (enabled ? "private test" : nil))
            #expect(pipe.take(file.lastPathComponent) == nil)
            try FileManager.default.removeItem(at: file)
        }
    }

    @Test(arguments: [AgentKind.antigravityCLI, .antigravityDesktop])
    func antigravityOnlyPreviewsTheTopLevelMessage(_ agent: AgentKind) throws {
        let h = try Harness()
        try h.store.recordIntegrationState(.init(agentID: agent.id, status: .installed, integrationID: agent.id))
        let product = agent == .antigravityDesktop ? "antigravity" : "antigravity-cli"
        try h.enable(true)
        h.monitor.start()
        let context = HookAdapterContext(agent: .antigravityCLI, host: "antigravity-cli")
        let root = UUID().uuidString.lowercased()
        for (id, number, message) in [(root, 0, "first prompt"), (UUID().uuidString.lowercased(), 0, "child"), (root, 1, "follow-up")] {
            let input = """
                {"hookEventName":"PreInvocation","invocationNum":\(number),"conversationId":"\(id)",
                "rootConversationId":"\(root)","transcriptPath":"/test/.gemini/\(product)/brain/\(id)/log","lastUserInput":"\(message)"}
                """
            _ = h.runner.runAntigravityHook(stdin: Data(input.utf8), context: context)
            h.monitor.poll()
            #expect(Array(h.live.values) == ["first prompt"])
        }
    }

    @Test func unexpectedFilesAtPipePathAreNeitherReadNorReplaced() throws {
        let h = try Harness()
        try h.enable(true)
        try ControlRuntimeStore(paths: h.paths).prepareRuntimeDirectory()
        let sentinel = Data("must survive".utf8)
        try sentinel.write(to: h.paths.taskPreviewPipeURL)
        h.monitor.start()
        try h.hook("UserPromptSubmit", prompt: "private test")
        #expect(h.monitor.aggregateHoldState.shouldHold)
        #expect(h.live.isEmpty)
        #expect(try Data(contentsOf: h.paths.taskPreviewPipeURL) == sentinel)
    }

    @Test func aDelayedHookCannotReplaceANewerMessageOnTheSameTurn() throws {
        let engine = LeaseEngine()
        let now = Date()
        var submission = HookAdapterEvent(agent: .codexCLI, host: "codex-cli", event: .turnStarted,
                                          integrationSessionId: "conversation", turnID: "turn", occurredAt: now)
        engine.apply(submission, at: now, preview: TaskPreview("Latest message"))
        submission.occurredAt = now.addingTimeInterval(-1)
        engine.apply(submission, at: now, preview: TaskPreview("Delayed message"))
        #expect(engine.sessions.first?.turns["turn"]?.taskPreview?.text == "Latest message")
        engine.releaseAll(at: now)
        #expect(engine.sessions.first?.turns.isEmpty == true)
    }

    @Test func missingReaderOrFullPipeDoesNotBlockTurnDelivery() throws {
        let h = try Harness()
        try h.enable(true)
        try ControlRuntimeStore(paths: h.paths).prepareRuntimeDirectory()
        #expect(mkfifo(h.paths.taskPreviewPipeURL.path, 0o600) == 0)
        try h.hook("UserPromptSubmit", prompt: "No listener", poll: false)
        let pipe = try #require(TaskPreviewPipe(paths: h.paths))
        let fd = open(h.paths.taskPreviewPipeURL.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        let frame = [UInt8](repeating: 0, count: Int(PIPE_BUF))
        for _ in 0..<1_024 {
            if write(fd, frame, frame.count) < 0 { break }
        }
        #expect(write(fd, frame, frame.count) == -1)
        try h.hook("UserPromptSubmit", turn: "next", prompt: "Pipe full", poll: false)
        #expect(EventSpool(paths: h.paths).drain().count == 2)
        pipe.collect()
    }
}

private struct NoSnapshots: ProcessSnapshotProviding {
    func snapshots() throws -> [ProcessSnapshot] { [] }
}

private final class Harness {
    let paths: AgentWakePaths
    let store: SettingsStore
    let monitor: AgentMonitor
    let runner: HookAdapterRunner
    var live: [UUID: String] { monitor.activitySnapshot(includingTaskPreviews: true).taskPreviews }

    init() throws {
        paths = AgentWakePaths(applicationSupportDirectory: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true))
        let store = SettingsStore(paths: paths)
        self.store = store
        try store.save(AgentWakeSettings())
        let spool = EventSpool(paths: paths)
        monitor = AgentMonitor(snapshotProvider: NoSnapshots(), spool: spool, settingsProvider: { store.settings })
        runner = HookAdapterRunner(spool: spool)
    }

    deinit {
        monitor.stop()
        try? FileManager.default.removeItem(at: paths.applicationSupportDirectory)
    }

    func enable(_ on: Bool) throws {
        try store.update { $0.showTaskPreviews = on }
        monitor.refreshTaskPreviews()
    }

    func hook(_ event: String, agent: AgentKind = .codexCLI, session: String = "s", turn: String? = "t",
              prompt: String? = nil, poll: Bool = true) throws {
        var payload = ["hook_event_name": event, "session_id": session, "tool_input": "private tool input"]
        payload["prompt"] = prompt
        payload[agent == .codexCLI ? "turn_id" : "prompt_id"] = turn
        let input = try JSONSerialization.data(withJSONObject: payload)
        let context = HookAdapterContext(agent: agent, host: agent.id)
        let result = agent == .codexCLI ? runner.runCodexHook(stdin: input, context: context)
                                       : runner.runClaudeCodeHook(stdin: input, context: context)
        #expect(result == HookAdapterRunResult())
        if poll { monitor.poll() }
    }
}
