import CryptoKit
import Darwin
import Foundation
import ServiceManagement

public enum AgentWakeHelperError: Error, Equatable, LocalizedError {
    /// No helper is listening.
    case notInstalled
    /// A helper answered, but it is from an older AgentWake.
    case outdated
    case unavailable(String)
    case refused(LidHelperRefusal, String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled:
            "The Lid-Closed Awake helper is not installed yet."
        case .outdated:
            "The installed helper is from an older AgentWake and needs to be updated."
        case .unavailable(let message):
            message
        case .refused(_, let message):
            message
        }
    }
}

/// How the app talks to the helper. A protocol so tests can stand in for it.
public protocol LidHelperClient: Sendable {
    func send(_ request: LidHelperRequest) throws -> LidHelperResponse
}

/// Talks to the helper over its Unix socket. Every call has a deadline, so a
/// helper that stops answering cannot hang the app.
public struct UnixLidHelperClient: LidHelperClient {
    public let socketPath: String
    public let timeoutSeconds: Int
    public let maxResponseBytes: Int

    public init(
        socketPath: String = AgentWakeHelperConstants.socketPath,
        timeoutSeconds: Int = 4,
        maxResponseBytes: Int = 64 * 1024
    ) {
        self.socketPath = socketPath
        self.timeoutSeconds = timeoutSeconds
        self.maxResponseBytes = maxResponseBytes
    }

    public func send(_ request: LidHelperRequest) throws -> LidHelperResponse {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw AgentWakeHelperError.unavailable("Could not open a socket to the helper.")
        }
        defer {
            Darwin.close(descriptor)
        }
        UnixSocketIO.configure(descriptor, timeoutSeconds: timeoutSeconds)

        do {
            try UnixSocketIO.withAddress(path: socketPath) { address, length in
                // A refused connection can just mean the helper's queue is full
                // for a moment, so try a few times before concluding it is gone.
                var attempt = 0
                while Darwin.connect(descriptor, address, length) != 0 {
                    let reason = errno
                    attempt += 1
                    if reason == EINTR {
                        continue
                    }
                    if reason == ECONNREFUSED, attempt < 6 {
                        usleep(100_000)
                        continue
                    }
                    if reason == EACCES || reason == EPERM {
                        throw AgentWakeHelperError.unavailable("The helper is installed for a different user.")
                    }
                    throw AgentWakeHelperError.notInstalled
                }
            }
            try UnixSocketIO.write(try JSONEncoder().encode(request), to: descriptor)
            Darwin.shutdown(descriptor, SHUT_WR)
            let data = try UnixSocketIO.read(from: descriptor, maxBytes: maxResponseBytes)

            guard let response = try? JSONDecoder().decode(LidHelperResponse.self, from: data),
                  response.protocolVersion == AgentWakeHelperConstants.protocolVersion else {
                // Helpers before protocol 2 answer in a different shape.
                throw AgentWakeHelperError.outdated
            }
            if !response.ok, response.refusal == .wrongProtocol {
                throw AgentWakeHelperError.outdated
            }
            return response
        } catch let error as AgentWakeHelperError {
            throw error
        } catch {
            throw AgentWakeHelperError.unavailable("The helper did not answer: \(error.localizedDescription)")
        }
    }
}

/// Small blocking socket helpers shared by the app, CLI and helper.
public enum UnixSocketIO {
    public struct Failure: Error, LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    /// Applies read and write deadlines and stops a closed peer from raising SIGPIPE.
    public static func configure(_ descriptor: Int32, timeoutSeconds: Int) {
        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, size)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
        var on: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Whether a failed `accept` is worth retrying. A client that disconnects
    /// before it is accepted, a signal, or a brief shortage of descriptors are
    /// all passing conditions. Anything else means the listener itself is gone.
    public static func shouldKeepAccepting(after error: Int32) -> Bool {
        switch error {
        case EINTR, ECONNABORTED:
            return true
        case EMFILE, ENFILE, ENOBUFS, ENOMEM:
            usleep(100_000)
            return true
        default:
            return false
        }
    }

