import CryptoKit
import Foundation

public enum HookAdapterEventKind: String, Codable, CaseIterable, Equatable, Sendable {
    case sessionStarted = "session_started"
    case turnStarted = "turn_started"
    case toolStarted = "tool_started"
    case toolFinishedContinuing = "tool_finished_continuing"
    case toolFailedContinuing = "tool_failed_continuing"
    case agentResumed = "agent_resumed"
    /// Any other sign that the turn is still running, such as a model request.
    case activity = "activity"
    /// The agent is blocked on the user, for example at a permission prompt.
    case waitingForUser = "waiting_for_user"
    case turnFinished = "turn_finished"
    case turnFailed = "turn_failed"
    case turnInterrupted = "turn_interrupted"
    /// The agent reports that it is sitting idle at its prompt.
    case sessionIdle = "session_idle"
    case subagentStarted = "subagent_started"
    case subagentFinished = "subagent_finished"
    case sessionFinished = "session_finished"

    /// A signal that can start or refresh work. Codex approves each hook
    /// separately, so a session opening or a completion alone cannot prove this.
    var reportsWork: Bool {
        switch self {
        case .turnStarted, .agentResumed, .toolStarted, .toolFinishedContinuing, .toolFailedContinuing,
             .activity, .subagentStarted:
            true
        case .sessionStarted, .waitingForUser, .turnFinished, .turnFailed, .turnInterrupted,
             .sessionIdle, .subagentFinished, .sessionFinished:
            false
        }
    }
}

/// The entire persisted event. Optional live previews travel separately and
/// are never encoded in an event, even when the app is running.
public struct HookAdapterEvent: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var agent: AgentKind
    public var host: String
    public var event: HookAdapterEventKind
    public var pid: Int32?
    public var processStartTime: Date?
    /// The agent's session (conversation) id.
    public var integrationSessionId: String?
    /// The agent's id for one turn within the session.
    public var turnID: String?
    public var subagentID: String?
    /// The agent's id for one tool call, shared by its start and finish hooks.
    public var toolID: String?
    /// Distinguishes a completed model request from fresh model activity.
    /// Optional so both older and newer adapters can use the same spool.
    public var isModelResponse: Bool?
    /// First step for Desktop or T3, plus T3’s opaque profile ID when applicable.
    var antigravityTurn: AntigravityTurn?
    /// Ancestors of the hook process, nearest first, with leading shells removed.
    public var ancestry: [ProcessRef]?
    /// Background agents still running when the turn ended.
    public var backgroundAgentTasks: Int?
    /// Other background tasks (shells, monitors) still running when the turn ended.
    public var backgroundOtherTasks: Int?
    public var cwdHash: String?
    public var occurredAt: Date?
    public var eventID: String

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case agent
        case host
        case event
        case pid
        case processStartTime
        case integrationSessionId
        case turnID = "turnId"
        case subagentID = "subagentId"
        case toolID = "toolId"
        case isModelResponse
        case antigravityTurn = "acpTurn" // Preserve events queued by v0.6.1.
        case ancestry
        case backgroundAgentTasks
        case backgroundOtherTasks
        case cwdHash
        case occurredAt
        case eventID = "eventId"
    }

    public init(
        schemaVersion: Int = HookAdapterEvent.currentSchemaVersion,
        agent: AgentKind,
        host: String,
        event: HookAdapterEventKind,
        pid: Int32? = nil,
        processStartTime: Date? = nil,
        integrationSessionId: String? = nil,
        turnID: String? = nil,
        subagentID: String? = nil,
        toolID: String? = nil,
        isModelResponse: Bool? = nil,
        ancestry: [ProcessRef]? = nil,
        backgroundAgentTasks: Int? = nil,
        backgroundOtherTasks: Int? = nil,
        cwdHash: String? = nil,
        occurredAt: Date? = nil,
        eventID: String = UUID().uuidString
    ) {
        self.schemaVersion = schemaVersion
        self.agent = agent
        self.host = host
        self.event = event
        self.pid = pid
        self.processStartTime = processStartTime
        self.integrationSessionId = integrationSessionId
        self.turnID = turnID
        self.subagentID = subagentID
        self.toolID = toolID
        self.isModelResponse = isModelResponse
        self.ancestry = ancestry
        self.backgroundAgentTasks = backgroundAgentTasks
        self.backgroundOtherTasks = backgroundOtherTasks
        self.cwdHash = cwdHash
        self.occurredAt = occurredAt
        self.eventID = eventID
    }
}

