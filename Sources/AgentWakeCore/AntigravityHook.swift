import Foundation

extension HookAdapterEvent {
    var isAntigravityStatus: Bool { agent.isAntigravity && host == "antigravity-status" }
}

extension HookAdapterMapper {
    /// The native hooks are shared by the App, IDE and CLI. Check the product
    /// directory in the supplied metadata without opening a transcript.
    static func antigravityEvent(from data: Data, context: HookAdapterContext) throws -> HookAdapterEvent? {
        guard context.agent.isAntigravity else { throw HookAdapterError.unsupportedAgent(context.agent.id) }
        let input = try JSONDecoder().decode(AntigravityInput.self, from: data)
        guard let name = input.hookEventName else {
            return context.agent == .antigravityCLI ? input.statusEvent(context) : nil
        }
        guard let id = input.conversationId, let path = input.transcriptPath else { return nil }
        let suffix = "/brain/\(id.uuidString.lowercased())/"
        let profile = AntigravityTurn.t3Profile(in: path, suffix: suffix)
        // Keep the existing installed command. The payload, not the command's
        // legacy --agent value, identifies the product that ran the hook.
        let agent: AgentKind
        if profile != nil || path.contains("/antigravity-cli" + suffix) {
            agent = .antigravityCLI
        } else if path.contains("/antigravity" + suffix) {
            agent = .antigravityDesktop
        } else {
            return nil
        }

        let root = input.rootConversationId ?? id
        let child = root != id
        let kind: HookAdapterEventKind
        var background: Int?
        switch name {
        case "PreInvocation":
            guard let number = input.invocationNum, number >= 0 else { return nil }
            // The counter resets on every prompt, including after Esc.
            kind = child ? .subagentStarted : (number == 0 ? .turnStarted : .activity)
        case "PreToolUse", "PostToolUse":
            guard !child, let tool = input.toolCall else { return nil }
            if name == "PostToolUse" {
                kind = .toolFinishedContinuing
            } else {
                kind = tool.name == "ask_question" ? .waitingForUser : .toolStarted
            }
        case "Stop":
            guard let idle = input.fullyIdle else { return nil }
            if child {
                guard idle else { return nil }
                kind = .subagentFinished
            } else if !idle {
                // Only a boolean is available. Use the bounded background
                // grace until another invocation or a definitive idle report.
                kind = .turnFinished
                background = 1
            } else {
                background = 0
                switch input.terminationReason {
                case "USER_CANCELED", "TERMINAL_CUSTOM_HOOK": kind = .turnInterrupted
                case "ERROR", "MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS", "MAX_TOKEN_BUDGET_EXCEEDED":
                    kind = .turnFailed
                default: kind = .turnFinished
                }
            }
        default: return nil
        }
        var event = HookAdapterEvent(
            agent: agent, host: agent.id, event: kind,
            pid: context.processID, processStartTime: context.processStartTime,
            integrationSessionId: root.uuidString.lowercased(),
            subagentID: child ? id.uuidString.lowercased() : nil,
            toolID: input.toolCall?.id,
            // Desktop runs hooks from its worker. The window can outlive it
            // and must never inherit the hold if the worker exits early.
            ancestry: agent == .antigravityDesktop || context.ancestry.isEmpty ? nil : context.ancestry,
            backgroundAgentTasks: background == 0 ? 0 : nil, backgroundOtherTasks: background,
            cwdHash: context.cwdHashSalt.flatMap { salt in input.cwd.map { CWDHash.hmacSHA256($0, salt: salt) } },
            occurredAt: context.now(), eventID: context.eventIDProvider()
        )
        if !child, agent == .antigravityDesktop || profile != nil, let steps = input.initialNumSteps, steps > 0 {
            event.antigravityTurn = AntigravityTurn(profileID: profile, minimumSteps: steps)
        }
        return event
    }
}

/// Decode only what affects a hold. Neither hook input nor the terminal's
/// account, model, title and usage data belong in the event spool.
private struct AntigravityInput: Decodable {
    struct Tool: Decodable { var id: String?; var name: String }
    struct Subagent: Decodable { var status: String }
    var hookEventName: String?
    var conversationId: UUID?
    var rootConversationId: UUID?
    var transcriptPath: String?
    var cwd: String?
    var invocationNum: Int?
    var initialNumSteps: Int?
    var toolCall: Tool?
    var fullyIdle: Bool?
    var terminationReason: String?

    var conversation_id: UUID?
    var agent_state: String?
    var tool_confirmation_pending: Bool?
    var pending_input_count: Int?
    var task_count: Int?
    var subagents: [Subagent]?

    func statusEvent(_ context: HookAdapterContext) -> HookAdapterEvent? {
        guard let id = conversation_id else { return nil }
        let kind: HookAdapterEventKind
        if tool_confirmation_pending == true || agent_state == "reviewing" {
            kind = .waitingForUser
        } else if agent_state == "working" || agent_state == "tool_use" {
            kind = .agentResumed
        } else if agent_state == "idle" || agent_state == "error" {
            guard (pending_input_count ?? 0) == 0, (task_count ?? 0) == 0,
                  subagents?.contains(where: { $0.status != "completed" }) != true else { return nil }
            kind = .sessionIdle
        } else {
            return nil
        }
        // A terminal may detach from a shared server. Only native hooks
        // identify the process whose exit ends the work.
        return HookAdapterEvent(agent: .antigravityCLI, host: "antigravity-status", event: kind,
                                integrationSessionId: id.uuidString.lowercased(),
                                occurredAt: context.now(), eventID: context.eventIDProvider())
    }
}
