import AgentWakeCore
import AppKit
import SwiftUI

@MainActor
final class MenuBarApp: NSObject, NSMenuDelegate {
    let model: WakeModel
    private let statusItem: NSStatusItem
    private let menu = NSMenu(title: "AgentWake")
    private let notifications: InputNotifications
    private var timer: Timer?
    private var tracking = false
    private var running = false
    private var header: NSHostingView<MenuHeader>?
    private var previousSignal: MoonSignal?
    private var previousStatus: WakeStatus?
    private var setup: MacWindow?
    private var preferences: MacWindow?
    private var deskSession: MacWindow?
    private var activity: MacWindow?
    private var hint: NSPopover?
    private var lastCheck = Date.distantPast
    private var services: AgentWakeServices { model.services }
    var hasUsableMenu: Bool {
        guard let header, header.frame.width > 0, header.frame.height > 0,
              header.autoresizingMask.contains(.width),
              statusItem.button?.image?.isTemplate == true else { return false }
        let commands = menu.items + menu.items.flatMap { $0.submenu?.items ?? [] }
        guard commands.filter({ $0.representedObject is MenuAction }).allSatisfy({
            $0.toolTip?.isEmpty == false && $0.accessibilityHelp() == $0.toolTip
        }) else { return false }
        return [model.snapshot.paused ? MenuAction.resume : .pause, .settings, .quit].allSatisfy { expected in
            menu.items.contains { ($0.representedObject as? MenuAction) == expected && $0.isEnabled }
        }
    }

    init(services: AgentWakeServices, isolated: Bool = false) {
        let model = WakeModel(services, isolated: isolated)
        self.model = model
        notifications = InputNotifications(model: model)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        model.route = { [weak self] in self?.present($0) }
        model.didRefresh = { [weak self] in self?.render($0) }
        model.showError = { [weak self] in self?.alert($0, $1) }
        model.notificationToggle = { [weak self] in self?.notifications.setEnabled($0) }
        model.offerUninstall = { [weak self] in self?.confirmUninstall() }
        model.screenChanged = { [weak self] screen in self?.resizeSetup(screen) }
    }