public enum HookAdapterError: Error, Equatable, LocalizedError {
    case invalidPayload
    case unsupportedAgent(String)
    case unsupportedEvent(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPayload:
            "Hook adapter payload was not valid JSON."
        case .unsupportedAgent(let agent):
            "Unsupported hook adapter agent: \(agent)."
        case .unsupportedEvent(let event):
            "Unsupported hook adapter event: \(event)."
        }
    }
}

public struct HookAdapterContext: Sendable {
    public var agent: AgentKind
    public var host: String
    public var processID: Int32?
    public var processStartTime: Date?
    /// Ancestors of the hook process, nearest first, with leading shells removed.
    public var ancestry: [ProcessRef]
    public var cwdHashSalt: String?
    public var now: @Sendable () -> Date
    public var eventIDProvider: @Sendable () -> String

    public init(
        agent: AgentKind,
        host: String,
        processID: Int32? = Int32(ProcessInfo.processInfo.processIdentifier),
        processStartTime: Date? = nil,
        ancestry: [ProcessRef] = [],
        cwdHashSalt: String? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        eventIDProvider: @escaping @Sendable () -> String = { UUID().uuidString }
    ) {
        self.agent = agent
        self.host = host
        self.processID = processID
        self.processStartTime = processStartTime
        self.ancestry = ancestry
        self.cwdHashSalt = cwdHashSalt
        self.now = now
        self.eventIDProvider = eventIDProvider
    }
}

public enum HookAdapterMapper {
    public static func claudeCodeEvent(
        from data: Data,
        context: HookAdapterContext
    ) throws -> HookAdapterEvent? {
        guard context.agent == .claudeCode else {
            throw HookAdapterError.unsupportedAgent(context.agent.rawValue)
        }

        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HookAdapterError.invalidPayload
        }

        guard let nativeEvent = payload["hook_event_name"] as? String else {
            throw HookAdapterError.invalidPayload
        }

        guard let event = claudeEventKind(for: nativeEvent, payload: payload) else {
            return nil
        }

        var backgroundAgentTasks: Int?
        var backgroundOtherTasks: Int?
        if event == .turnFinished, let tasks = payload["background_tasks"] as? [[String: Any]] {
            let agentTasks = tasks.filter { task in
                claudeAgentTaskTypes.contains((task["type"] as? String ?? "").lowercased())
            }.count
            backgroundAgentTasks = agentTasks
            backgroundOtherTasks = tasks.count - agentTasks
        }

