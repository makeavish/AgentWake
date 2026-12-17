import Foundation

public enum AgentWakeHelperConstants {
    public static let label = "com.makeavish.AgentWake.LidHelper"
    public static let plistName = "\(label).plist"
    public static let socketPath = "/var/run/agentwake-lid-helper.sock"
    /// Where the helper ships inside the app bundle.
    public static let bundledHelperRelativePath = "Contents/Library/PrivilegedHelperTools/AgentWakeHelper"
    /// Where the helper runs from. Root-owned, so nothing running as the user can replace it.
    public static let installedHelperPath = "/Library/PrivilegedHelperTools/\(label)"
    public static let installedPlistPath = "/Library/LaunchDaemons/\(plistName)"
    public static let ledgerPath = "/Library/Application Support/AgentWake/helper-ledger.json"
    /// Bumped whenever the app and helper must be updated together.
    public static let protocolVersion = 2

    /// The helper that AgentWake 0.3 installed. It ran from inside the app
    /// bundle under this label. Installing or removing the current helper also
    /// removes it.
    public static let legacyLabel = "com.makeavish.AgentWake.Helper"
    public static let legacyInstalledHelperPath = "/Library/PrivilegedHelperTools/\(legacyLabel)"
    public static let legacyInstalledPlistPath = "/Library/LaunchDaemons/\(legacyLabel).plist"
    public static let legacySocketPath = "/var/run/agentwake-helper.sock"
}

public enum LidHelperCommand: String, Codable, Equatable, Sendable {
    case status
    /// Keep lid sleep disabled for the next `ttlSeconds`. Repeat to extend.
    case hold
    // Distinct wire commands make old helpers reject a request whose AC and
    // absolute deadline constraints they don't know how to enforce.
    case beginDesk
    case renewDesk
    /// Restore lid sleep now.
    case release
}

public struct LidHelperRequest: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var command: LidHelperCommand
    public var ttlSeconds: Double?
    public var batteryFloorPercent: Int?
    public var maxSeconds: Double?
    public var deskID: UUID?
    public var deadline: Date?

    public init(
        protocolVersion: Int = AgentWakeHelperConstants.protocolVersion,
        command: LidHelperCommand,
        ttlSeconds: Double? = nil,
        batteryFloorPercent: Int? = nil,
        maxSeconds: Double? = nil,
        deskID: UUID? = nil,
        deadline: Date? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.command = command
        self.ttlSeconds = ttlSeconds
        self.batteryFloorPercent = batteryFloorPercent
        self.maxSeconds = maxSeconds
        self.deskID = deskID
        self.deadline = deadline
    }
}

public enum LidHelperReleaseReason: String, Codable, Equatable, Sendable {
    case requested
    /// The app stopped renewing: it quit, crashed or hung.
    case leaseExpired
    case timeLimit
    case batteryFloor
    case externalPower
}

public enum LidHelperRefusal: String, Codable, Equatable, Sendable {
    case wrongProtocol
    case notAllowed
    /// Lid sleep was already disabled without an AgentWake record. Leave it alone.
    case heldByOther
    case batteryFloor
    case externalPower
    case timeLimit
    case powerCommandFailed
    case badRequest
}

public struct LidHelperResponse: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var ok: Bool
    public var message: String
    public var refusal: LidHelperRefusal?
    /// The system's current `SleepDisabled` value, when it could be read.
    public var sleepDisabled: Int?
    /// Whether the helper currently owns the disabled-lid-sleep setting.
    public var holding: Bool
    public var expiresAt: Date?
    public var heldSince: Date?
    public var lastReleaseReason: LidHelperReleaseReason?
    public var lastReleaseAt: Date?
    /// SHA-256 of the running helper's executable, so the app can tell when
    /// the installed helper is not the one it ships.
    public var helperBuild: String?

    public init(
        protocolVersion: Int = AgentWakeHelperConstants.protocolVersion,
        ok: Bool,
        message: String,
        refusal: LidHelperRefusal? = nil,
        sleepDisabled: Int? = nil,
        holding: Bool = false,
        expiresAt: Date? = nil,
        heldSince: Date? = nil,
        lastReleaseReason: LidHelperReleaseReason? = nil,
        lastReleaseAt: Date? = nil,
        helperBuild: String? = nil
    ) {
        self.helperBuild = helperBuild
        self.protocolVersion = protocolVersion
        self.ok = ok
        self.message = message
        self.refusal = refusal
        self.sleepDisabled = sleepDisabled
        self.holding = holding
        self.expiresAt = expiresAt
        self.heldSince = heldSince
        self.lastReleaseReason = lastReleaseReason
        self.lastReleaseAt = lastReleaseAt
    }
}

