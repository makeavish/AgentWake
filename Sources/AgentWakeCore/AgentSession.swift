import Foundation

public enum AgentKind: String, Codable, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case claudeCode = "claude-code"
    case codexCLI = "codex-cli"
    case antigravityCLI = "antigravity-cli"
    case antigravityDesktop = "antigravity-desktop"

    public var id: String {
        rawValue
    }

    public var isAntigravity: Bool {
        self == .antigravityCLI || self == .antigravityDesktop
    }

    public var displayName: String {
        switch self {
        case .claudeCode:
            "Claude Code"
        case .codexCLI:
            "Codex CLI"
        case .antigravityCLI:
            "Antigravity CLI"
        case .antigravityDesktop:
            "Antigravity Desktop"
        }
    }

    public var defaultExecutableNames: Set<String> {
        switch self {
        case .claudeCode:
            ["claude", "claude-code"]
        case .codexCLI:
            ["codex", "codex-aarch64-apple-darwin", "codex-x86_64-apple-darwin"]
        case .antigravityCLI:
            ["agy"]
        case .antigravityDesktop:
            ["language_server"]
        }
    }

    public init?(agentID: String) {
        self.init(rawValue: agentID)
    }
}

public struct AgentAggregateHoldState: Equatable, Sendable {
    public var shouldHold: Bool
    public var heldSessionIDs: [UUID]
    /// The subset currently contributing through native agent activity.
    public var deskSessionIDs: Set<UUID>
    public var isPaused: Bool
    public var isSafetyCutoffActive: Bool
    public var isManuallyKeepingAwake: Bool
    public var manualKeepAwakeExpiresAt: Date?

    public init(
        shouldHold: Bool,
        heldSessionIDs: [UUID],
        deskSessionIDs: Set<UUID>? = nil,
        isPaused: Bool = false,
        isSafetyCutoffActive: Bool = false,
        isManuallyKeepingAwake: Bool = false,
        manualKeepAwakeExpiresAt: Date? = nil
    ) {
        self.shouldHold = shouldHold
        self.heldSessionIDs = heldSessionIDs
        self.deskSessionIDs = deskSessionIDs ?? Set(heldSessionIDs)
        self.isPaused = isPaused
        self.isSafetyCutoffActive = isSafetyCutoffActive
        self.isManuallyKeepingAwake = isManuallyKeepingAwake
        self.manualKeepAwakeExpiresAt = manualKeepAwakeExpiresAt
    }
}