    /// Reads until the peer closes its sending side.
    public static func read(from descriptor: Int32, maxBytes: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 {
                data.append(buffer, count: count)
                guard data.count <= maxBytes else {
                    throw Failure(message: "The message is too large.")
                }
                continue
            }
            if count == 0 {
                break
            }
            if errno == EINTR {
                continue
            }
            throw Failure(message: errno == EAGAIN ? "Timed out waiting for data." : String(cString: strerror(errno)))
        }
        guard !data.isEmpty else {
            throw Failure(message: "The connection closed without sending anything.")
        }
        return data
    }

    public static func write(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else {
                return
            }
            var written = 0
            while written < data.count {
                let result = Darwin.write(descriptor, base.advanced(by: written), data.count - written)
                if result > 0 {
                    written += result
                    continue
                }
                if result == -1, errno == EINTR {
                    continue
                }
                throw Failure(message: errno == EAGAIN ? "Timed out sending data." : String(cString: strerror(errno)))
            }
        }
    }

    public static func withAddress<T>(
        path: String,
        _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T
    ) throws -> T {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw Failure(message: "The socket path is too long: \(path)")
        }

        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { rawBuffer in
            for (index, byte) in bytes.enumerated() {
                rawBuffer[index] = byte
            }
            rawBuffer[bytes.count] = 0
        }
        let length = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + bytes.count + 1
        address.sun_len = UInt8(length)

        return try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try body($0, socklen_t(length))
            }
        }
    }
}

/// Even explicit control commands in an isolated development copy must
/// never install, remove or update the system helper.
public struct DisconnectedHelperManager: AgentWakePrivilegedHelperManaging {
    public init() {}
    public func installState() -> LidHelperInstallState { .notInstalled }
    public func statusMessage() -> String { "The helper is unavailable in an isolated copy." }
    public func repair() throws -> String { throw AgentWakeHelperError.unavailable(statusMessage()) }
    public func unregister() throws -> String { throw AgentWakeHelperError.unavailable(statusMessage()) }
}

public extension AgentWakePrivilegedHelperManaging {
    func removeLegacyServiceRegistration() {}
    func automaticInstallState() -> LidHelperInstallState { installState() }

    func restoreLidSleep(to value: Int) throws {
        throw AgentWakeHelperError.unavailable("This copy of AgentWake cannot change the lid sleep setting.")
    }
}

public enum LidHelperInstallState: Equatable, Sendable {
    case ready
    case notInstalled
    case outdated
    case unreachable(String)
}

public protocol AgentWakePrivilegedHelperManaging: Sendable {
    /// Best-effort removal of what an older AgentWake registered. No prompt.
    func removeLegacyServiceRegistration()
    func installState() -> LidHelperInstallState
    func automaticInstallState() -> LidHelperInstallState
    func statusMessage() -> String
    /// Installs or updates the helper. Shows one administrator prompt.
    func repair() throws -> String
    /// Removes the helper. Shows one administrator prompt if one is installed.
    func unregister() throws -> String
    /// Sets `pmset disablesleep` directly, without the helper. Shows one
    /// administrator prompt. Only for the setting AgentWake 0.3 left behind.
    func restoreLidSleep(to value: Int) throws
}

/// Installs, updates and removes the helper.
///
/// The helper runs as root, so where it runs from matters. It is copied to a
/// root-owned location and launched from there; the copy inside the app bundle,
/// which the user's own processes can overwrite, is never executed as root.
///
/// AgentWake is not signed with a Developer ID, so the helper cannot verify its
/// caller by code signature. It accepts commands from one user ID, recorded at
/// install time, and can do exactly one thing: turn lid sleep off for a bounded
/// time and put it back.
public final class AgentWakePrivilegedHelperManager: AgentWakePrivilegedHelperManaging, @unchecked Sendable {
    private let client: LidHelperClient
    private let bundleURL: URL
    private let bundledBuild: String?

    public init(client: LidHelperClient = UnixLidHelperClient(), bundleURL: URL = Bundle.main.bundleURL) {
        self.client = client
        self.bundleURL = bundleURL
        // Compare against the build this app launched with. An installation
        // still verifies the bundle and hashes the file again before copying.
        self.bundledBuild = Self.sha256(of: bundleURL.appendingPathComponent(AgentWakeHelperConstants.bundledHelperRelativePath))
    }

    public func installState() -> LidHelperInstallState { checkBuild(automatic: false) }

    /// The published 0.4.1 and 0.4.2 helper already verifies and restores
    /// automatic holds. Keep that exact build working until the user chooses
    /// the new AC-only feature. Older, unverified binaries still need repair.
    static let automaticOnlyBuild = "fbc18c6f9096f295f2895e19e243817342aacc0e010cdf971d2a269c4d89b10e"

    public func automaticInstallState() -> LidHelperInstallState { checkBuild(automatic: true) }

