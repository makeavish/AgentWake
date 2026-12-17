import Foundation
import Testing
@testable import AgentWakeCore

struct MenuBarModelTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func model(working: Bool = false) -> MenuBarModel {
        let hold = AgentAggregateHoldState(shouldHold: working, heldSessionIDs: working ? [UUID()] : [])
        let activity = AgentActivitySnapshot(holdState: hold, summary: "", protectableProcessCount: 0)
        let lid = LidObservation(status: .off, automatic: false, checkedAt: now, value: 0, restoring: false)
        let assertion = HeldPowerAssertion(type: .preventUserIdleSystemSleep, id: .init(rawValue: 7))
        return MenuBarModel(
            activity: activity, lid: lid, settings: .init(hasCompletedOnboarding: true),
            assertions: .init(runState: .started, desiredShouldHold: working, heldAssertions: working ? [assertion] : []),
            sample: .idle, power: .ac, now: now
        )
    }

    private func verified() -> MenuBarModel {
        var result = model(working: true)
        result.lid = LidObservation(
            status: .active, automatic: false, deskDeadline: now.addingTimeInterval(3600),
            checkedAt: now, value: 1, leaseExpiresAt: now.addingTimeInterval(90), restoring: false
        )
        return result
    }

    @Test func idleMenuHasTheStandingControlsAndNoEmptyHistory() {
        let menu = model()
        #expect(menu.status.signal == .idle)
        #expect(menu.controls.map(\.action) == [.timers, .pause])
        #expect(menu.footer.map(\.action) == [.settings, .quit])
        #expect(!menu.status.accessibilityLabel.isEmpty)
    }

    @Test func deskCommandOnlyAppearsForPluggedInAgentWorkWithNoExistingMode() {
        var menu = model(working: true)
        let task = SessionSummaryRow(agent: .codexCLI, activity: .working, isHolding: true, since: now,
                                     localID: menu.hold.heldSessionIDs[0])
        menu.activity.rows = [task]
        #expect(menu.controls.map(\.action) == [.deskSession, .timers, .pause])
        #expect(menu.controls.first?.title == "Start Desk Session…")
        #expect(menu.help(for: .deskSession).contains("current tasks"))
        // Opening the composer requests a fresh reading before the user can start.
        menu.now.addTimeInterval(31)
        #expect(menu.canOfferDeskSession)
        #expect(!menu.normalSettingConfirmed)
        for change in [
            { (m: inout MenuBarModel) in m.power = .battery },
            { $0.power = .unknown },
            { $0.lid.automatic = true },
            { $0.lid.deskDeadline = $0.now.addingTimeInterval(600) },
            { $0.lid.restoring = true },
            { $0.lid.status = .heldByOther },
            { $0.lid.status = .unknown(reason: "read failed") },
            { $0.changingLid = true },
            { $0.activity.holdState.isPaused = true },
            { $0.activity.rows[0].activity = .heldWhileOpen },
            { $0.activity.holdState.deskSessionIDs = [] },
            { $0.assertions.heldAssertions = [] }
        ] as [(inout MenuBarModel) -> Void] {
            var changed = menu
            change(&changed)
            #expect(!changed.canOfferDeskSession)
            #expect(!changed.controls.contains { $0.action == .deskSession })
        }
    }

    @Test func anUnclearSettingOrBatteryCutoffOffersACheckWithoutTakingOwnership() {
        var menu = model(working: true)
        menu.activity.rows = [.init(agent: .codexCLI, activity: .working, isHolding: true,
                                    since: now, localID: menu.hold.heldSessionIDs[0])]
        for status in [ClosedLidStatus.unknown(reason: "read failed"), .heldByOther, .cutoff(.battery)] {
            menu.lid.status = status
            menu.power = status == .cutoff(.battery) ? .battery : .ac
            menu.lid.value = status == .heldByOther ? 1 : nil
            #expect(menu.controls.map(\.action) == [.checkLid, .timers, .pause])
            #expect(menu.controls.first?.enabled == true)
            #expect(menu.controls.first?.title == "Check Lid Sleep…")
            #expect(!menu.canEndMode)
            #expect(!menu.canOfferDeskSession)
        }
    }

    @Test func automaticHasDirectActionsAndAnUnverifiedHoldAddsACheck() {
        var menu = verified()
        menu.lid.deskDeadline = nil
        menu.lid.automatic = true
        #expect(menu.controls.map(\.action) == [.endMode, .timers, .pause])
        #expect(menu.help(for: .pause).contains("keep running"))
        #expect(menu.lidStatus.signal == .verified)
        menu.now.addTimeInterval(31)
        #expect(menu.lidStatus.signal == .warning)
        #expect(menu.controls.map(\.action) == [.checkLid, .endMode, .timers, .pause])
        #expect(menu.help(for: .checkLid).contains("Lid & Safety"))
        menu.lid.restoring = true
        #expect(menu.controls.first?.action == .endMode)
        #expect(menu.help(for: .endMode).contains("again"))
        for entry in menu.controls + menu.footer {
            #expect(!menu.help(for: entry.action).isEmpty)
        }
    }

    @Test func pausedCheckNeedsBothAFreshReadingAndReleasedRequests() {
        var menu = model()
        menu.activity.holdState.isPaused = true
        #expect(menu.controls.map(\.action) == [.checkLid, .resume])
        #expect(menu.lidStatus.title == "Lid sleep is on")
        #expect(menu.lidStatus.detail.contains("released"))
        for change in [
            { (m: inout MenuBarModel) in m.lid.value = 1 },
            { $0.lid.value = nil },
            { $0.lid.checkedAt = nil },
            { $0.now.addTimeInterval(31) },
            { $0.lid.checkedAt = $0.now.addingTimeInterval(1) },
            { $0.lid.status = .heldByOther },
            { $0.lid.status = .unknown(reason: "read failed") },
            { $0.lid.restoring = true },
            { $0.changingLid = true },
            { $0.sample = .releaseUnconfirmed },
            { $0.activity.holdState.shouldHold = true }
        ] as [(inout MenuBarModel) -> Void] {
            var changed = menu
            change(&changed)
            #expect(changed.lidStatus.title != "Lid sleep is on")
            #expect(!changed.lidStatus.detail.contains("requests released"))
        }
    }

    @Test func previewsStayInLiveRowsAndOutOfStatusAnnouncementsAndReports() throws {
        var menu = model(working: true)
        let key = try #require(menu.hold.heldSessionIDs.first)
        let message = "Preview canary"
        menu.activity.rows = [.init(agent: .codexCLI, activity: .working, isHolding: true, since: now, localID: key)]
        menu.activity.taskPreviews[key] = message
        #expect(menu.sessions.first?.taskPreview == nil)
        menu.settings.showTaskPreviews = true
        #expect(menu.sessions.first?.taskPreview == message)
        #expect(!menu.menuHeader.status.accessibilityLabel.contains(message))
        #expect(!menu.redactedReport(temperature: .unavailable).contains(message))
        menu.activity.rows.append(.init(agent: .codexCLI, activity: .working, isHolding: true, since: now, localID: UUID()))
        #expect(menu.menuHeader.rows.map(\.taskPreview) == [message, nil])
    }

    @Test func activeRequiresAnActualAssertionAndNeverMeansLidSleepOff() {
        var menu = model(working: true)
        #expect(menu.status.signal == .open)
        #expect(menu.status.title == "Idle sleep prevented")
        menu.assertions.heldAssertions = []
        #expect(menu.status.signal == .checking)
        menu.assertions.lastErrorDescription = "refused"
        #expect(menu.status.signal == .warning)
        #expect(menu.status.title.contains("Couldn’t"))
        #expect(AgentWakeState.derived(from: menu.hold, assertionHeld: false) == .failed)
    }

    @Test func onlyARecentOwnedReadbackOnPowerLightsTheDeskStatus() {
        let menu = verified()
        #expect(menu.status.signal == .verified)
        #expect(menu.status.title == "Lid sleep is off")
        #expect(menu.status.detail.contains("Desk session"))
        #expect(menu.controls.contains { $0.action == .endMode && $0.enabled })
        for edit in [
            { (m: inout MenuBarModel) in m.lid.value = 0 },
            { $0.lid.leaseExpiresAt = nil },
            { $0.lid.checkedAt = nil },
            { $0.lid.leaseExpiresAt = $0.now },
            { $0.lid.deskDeadline = $0.now },
            { $0.lid.checkedAt = $0.now.addingTimeInterval(0.1) },
            { $0.now.addTimeInterval(31) },
            { $0.power = .battery },
            { $0.power = .unknown },
            { $0.lid.restoring = true },
            { $0.activity.holdState.isPaused = true }
        ] as [(inout MenuBarModel) -> Void] {
            var changed = menu
            edit(&changed)
            #expect(changed.status.signal == .warning)
            #expect(!changed.status.accessibilityLabel.contains("Lid sleep is off"))
        }
    }

    @Test func menuSummarizesOneTaskWithoutHidingWarningsOrDeadlines() {
        var menu = verified()
        let task = SessionSummaryRow(agent: .codexCLI, activity: .working, isHolding: true, since: now,
                                     localID: menu.hold.heldSessionIDs[0])
        menu.activity.rows = [task]
        #expect(menu.menuHeader.status == menu.status)
        #expect(menu.menuHeader.rows.count == 1)
        menu.lid.deskDeadline = nil
        menu.lid.automatic = true
        #expect(menu.menuHeader.status.title == "Awake for Codex")
        #expect(menu.menuHeader.status.detail.contains("Lid sleep is off"))
        #expect(menu.menuHeader.rows.isEmpty)
        #expect(menu.sessions.count == 1)
        menu.activity.rows.append(task)
        #expect(menu.menuHeader.rows.count == 2)
        menu.activity.rows.removeLast()
        menu.lid.settlingUntil = now.addingTimeInterval(60)
        #expect(menu.menuHeader.status.detail.contains("Releasing"))
        menu.lid.settlingUntil = nil
        menu.now.addTimeInterval(31)
        #expect(menu.menuHeader.status.signal == .warning)
        #expect(menu.menuHeader.rows.count == 1)
        #expect(!menu.menuHeader.status.detail.contains("Lid sleep is off"))
    }

    @Test func aSingleOpenLidTaskKeepsLidInstructionsAndInputRequestsVisible() {
        var menu = model(working: true)
        let task = SessionSummaryRow(agent: .claudeCode, activity: .working, isHolding: true, since: now,
                                     localID: menu.hold.heldSessionIDs[0])
        menu.activity.rows = [task]
        #expect(menu.menuHeader.status.title == "Awake for Claude Code")
        #expect(menu.menuHeader.status.detail == "Keep the lid open")
        #expect(menu.pauseNote == nil)
        menu.activity.rows[0].activity = .waitingForUser
        #expect(menu.menuHeader.rows.first?.detail == "Needs input")
        #expect(menu.menuHeader.status == menu.status)
    }

    @Test func standingAutomaticModeIsVisibleEvenWithNoWork() {
        var menu = model()
        menu.lid.automatic = true
        menu.lid.status = .armedIdle
        #expect(menu.status.signal == .armed)
        #expect(menu.controls.contains { $0.action == .endMode })
        menu.lid.status = .needsHelper
        #expect(menu.status.title.contains("Helper"))
        #expect(menu.status.signal == .warning)
        menu.lid.status = .unknown(reason: "read failed")
        #expect(menu.controls.contains { $0.action == .endMode })
    }

    @Test func anUnownedSettingIsNotReportedAsOursOrNormal() {
        var menu = model()
        menu.lid.status = .heldByOther
        menu.lid.value = 1
        #expect(!menu.normalSettingConfirmed)
        #expect(menu.status.detail.contains("Owner unknown"))
        #expect(!menu.controls.contains { $0.action == .endMode })
        menu.lid.automatic = true
        #expect(menu.controls.contains { $0.action == .endMode })
    }

    @Test func refusalAndCutoffDistinguishRecoveryFromPause() {
        var menu = model()
        menu.lid.status = .cutoff(.battery)
        #expect(menu.status.detail.contains("Battery limit"))
        #expect(menu.status.signal == .warning)
        menu.activity.holdState.isPaused = true
        #expect(menu.status.signal == .paused)
        #expect(menu.controls.map(\.action) == [.checkLid, .resume])
        menu.lid.restoring = true
        #expect(menu.status.signal == .warning)
        #expect(menu.controls.first { $0.action == .resume }?.enabled == false)
        #expect(!menu.released)
    }

    @Test func inFlightChangeWithdrawsAnyClaimAndDisablesChanges() {
        var menu = verified()
        menu.busy = true
        menu.changingLid = true
        #expect(menu.status.signal == .checking)
        #expect(menu.controls.allSatisfy { !$0.enabled })
    }

    @Test func manualAndSampleHoldsHaveSeparateStopActions() {
        var menu = model(working: true)
        menu.activity.holdState.heldSessionIDs.removeAll()
        menu.activity.holdState.isManuallyKeepingAwake = true
        menu.activity.holdState.manualKeepAwakeExpiresAt = now.addingTimeInterval(120)
        #expect(menu.status.detail.contains("Until"))
        #expect(menu.deskCandidates.isEmpty)
        menu.sample = .running(seconds: 43)
        #expect(menu.status.detail.contains("0:43"))
        #expect(menu.controls.contains { $0.action == .finishSample })
        #expect(menu.controls.contains { $0.action == .stopTimer })
        menu.sample = .releaseUnconfirmed
        #expect(menu.status.signal == .warning)
    }

    @Test func aPendingReconcileIsNotAReleaseFailure() {
        var menu = model(working: true)
        menu.activity.holdState = .init(shouldHold: false, heldSessionIDs: [])
        #expect(menu.status.signal != .warning)
        #expect(!menu.released)
        menu.assertions.desiredShouldHold = false
        #expect(menu.status.signal == .warning)
        menu.assertions.heldAssertions = []
        #expect(menu.released)
        menu.settings.hasCompletedOnboarding = false
        #expect(menu.status.detail == "Continue from this menu")
    }

    @Test func waitingGraceAndAgentWorkAreIndependent() {
        var menu = model(working: true)
        let waiting = SessionSummaryRow(agent: .claudeCode, activity: .waitingForUser, isHolding: true, since: now,
                                        localID: UUID(), waitingSince: now, waitingUntil: now.addingTimeInterval(900))
        let work = SessionSummaryRow(agent: .codexCLI, activity: .working, isHolding: true, since: now,
                                     localID: menu.hold.heldSessionIDs[0])
        menu.activity.rows = [waiting, work]
        #expect(menu.sessions.map(\.detail) == ["Needs input · 15 min left", "Working"])
        #expect(menu.deskCandidates == Set(menu.hold.heldSessionIDs))
        menu.now.addTimeInterval(901)
        #expect(menu.sessions.first?.detail.contains("grace ended") == true)
        #expect(menu.status.signal == .open)
        #expect(!menu.normalSettingConfirmed)
        menu.activity.recent.append(.init(agent: .codexCLI, time: now, reason: .interrupted))
        #expect(menu.footer.contains { $0.action == .lastRun })
    }

    @Test func deskSessionOnlyListsWorkCoveredByTheCurrentRequest() {
        var menu = verified()
        let current = UUID(), later = UUID(), manual = UUID()
        menu.lid.deskSessions = [current]
        menu.activity.holdState = .init(shouldHold: true, heldSessionIDs: [current, later, manual], deskSessionIDs: [current, later])
        menu.activity.rows = [current, later, manual].map { id in
            SessionSummaryRow(agent: .codexCLI, activity: id == manual ? .heldWhileOpen : .working,
                              isHolding: true, since: now, localID: id)
        }
        #expect(menu.sessions.count == 3)
        #expect(menu.deskSessionRows.compactMap(\.row.localID) == [current])
        menu.lid.deskDeadline = nil
        #expect(menu.deskSessionRows.compactMap(\.row.localID) == [current, later])
        menu.lid.automatic = true
        #expect(!menu.canOfferDeskSession)
        #expect(menu.controls.filter { $0.action == .pause }.map(\.title) == ["Pause AgentWake"])
        #expect(menu.pauseNote?.contains("Automatic mode stays off") == true)
    }

    @Test func codexHistoryCannotMaskMissingWorkHooksAfterRelaunchOrReinstall() {
        var menu = model()
        let id = AgentKind.codexCLI.id
        let installed = now.addingTimeInterval(-3600)
        #expect(!menu.waitingForCodexWork)
        var saved = IntegrationState(agentID: id, status: .installed, integrationID: "codex", updatedAt: installed)
        saved.firstEventAt = installed
        saved.verifiedTurnAt = installed
        menu.settings.integrationStates[id] = saved
        #expect(menu.waitingForCodexWork)
        menu.activity.lastEventAtByAgent[.codexCLI] = installed.addingTimeInterval(-1)
        #expect(menu.waitingForCodexWork)
        menu.activity.lastEventAtByAgent[.codexCLI] = now
        #expect(!menu.waitingForCodexWork)
        #expect(menu.lastEvent(for: .codexCLI) == now)
        menu.activity.lastEventAtByAgent = [:]
        #expect(menu.waitingForCodexWork)
        menu.settings.integrationSuppressions[id] = .init()
        #expect(!menu.waitingForCodexWork)
    }

    @Test func recoveryGoesToOnlyTheMissingAgent() {
        var menu = model()
        menu.settings.setup = SetupProgress(.verify, selected: [.claudeCode, .codexCLI])
        var claude = IntegrationState(agentID: "claude-code", status: .installed, integrationID: "hook", updatedAt: now)
        claude.verifiedTurnAt = now
        menu.settings.integrationStates["claude-code"] = claude
        #expect(menu.controls.first?.title == "Finish Codex CLI Setup…")
        menu.settings.integrationStates["codex-cli"] = .init(agentID: "codex-cli", status: .failed, integrationID: "hook", updatedAt: now)
        #expect(menu.controls.contains { $0.action == .repair(.codexCLI) })
        #expect(!menu.controls.contains { $0.action == .repair(.claudeCode) })
    }

    @Test func noPathsOrFreeFormErrorsAreCopied() {
        var menu = model()
        menu.lid.status = .unknown(reason: "/Users/Secret/project")
        menu.assertions.lastErrorDescription = "sensitive"
        menu.settings.integrationStates["codex-cli"] = .init(
            agentID: "codex-cli", status: .failed, integrationID: "secret", settingsFile: "/private/path", updatedAt: now
        )
        let report = menu.redactedReport(temperature: .unavailable)
        #expect(!report.contains("Secret") && !report.contains("sensitive") && !report.contains("private"))
        #expect(report.contains("Codex CLI"))
    }

    @Test func aDeadlineAcrossMidnightSaysTomorrow() {
        let date = Calendar.current.startOfDay(for: now).addingTimeInterval(60)
        #expect(WakeTime.time(date, relativeTo: date.addingTimeInterval(-120)).hasSuffix("tomorrow"))
    }
}