/// What the helper wrote down before it touched the system setting, so it can
/// always put things back: after the app dies, after the helper restarts, after
/// a reboot.
public struct LidHelperLedger: Codable, Equatable, Sendable {
    public var priorDisablesleep: Int
    public var ownerUID: UInt32
    public var appliedAt: Date
    public var expiresAt: Date
    public var hardDeadline: Date
    public var batteryFloorPercent: Int
    /// Optional so that a version 2 automatic lease survives a helper update.
    public var deskID: UUID?
    /// If a restore fails, never resume this lease after reconnect or restart.
    public var pendingRelease: LidHelperReleaseReason?

    public init(
        priorDisablesleep: Int,
        ownerUID: UInt32,
        appliedAt: Date,
        expiresAt: Date,
        hardDeadline: Date,
        batteryFloorPercent: Int,
        deskID: UUID? = nil
    ) {
        self.priorDisablesleep = priorDisablesleep
        self.ownerUID = ownerUID
        self.appliedAt = appliedAt
        self.expiresAt = expiresAt
        self.hardDeadline = hardDeadline
        self.batteryFloorPercent = batteryFloorPercent
        self.deskID = deskID
    }
}

public protocol LidHelperPowerBackend {
    func currentDisablesleep() throws -> Int
    func setDisablesleep(_ value: Int) throws
    /// Nil when the Mac has no battery or it could not be read.
    func batteryPercent() -> Int?
    /// Nil when unknown.
    func isOnBattery() -> Bool?
}

public protocol LidHelperLedgerStore {
    func load() -> LidHelperLedger?
    func save(_ ledger: LidHelperLedger) throws
    func clear() throws
}

/// The helper's decisions, separate from sockets and `pmset` so they can be tested.
///
/// The helper is the safety authority for Lid-Closed Awake. It does not trust
/// the app to stay alive or to be right: lid sleep stays disabled only while the
/// app keeps renewing a short lease, and the helper restores it by itself when
/// the lease lapses, a time limit passes, or the battery runs low.
public final class LidHelperCore {
    public static let ttlRange: ClosedRange<Double> = 15...300
    public static let maxSecondsRange: ClosedRange<Double> = 60...(24 * 60 * 60)
    public static let defaultMaxSeconds: Double = 12 * 60 * 60
    public static let batteryFloorRange: ClosedRange<Int> = 5...80
    public static let defaultBatteryFloor = 15

    private let backend: LidHelperPowerBackend
    private let ledgerStore: LidHelperLedgerStore
    private let allowedUID: UInt32?
    private let buildIdentity: String?
    private let now: () -> Date
    private var lastReleaseReason: LidHelperReleaseReason?
    private var lastReleaseAt: Date?
    private var retryReason: LidHelperReleaseReason?
    /// Set when the time limit ends a hold. Further holds are refused until the
    /// app sends an explicit release, which it only does when the user turns
    /// the mode off or on again. Without this, an app that kept asking would
    /// simply start a fresh window.
    private var timeLimitLatched = false

    /// `allowedUID` is the one non-root user who may give commands. Nil allows only root.
    public init(
        backend: LidHelperPowerBackend,
        ledgerStore: LidHelperLedgerStore,
        allowedUID: UInt32?,
        buildIdentity: String? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.backend = backend
        self.ledgerStore = ledgerStore
        self.allowedUID = allowedUID
        self.buildIdentity = buildIdentity
        self.now = now
    }

    public func handle(_ request: LidHelperRequest, peerUID: UInt32) -> LidHelperResponse {
        guard request.protocolVersion == AgentWakeHelperConstants.protocolVersion else {
            return refuse(.wrongProtocol, "This helper speaks protocol \(AgentWakeHelperConstants.protocolVersion). Update the helper from AgentWake.")
        }
        guard peerUID == 0 || peerUID == allowedUID else {
            return refuse(.notAllowed, "This helper was installed for a different user.")
        }

        switch request.command {
        case .status:
            return status(message: "Helper running")
        case .hold, .beginDesk, .renewDesk:
            return hold(request, peerUID: peerUID)
        case .release:
            timeLimitLatched = false
            if ledgerStore.load() == nil {
                return status(message: "Nothing to release")
            }
            return release(reason: .requested)
        }
    }

    /// Call every few seconds and once at startup. Restores lid sleep when the
    /// lease has lapsed or a limit is reached.
    @discardableResult
    public func tick() -> LidHelperReleaseReason? {
        guard let ledger = ledgerStore.load() else {
            return nil
        }

        let timestamp = now()
        let reason: LidHelperReleaseReason?
        if timestamp >= ledger.hardDeadline {
            reason = .timeLimit
        } else if timestamp >= ledger.expiresAt {
            reason = .leaseExpired
        } else if let pending = retryReason ?? ledger.pendingRelease {
            reason = pending
        } else if ledger.deskID != nil && backend.isOnBattery() != false {
            reason = .externalPower
        } else if isBatteryBelowFloor(ledger.batteryFloorPercent) {
            reason = .batteryFloor
        } else {
            reason = nil
        }

        guard let reason else {
            return nil
        }
        guard release(reason: reason).ok else {
            return nil
        }
        if reason == .timeLimit {
            timeLimitLatched = true
        }
        return reason
    }

