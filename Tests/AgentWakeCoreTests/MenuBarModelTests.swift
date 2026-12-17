import Foundation
import Testing
@testable import AgentWakeCore

/// What the menu shows for each state.
struct MenuBarModelTests {
    private func titles(_ snapshot: MenuBarSnapshot) -> [String] {
        snapshot.items.map(\.title)
    }

    private func item(_ kind: MenuBarItemKind, in snapshot: MenuBarSnapshot) -> MenuBarItem? {
        snapshot.items.first { $0.kind == kind }
    }

    @Test func idleMenuHasTheStandingControls() {
        let snapshot = MenuBarModel.snapshot(currentState: .idle, closedLidStatus: .off)
        #expect(snapshot.items.first?.title == "Idle")
        #expect(titles(snapshot).contains("Keep Mac Active"))
        #expect(titles(snapshot).contains("Pause Sleep Protection"))
        #expect(titles(snapshot).contains("Lid-Closed Awake: Off"))
        #expect(item(.closedLidEnable, in: snapshot)?.isEnabled == true)
        #expect(item(.closedLidDisable, in: snapshot) == nil)
        #expect(titles(snapshot).suffix(3) == ["Settings...", "", "Quit AgentWake"])
        #expect(snapshot.statusItemIcon.baseSystemImageName == "moon.fill")
    }

    @Test func activeMenuLeadsWithWhatIsBeingKeptAwake() {
        let snapshot = MenuBarModel.snapshot(currentState: .active, sessionSummary: "2 sessions kept awake")
        #expect(snapshot.items.first?.title == "2 sessions kept awake")
        #expect(snapshot.statusItemIcon.baseSystemImageName == "bolt.fill")
        #expect(snapshot.statusItemIcon.overlaySystemImageName == nil)
    }

    @Test func theLockAppearsOnlyWhileTheLidIsActuallyBeingKeptAwake() {
        let armedOnly = MenuBarModel.snapshot(currentState: .active, closedLidStatus: .armedIdle)
        #expect(armedOnly.statusItemIcon.overlaySystemImageName == nil)

        let lidAwake = MenuBarModel.snapshot(currentState: .active, closedLidStatus: .active)
        #expect(lidAwake.statusItemIcon.overlaySystemImageName == "lock.fill")
        #expect(titles(lidAwake).contains("Lid-Closed Awake: On, lid can be closed"))
    }

    @Test func lidModeOnOffersOffAndExplainsWhatItIsDoing() {
        let waiting = MenuBarModel.snapshot(currentState: .idle, closedLidStatus: .armedIdle)
        #expect(titles(waiting).contains("Lid-Closed Awake: On"))
        #expect(waiting.items.first { $0.title == "Lid-Closed Awake: On" }?.detail?.contains("sleeps normally") == true)
        #expect(item(.closedLidDisable, in: waiting)?.isEnabled == true)
        #expect(item(.closedLidEnable, in: waiting) == nil)
    }

    @Test func aMissingHelperIsSaidPlainlyAndOffersTheFix() {
        let snapshot = MenuBarModel.snapshot(currentState: .idle, closedLidStatus: .needsHelper)
        #expect(titles(snapshot).contains("Lid-Closed Awake: Needs its helper"))
        #expect(item(.closedLidEnable, in: snapshot)?.title == "Install Lid-Closed Awake Helper...")
        #expect(item(.closedLidDisable, in: snapshot) != nil)
    }

    @Test func aSafetyCutoffSaysWhyAndOffersToTurnBackOn() {
        let snapshot = MenuBarModel.snapshot(currentState: .idle, closedLidStatus: .cutoff(.battery))
        let status = snapshot.items.first { $0.title == "Lid-Closed Awake turned itself off" }
        #expect(status?.detail?.contains("battery") == true)
        #expect(item(.closedLidEnable, in: snapshot)?.isEnabled == true)
    }

    @Test func anUnownedSettingIsLeftAloneWithoutBlamingAnotherTool() {
        let snapshot = MenuBarModel.snapshot(currentState: .idle, closedLidStatus: .heldByOther)
        let status = snapshot.items.first { $0.title == "Lid sleep is disabled" }
        #expect(status?.detail?.contains("cannot confirm") == true)
        #expect(item(.closedLidEnable, in: snapshot)?.isEnabled == false)
        #expect(snapshot.statusItemIcon.baseSystemImageName == "moon")
    }

