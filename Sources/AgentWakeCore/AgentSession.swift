import Foundation

public enum AgentKind: String, Codable, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case claudeCode = "claude-code"
    case codexCLI = "codex-cli"

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .claudeCode:
            "Claude Code"
        case .codexCLI:
            "Codex CLI"
        }
    }

    public var defaultExecutableNames: Set<String> {
        switch self {
        case .claudeCode:
            ["claude", "claude-code"]
        case .codexCLI:
            ["codex", "codex-aarch64-apple-darwin", "codex-x86_64-apple-darwin"]
        }
    }

    public init?(agentID: String) {
        self.init(rawValue: agentID)
    }
}

public struct AgentAggregateHoldState: Equatable, Sendable {
    public var shouldHold: Bool
    public var heldSessionIDs: [UUID]
    public var isPaused: Bool
    public var isSafetyCutoffActive: Bool
    public var isManuallyKeepingAwake: Bool
    public var manualKeepAwakeExpiresAt: Date?

    public init(
        shouldHold: Bool,
        heldSessionIDs: [UUID],
        isPaused: Bool = false,
        isSafetyCutoffActive: Bool = false,
        isManuallyKeepingAwake: Bool = false,
        manualKeepAwakeExpiresAt: Date? = nil
    ) {
        self.shouldHold = shouldHold
        self.heldSessionIDs = heldSessionIDs
        self.isPaused = isPaused
        self.isSafetyCutoffActive = isSafetyCutoffActive
        self.isManuallyKeepingAwake = isManuallyKeepingAwake
        self.manualKeepAwakeExpiresAt = manualKeepAwakeExpiresAt
    }
}