    private func checkBuild(automatic: Bool) -> LidHelperInstallState {
        do {
            let response = try client.send(LidHelperRequest(command: .status))
            if automatic, response.helperBuild == Self.automaticOnlyBuild { return .ready }
            // Same protocol is not enough: a fixed helper must replace the old one.
            guard let running = response.helperBuild, let bundled = bundledBuild,
                  running == bundled else { return .outdated }
            return .ready
        } catch AgentWakeHelperError.notInstalled {
            return .notInstalled
        } catch AgentWakeHelperError.outdated {
            return .outdated
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    private var bundledHelperURL: URL {
        bundleURL.appendingPathComponent(AgentWakeHelperConstants.bundledHelperRelativePath)
    }

    /// Whether a helper has been installed on this Mac. A file check only.
    public static var isInstalledOnDisk: Bool {
        FileManager.default.fileExists(atPath: AgentWakeHelperConstants.installedHelperPath)
    }

    public static func sha256(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func statusMessage() -> String {
        do {
            let response = try client.send(LidHelperRequest(command: .status))
            var lines = ["Helper: running (protocol \(response.protocolVersion))"]
            if let sleepDisabled = response.sleepDisabled {
                lines.append("SleepDisabled=\(sleepDisabled)")
            }
            lines.append(response.holding ? "Holding lid sleep off" : "Not holding")
            if let reason = response.lastReleaseReason {
                lines.append("Last release: \(reason.rawValue)")
            }
            return lines.joined(separator: "\n")
        } catch {
            return "Helper: \(error.localizedDescription)"
        }
    }

    public func repair() throws -> String {
        if installState() == .ready {
            return statusMessage()
        }

        let bundledHelper = bundledHelperURL
        // Refuse to install a helper from an app whose contents no longer match
        // its code signature. This catches a corrupted or casually modified
        // copy. It is not a defence against a determined process running as
        // this user, which could re-sign the app; without a Developer ID there
        // is no identity to pin, and the administrator prompt is the gate.
        try verifyBundleIsIntact()
        guard let expectedHash = Self.sha256(of: bundledHelper) else {
            throw AgentWakeHelperError.unavailable("This copy of AgentWake does not include the helper: \(bundledHelper.path)")
        }

        removeLegacyServiceRegistration()

        try runAdministratorShellScript(
            Self.installScript(
                bundledHelperPath: bundledHelper.path,
                expectedSHA256: expectedHash,
                allowedUID: getuid()
            ),
            prompt: "AgentWake wants to install its Lid-Closed Awake helper."
        )

        // launchd needs a moment to start the helper and create its socket.
        for _ in 0..<20 where installState() != .ready {
            Thread.sleep(forTimeInterval: 0.25)
        }
        guard installState() == .ready else {
            throw AgentWakeHelperError.unavailable("The helper was installed but is not answering yet. Try again in a moment.")
        }
        return statusMessage()
    }

    public func unregister() throws -> String {
        removeLegacyServiceRegistration()

        let fileManager = FileManager.default
        let installed = [
            AgentWakeHelperConstants.installedHelperPath,
            AgentWakeHelperConstants.installedPlistPath,
            AgentWakeHelperConstants.legacyInstalledHelperPath,
            AgentWakeHelperConstants.legacyInstalledPlistPath
        ].contains { fileManager.fileExists(atPath: $0) }
        guard installed || installState() != .notInstalled else {
            return "Helper: not installed"
        }

        try runAdministratorShellScript(
            Self.uninstallScript(),
            prompt: "AgentWake wants to remove its Lid-Closed Awake helper."
        )
        return "Helper: removed"
    }

    public func restoreLidSleep(to value: Int) throws {
        guard value == 0 || value == 1 else {
            throw AgentWakeHelperError.unavailable("Refusing to set disablesleep to \(value).")
        }
        try runAdministratorShellScript(
            ["/usr/bin/pmset disablesleep \(value)"],
            prompt: "AgentWake wants to turn lid sleep back on. An earlier version left it disabled."
        )
    }

    /// AgentWake 0.3 registered its helper with Service Management, which ran
    /// it as root from inside the app bundle. Drop that registration if it is
    /// still there. Needs no password; does nothing if there is none.
    public func removeLegacyServiceRegistration() {
        if #available(macOS 13.0, *) {
            try? SMAppService.daemon(plistName: "\(AgentWakeHelperConstants.legacyLabel).plist").unregister()
        }
    }

    // MARK: - Scripts run as root

    /// Stops and removes the 0.3 helper, and tells launchd not to start that
    /// label again even if an old registration resurfaces.
    static func legacyCleanupCommands() -> [String] {
        let legacy = AgentWakeHelperConstants.legacyLabel
        return [
            "(/bin/launchctl bootout \(shellQuote("system/\(legacy)")) >/dev/null 2>&1 || /usr/bin/true)",
            "(/bin/launchctl disable \(shellQuote("system/\(legacy)")) >/dev/null 2>&1 || /usr/bin/true)",
            "/bin/rm -f \(shellQuote(AgentWakeHelperConstants.legacyInstalledPlistPath)) \(shellQuote(AgentWakeHelperConstants.legacyInstalledHelperPath)) \(shellQuote(AgentWakeHelperConstants.legacySocketPath))"
        ]
    }

    /// Each line is one command. They are joined with `&&`, so any failure stops
    /// the install before the next step.
    static func installScript(bundledHelperPath: String, expectedSHA256: String, allowedUID: uid_t) -> [String] {
        let label = AgentWakeHelperConstants.label
        let helper = AgentWakeHelperConstants.installedHelperPath
        let plist = AgentWakeHelperConstants.installedPlistPath
        let staging = "\(helper).installing"
        return legacyCleanupCommands() + [
            "/bin/mkdir -p /Library/PrivilegedHelperTools",
            // Copy first, then check the copy. The bundle is user-writable, so the
            // file could change between the app reading it and root copying it.
            "/bin/cp -f \(shellQuote(bundledHelperPath)) \(shellQuote(staging))",
            "/usr/sbin/chown root:wheel \(shellQuote(staging))",
            "/bin/chmod 755 \(shellQuote(staging))",
            "/bin/test \"$(/usr/bin/shasum -a 256 \(shellQuote(staging)) | /usr/bin/cut -d ' ' -f 1)\" = \(shellQuote(expectedSHA256))",
            "(/bin/launchctl bootout \(shellQuote("system/\(label)")) >/dev/null 2>&1 || /usr/bin/true)",
            "/bin/mv -f \(shellQuote(staging)) \(shellQuote(helper))",
            "/usr/bin/printf '%s' \(shellQuote(launchDaemonPlist(allowedUID: allowedUID))) > \(shellQuote(plist))",
            "/usr/sbin/chown root:wheel \(shellQuote(plist))",
            "/bin/chmod 644 \(shellQuote(plist))",
            "/bin/launchctl bootstrap system \(shellQuote(plist))"
        ]
    }

    static func uninstallScript() -> [String] {
        let label = AgentWakeHelperConstants.label
        let ledger = AgentWakeHelperConstants.ledgerPath
        return legacyCleanupCommands() + [
            // Stopping the helper makes it restore lid sleep on its way out.
            "(/bin/launchctl bootout \(shellQuote("system/\(label)")) >/dev/null 2>&1 || /usr/bin/true)",
            // If its record is still there, the restore did not happen. Do it here.
            "(/bin/test ! -f \(shellQuote(ledger)) || /usr/bin/pmset disablesleep 0)",
            "/bin/rm -f \(shellQuote(ledger)) \(shellQuote(AgentWakeHelperConstants.installedPlistPath)) \(shellQuote(AgentWakeHelperConstants.installedHelperPath)) \(shellQuote(AgentWakeHelperConstants.socketPath))"
        ]
    }

    /// On one line, so it survives being passed through AppleScript and the shell.
    static func launchDaemonPlist(allowedUID: uid_t) -> String {
        [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">"#,
            #"<plist version="1.0"><dict>"#,
            "<key>Label</key><string>\(AgentWakeHelperConstants.label)</string>",
            "<key>ProgramArguments</key><array>",
            "<string>\(AgentWakeHelperConstants.installedHelperPath)</string>",
            "<string>--daemon</string><string>--allow-uid</string><string>\(allowedUID)</string>",
            "</array>",
            "<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>",
            "<key>StandardErrorPath</key><string>/var/log/agentwake-helper.log</string>",
            "</dict></plist>"
        ].joined()
    }

    /// The AppleScript that runs `lines` as root after one password prompt.
    static func administratorAppleScript(_ lines: [String], prompt: String) -> String {
        let script = lines.joined(separator: " && ")
        return "do shell script \(appleScriptString(script)) with prompt \(appleScriptString(prompt)) with administrator privileges"
    }

    private func verifyBundleIsIntact() throws {
        // A development build run outside an app bundle has no seal to check.
        guard bundleURL.pathExtension == "app" else {
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--verify", "--deep", "--strict", bundleURL.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw AgentWakeHelperError.unavailable("Could not check this copy of AgentWake: \(error.localizedDescription)")
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw AgentWakeHelperError.unavailable(
                "This copy of AgentWake has been changed since it was built, so its helper will not be installed. Download a fresh copy and try again."
            )
        }
    }

    private func runAdministratorShellScript(_ lines: [String], prompt: String) throws {
        let appleScript = Self.administratorAppleScript(lines, prompt: prompt)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", appleScript]
        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe

        do {
            try process.run()
        } catch {
            throw AgentWakeHelperError.unavailable(error.localizedDescription)
        }
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let detail = String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.contains("-128") {
                throw AgentWakeHelperError.unavailable("The administrator prompt was cancelled. Nothing was changed.")
            }
            throw AgentWakeHelperError.unavailable(detail.isEmpty ? "The administrator step failed." : detail)
        }
    }
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private func appleScriptString(_ value: String) -> String {
    "\"" + value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
    + "\""
}