    @Test func theSwitchCanBeTurnedOffWhileAnotherToolHoldsLidSleep() {
        let snapshot = MenuBarModel.snapshot(currentState: .idle, closedLidStatus: .heldByOther, closedLidArmed: true)
        #expect(item(.closedLidDisable, in: snapshot)?.isEnabled == true)
        #expect(item(.closedLidDisable, in: snapshot)?.detail?.contains("unchanged") == true)
        #expect(item(.closedLidEnable, in: snapshot) == nil)
    }

    @Test func lidControlsAreDisabledWhileAChangeIsInFlight() {
        let snapshot = MenuBarModel.snapshot(currentState: .idle, closedLidStatus: .off, closedLidActionInFlight: true)
        #expect(item(.closedLidEnable, in: snapshot)?.isEnabled == false)
    }

    @Test func pausedAndFailedStatesLookDifferent() {
        let paused = MenuBarModel.snapshot(currentState: .paused, isSleepProtectionPaused: true)
        #expect(paused.items.first?.title == "Paused")
        #expect(titles(paused).contains("Resume Sleep Protection"))
        #expect(paused.statusItemIcon.baseSystemImageName == "pause.circle.fill")

        let failed = MenuBarModel.snapshot(currentState: .failed)
        #expect(failed.items.first?.title == "Could not keep Mac awake")
        #expect(failed.statusItemIcon.baseSystemImageName == "exclamationmark.triangle.fill")
    }

    @Test func stateReflectsWhatTheSystemGrantedNotWhatWasAsked() {
        let wanted = AgentAggregateHoldState(shouldHold: true, heldSessionIDs: [UUID()])
        #expect(AgentWakeState.derived(from: wanted, assertionHeld: true) == .active)
        #expect(AgentWakeState.derived(from: wanted, assertionHeld: false) == .failed)
        #expect(AgentWakeState.derived(from: wanted) == .active)
        #expect(AgentWakeState.derived(from: AgentAggregateHoldState(shouldHold: false, heldSessionIDs: [])) == .idle)
        #expect(AgentWakeState.derived(from: AgentAggregateHoldState(shouldHold: false, heldSessionIDs: [], isPaused: true)) == .paused)
    }

    @Test func openButIdleSessionsCanBeHeldOnRequest() {
        let snapshot = MenuBarModel.snapshot(currentState: .idle, protectableDetectedSessionCount: 2)
        #expect(item(.protectDetectedSessions, in: snapshot)?.title == "Keep Awake While 2 Processes Are Open")
        let one = MenuBarModel.snapshot(currentState: .idle, protectableDetectedSessionCount: 1)
        #expect(item(.protectDetectedSessions, in: one)?.title == "Keep Awake While This Process Is Open")
        let none = MenuBarModel.snapshot(currentState: .idle, protectableDetectedSessionCount: 0)
        #expect(item(.protectDetectedSessions, in: none) == nil)
    }

    @Test func manualHoldShowsItsOwnControls() {
        let snapshot = MenuBarModel.snapshot(
            currentState: .active,
            isManualKeepMacActive: true,
            manualKeepMacActiveDetail: "Manual Mac-active hold ends in 30 minutes."
        )
        #expect(snapshot.items.first?.title == "Keeping Mac active")
        #expect(titles(snapshot).contains("Stop Keeping Mac Active"))
    }

    @Test func hooksThatHaveNotDeliveredYetAreCalledOut() {
        let waiting = IntegrationStatusSnapshot(
            agentID: "codex-cli",
            displayName: "Codex CLI",
            status: .installed,
            delivery: .awaitingFirstEvent
        )
        let working = IntegrationStatusSnapshot(
            agentID: "claude-code",
            displayName: "Claude Code",
            status: .installed,
            delivery: .delivering(lastEventAt: Date())
        )
        let snapshot = MenuBarModel.snapshot(currentState: .idle, integrationStatuses: [waiting, working])
        let note = item(.integrationStatus("codex-cli"), in: snapshot)
        #expect(note?.title == "Codex CLI: Waiting for work · Check /hooks")
        #expect(note?.detail?.contains("/hooks") == true)
        #expect(item(.integrationStatus("claude-code"), in: snapshot) == nil)
        #expect(item(.repairIntegrations, in: snapshot) == nil, "nothing is broken, so nothing to reinstall")

        let failed = IntegrationStatusSnapshot(agentID: "claude-code", displayName: "Claude Code", status: .failed, failureReason: "not JSON")
        let broken = MenuBarModel.snapshot(currentState: .idle, integrationStatuses: [failed])
        #expect(item(.repairIntegrations, in: broken) != nil)
    }
}
