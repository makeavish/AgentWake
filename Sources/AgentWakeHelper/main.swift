import AgentWakeCore
import Darwin
import Foundation

// The Lid-Closed Awake helper. Runs as root from launchd.
//
// It does one thing: keep `pmset disablesleep` at 1 while the app renews a
// short lease, and put the previous value back when the lease lapses, a limit
// is reached, or it is told to stop. All decisions live in `LidHelperCore`.

private struct PmsetPowerBackend: LidHelperPowerBackend {
    func currentDisablesleep() throws -> Int {
        try PmsetReader.currentDisablesleep()
    }

    func setDisablesleep(_ value: Int) throws {
        guard value == 0 || value == 1 else {
            throw HelperError("Refusing to set disablesleep to \(value).")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["disablesleep", String(value)]
        process.standardOutput = FileHandle.nullDevice
        let errorPipe = Pipe()
        process.standardError = errorPipe
        try process.run()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw HelperError("pmset failed: \(String(decoding: errorData, as: UTF8.self))")
        }
    }

    func batteryPercent() -> Int? {
        PowerSourceReader.currentBatteryPercent()
    }

    func isOnBattery() -> Bool? {
        switch PowerSourceReader.current() {
        case .battery:
            true
        case .ac:
            false
        case .unknown:
            nil
        }
    }
}

private struct HelperError: Error, LocalizedError {
    var message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}

private func log(_ message: String) {
    FileHandle.standardError.write(Data("\(Date()) \(message)\n".utf8))
}

private func allowedUID(from arguments: [String]) -> UInt32? {
    guard let index = arguments.firstIndex(of: "--allow-uid"),
          arguments.indices.contains(index + 1),
          let uid = UInt32(arguments[index + 1]),
          uid != 0 else {
        return nil
    }
    return uid
}

private func runDaemon(allowedUID: UInt32?) -> Never {
    let queue = DispatchQueue(label: "com.makeavish.AgentWake.Helper.core")
    let core = LidHelperCore(
        backend: PmsetPowerBackend(),
        ledgerStore: FileLidHelperLedgerStore(),
        allowedUID: allowedUID,
        buildIdentity: Bundle.main.executableURL.flatMap(AgentWakePrivilegedHelperManager.sha256(of:))
    )

    // A record left by a previous run means lid sleep may still be disabled.
    // Expired records are restored here; live ones are checked on every tick.
    queue.sync {
        if let reason = core.tick() {
            log("restored lid sleep at startup: \(reason.rawValue)")
        }
    }

    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
    timer.setEventHandler {
        if let reason = core.tick() {
            log("restored lid sleep: \(reason.rawValue)")
        }
    }
    timer.resume()

    // launchd stops the helper with SIGTERM on uninstall, update and shutdown.
    signal(SIGTERM, SIG_IGN)
    let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
    termination.setEventHandler {
        let response = core.handle(LidHelperRequest(command: .release), peerUID: 0)
        log("stopping: \(response.message)")
        unlink(AgentWakeHelperConstants.socketPath)
        exit(0)
    }
    termination.resume()

    // Only the user the helper was installed for may connect.
    let server = LidHelperSocketServer(
        socketPath: AgentWakeHelperConstants.socketPath,
        core: core,
        coreQueue: queue,
        socketOwnerUID: allowedUID
    )
    do {
        try server.start()
    } catch {
        log("could not listen: \(error.localizedDescription)")
        exit(1)
    }
    log("listening; allowed uid \(allowedUID.map(String.init) ?? "root only")")

    // The timer, the signal handler and the socket thread do the work from here.
    withExtendedLifetime([timer, termination] as [Any]) {
        dispatchMain()
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.contains("--daemon") {
    guard geteuid() == 0 else {
        FileHandle.standardError.write(Data("The helper must be started by launchd as root.\n".utf8))
        exit(1)
    }
    runDaemon(allowedUID: allowedUID(from: arguments))
}

print("AgentWake helper, protocol \(AgentWakeHelperConstants.protocolVersion). Started by launchd; not meant to be run by hand.")