        return HookAdapterEvent(
            agent: .claudeCode,
            host: context.host,
            event: event,
            pid: context.processID,
            processStartTime: context.processStartTime,
            integrationSessionId: nonEmptyString(payload["session_id"]),
            turnID: nonEmptyString(payload["prompt_id"]),
            subagentID: nonEmptyString(payload["agent_id"]),
            toolID: nonEmptyString(payload["tool_use_id"]),
            ancestry: context.ancestry.isEmpty ? nil : context.ancestry,
            backgroundAgentTasks: backgroundAgentTasks,
            backgroundOtherTasks: backgroundOtherTasks,
            cwdHash: cwdHash(from: payload, salt: context.cwdHashSalt),
            occurredAt: context.now(),
            eventID: eventID(from: payload, salt: context.cwdHashSalt, fallback: context.eventIDProvider)
        )
    }

    /// Codex's older `notify` program. It reports only that a turn completed.
    public static func codexNotifyEvent(
        from notificationPayload: String,
        context: HookAdapterContext
    ) throws -> HookAdapterEvent? {
        guard context.agent == .codexCLI else {
            throw HookAdapterError.unsupportedAgent(context.agent.rawValue)
        }

        guard let data = notificationPayload.data(using: .utf8),
              let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HookAdapterError.invalidPayload
        }

        let type = payload["type"] as? String
        guard type == "agent-turn-complete" else {
            return nil
        }

        let turnID = nonEmptyString(payload["turn-id"]) ?? nonEmptyString(payload["turn_id"])
        // A notify chain can run under a desktop host long after the agent
        // exits. It can close a named turn but cannot identify its process.
        return HookAdapterEvent(
            agent: .codexCLI,
            host: context.host,
            event: .turnFinished,
            integrationSessionId: nonEmptyString(payload["session_id"]) ?? nonEmptyString(payload["thread-id"]),
            turnID: turnID,
            occurredAt: context.now(),
            eventID: turnID.map { "codex-\($0)" } ?? context.eventIDProvider()
        )
    }

    public static func codexHookEvent(
        from data: Data,
        context: HookAdapterContext
    ) throws -> HookAdapterEvent? {
        guard context.agent == .codexCLI else {
            throw HookAdapterError.unsupportedAgent(context.agent.rawValue)
        }

        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HookAdapterError.invalidPayload
        }

        guard let nativeEvent = payload["hook_event_name"] as? String else {
            throw HookAdapterError.invalidPayload
        }

        guard let event = codexHookEventMap[nativeEvent] else {
            return nil
        }

        return HookAdapterEvent(
            agent: .codexCLI,
            host: context.host,
            event: event,
            pid: context.processID,
            processStartTime: context.processStartTime,
            integrationSessionId: nonEmptyString(payload["session_id"]),
            turnID: nonEmptyString(payload["turn_id"]) ?? nonEmptyString(payload["turn-id"]),
            subagentID: nonEmptyString(payload["agent_id"]),
            toolID: nonEmptyString(payload["tool_use_id"]),
            isModelResponse: nativeEvent == "PostModelRequest" ? true : nil,
            ancestry: context.ancestry.isEmpty ? nil : context.ancestry,
            cwdHash: cwdHash(from: payload, salt: context.cwdHashSalt),
            occurredAt: context.now(),
            eventID: codexEventID(from: payload, salt: context.cwdHashSalt, fallback: context.eventIDProvider)
        )
    }

    /// The hook events AgentWake asks Claude Code to send.
    public static let claudeHookEventNames = [
        "SessionStart",
        "UserPromptSubmit",
        "PreToolUse",
        "PostToolUse",
        "PostToolUseFailure",
        "PermissionRequest",
        "Notification",
        "SubagentStart",
        "SubagentStop",
        "Stop",
        "StopFailure",
        "SessionEnd"
    ]

    /// The hook events AgentWake asks Codex to send.
    public static let codexHookEventNames = [
        "SessionStart",
        "UserPromptSubmit",
        "PreToolUse",
        "PostToolUse",
        "PermissionRequest",
        "PostModelRequest",
        "SubagentStart",
        "SubagentStop",
        "Stop",
        "Interrupt",
        "SessionEnd"
    ]

    private static func claudeEventKind(for nativeEvent: String, payload: [String: Any]) -> HookAdapterEventKind? {
        switch nativeEvent {
        case "SessionStart":
            return .sessionStarted
        case "UserPromptSubmit":
            return .turnStarted
        case "PreToolUse":
            return .toolStarted
        case "PostToolUse":
            return .toolFinishedContinuing
        case "PostToolUseFailure":
            return .toolFailedContinuing
        case "PostToolBatch":
            return .activity
        case "PermissionRequest":
            return .waitingForUser
        case "Notification":
            let type = (payload["notification_type"] as? String) ?? (payload["type"] as? String) ?? ""
            switch type {
            case "permission_prompt", "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input":
                return .waitingForUser
            case "idle_prompt":
                // Sent about a minute after the agent finishes and nothing is
                // running in the background. Also covers a turn ended with Esc,
                // which sends no Stop.
                return .sessionIdle
            default:
                return nil
            }
        case "SubagentStart":
            return .subagentStarted
        case "SubagentStop":
            return .subagentFinished
        case "Stop":
            return .turnFinished
        case "StopFailure":
            return .turnFailed
        case "SessionEnd":
            return .sessionFinished
        default:
            return nil
        }
    }

    /// Background task types that mean an agent is still working after `Stop`.
    private static let claudeAgentTaskTypes: Set<String> = [
        "subagent", "workflow", "teammate", "cloud session"
    ]

    private static let codexHookEventMap: [String: HookAdapterEventKind] = [
        "SessionStart": .sessionStarted,
        "UserPromptSubmit": .turnStarted,
        "PreToolUse": .toolStarted,
        "PostToolUse": .toolFinishedContinuing,
        "PermissionRequest": .waitingForUser,
        "PreModelRequest": .activity,
        "PostModelRequest": .activity,
        "SubagentStart": .subagentStarted,
        "SubagentStop": .subagentFinished,
        "Stop": .turnFinished,
        "Interrupt": .turnInterrupted,
        "SessionEnd": .sessionFinished
    ]

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else {
            return nil
        }
        return string
    }

    private static func eventID(
        from payload: [String: Any],
        salt: String?,
        fallback: @Sendable () -> String
    ) -> String {
        if let eventID = payload["event_id"] as? String, !eventID.isEmpty {
            return eventID
        }

        if let salt,
           !salt.isEmpty,
           let hookEvent = payload["hook_event_name"] as? String,
           let toolUseID = payload["tool_use_id"] as? String,
           !toolUseID.isEmpty {
            let sessionID = payload["session_id"] as? String ?? "unknown-session"
            return "claude-\(CWDHash.hmacSHA256("\(sessionID):\(hookEvent):\(toolUseID)", salt: salt))"
        }

        return fallback()
    }

    private static func codexEventID(
        from payload: [String: Any],
        salt: String?,
        fallback: @Sendable () -> String
    ) -> String {
        guard let salt,
              !salt.isEmpty,
              let hookEvent = payload["hook_event_name"] as? String,
              !hookEvent.isEmpty else {
            return fallback()
        }

        let occurrenceFields = [
            ("event_id", payload["event_id"] as? String),
            ("session_id", payload["session_id"] as? String),
            ("turn_id", payload["turn_id"] as? String ?? payload["turn-id"] as? String),
            ("tool_use_id", payload["tool_use_id"] as? String),
            ("source", payload["source"] as? String)
        ]
        let occurrenceParts = occurrenceFields.compactMap { name, value -> String? in
            guard let value, !value.isEmpty else {
                return nil
            }
            return "\(name)=\(value)"
        }

        guard !occurrenceParts.isEmpty else {
            return fallback()
        }

        let replayKey = ([hookEvent] + occurrenceParts).joined(separator: ":")
        return "codex-\(CWDHash.hmacSHA256(replayKey, salt: salt))"
    }

    private static func cwdHash(from payload: [String: Any], salt: String?) -> String? {
        guard let cwd = payload["cwd"] as? String, let salt else {
            return nil
        }

        return CWDHash.hmacSHA256(cwd, salt: salt)
    }
}

