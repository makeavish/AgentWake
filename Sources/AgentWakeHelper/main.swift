import AgentWakeCore
import Darwin
import Foundation

// The Lid-Closed Awake helper. Runs as root from launchd.
//
// It does one thing: keep `pmset disablesleep` at 1 while the app renews a
// short lease, and put the previous value back when the lease lapses, a limit
// is reached, or it is told to stop. All decisions live in `LidHelperCore`.

private let maxRequestBytes = 16 * 1024
private let socketTimeoutSeconds = 3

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
    // A client that disconnects early must not be able to kill the helper.
    signal(SIGPIPE, SIG_IGN)

    let queue = DispatchQueue(label: "com.makeavish.AgentWake.Helper.core")
    let core = LidHelperCore(
        backend: PmsetPowerBackend(),
        ledgerStore: FileLidHelperLedgerStore(),
        allowedUID: allowedUID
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

    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    guard listener >= 0 else {
        log("could not create socket: \(String(cString: strerror(errno)))")
        exit(1)
    }
    _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
    unlink(AgentWakeHelperConstants.socketPath)

    do {
        try UnixSocketIO.withAddress(path: AgentWakeHelperConstants.socketPath) { address, length in
            guard bind(listener, address, length) == 0 else {
                throw HelperError("bind failed: \(String(cString: strerror(errno)))")
            }
        }
    } catch {
        log(error.localizedDescription)
        exit(1)
    }

    // Only the user the helper was installed for may connect.
    _ = chown(AgentWakeHelperConstants.socketPath, allowedUID ?? 0, 0)
    _ = chmod(AgentWakeHelperConstants.socketPath, 0o600)

    guard listen(listener, 8) == 0 else {
        log("listen failed: \(String(cString: strerror(errno)))")
        exit(1)
    }
    log("listening; allowed uid \(allowedUID.map(String.init) ?? "root only")")

    while true {
        let client = accept(listener, nil, nil)
        if client < 0 {
            if errno == EINTR {
                continue
            }
            log("accept failed: \(String(cString: strerror(errno)))")
            exit(1)
        }

        // Deadlines on both directions: a client that connects and says nothing
        // is dropped after a few seconds instead of blocking everyone else.
        UnixSocketIO.configure(client, timeoutSeconds: socketTimeoutSeconds)
        serve(client, core: core, queue: queue)
        close(client)
    }
}

private func serve(_ client: Int32, core: LidHelperCore, queue: DispatchQueue) {
    var uid = uid_t()
    var gid = gid_t()
    guard getpeereid(client, &uid, &gid) == 0 else {
        return
    }

    let response: LidHelperResponse
    do {
        let data = try UnixSocketIO.read(from: client, maxBytes: maxRequestBytes)
        let request = try JSONDecoder().decode(LidHelperRequest.self, from: data)
        response = queue.sync {
            core.handle(request, peerUID: uid)
        }
    } catch {
        response = LidHelperResponse(ok: false, message: "Bad request", refusal: .badRequest)
    }

    if let data = try? JSONEncoder().encode(response) {
        try? UnixSocketIO.write(data, to: client)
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
