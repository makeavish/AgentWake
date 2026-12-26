import Foundation
import Testing
@testable import AgentWakeCore

struct AntigravityTests {
    private let id = "e1d75573-c393-4907-b917-e435516ce201"
    private let child = "e1d75573-c393-4907-b917-e435516ce202"

    private func at(_ seconds: Int) -> Date { Date(timeIntervalSince1970: Double(seconds)) }

    private func event(_ name: String, _ time: Int, _ fields: [String: Any] = [:], child: Bool = false) throws -> HookAdapterEvent {
        let conversation = child ? self.child : id
        var payload: [String: Any] = [
            "hookEventName": name, "conversationId": conversation, "rootConversationId": id,
            "transcriptPath": "/test/antigravity-cli/brain/\(conversation)/logs/transcript_full.jsonl",
            "invocationNum": 0, "terminationReason": "NO_TOOL_CALL", "fullyIdle": true,
            "lastUserInput": "private prompt", "cwd": "/private/project", "result": "private result"
        ]
        if name == "status" { payload = ["conversation_id": id, "email": "private email"] }
        payload.merge(fields) { _, value in value }
        let data = try JSONSerialization.data(withJSONObject: payload)
        let stamp = at(time)
        let context = HookAdapterContext(agent: .antigravityCLI, host: "antigravity-cli", processID: 42,
                                         cwdHashSalt: "salt", now: { stamp })
        return try #require(try HookAdapterMapper.antigravityEvent(from: data, context: context))
    }

    @Test func quickFollowUpAndLateStopStaySeparate() throws {
        let engine = LeaseEngine()
        let stop = try event("Stop", 2)
        engine.apply(try event("PreInvocation", 1), at: at(1))
        engine.apply(stop, at: at(2))
        #expect(!engine.aggregateHoldState(at: at(2)).shouldHold)
        engine.apply(try event("PreInvocation", 3), at: at(3))
        engine.apply(stop, at: at(4))
        engine.apply(try event("status", 2, ["agent_state": "idle"]), at: at(5))
        #expect(engine.aggregateHoldState(at: at(5)).shouldHold)
        engine.releaseAll(at: at(6))
        engine.apply(try event("PreInvocation", 5), at: at(7))
        engine.apply(try event("PreInvocation", 7, ["invocationNum": 1]), at: at(7))
        engine.apply(try event("Stop", 7, ["fullyIdle": false]), at: at(7))
        engine.apply(try event("PreInvocation", 8, child: true), at: at(8))
        #expect(!engine.aggregateHoldState(at: at(8)).shouldHold)
        engine.apply(try event("PreInvocation", 9), at: at(9))
        #expect(engine.aggregateHoldState(at: at(9)).shouldHold)
    }

    @Test(arguments: ["working", "tool_use"])
    func permissionWaitResumesAndEscapeReleasesWithoutStop(_ resumed: String) throws {
        let engine = LeaseEngine()
        let working = ["agent_state": "working"]
        engine.apply(try event("status", 1, working), at: at(1))
        #expect(engine.sessions.isEmpty)
        engine.apply(try event("PreInvocation", 2), at: at(2))
        engine.apply(try event("PreToolUse", 3, ["toolCall": ["name": "run_command", "id": "tool"]]), at: at(3))
        engine.apply(try event("status", 4, ["agent_state": "tool_use", "tool_confirmation_pending": true]), at: at(4))
        #expect(engine.aggregateHoldState(at: at(5)).shouldHold)
        #expect(!engine.aggregateHoldState(at: at(905)).shouldHold)
        engine.apply(try event("status", 906, ["agent_state": resumed]), at: at(906))
        #expect(engine.aggregateHoldState(at: at(906)).shouldHold)
        engine.apply(try event("status", 907, ["agent_state": "idle"]), at: at(907))
        engine.apply(try event("status", 908, working), at: at(908))
        #expect(!engine.aggregateHoldState(at: at(908)).shouldHold)
        #expect(engine.sessions.first?.process?.pid == 42)
    }

