import Foundation

public enum AgentWakeState: String, CaseIterable, Equatable, Identifiable, Sendable {
    case idle
    case active
    case paused
    /// Something should be keeping the Mac awake, but the system refused the request.
    case failed

    public var id: String {
        rawValue
    }

    public var menuTitle: String {
        switch self {
        case .idle:
            "Idle"
        case .active:
            "Keeping Mac awake"
        case .paused:
            "Paused"
        case .failed:
            "Could not keep Mac awake"
        }
    }

    public var placeholderDetail: String {
        switch self {
        case .idle:
            "No agent is working"
        case .active:
            "Keeping this Mac awake for agent work"
        case .paused:
            "Sleep protection paused"
        case .failed:
            "macOS refused the request to stay awake. The Mac may sleep."
        }
    }

    /// `assertionHeld` is what the system actually granted. Pass nil when unknown.
    public static func derived(
        from holdState: AgentAggregateHoldState,
        assertionHeld: Bool? = nil
    ) -> AgentWakeState {
        if holdState.isPaused || holdState.isSafetyCutoffActive {
            return .paused
        }

        guard holdState.shouldHold else {
            return .idle
        }
        return assertionHeld == false ? .failed : .active
    }
}
