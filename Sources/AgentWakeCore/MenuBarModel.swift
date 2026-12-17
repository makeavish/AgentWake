import Foundation

public enum MenuBarItemKind: Equatable, Sendable {
    case status
    case diagnostic
    case separator
    case pauseProtection
    case resumeProtection
    case keepMacActive
    case stopKeepingMacActive
    case protectDetectedSessions
    case closedLidEnable
    case closedLidDisable
    case integrationStatus(String)
    case repairIntegrations
    case settings
    case quit
}

public struct MenuBarItem: Equatable, Sendable {
    public let title: String
    public let detail: String?
    public let isEnabled: Bool
    public let kind: MenuBarItemKind

    public init(
        title: String,
        detail: String? = nil,
        isEnabled: Bool,
        kind: MenuBarItemKind
    ) {
        self.title = title
        self.detail = detail
        self.isEnabled = isEnabled
        self.kind = kind
    }
}

public struct MenuBarSnapshot: Equatable, Sendable {
    public let currentState: AgentWakeState
    public let statusItemAccessibilityTitle: String
    public let statusItemIcon: MenuBarStatusIcon
    public let items: [MenuBarItem]

    public init(
        currentState: AgentWakeState,
        statusItemAccessibilityTitle: String,
        statusItemIcon: MenuBarStatusIcon,
        items: [MenuBarItem]
    ) {
        self.currentState = currentState
        self.statusItemAccessibilityTitle = statusItemAccessibilityTitle
        self.statusItemIcon = statusItemIcon
        self.items = items
    }
}

public enum MenuBarStatusTint: String, Equatable, Sendable {
    case secondary
    case accent
    case warning
    case unknown
}

public struct MenuBarStatusIcon: Equatable, Sendable {
    public let baseSystemImageName: String
    public let overlaySystemImageName: String?
    public let tint: MenuBarStatusTint
    public let accessibilityDescription: String

    public init(
        baseSystemImageName: String,
        overlaySystemImageName: String? = nil,
        tint: MenuBarStatusTint,
        accessibilityDescription: String
    ) {
        self.baseSystemImageName = baseSystemImageName
        self.overlaySystemImageName = overlaySystemImageName
        self.tint = tint
        self.accessibilityDescription = accessibilityDescription
    }
}

public enum MenuBarModel {
    public static func snapshot(
        currentState: AgentWakeState,
        sessionSummary: String? = nil,
        closedLidStatus: ClosedLidStatus? = nil,
        closedLidArmed: Bool = false,
        closedLidActionInFlight: Bool = false,
        protectableDetectedSessionCount: Int = 0,
        isSleepProtectionPaused: Bool = false,
        isManualKeepMacActive: Bool = false,
        manualKeepMacActiveDetail: String? = nil,
        integrationStatuses: [IntegrationStatusSnapshot] = []
    ) -> MenuBarSnapshot {
        var items = [
            MenuBarItem(
                title: statusTitle(
                    currentState: currentState,
                    sessionSummary: sessionSummary,
                    isManualKeepMacActive: isManualKeepMacActive
                ),
                detail: isManualKeepMacActive ? (manualKeepMacActiveDetail ?? "Manual Mac-active hold is on.") : currentState.placeholderDetail,
                isEnabled: false,
                kind: .status
            )
        ]

        if let sessionSummary, !sessionSummary.isEmpty, !statusIncludesSessionSummary(currentState: currentState, sessionSummary: sessionSummary) {
            items.append(
                MenuBarItem(
                    title: sessionSummary,
                    isEnabled: false,
                    kind: .diagnostic
                )
            )
        }

        if protectableDetectedSessionCount > 0, !isManualKeepMacActive {
            let count = protectableDetectedSessionCount
            items.append(
                MenuBarItem(
                    title: count == 1 ? "Keep Awake While This Process Is Open" : "Keep Awake While \(count) Processes Are Open",
                    detail: "Keeps the Mac awake until these agent processes quit, even between turns.",
                    isEnabled: true,
                    kind: .protectDetectedSessions
                )
            )
        }

        items.append(
            MenuBarItem(
                title: isManualKeepMacActive ? "Stop Keeping Mac Active" : "Keep Mac Active",
                detail: isManualKeepMacActive ? manualKeepMacActiveDetail : "Keeps this Mac awake for a chosen duration.",
                isEnabled: true,
                kind: isManualKeepMacActive ? .stopKeepingMacActive : .keepMacActive
            )
        )

        items.append(
            MenuBarItem(
                title: isSleepProtectionPaused ? "Resume Sleep Protection" : "Pause Sleep Protection",
                detail: isSleepProtectionPaused
                    ? "Allows AgentWake to keep the Mac awake again."
                    : "Lets the Mac sleep until you resume, with the lid open or closed.",
                isEnabled: true,
                kind: isSleepProtectionPaused ? .resumeProtection : .pauseProtection
            )
        )

        items.append(separatorItem())

        if let closedLidStatus {
            items.append(
                MenuBarItem(
                    title: closedLidStatusTitle(closedLidStatus),
                    detail: closedLidActionInFlight ? "Working..." : closedLidStatusDetail(closedLidStatus),
                    isEnabled: false,
                    kind: .diagnostic
                )
            )

            // The switch can be on while the status shows something else, for
            // example when another tool is holding lid sleep off. It must still
            // be possible to turn it off.
            let canTurnOff = closedLidStatus.isOn || closedLidArmed
            if canTurnOff {
                items.append(
                    MenuBarItem(
                        title: "Turn Off Lid-Closed Awake",
                        detail: closedLidStatus == .heldByOther
                            ? "Turns off AgentWake’s switch and leaves the system setting unchanged."
                            : "Restores normal lid sleep now.",
                        isEnabled: !closedLidActionInFlight,
                        kind: .closedLidDisable
                    )
                )
            }
            if !canTurnOff || closedLidStatus == .needsHelper {
                items.append(
                    MenuBarItem(
                        title: closedLidStatus == .needsHelper ? "Install Lid-Closed Awake Helper..." : "Turn On Lid-Closed Awake",
                        detail: closedLidStatus == .needsHelper
                            ? "macOS asks for an administrator password once."
                            : "Stays awake with the lid closed while an agent is working, then sleeps when the work is done.",
                        isEnabled: !closedLidActionInFlight && closedLidStatus != .heldByOther,
                        kind: .closedLidEnable
                    )
                )
            }
        }

        let integrationNotes = integrationStatuses.filter { snapshot in
            snapshot.status != .installed || snapshot.delivery == .awaitingFirstEvent
        }
        if !integrationNotes.isEmpty {
            items.append(separatorItem())
            items += integrationNotes.map { snapshot in
                let waiting = snapshot.agentID == AgentKind.codexCLI.rawValue
                    ? "Waiting for work · Check /hooks" : "waiting for first event"
                return MenuBarItem(
                    title: "\(snapshot.displayName): \(snapshot.status == .installed ? waiting : snapshot.status.displayTitle)",
                    detail: snapshot.summary,
                    isEnabled: false,
                    kind: .integrationStatus(snapshot.agentID)
                )
            }
            if integrationNotes.contains(where: { $0.status != .installed }) {
                items.append(
                    MenuBarItem(
                        title: "Reinstall agent hooks",
                        isEnabled: true,
                        kind: .repairIntegrations
                    )
                )
            }
        }

        items += [
            MenuBarItem(
                title: "Settings...",
                isEnabled: true,
                kind: .settings
            ),
            separatorItem(),
            MenuBarItem(
                title: "Quit AgentWake",
                isEnabled: true,
                kind: .quit
            )
        ]

        return MenuBarSnapshot(
            currentState: currentState,
            statusItemAccessibilityTitle: "AgentWake",
            statusItemIcon: statusItemIcon(currentState: currentState, closedLidStatus: closedLidStatus),
            items: items
        )
    }