    @Test func terminalRepaintsCannotAnswerAQuestion() throws {
        let engine = LeaseEngine()
        let question = ["toolCall": ["name": "ask_question", "id": "q"]]
        engine.apply(try event("PreInvocation", 1), at: at(1))
        engine.apply(try event("PreToolUse", 2, question), at: at(2))
        let repaint = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 1, newestDescendantStart: at(3))
        engine.refresh(at: at(4)) { _ in repaint }
        #expect(engine.activity(of: engine.sessions[0], at: at(4)) == .waitingForUser)
        engine.apply(try event("status", 5, ["agent_state": "working"]), at: at(5))
        engine.apply(try event("status", 6, ["agent_state": "tool_use"]), at: at(6))
        #expect(!engine.aggregateHoldState(at: at(905)).shouldHold)
        engine.apply(try event("PostToolUse", 906, question), at: at(906))
        #expect(engine.aggregateHoldState(at: at(906)).shouldHold)
    }

    @Test func interimStopAndChildCompletionCannotVerifyOrReleaseTheParent() throws {
        var check = TurnCheck()
        let engine = LeaseEngine()
        let events = try [
            event("PreInvocation", 1),
            event("PreInvocation", 2, child: true),
            event("Stop", 3, ["fullyIdle": false]),
            event("Stop", 4, child: true),
            event("PreInvocation", 5)
        ]
        for e in events {
            engine.apply(e, at: at(10))
            #expect(engine.aggregateHoldState(at: at(10)).deskSessionIDs.count == 1)
            let verified = check.accept(e, installedAt: at(0), now: at(10))
            #expect(!verified)
        }
        let stop = try event("Stop", 6)
        engine.apply(stop, at: at(10))
        let verified = check.accept(stop, installedAt: at(0), now: at(10))
        #expect(verified)
        #expect(!engine.aggregateHoldState(at: at(10)).shouldHold)
    }

    @Test func cancelReturnsVerificationToWaitingWithoutLosingTheNextStart() throws {
        var check = TurnCheck()
        let idle = try event("status", 2, ["agent_state": "idle"])
        _ = check.accept(try event("PreInvocation", 1), installedAt: at(0), now: at(4))
        _ = check.accept(idle, installedAt: at(0), now: at(4))
        #expect(check.progress(for: at(0)) == .waiting)
        _ = check.accept(try event("PreInvocation", 3), installedAt: at(0), now: at(4))
        _ = check.accept(idle, installedAt: at(0), now: at(4))
        #expect(check.progress(for: at(0)) == .started(otherStop: false))
    }

    @Test func sharedHooksIgnoreOtherProductsAndReduceTerminalUpdates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let spool = EventSpool(directory: dir)
        let context = HookAdapterContext(agent: .antigravityCLI, host: "antigravity-cli")
        for fields in [#""task_count":1"#, #""pending_input_count":1"#, #""subagents":[{"status":"running"}]"#] {
            let input = #"{"conversation_id":"\#(id)","agent_state":"idle",\#(fields)}"#
            #expect(try HookAdapterMapper.antigravityEvent(from: Data(input.utf8), context: context) == nil)
        }
        for host in ["antigravity-ide", "antigravity-acp", "antigravity-beta", "not-antigravity"] {
            let input = #"{"hookEventName":"PreInvocation","invocationNum":0,"conversationId":"\#(id)","transcriptPath":"/test/\#(host)/brain/\#(id)/logs/t"}"#
            #expect(try HookAdapterMapper.antigravityEvent(from: Data(input.utf8), context: context) == nil)
        }
        try spool.write(event("PreInvocation", 1))
        try spool.write(event("status", 2, ["agent_state": "working"]))
        try spool.write(event("status", 3, ["agent_state": "idle"]))
        let events = spool.drain()
        #expect(events.map(\.event) == [.turnStarted, .sessionIdle])
        let data = try JSONEncoder().encode(events)
        #expect(!String(decoding: data, as: UTF8.self).contains("private"))
    }

    @Test func desktopAndTerminalCanWorkOnTheSameConversationIndependently() throws {
        let engine = LeaseEngine()
        let path = "/Users/private/.gemini/antigravity/brain/\(id)/.system_generated/logs/transcript.jsonl"
        let start = try event("PreInvocation", 1, ["transcriptPath": path, "initialNumSteps": 5])
        #expect(start.agent == .antigravityDesktop && start.host == "antigravity-desktop")
        #expect(start.antigravityTurn == AntigravityTurn(profileID: nil, minimumSteps: 5))
        let data = try JSONEncoder().encode(start)
        #expect(!String(decoding: data, as: UTF8.self).contains("private"))
        engine.apply(try JSONDecoder().decode(HookAdapterEvent.self, from: data), at: at(1))
        engine.apply(try event("PreInvocation", 2), at: at(2))
        #expect(engine.aggregateHoldState(at: at(2)).deskSessionIDs.count == 2)
        engine.apply(try event("status", 3, ["agent_state": "idle"]), at: at(3))
        #expect(engine.sessions.filter(\.hasOpenWork).map(\.agent) == [.antigravityDesktop])
        engine.apply(try event("Stop", 4, ["transcriptPath": path, "terminationReason": "USER_CANCELED"]), at: at(4))
        #expect(!engine.aggregateHoldState(at: at(4)).shouldHold)
    }

    @Test func desktopHoldEndsWhenTheWorkerExitsBeforeItsSecondHook() throws {
        let engine = LeaseEngine()
        let worker = ProcessRef(pid: 42)
        let window = ProcessRef(pid: 41)
        let context = HookAdapterContext(agent: .antigravityCLI, host: "antigravity-cli",
                                         processID: worker.pid, ancestry: [worker, window])
        let input = #"{"hookEventName":"PreInvocation","invocationNum":0,"conversationId":"\#(id)","transcriptPath":"/test/antigravity/brain/\#(id)/logs/t"}"#
        let start = try #require(try HookAdapterMapper.antigravityEvent(from: Data(input.utf8), context: context))
        let now = Date()
        engine.apply(start, at: now)
        #expect(engine.aggregateHoldState(at: now).shouldHold)
        engine.processExited(worker, at: now, isAlive: { $0 == window })
        #expect(!engine.aggregateHoldState(at: now).shouldHold)
    }

    @Test func desktopListsOnlyItsOwnWorkerOnce() {
        let app = "/Applications/Antigravity.app/Contents"
        let server = "/Resources/bin/language_server"
        let snapshots: [ProcessSnapshot] = [
            .init(pid: 10, processName: "Antigravity", executablePath: app + "/MacOS/Antigravity"),
            .init(pid: 11, parentPID: 10, processName: "language_server", executablePath: app + server),
            .init(pid: 12, parentPID: 10, processName: "language_server", executablePath: "/other" + server),
            .init(pid: 13, processName: "Antigravity IDE", executablePath: "/IDE.app/Contents/MacOS/Antigravity IDE"),
            .init(pid: 14, parentPID: 13, processName: "language_server", executablePath: "/IDE.app/Contents" + server),
            .init(pid: 15, processName: "language_server")
        ]
        let found = AgentProcessDetector().observations(in: snapshots)
        #expect(found.map(\.agent) == [.antigravityDesktop])
        #expect(found.map(\.snapshot.pid) == [11])
    }
}
