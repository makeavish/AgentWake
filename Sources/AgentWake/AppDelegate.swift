import AppKit
import AgentWakeCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarApp: MenuBarApp?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A development copy pointed at its own data directory must not edit
        // the real Claude Code and Codex configuration.
        let isDevelopmentCopy = ProcessInfo.processInfo.environment[AgentWakePaths.overrideEnvironmentKey] != nil
        let services = AgentWakeServices(autoInstallIntegrations: !isDevelopmentCopy)
        let app = MenuBarApp(services: services)
        menuBarApp = app
        app.start()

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

    func applicationWillTerminate(_ notification: Notification) {
        menuBarApp?.stop()
    }
}