    private static func statusItemIcon(currentState: AgentWakeState, closedLidStatus: ClosedLidStatus?) -> MenuBarStatusIcon {
        switch currentState {
        case .idle:
            return MenuBarStatusIcon(
                baseSystemImageName: closedLidStatus == .heldByOther ? "moon" : "moon.fill",
                tint: closedLidStatus == .heldByOther ? .unknown : .secondary,
                accessibilityDescription: "Idle"
            )
        case .active:
            let lidAwake = closedLidStatus == .active
            return MenuBarStatusIcon(
                baseSystemImageName: "bolt.fill",
                overlaySystemImageName: lidAwake ? "lock.fill" : nil,
                tint: .accent,
                accessibilityDescription: lidAwake ? "Keeping Mac awake, including with the lid closed" : "Keeping Mac awake"
            )
        case .paused:
            return MenuBarStatusIcon(
                baseSystemImageName: "pause.circle.fill",
                tint: .warning,
                accessibilityDescription: "Sleep protection paused"
            )
        case .failed:
            return MenuBarStatusIcon(
                baseSystemImageName: "exclamationmark.triangle.fill",
                tint: .warning,
                accessibilityDescription: "Could not keep the Mac awake"
            )
        }
    }

    private static func statusTitle(
        currentState: AgentWakeState,
        sessionSummary: String?,
        isManualKeepMacActive: Bool
    ) -> String {
        if currentState == .active, isManualKeepMacActive {
            return "Keeping Mac active"
        }

        if currentState == .active,
           let sessionSummary,
           statusIncludesSessionSummary(currentState: currentState, sessionSummary: sessionSummary) {
            return sessionSummary
        }

        return currentState.menuTitle
    }

    private static func closedLidStatusTitle(_ status: ClosedLidStatus) -> String {
        switch status {
        case .off:
            "Lid-Closed Awake: Off"
        case .armedIdle:
            "Lid-Closed Awake: On"
        case .active:
            "Lid-Closed Awake: On, lid can be closed"
        case .heldByOther:
            "Lid sleep is disabled"
        case .needsHelper:
            "Lid-Closed Awake: Needs its helper"
        case .cutoff:
            "Lid-Closed Awake turned itself off"
        case .unknown:
            "Lid-Closed Awake: Unknown"
        }
    }

    private static func closedLidStatusDetail(_ status: ClosedLidStatus) -> String? {
        switch status {
        case .off:
            nil
        case .armedIdle:
            "No agent is working, so the Mac sleeps normally when you close the lid."
        case .active:
            "An agent is working. Lid sleep returns about two minutes after it finishes."
        case .heldByOther:
            "AgentWake cannot confirm who changed this setting, so it left it alone."
        case .needsHelper:
            "Install the current helper before relying on Lid-Closed Awake."
        case .cutoff(let reason):
            "Because \(reason.explanation). Turn it on again when you are ready."
        case .unknown(let reason):
            reason
        }
    }

    private static func statusIncludesSessionSummary(currentState: AgentWakeState, sessionSummary: String?) -> Bool {
        currentState == .active && sessionSummary?.contains("kept awake") == true
    }

    private static func separatorItem() -> MenuBarItem {
        MenuBarItem(title: "", isEnabled: false, kind: .separator)
    }
}

public extension IntegrationInstallStatus {
    var displayTitle: String {
        switch self {
        case .notInstalled:
            "Not installed"
        case .installed:
            "Installed"
        case .failed:
            "Needs repair"
        case .degraded:
            "Degraded"
        case .removed:
            "Removed"
        }
    }
}
