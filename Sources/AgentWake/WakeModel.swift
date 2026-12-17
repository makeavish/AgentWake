import AgentWakeCore
import AppKit
import IOKit.ps
import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case general = "General", agents = "Agents", lid = "Lid & Safety", support = "Support"
    var id: Self { self }
}

enum Destination: Equatable {
    case setup, setupFinished, settings(SettingsPane), deskSession, activity, lastRun, showMoon
}

enum SetupScreen: Equatable {
    case welcome, sample, choose, review, verify, manual
}

enum ConnectionHealth: Equatable, Sendable {
    case current
    case edited
    case unreadable(String)
}

@MainActor
final class WakeModel: ObservableObject {
    let services: AgentWakeServices
    let isolated: Bool
    @Published var snapshot: MenuBarModel
    @Published var screen: SetupScreen = .welcome {
        didSet { if oldValue != screen { screenChanged(screen) } }
    }
    var screenChanged: (SetupScreen) -> Void = { _ in }
    @Published var selected = [AgentKind]()
    @Published var reviews = [IntegrationReview]()
    @Published var health = [AgentKind: ConnectionHealth]()
    @Published var helperState: LidHelperInstallState?
    @Published var pane: SettingsPane = .general
    @Published var lastRun = false
    @Published var operation: String?
    @Published var notificationStatus: String?
    @Published var loginState = LaunchAtLoginController.displayState

    var route: (Destination) -> Void = { _ in }
    var showError: (String, String) -> Void = { _, _ in }
    var didRefresh: (MenuBarModel) -> Void = { _ in }
    var notificationToggle: @MainActor (Bool) -> Void = { _ in }
    var offerUninstall: () -> Void = {}
    var quitWhenIdle: (() -> Void)?
    private var isChangingLid = false
    private var checkingHelper = false
    private var checkingFiles = false
    private var updatingSetup = true
    private var sampleReturn = SetupScreen.choose
    var busy: Bool { operation != nil }

    init(_ services: AgentWakeServices, isolated: Bool = false) {
        self.services = services
        self.isolated = isolated
        self.snapshot = Self.read(services)
    }

    private static func read(_ services: AgentWakeServices) -> MenuBarModel {
        MenuBarModel(
            activity: services.agentMonitor.activitySnapshot(includingTaskPreviews: true),
            lid: services.closedLidModeController.observation,
            settings: services.settingsStore.settings,
            assertions: services.assertionManager.snapshot,
            sample: services.sampleRun.snapshot,
            power: power(), now: Date()
        )
    }

    /// IOKit provides this without spawning pmset every time the menu opens.
    private static func power() -> PowerSource {
        guard let sources = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(sources)?.takeUnretainedValue() else { return .unknown }
        switch source as String {
        case kIOPSACPowerValue: return .ac
        case kIOPSBatteryPowerValue: return .battery
        default: return .unknown
        }
    }

    func refresh() {
        var value = Self.read(services)
        value.changingLid = isChangingLid
        value.busy = busy
        snapshot = value
        didRefresh(value)
    }

    /// Admin prompts, process sampling and file operations run away from the
    /// main thread. The menu continues to update during a system prompt.
    func perform<T: Sendable>(
        _ action: String, lid: Bool = false,
        work: @escaping @Sendable (AgentWakeServices) throws -> T,
        then: @escaping (T) -> Void = { _ in }
    ) {
        guard !busy else { return }
        operation = action
        isChangingLid = lid
        refresh()
        Task { [services] in
            let result = await Task.detached(priority: .userInitiated) { try work(services) }.result
            defer {
                if !busy, let reply = quitWhenIdle {
                    quitWhenIdle = nil
                    reply()
                }
            }
            operation = nil
            isChangingLid = false
            refresh()
            switch result {
            case .success(let value):
                then(value)
            case .failure(let error):
                if let failure = error as? UninstallFailure {
                    let completed = failure.completed.map { "\($0)." }.joined(separator: " ")
                    showError("Uninstall stopped", "\(completed)\n\(failure.localizedDescription)\nThe app is still here. Fix the problem and try again.")
                } else if let failure = error as? IntegrationManagerError, failure == .fileChanged {
                    reviews = []
                    choose()
                    showError("Review the files again", failure.localizedDescription)
                } else {
                    showError("Couldn’t \(action)", error.localizedDescription)
                }
            }
        }
    }

    @discardableResult
    func save(_ change: () throws -> Void) -> Bool {
        do {
            try change()
            refresh()
            return true
        } catch {
            showError("Couldn’t save changes", error.localizedDescription)
            return false
        }
    }