    // MARK: - Commands

    private func hold(_ request: LidHelperRequest, peerUID: UInt32) -> LidHelperResponse {
        let timestamp = now()
        let ttl = clamp(request.ttlSeconds ?? 90, to: Self.ttlRange)
        let floor = clamp(request.batteryFloorPercent ?? Self.defaultBatteryFloor, to: Self.batteryFloorRange)

        if timeLimitLatched {
            return refuse(.timeLimit, "The time limit for keeping the lid awake was reached. Turn Lid-Closed Awake on again to continue.")
        }

        let currentLedger = ledgerStore.load()
        if let reason = retryReason ?? currentLedger?.pendingRelease {
            _ = tick()
            return refuse(reason == .externalPower ? .externalPower : .powerCommandFailed,
                          "The previous request ended. Check lid sleep before trying again.")
        }
        let isDesk = request.command != .hold
        if isDesk {
            guard let id = request.deskID, let deadline = request.deadline,
                  deadline > timestamp, deadline.timeIntervalSince(timestamp) <= Self.maxSecondsRange.upperBound else {
                return refuse(.badRequest, "Check the end time and start a new desk session.")
            }
            if request.command == .beginDesk {
                guard currentLedger == nil else { return refuse(.badRequest, "End the existing hold first.") }
            } else {
                // An expired or unplugged session cannot restart on renewal.
                guard let ledger = currentLedger, ledger.deskID == id,
                      ledger.ownerUID == peerUID, timestamp < ledger.expiresAt else {
                    _ = tick()
                    let unplugged = lastReleaseReason == .externalPower
                    return refuse(unplugged ? .externalPower : .timeLimit, "The desk session ended.")
                }
            }
            guard backend.isOnBattery() == false else {
                if currentLedger != nil { _ = release(reason: .externalPower) }
                return refuse(.externalPower, "A desk session requires external power.")
            }
        } else if currentLedger?.deskID != nil {
            return refuse(.badRequest, "An automatic hold cannot replace a desk session.")
        }

        if isBatteryBelowFloor(floor) {
            if currentLedger != nil {
                _ = release(reason: .batteryFloor)
            }
            return refuse(.batteryFloor, "Battery is at or below \(floor)%. Lid sleep was left on.")
        }

        if var ledger = currentLedger {
            guard ledger.ownerUID == peerUID || peerUID == 0 else {
                return refuse(.notAllowed, "Lid sleep is being held for a different user.")
            }
            guard timestamp < ledger.hardDeadline else {
                _ = release(reason: .timeLimit)
                timeLimitLatched = true
                return refuse(.timeLimit, "The time limit for keeping the lid awake was reached.")
            }

            ledger.expiresAt = min(timestamp.addingTimeInterval(ttl), ledger.hardDeadline)
            ledger.batteryFloorPercent = floor
            do {
                try ledgerStore.save(ledger)
                // Sleep, wake or another tool can reset the setting while we hold it.
                if (try backend.currentDisablesleep()) != 1 {
                    try setAndVerifyDisablesleep(1)
                }
            } catch {
                // Repeating a failed ledger write must never leave the last
                // hold in place. Restore now, even before the old lease ends.
                let restored = release(reason: .requested)
                let detail = restored.ok ? "Lid sleep was restored." : "Restoring will be retried."
                return refuse(.powerCommandFailed, "Could not renew the request. \(detail) \(describe(error))")
            }
            return status(message: "Lid sleep stays disabled", verifiedValue: 1)
        }

        let current: Int
        do {
            current = try backend.currentDisablesleep()
        } catch {
            return refuse(.powerCommandFailed, describe(error))
        }
        guard current == 0 else {
            return refuse(.heldByOther, "Lid sleep is already disabled. AgentWake has no record of changing it.")
        }

        let maxSeconds = clamp(request.maxSeconds ?? Self.defaultMaxSeconds, to: Self.maxSecondsRange)
        let hardDeadline = min(timestamp.addingTimeInterval(maxSeconds), isDesk ? request.deadline ?? timestamp : .distantFuture)
        let ledger = LidHelperLedger(
            priorDisablesleep: current,
            ownerUID: peerUID,
            appliedAt: timestamp,
            expiresAt: min(timestamp.addingTimeInterval(ttl), hardDeadline),
            hardDeadline: hardDeadline,
            batteryFloorPercent: floor,
            deskID: isDesk ? request.deskID : nil
        )

        do {
            // Write the record first. If anything after this fails or the helper
            // dies, the record is what lets the next tick put the setting back.
            try ledgerStore.save(ledger)
        } catch {
            return refuse(.powerCommandFailed, "Could not record the current setting, so nothing was changed. \(describe(error))")
        }

        do {
            try setAndVerifyDisablesleep(1)
        } catch {
            // The setting may or may not have been applied. Releasing restores
            // it and clears the record only once the restore is confirmed.
            let restored = release(reason: .requested)
            let detail = restored.ok ? "The previous setting was restored." : "Restoring will be retried."
            return refuse(.powerCommandFailed, "\(describe(error)) \(detail)")
        }

        return status(message: "Lid sleep disabled", verifiedValue: 1)
    }