    func start(presentSetup: Bool = true) {
        guard !running else { return }
        running = true
        services.startAll()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.button?.setAccessibilityTitle("AgentWake")
        statusItem.menu = menu
        installMainMenu()
        services.closedLidSafetyMonitor.onChange = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.running else { return }
                self.model.refresh()
            }
        }
        model.refresh()
        populate(menu, with: model.snapshot)
        if presentSetup && !model.snapshot.settings.hasCompletedOnboarding && model.snapshot.settings.setup == nil {
            // Show the welcome window once. Closing it leaves a resumable
            // setup item instead of reopening the window on every login.
            model.save { try services.settingsStore.recordSetupProgress(SetupProgress(.welcome)) }
            model.resumeSetup()
        }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.15
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        guard running else { return }
        running = false
        timer?.invalidate()
        timer = nil
        hint?.close()
        notifications.stop()
        NSStatusBar.system.removeStatusItem(statusItem)
        services.stopAll()
    }

    private func tick() {
        guard running else { return }
        model.refresh()
        // Keep the reading fresh only while it is on screen. Active leases
        // have their own heartbeat.
        let showsLid = deskSession?.isVisible == true || (preferences?.isVisible == true && model.pane == .lid)
        if showsLid && !model.busy && !model.snapshot.canEndMode &&
           Date().timeIntervalSince(lastCheck) >= 15 {
            lastCheck = Date()
            let services = services
            Task.detached(priority: .utility) { services.closedLidModeController.checkNow() }
        }
    }

    func reopen() {
        model.refresh()
        if let window = [setup, deskSession, preferences, activity].compactMap({ $0 }).first(where: { $0.isVisible || $0.isMiniaturized }) {
            window.present()
        } else if model.snapshot.setup != nil {
            model.resumeSetup()
        } else {
            present(.settings(.general))
        }
    }

    private func render(_ state: MenuBarModel) {
        let status = state.menuHeader.status
        if previousSignal != status.signal {
            statusItem.button?.image = MenuSymbol.image(status.signal)
            previousSignal = status.signal
            services.logStore.append(kind: .stateChanged, message: status.title, metadata: ["state": status.signal.rawValue])
        }
        if previousStatus != status {
            statusItem.button?.setAccessibilityLabel(status.accessibilityLabel)
            statusItem.button?.toolTip = status.accessibilityLabel
            if previousStatus?.signal != status.signal, let window = NSApp.keyWindow, NSApp.isActive {
                NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                    .announcement: status.accessibilityLabel,
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue
                ])
            }
            previousStatus = status
        }
        notifications.update(state)
        if tracking { refreshOpenMenu(state) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard !tracking else { return }
        hint?.close()
        model.refresh()
        populate(menu, with: model.snapshot)
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu.items.isEmpty { menuNeedsUpdate(menu) }
        tracking = true
    }
    func menuDidClose(_ menu: NSMenu) {
        tracking = false
        // A closed NSMenu keeps its hosting view alive between openings.
        if let header, !header.rootView.snapshot.activity.taskPreviews.isEmpty {
            var state = model.snapshot
            state.activity.taskPreviews = [:]
            header.rootView = MenuHeader(snapshot: state)
        }
    }

    private func populate(_ menu: NSMenu, with state: MenuBarModel) {
        menu.removeAllItems()
        let info = NSMenuItem()
        let view = NSHostingView(rootView: MenuHeader(snapshot: state))
        // Disabling intrinsic sizing gives AppKit a zero-height menu item.
        view.sizingOptions = [.intrinsicContentSize]
        view.autoresizingMask = [.width]
        view.setFrameSize(view.intrinsicContentSize)
        header = view
        info.view = view
        info.title = state.menuHeader.status.accessibilityLabel
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())
        for entry in state.controls { menu.addItem(item(entry, in: state)) }
        menu.addItem(.separator())
        for entry in state.footer { menu.addItem(item(entry, in: state)) }
    }

    private func refreshOpenMenu(_ state: MenuBarModel) {
        if let header {
            header.rootView = MenuHeader(snapshot: state)
            // AppKit widens the view for commands and keyboard shortcuts.
            // Preserve that width when the live status changes.
            let height = header.intrinsicContentSize.height
            if header.frame.height != height {
                header.setFrameSize(NSSize(width: header.frame.width, height: height))
            }
        }
        menu.items.first?.title = state.menuHeader.status.accessibilityLabel
        let entries = state.controls + state.footer
        // Avoid replacing the tracking menu or moving the selected command.
        // An action that is no longer valid cannot be invoked.
        for item in menu.items {
            guard let action = item.representedObject as? MenuAction else { continue }
            let updated = entries.first { $0.action == action }
            item.isEnabled = updated?.enabled == true
            if let updated, item.title != updated.title { item.title = updated.title }
            item.setHelp(updated.map { state.help(for: $0.action) })
        }
    }

    private func item(_ entry: MenuEntry, in state: MenuBarModel) -> NSMenuItem {
        let shortcut = entry.action == .settings ? "," : entry.action == .quit ? "q" : ""
        let item = NSMenuItem(title: entry.title, action: #selector(performMenuAction(_:)), keyEquivalent: shortcut)
        item.representedObject = entry.action
        item.target = self
        item.isEnabled = entry.enabled
        item.setHelp(state.help(for: entry.action))
        if entry.action == .timers || entry.action == .pause {
            let pause = entry.action == .pause
            let submenu = NSMenu(title: entry.title)
            submenu.autoenablesItems = false
            if pause, let explanation = state.pauseNote {
                let note = NSMenuItem(title: explanation, action: nil, keyEquivalent: "")
                note.isEnabled = false
                submenu.addItem(note)
                submenu.addItem(.separator())
            }
            func option(_ title: String, _ tag: Int) {
                let item = NSMenuItem(title: title, action: #selector(duration(_:)), keyEquivalent: "")
                item.target = self
                item.tag = tag
                item.representedObject = entry.action
                if pause {
                    item.setHelp(tag == 0
                        ? "Pause wake requests until you resume. Your agents keep running."
                        : "Resume with the lid open when the pause ends. Automatic mode stays off.")
                } else {
                    item.setHelp(tag == -2
                        ? "Keep your Mac awake with the lid open until these agents quit."
                        : state.help(for: .timers))
                }
                submenu.addItem(item)
            }
            if !pause { option("1 Minute", 1) }
            option("30 Minutes", 30)
            option("1 Hour", 60)
            option("4 Hours", 240)
            if pause {
                option("Until Tomorrow at 8 AM", -1)
                submenu.addItem(.separator())
                option("Until I Resume", 0)
            } else {
                option("Until Stopped", -1)
                let count = state.activity.protectableProcessCount
                if count > 0 {
                    submenu.addItem(.separator())
                    option(count == 1 ? "While This Agent Is Open" : "While These \(count) Agents Are Open", -2)
                }
            }
            item.submenu = submenu
        }
        return item
    }

    @objc private func duration(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? MenuAction, !model.busy else { return }
        model.refresh()
        guard !model.snapshot.paused else { return }
        if action == .pause {
            if sender.tag == 0 {
                model.pause()
            } else if sender.tag > 0 {
                model.pause(minutes: sender.tag)
            } else {
                let calendar = Calendar.current
                guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date()),
                      let end = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: tomorrow) else { return }
                model.perform("pause AgentWake", lid: true) { try $0.pause(until: end) }
            }
        } else if sender.tag == -2 {
            model.holdProcesses()
        } else {
            model.setTimer(minutes: sender.tag > 0 ? sender.tag : nil)
        }
    }

    @objc private func performMenuAction(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? MenuAction else { return }
        model.refresh()
        let state = model.snapshot
        guard (state.controls + state.footer).contains(where: { $0.action == action && $0.enabled }) else { return }
        switch action {
        case .finishSetup: model.resumeSetup()
        case .finishSample: model.finishSample()
        case .activity: present(.activity)
        case .lastRun: present(.lastRun)
        case .deskSession: present(.deskSession)
        case .checkLid:
            present(.settings(.lid))
            lastCheck = Date()
            model.recheck()
        case .endMode: model.endMode()
        case .stopTimer: model.stopTimer()
        case .resume: model.resume()
        case .timers, .pause: break
        case .repair(let agent): model.manage(agent, verify: false)
        case .settings: openSettings()
        case .quit: NSApp.terminate(nil)
        }
    }

    private func present(_ destination: Destination) {
        switch destination {
        case .setup:
            if setup == nil {
                let window = MacWindow(title: "AgentWake", size: setupSize(model.screen)) { Onboarding(model: model) }
                window.onFocus = { [weak self] in self?.model.refreshLoginState() }
                window.onClose = { [weak self] in
                    self?.model.finishSample()
                    self?.setup = nil
                }
                setup = window
            }
            setup?.present()
        case .setupFinished:
            setup?.close()
            showHint()
        case .settings(let pane):
            model.pane = pane
            if preferences == nil {
                let window = Preferences.window(for: model)
                window.onFocus = { [weak self] in
                    self?.model.updateSettings()
                    self?.notifications.refreshPermission()
                }
                preferences = window
            }
            preferences?.present()
        case .deskSession:
            if deskSession == nil {
                let window = MacWindow(title: "Desk Session", size: .init(width: 430, height: 410)) { DeskSession(model: model) }
                window.onClose = { [weak self] in self?.deskSession = nil }
                deskSession = window
            }
            lastCheck = Date()
            deskSession?.present()
            model.recheck()
        case .activity, .lastRun:
            model.lastRun = destination == .lastRun
            if activity == nil {
                activity = MacWindow(title: "AgentWake Activity", size: .init(width: 432, height: 400)) {
                    Activity(model: model)
                }
            }
            activity?.present()
            // A mouse-opened window starts on the content. Tab still enters
            // the normal button loop, and keyboard launches keep their focus.
            if NSApp.currentEvent?.type != .keyDown { activity?.makeFirstResponder(nil) }
        case .showMoon: showHint()
        }
    }

    private func setupSize(_ screen: SetupScreen) -> NSSize {
        switch screen {
        case .choose: .init(width: 552, height: 456)
        case .review: .init(width: 568, height: 568)
        case .verify: .init(width: 552, height: 475)
        default: .init(width: 552, height: 470)
        }
    }

    private func resizeSetup(_ screen: SetupScreen) {
        guard let setup else { return }
        let size = setupSize(screen)
        let frame = NSRect(x: setup.frame.midX - size.width / 2, y: setup.frame.midY - size.height / 2,
                           width: size.width, height: size.height)
        setup.setFrame(setup.constrainFrameRect(frame, to: setup.screen), display: true, animate: false)
    }

    private func showHint() {
        hint?.close()
        guard let button = statusItem.button, let window = button.window, window.isVisible,
              let screen = window.screen, screen.frame.contains(window.frame),
              window.occlusionState.contains(.visible) else {
            if preferences?.isKeyWindow == true {
                alert("The moon isn’t visible", "Reveal the menu bar or open AgentWake again from Spotlight.")
            }
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.contentViewController = NSHostingController(rootView:
            Text("Find AgentWake here.").fontWeight(.medium).padding(.horizontal, 15).padding(.vertical, 12)
        )
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        hint = popover
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak popover] in popover?.close() }
    }


    private func installMainMenu() {
        let bar = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            bar.addItem(item)
            let menu = NSMenu(title: title)
            item.submenu = menu
            return menu
        }
        let app = submenu("AgentWake")
        app.addItem(withTitle: "About AgentWake", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide AgentWake", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit AgentWake", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = submenu("File")
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = submenu("Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let windows = submenu("Window")
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        NSApp.windowsMenu = windows
        NSApp.mainMenu = bar
    }

    @objc private func openSettings() { present(.settings(model.pane)) }

    private func alert(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        show(alert) { _ in }
    }

    private func show(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window = NSApp.keyWindow, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            completion(alert.runModal())
        }
    }

    private func confirmUninstall() {
        guard !model.isolated, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let alert = NSAlert()
        alert.messageText = "Uninstall AgentWake?"
        alert.informativeText = "Restore lid sleep, remove AgentWake’s hooks and helper, turn off launch at login, then move the app to Trash. macOS may ask for administrator approval. If a step fails, the app stays here so you can try again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Uninstall").hasDestructiveAction = true
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Also remove saved settings"
        show(alert) { [weak self] result in
            guard result == .alertSecondButtonReturn, let self else { return }
            let reset = alert.suppressionButton?.state == .on
            self.model.perform("uninstall AgentWake", lid: true) { services in
                try services.uninstall(removeSettings: reset)
            } then: { [weak self] _ in
                guard let self else { return }
                do {
                    if LaunchAtLoginController.displayState != .off {
                        try LaunchAtLoginController.setEnabled(false)
                    }
                    if !reset { try self.services.settingsStore.setLaunchAtLogin(false) }
                    try FileManager.default.trashItem(at: Bundle.main.bundleURL, resultingItemURL: nil)
                    if self.model.quitWhenIdle == nil { NSApp.terminate(nil) }
                } catch {
                    self.alert("Uninstall stopped", "The hooks and helper were removed. The app remains in place. \(error.localizedDescription)")
                }
            }
        }
    }
}