public enum CWDHash {
    public static func hmacSHA256(_ value: String, salt: String) -> String {
        hmacSHA256(Data(value.utf8), salt: salt)
    }

    public static func hmacSHA256(_ data: Data, salt: String) -> String {
        let key = SymmetricKey(data: Data(salt.utf8))
        let code = HMAC<SHA256>.authenticationCode(for: data, using: key)
        return code.map { String(format: "%02x", $0) }.joined()
    }
}

public final class CWDHashSaltStore {
    private let paths: AgentWakePaths
    private let fileManager: FileManager

    public init(paths: AgentWakePaths = .defaultPaths(), fileManager: FileManager = .default) {
        self.paths = paths
        self.fileManager = fileManager
    }

    public func loadOrCreateSalt() throws -> String {
        if fileManager.fileExists(atPath: paths.cwdHashSaltURL.path) {
            return try String(contentsOf: paths.cwdHashSaltURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let salt = UUID().uuidString + UUID().uuidString
        try AtomicFileWriter.write(Data(salt.utf8), to: paths.cwdHashSaltURL, fileManager: fileManager)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.cwdHashSaltURL.path)
        return salt
    }
}

public struct HookAdapterRunResult: Equatable, Sendable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String

    public init(exitCode: Int32 = 0, stdout: String = "", stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Runs one hook invocation: reduce the payload to an event and hand it off.
/// Every failure is swallowed. A hook must never fail or slow down the agent.
public final class HookAdapterRunner {
    private let deliver: (HookAdapterEvent, Data?) throws -> Void

    public init(spool: EventSpool = EventSpool()) {
        self.deliver = { event, input in
            // One global Antigravity hook receives both products. Discard
            // unconnected sessions before any metadata or preview is sent.
            if event.agent.isAntigravity, let paths = spool.paths {
                guard AgentWakeSettings.forHook(at: paths)?.monitorsHooks(for: event.agent) == true else { return }
            }
            try spool.write(event) { name in
                guard event.event == .turnStarted, event.integrationSessionId != nil,
                      event.subagentID == nil, let paths = spool.paths, let input else { return }
                TaskPreviewPipe.send(input, for: event.agent, name: name, paths: paths)
            }
        }
    }

    public init(deliver: @escaping (HookAdapterEvent) throws -> Void) {
        self.deliver = { event, _ in try deliver(event) }
    }

    public func runClaudeCodeHook(
        stdin: Data,
        context: HookAdapterContext
    ) -> HookAdapterRunResult {
        if let event = try? HookAdapterMapper.claudeCodeEvent(from: stdin, context: context) {
            try? deliver(event, stdin)
        }
        return HookAdapterRunResult()
    }

    public func runCodexNotify(
        payload: String,
        context: HookAdapterContext,
        forwardNotifyCommand: [String] = []
    ) -> HookAdapterRunResult {
        if let event = try? HookAdapterMapper.codexNotifyEvent(from: payload, context: context) {
            try? deliver(event, nil)
        }

        forwardCodexNotifyIfNeeded(command: forwardNotifyCommand, payload: payload)
        return HookAdapterRunResult()
    }

    public func runCodexHook(
        stdin: Data,
        context: HookAdapterContext
    ) -> HookAdapterRunResult {
        if let event = try? HookAdapterMapper.codexHookEvent(from: stdin, context: context) {
            try? deliver(event, stdin)
        }
        return HookAdapterRunResult()
    }

    public func runAntigravityHook(stdin: Data, context: HookAdapterContext) -> HookAdapterRunResult {
        if let event = try? HookAdapterMapper.antigravityEvent(from: stdin, context: context) {
            try? deliver(event, stdin)
        }
        return HookAdapterRunResult()
    }

    /// Passes the notification on to the program the user had configured before
    /// AgentWake. It inherits this process's output streams and is not waited
    /// for, so it behaves as if Codex had started it directly.
    private func forwardCodexNotifyIfNeeded(command: [String], payload: String) {
        guard let executable = command.first else {
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(command.dropFirst()) + [payload]
        try? process.run()
    }
}
