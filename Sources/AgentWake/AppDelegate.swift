import AppKit
import AgentWakeCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarApp: MenuBarApp?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A development copy pointed at its own data directory must not edit
        // the real Claude Code and Codex configuration.
        let isDevelopmentCopy = ProcessInfo.processInfo.environment[AgentWakePaths.overrideEnvironmentKey] != nil
        let services = AgentWakeServices(
            lidHelperClient: isDevelopmentCopy ? DisconnectedLidHelperClient() : nil,
            privilegedHelperManager: isDevelopmentCopy ? DisconnectedHelperManager() : nil,
            integrationLocations: isDevelopmentCopy ? nil : .defaultLocations()
        )
        let app = MenuBarApp(services: services, isolated: isDevelopmentCopy)
        menuBarApp = app
        app.start(presentSetup: ProcessInfo.processInfo.environment["AGENTWAKE_SKIP_ONBOARDING"] != "1")

        // A development copy leaves the installed app's helper and the lid
        // setting alone.
        guard !isDevelopmentCopy else {
            return
        }
        DispatchQueue.global(qos: .utility).async {
            services.restoreLidSleepLeftByOlderVersion()
            // The 0.3 helper ran as root from inside this app bundle. Stop that
            // as soon as the new version starts, whether or not Lid-Closed Awake
            // is used.
            services.privilegedHelperManager.removeLegacyServiceRegistration()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        menuBarApp?.reopen()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = menuBarApp?.model, model.busy else { return .terminateNow }
        // Finish any in-flight config write or helper request, then allow
        // Quit, logout or restart without requiring a second attempt.
        model.quitWhenIdle = { [weak sender] in sender?.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        menuBarApp?.stop()
    }
}
