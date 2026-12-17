import AppKit
import AgentWakeCore

let application = NSApplication.shared
application.setActivationPolicy(.accessory)

if CommandLine.arguments.contains("--smoke-test") {
    let smokeDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("AgentWakeSmoke-\(UUID().uuidString)", isDirectory: true)
    defer {
        try? FileManager.default.removeItem(at: smokeDirectory)
    }

    // The smoke test must not reach a real helper or the user's real settings.
    let app = MenuBarApp(
        services: AgentWakeServices(
            lidHelperClient: DisconnectedLidHelperClient(),
            privilegedHelperManager: DisconnectedHelperManager(),
            lidSafetyInputProvider: { _ in
                LidSafetyInput(isOnBattery: nil, batteryPercent: nil, thermalPressure: nil, temperature: .unavailable)
            },
            paths: AgentWakePaths(applicationSupportDirectory: smokeDirectory)
        ), isolated: true
    )
    app.start(presentSetup: false)
    precondition(app.hasUsableMenu, "AgentWake menu is missing its status or actions")
    let settings = Preferences.window(for: app.model)
    precondition(settings.toolbar == nil && !settings.styleMask.contains(.fullSizeContentView)
                 && settings.standardWindowButton(.closeButton) != nil
                 && settings.standardWindowButton(.miniaturizeButton) != nil,
                 "Settings should keep standard window controls above its pane selector")
    settings.close()
    app.stop()
    print("AgentWake launch smoke passed")
} else {
    // A second copy would take over the control socket and run its own safety checks.
    let instanceLock = InstanceLock()
    guard instanceLock.acquire(at: AgentWakePaths.defaultPaths().instanceLockURL) else {
        FileHandle.standardError.write(Data("AgentWake is already running.\n".utf8))
        exit(0)
    }

    let delegate = AppDelegate()
    application.delegate = delegate
    application.run()
}
