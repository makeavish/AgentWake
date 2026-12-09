import AppKit
import AgentWakeCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarApp: MenuBarApp?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let services = AgentWakeServices(autoInstallIntegrations: true)
        let app = MenuBarApp(services: services)
        menuBarApp = app
        app.start()

        // The 0.3 helper ran as root from inside this app bundle. Stop that as
        // soon as the new version starts, whether or not Lid-Closed Awake is used.
        DispatchQueue.global(qos: .utility).async {
            services.privilegedHelperManager.removeLegacyServiceRegistration()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        menuBarApp?.stop()
    }
}