    func resumeSetup(welcome: Bool = false) {
        guard !busy else { return }
        let progress = snapshot.setup ?? SetupProgress(.welcome)
        // Replaying Welcome from Settings is independent of unfinished setup.
        updatingSetup = !welcome && snapshot.setup != nil
        selected = welcome ? [] : progress.selected
        if welcome {
            screen = .welcome
        } else {
            switch progress.page {
            case .welcome: screen = .welcome
            case .choose: screen = .choose
            case .review, .verify:
                screen = .choose
                if !selected.isEmpty { review(verify: progress.page == .verify) }
            case .manual: screen = .manual
            }
        }
        route(.setup)
    }

    func sample() {
        guard !snapshot.paused, !busy else { return }
        if screen != .sample { sampleReturn = screen == .verify ? .verify : .choose }
        _ = services.sampleRun.start()
        screen = .sample
        refresh()
    }

    func finishSample() {
        services.sampleRun.finish()
        refresh()
    }

    func leaveSample() {
        finishSample()
        guard !snapshot.sample.holding else { return }
        if sampleReturn == .verify { screen = .verify } else { choose() }
    }

    func choose() {
        screen = .choose
        if updatingSetup { saveProgress(.choose) }
    }

    func select(_ agent: AgentKind, enabled: Bool) {
        selected = AgentKind.allCases.filter { $0 == agent ? enabled : selected.contains($0) }
        if updatingSetup { saveProgress(.choose) }
    }

    private func saveProgress(_ page: SetupProgress.Page) {
        let progress = SetupProgress(page, selected: selected)
        save { try services.settingsStore.recordSetupProgress(progress) }
    }

    func manage(_ agent: AgentKind, verify: Bool) {
        guard !busy else { return }
        selected = [agent]
        updatingSetup = false
        screen = .choose
        route(.setup)
        review(verify: verify)
    }

    func review(verify: Bool = false) {
        let agents = selected
        guard !agents.isEmpty else { return }
        perform("read agent files") { services in
            try agents.map { try services.integrationManager.review($0) }
        } then: { [self] result in
            reviews = result
            let installed = agents.allSatisfy { snapshot.settings.integrationStates[$0.id]?.status == .installed }
            let ready = verify && installed && !result.contains(where: \.needsChanges)
            screen = ready ? .verify : .review
            if updatingSetup { saveProgress(ready ? .verify : .review) }
        }
    }

    func connect() {
        let approved = reviews
        guard !approved.isEmpty, approved.map(\.agent) == selected else { return }
        perform("connect the selected agents") { services in
            try services.integrationManager.connect(approved)
            services.agentMonitor.poll()
        } then: { [self] in
            for item in approved { health[item.agent] = .current }
            screen = .verify
            guard !snapshot.settings.hasCompletedOnboarding else { return }
            updatingSetup = true
            // Keep other outstanding checks in the menu without asking the
            // user to approve a second set of files after this connection.
            let previous = snapshot.setup
            let remaining = previous?.page == .verify ? previous?.pending(in: snapshot.settings) ?? [] : []
            let progress = SetupProgress(.verify, selected: selected + remaining)
            save { try services.settingsStore.recordSetupProgress(progress) }
        }
    }

    func verification(_ agent: AgentKind) -> ConnectionCheck {
        guard let state = snapshot.settings.integrationStates[agent.id], state.status == .installed else { return .waiting }
        if let date = state.verifiedTurnAt, agent != .codexCLI || snapshot.lastEvent(for: agent) != nil {
            return .verified(date)
        }
        return services.agentMonitor.connectionCheck(agent, installedAt: state.updatedAt)
    }

    func completeSetup(later: Bool = false) {
        finishSample()
        guard !snapshot.sample.holding else { return }
        if !later {
            if screen == .verify, let progress = snapshot.setup, progress.page == .verify {
                let remaining = progress.pending(in: snapshot.settings).filter { !selected.contains($0) }
                let next = remaining.isEmpty ? nil : SetupProgress(.verify, selected: remaining)
                guard save({ try services.settingsStore.recordSetupProgress(next) }) else { return }
            } else if updatingSetup {
                guard save({ try services.settingsStore.recordSetupProgress(nil) }) else { return }
            }
        }
        route(.setupFinished)
    }

    func useManually() {
        finishSample()
        guard !snapshot.sample.holding else { return }
        screen = .manual
        if updatingSetup { saveProgress(.manual) }
    }

    func checkFiles() {
        guard !checkingFiles else { return }
        checkingFiles = true
        Task { [services] in
            let results = await Task.detached(priority: .utility) {
                var results: [AgentKind: ConnectionHealth] = [:]
                let settings = services.settingsStore.settings
                for agent in AgentKind.allCases where settings.integrationStates[agent.id]?.status == .installed {
                    do {
                        let review = try services.integrationManager.review(agent)
                        let moved = settings.integrationStates[agent.id]?.settingsFile.map { $0 != review.files.first?.url.path } ?? false
                        results[agent] = review.needsChanges || moved ? .edited : .current
                    } catch {
                        results[agent] = .unreadable(error.localizedDescription)
                    }
                }
                return results
            }.value
            health = results
            checkingFiles = false
        }
    }