private extension NSMenuItem {
    func setHelp(_ text: String?) {
        // Reassigning during live menu updates can restart AppKit’s hover delay.
        guard toolTip != text else { return }
        toolTip = text
        setAccessibilityHelp(text)
    }
}

/// A single non-interactive header in a stock NSMenu. Live changes to this
/// view leave keyboard navigation and tracking in the rest of the menu intact.
struct MenuHeader: View {
    let snapshot: MenuBarModel

    private func excerpt(_ text: String) -> some View {
        Text(verbatim: text).lineLimit(1).truncationMode(.tail)
            .foregroundStyle(.primary.opacity(0.78)).privacySensitive()
            // Take the width AppKit gives the menu. A long message should
            // never stretch the menu or take room away from the status.
            .frame(minWidth: 0, idealWidth: 170, maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        let (status, sessions) = snapshot.menuHeader
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                MoonTile(signal: status.signal, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.title).font(.system(size: 13, weight: .semibold))
                    Text(status.detail).foregroundStyle(.secondary).font(.system(size: 12)).monospacedDigit()
                    if sessions.isEmpty, let preview = snapshot.sessions.first?.taskPreview { excerpt(preview) }
                }
            }.accessibilityElement(children: .combine)
            if !sessions.isEmpty {
                Divider()
                ForEach(sessions.prefix(4), id: \.row.localID) { session in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(session.name).fontWeight(.medium)
                            Spacer()
                            Text(session.detail).monospacedDigit().foregroundStyle(.secondary)
                        }
                        if let preview = session.taskPreview { excerpt(preview) }
                    }.accessibilityElement(children: .combine)
                }
                if sessions.count > 4 { Text("\(sessions.count - 4) more in Activity…").foregroundStyle(.secondary) }
            } else if let setup = snapshot.setup, setup.page == .verify {
                Divider()
                ForEach(setup.selected) { agent in
                    HStack {
                        Text(agent.displayName).fontWeight(.medium)
                        Spacer()
                        if agent == .codexCLI && snapshot.waitingForCodexWork {
                            Text("Check /hooks").foregroundStyle(.secondary)
                        } else {
                            Text(setup.pending(in: snapshot.settings).contains(agent) ? "Needs verification" : "Connected")
                                .foregroundStyle(.secondary)
                        }
                    }.accessibilityElement(children: .combine)
                }
            }
            if snapshot.waitingForCodexWork && !snapshot.paused &&
                !(sessions.isEmpty && snapshot.setup?.page == .verify && snapshot.setup?.selected.contains(.codexCLI) == true) {
                Divider()
                Text("Codex · Waiting for work · Check /hooks").foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 5)
        .frame(minWidth: 252, maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