    private func release(reason: LidHelperReleaseReason) -> LidHelperResponse {
        guard var ledger = ledgerStore.load() else {
            return status(message: "Nothing to release")
        }

        do {
            // The ledger owns this change. A stale read must never let us skip
            // the restore, including on a retry after an unconfirmed write.
            try setAndVerifyDisablesleep(ledger.priorDisablesleep)
            // Only forget the record once the restore is confirmed.
            try ledgerStore.clear()
        } catch {
            retryReason = reason
            ledger.pendingRelease = reason
            try? ledgerStore.save(ledger)
            return refuse(.powerCommandFailed, "Could not restore lid sleep; it will be retried. \(describe(error))")
        }

        retryReason = nil
        lastReleaseReason = reason
        lastReleaseAt = now()
        return status(message: "Lid sleep restored", verifiedValue: ledger.priorDisablesleep)
    }

    private func setAndVerifyDisablesleep(_ value: Int) throws {
        try backend.setDisablesleep(value)
        guard try PmsetReader.verifyWrite({ try backend.currentDisablesleep() == value }) else {
            throw LidHelperFailure("macOS did not confirm SleepDisabled=\(value).")
        }
    }

    private func status(message: String, verifiedValue: Int? = nil) -> LidHelperResponse {
        let ledger = ledgerStore.load()
        return LidHelperResponse(
            ok: true,
            message: message,
            sleepDisabled: verifiedValue ?? (try? backend.currentDisablesleep()),
            holding: ledger != nil,
            expiresAt: ledger?.expiresAt,
            heldSince: ledger?.appliedAt,
            lastReleaseReason: lastReleaseReason,
            lastReleaseAt: lastReleaseAt,
            helperBuild: buildIdentity
        )
    }

    private func refuse(_ refusal: LidHelperRefusal, _ message: String) -> LidHelperResponse {
        let ledger = ledgerStore.load()
        return LidHelperResponse(
            ok: false,
            message: message,
            refusal: refusal,
            sleepDisabled: try? backend.currentDisablesleep(),
            holding: ledger != nil,
            expiresAt: ledger?.expiresAt,
            heldSince: ledger?.appliedAt,
            lastReleaseReason: lastReleaseReason,
            lastReleaseAt: lastReleaseAt,
            helperBuild: buildIdentity
        )
    }

    private func isBatteryBelowFloor(_ floor: Int) -> Bool {
        guard backend.isOnBattery() == true, let percent = backend.batteryPercent() else {
            return false
        }
        return percent <= floor
    }

    private func clamp<T: Comparable>(_ value: T, to range: ClosedRange<T>) -> T {
        min(max(value, range.lowerBound), range.upperBound)
    }

    private func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}

struct LidHelperFailure: Error, LocalizedError {
    var message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}

/// Keeps the ledger in a file that only root can write.
public struct FileLidHelperLedgerStore: LidHelperLedgerStore {
    public let url: URL

    public init(url: URL = URL(fileURLWithPath: AgentWakeHelperConstants.ledgerPath)) {
        self.url = url
    }

    public func load() -> LidHelperLedger? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        if let data = try? Data(contentsOf: url),
           let ledger = try? JSONDecoder().decode(LidHelperLedger.self, from: data) {
            return ledger
        }
        // A record exists but cannot be read. Something of ours was applied, so
        // treat it as an expired hold with the normal setting to go back to.
        return LidHelperLedger(
            priorDisablesleep: 0,
            ownerUID: 0,
            appliedAt: .distantPast,
            expiresAt: .distantPast,
            hardDeadline: .distantFuture,
            batteryFloorPercent: LidHelperCore.defaultBatteryFloor
        )
    }

    public func save(_ ledger: LidHelperLedger) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        let data = try JSONEncoder().encode(ledger)
        try AtomicFileWriter.write(data, to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func clear() throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        try FileManager.default.removeItem(at: url)
    }
}