    func setAgent(_ agent: AgentKind, enabled: Bool) {
        perform("change monitoring") { services in
            try services.settingsStore.setAgentEnabled(agentID: agent.id, isEnabled: enabled)
            services.agentMonitor.poll()
        }
    }

    func disconnect(_ agent: AgentKind) {
        perform("disconnect \(agent.displayName)") { services in
            try services.integrationManager.removeIntegration(agentID: agent.id)
            services.agentMonitor.poll()
        } then: { [self] in
            health[agent] = nil
            selected.removeAll { $0 == agent }
            if screen == .verify || screen == .review { screen = .choose }
        }
    }
}

extension WakeModel {
    func setTimer(minutes: Int?) {
        perform("start a timer") { services in
            guard !services.agentMonitor.aggregateHoldState.isPaused else {
                throw ClosedLidModeError.pmsetFailed("Resume AgentWake before starting a timer.")
            }
            try services.settingsStore.keepMacAwake(until: minutes.map { Date().addingTimeInterval(Double($0 * 60)) })
            services.agentMonitor.poll()
            services.assertionManager.reconcile()
        }
    }

    func stopTimer() {
        perform("stop the timer") { services in
            try services.settingsStore.stopKeepingMacAwake()
            services.agentMonitor.poll()
            services.assertionManager.reconcile()
        }
    }

    func holdProcesses() {
        perform("keep the Mac awake") { services in
            guard !services.agentMonitor.aggregateHoldState.isPaused else { return }
            _ = services.agentMonitor.protectDetectedSessions(at: Date())
            services.assertionManager.reconcile()
        }
    }

    func pause(minutes: Int? = nil) {
        perform("pause AgentWake", lid: true) { services in
            try services.pause(until: minutes.map { Date().addingTimeInterval(Double($0 * 60)) })
        }
    }

    func resume() {
        perform("resume AgentWake", lid: true) { try $0.resumeWithLidOpen() }
    }

    func checkHelper() {
        guard !checkingHelper else { return }
        checkingHelper = true
        Task { [services] in
            let result = await Task.detached(priority: .utility) {
                services.privilegedHelperManager.installState()
            }.value
            helperState = result
            checkingHelper = false
        }
    }

    func recheck() {
        perform("check the lid setting", lid: true) { services in
            services.agentMonitor.poll()
            services.assertionManager.reconcile()
            services.closedLidSafetyMonitor.evaluateNow()
            services.closedLidModeController.checkNow()
        } then: { [self] in checkHelper() }
    }

    func changeHelper(remove: Bool) {
        perform(remove ? "remove the helper" : "install the helper", lid: true) { services in
            if remove {
                try services.removeLidHelper()
            } else {
                if services.closedLidModeController.isArmed || services.closedLidModeController.observation.restoring {
                    throw ClosedLidModeError.pmsetFailed("End closed-lid mode before changing the helper.")
                }
                _ = try services.privilegedHelperManager.repair()
            }
        } then: { [self] in checkHelper() }
    }

    func enableAutomatic() {
        perform("turn on automatic mode", lid: true) { services in
            _ = try services.enableClosedLidMode()
        } then: { [self] in checkHelper() }
    }

    func endMode() {
        perform("restore lid sleep", lid: true) { services in _ = try services.disableClosedLidMode() }
    }

    func startDesk(until deadline: Date, sessions: Set<UUID>) {
        perform("start a desk session", lid: true) { services in
            try services.beginDeskSession(until: deadline, sessions: sessions)
        }
    }

    func setTaskPreviews(_ enabled: Bool) {
        save {
            try services.settingsStore.update { $0.showTaskPreviews = enabled }
            services.agentMonitor.refreshTaskPreviews()
        }
    }

    func setLogin(_ enabled: Bool) {
        guard !isolated else { return }
        save {
            try LaunchAtLoginController.setEnabled(enabled)
            try services.settingsStore.setLaunchAtLogin(enabled)
        }
        refreshLoginState()
    }

    func refreshLoginState() {
        loginState = LaunchAtLoginController.displayState
    }

    func setSafety(_ safety: SafetySettings) {
        guard save({ try services.settingsStore.setSafety(safety) }) else { return }
        services.closedLidSafetyMonitor.evaluateSoon()
    }

    func updateSettings() {
        refreshLoginState()
        checkFiles()
        checkHelper()
    }
}
