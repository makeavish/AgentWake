import Foundation
import IOKit

/// Reads the system's lid-sleep setting. Needs no privileges.
public enum PmsetReader {
    public static func currentDisablesleep() throws -> Int {
        try currentDisablesleep(systemValue: systemSleepDisabled(), readLive: { try run(["-g", "live"]) })
    }

    // powerd can publish an explicit false here even before the first write,
    // when pmset omits the row. Never infer false from a missing property.
    private static func systemSleepDisabled() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(
            service, "SleepDisabled" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue(), CFGetTypeID(value) == CFBooleanGetTypeID() else {
            return nil
        }
        return value as? Bool
    }

    static func currentDisablesleep(systemValue: Bool?, readLive: () throws -> String) throws -> Int {
        if let systemValue {
            return systemValue ? 1 : 0
        }

        // Only an explicit value counts. The per-power-source profiles in
        // pmset -g custom omit this system-wide setting even while it is on.
        let output: String
        do {
            output = try readLive()
        } catch {
            output = try readLive()
        }
        guard let value = parseDisablesleepValue(from: output) else {
            throw ClosedLidModeError.pmsetFailed("macOS did not report the SleepDisabled setting.")
        }
        return value
    }

    /// pmset saves the preference before powerd updates IOPMrootDomain.
    /// Allow half a second for propagation without repeating the write.
    static func verifyWrite(_ matches: () throws -> Bool) rethrows -> Bool {
        for delay in [0, 0.025, 0.075, 0.15, 0.25] {
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            if try matches() { return true }
        }
        return false
    }

    public static func parseDisablesleepValue(from output: String) -> Int? {
        var result: Int?
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let key = fields.first?.lowercased(), key == "sleepdisabled" || key == "disablesleep" else {
                continue
            }
            guard result == nil, fields.count == 2, fields[1] == "0" || fields[1] == "1" else {
                return nil
            }
            result = Int(fields[1])
        }
        return result
    }

    private static func run(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = arguments
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ClosedLidModeError.pmsetFailed("pmset \(arguments.joined(separator: " ")) failed")
        }
        return String(decoding: data, as: UTF8.self)
    }
}

public enum ClosedLidModeError: Error, Equatable, LocalizedError {
    case pmsetFailed(String)
    case helperNeeded(LidHelperInstallState)
    case releaseFailed(String)

    public var errorDescription: String? {
        switch self {
        case .pmsetFailed(let message):
            message
        case .helperNeeded(.outdated):
            "The Lid-Closed Awake helper needs to be updated. macOS will ask for an administrator password once."
        case .helperNeeded:
            "Lid-Closed Awake needs its helper installed. macOS will ask for an administrator password once."
        case .releaseFailed(let message):
            "Could not restore lid sleep: \(message)"
        }
    }
}

/// Why Lid-Closed Awake turned itself off. It stays off until the user turns it on again.
public enum LidCutoffReason: String, Codable, Equatable, Sendable {
    case battery
    case externalPower
    case thermalPressure
    case temperature
    case timeLimit

    public var explanation: String {
        switch self {
        case .battery:
            "the battery reached the floor you set"
        case .externalPower:
            "external power was disconnected or could not be confirmed"
        case .thermalPressure:
            "macOS reported critical thermal pressure"
        case .temperature:
            "the temperature sensor stayed above your cutoff"
        case .timeLimit:
            "it had been on for the maximum time"
        }
    }
}

public enum ClosedLidStatus: Equatable, Sendable {
    /// The user has not turned Lid-Closed Awake on.
    case off
    /// On, with no agent working. The Mac sleeps normally when the lid closes.
    case armedIdle
    /// On, and lid sleep is disabled right now because an agent is working.
    case active
    /// Lid sleep is disabled, but AgentWake cannot confirm ownership.
    case heldByOther
    /// On, but the helper is missing or out of date, so it cannot take effect.
    case needsHelper
    /// Turned itself off for safety.
    case cutoff(LidCutoffReason)
    case unknown(reason: String)

    public var isOn: Bool {
        switch self {
        case .armedIdle, .active, .needsHelper:
            true
        case .off, .heldByOther, .cutoff, .unknown:
            false
        }
    }
}

/// UI reads these values together, without doing IPC. A lease and a fresh
/// readback are both required before showing the illuminated status.
public struct LidObservation: Equatable, Sendable {
    public var status: ClosedLidStatus
    public var automatic: Bool
    public var deskDeadline: Date?
    public var checkedAt: Date?
    public var value: Int?
    public var leaseExpiresAt: Date?
    public var restoring: Bool
    public var settlingUntil: Date?
    /// In-memory only. These IDs are never written to the helper ledger.
    public var deskSessions: Set<UUID> = []

    public func verifiedHold(at time: Date) -> Bool {
        guard status == .active, !restoring, value == 1, let checkedAt, let leaseExpiresAt,
              checkedAt <= time, time.timeIntervalSince(checkedAt) <= 30, time < leaseExpiresAt,
              time < (deskDeadline ?? .distantFuture) else { return false }
        return automatic || deskDeadline != nil
    }

    public var needsAttention: Bool {
        if restoring { return true }
        switch status {
        case .unknown, .heldByOther, .cutoff, .needsHelper: return true
        default: return false
        }
    }
}

/// Lid-Closed Awake: a standing switch that follows the work.
///
/// While it is on, lid sleep is disabled whenever an agent is working and
/// restored a short while after the work ends. The helper enforces the lease;
/// this class only decides when to ask for it.
///
/// `status()` never touches the helper or runs a command, so the UI can call it
/// freely. All helper traffic happens in `reconcile`, `arm`, `disarm` and
/// `shutdown`, which the caller runs off the main thread.
public final class ClosedLidModeController: @unchecked Sendable {
    /// How long each lease lasts. Renewed well inside this.
    public static let leaseSeconds: Double = 90
    /// How long lid sleep stays disabled after the last hold ends. A wrong
    /// release with the lid shut cannot be undone until the user opens the Mac,
    /// so this errs toward staying awake a little longer.
    public static let releaseSettleSeconds: TimeInterval = 120

    private struct PersistedState: Codable {
        var armed: Bool
        var cutoffReason: LidCutoffReason?
        var cutoffAt: Date?
    }

    /// What AgentWake 0.3 kept in this same file while it had lid sleep
    /// disabled. 0.3 changed the setting itself, with nothing to put it back if
    /// the app died.
    private struct LegacyState: Decodable {
        var previousDisablesleep: Int
        var phase: String
    }

    private let paths: AgentWakePaths
    private let helper: LidHelperClient
    private let helperInstallState: () -> LidHelperInstallState
    private let readDisablesleep: () throws -> Int
    private let safetyProvider: () -> SafetySettings
    private let now: () -> Date
    private let lock = NSLock()
    // Serialize state-changing IPC and replies, never UI reads. Reconciliation
    // can itself need to disarm on a cutoff.
    private let operations = NSRecursiveLock()
    private struct Desk {
        let id: UUID
        let deadline: Date
        let sessions: Set<UUID>
    }
    private var desk: Desk?
    private var checkedAt: Date?
    private var checkedValue: Int?
    private var leaseExpiresAt: Date?
    private var settlingUntil: Date?
    private var restoreUnconfirmed = false
    private var pendingDisarmSave = false

    private var persisted: PersistedState
    private var helperHolding = false
    private var needsHelper = false
    private var heldByOther = false
    private var lastHoldWantedAt: Date?
    private var lastOtherCheckAt: Date?
    private var lastError: String?
    /// The value 0.3 meant to restore, while that restore is still owed.
    private var legacyRestoreValue: Int?

    public init(
        paths: AgentWakePaths = .defaultPaths(),
        helper: LidHelperClient = UnixLidHelperClient(),
        helperInstallState: @escaping () -> LidHelperInstallState = { .ready },
        readDisablesleep: @escaping () throws -> Int = PmsetReader.currentDisablesleep,
        safetyProvider: @escaping () -> SafetySettings = { SafetySettings() },
        now: @escaping () -> Date = Date.init
    ) {
        self.paths = paths
        self.helper = helper
        self.helperInstallState = helperInstallState
        self.readDisablesleep = readDisablesleep
        self.safetyProvider = safetyProvider
        self.now = now
        if let data = try? Data(contentsOf: paths.closedLidModeStateURL),
           let state = try? JSONDecoder().decode(PersistedState.self, from: data) {
            self.persisted = state
        } else {
            self.persisted = PersistedState(armed: false)
            if let data = try? Data(contentsOf: paths.closedLidModeStateURL),
               let legacy = try? JSONDecoder().decode(LegacyState.self, from: data),
               legacy.phase == "active", legacy.previousDisablesleep == 0 {
                self.legacyRestoreValue = legacy.previousDisablesleep
            }
        }
    }

    // MARK: - Reading state (no I/O)

    public var isArmed: Bool {
        lock.withLock { persisted.armed || desk != nil }
    }

    public var observation: LidObservation {
        lock.withLock {
            LidObservation(
                status: statusLocked(), automatic: persisted.armed, deskDeadline: desk?.deadline,
                checkedAt: checkedAt, value: checkedValue, leaseExpiresAt: leaseExpiresAt,
                restoring: pendingDisarmSave || restoreUnconfirmed || (helperHolding && !persisted.armed && desk == nil),
                settlingUntil: settlingUntil, deskSessions: desk?.sessions ?? []
            )
        }
    }

    /// Whether the helper is holding lid sleep off for AgentWake right now.
    public func isAgentWakeOwnedEnabled() -> Bool {
        lock.withLock { helperHolding }
    }

    public func status() -> ClosedLidStatus { lock.withLock { statusLocked() } }

    private func statusLocked() -> ClosedLidStatus {
        if persisted.armed || desk != nil {
            if needsHelper {
                return .needsHelper
            }
            if heldByOther {
                return .heldByOther
            }
            if let lastError {
                return .unknown(reason: lastError)
            }
            return helperHolding ? .active : .armedIdle
        }
        if helperHolding {
            return .active
        }
        if legacyRestoreValue != nil {
            return .unknown(reason: "an earlier version of AgentWake left lid sleep disabled. Choose Turn On, or reopen AgentWake, and approve the prompt to restore it.")
        }
        if heldByOther {
            return .heldByOther
        }
        if let lastError {
            return .unknown(reason: lastError)
        }
        if let reason = persisted.cutoffReason { return .cutoff(reason) }
        return .off
    }

    public func statusMessage() -> String {
        let reading = observation
        if reading.restoring { return "Lid sleep restoration is unconfirmed. Keep the lid open and check again." }
        switch reading.status {
        case .off:
            return "Lid-Closed Awake is off."
        case .armedIdle:
            return "Automatic mode is on. The next agent turn can disable lid sleep."
        case .active:
            guard reading.verifiedHold(at: now()), let date = reading.checkedAt else {
                return "Keep the lid open. Waiting for a fresh check of the lid sleep setting."
            }
            let mode = reading.deskDeadline.map { "Desk session until \($0.formatted())." } ?? "Automatic mode."
            return "Lid sleep is off. Checked \(date.formatted()). \(mode)"
        case .heldByOther:
            return "Lid sleep is disabled. AgentWake cannot confirm who changed it, so it left the setting alone."
        case .needsHelper:
            return "Lid-Closed Awake is on but its helper is not installed or needs an update."
        case .cutoff(let reason):
            return "Lid-Closed Awake turned itself off because \(reason.explanation). Turn it on again when you are ready."
        case .unknown(let reason):
            return "Lid-Closed Awake status is unknown: \(reason)"
        }
    }

    public func currentDisablesleepValue() throws -> Int {
        try readDisablesleep()
    }

    /// The value lid sleep must be put back to because AgentWake 0.3 left it
    /// disabled, or nil when nothing is owed. Reads the system setting.
    public func lidSleepLeftDisabledByOlderVersion() -> Int? {
        guard let value = lock.withLock({ legacyRestoreValue }) else {
            return nil
        }
        guard let current = try? readDisablesleep(), current == value else {
            return value
        }
        // Already back, by this app or by hand. Drop 0.3's record.
        lock.withLock {
            legacyRestoreValue = nil
            heldByOther = false
        }
        try? save()
        return nil
    }

    // MARK: - Changing state

    /// Turns the mode on. Throws `helperNeeded` if the helper must be installed first.
    @discardableResult
    public func arm() throws -> String {
        operations.lock()
        defer { operations.unlock() }
        guard lock.withLock({ desk == nil }) else {
            throw ClosedLidModeError.pmsetFailed("End the desk session before turning on automatic mode.")
        }
        let response: LidHelperResponse
        do {
            // An explicit release clears any latched time limit in the helper
            // and proves the helper is reachable before we claim to be on.
            response = try helper.send(LidHelperRequest(command: .release))
        } catch AgentWakeHelperError.notInstalled {
            throw ClosedLidModeError.helperNeeded(.notInstalled)
        } catch AgentWakeHelperError.outdated {
            throw ClosedLidModeError.helperNeeded(.outdated)
        } catch {
            throw ClosedLidModeError.helperNeeded(.unreachable(error.localizedDescription))
        }

        try recordRelease(response)
        lock.withLock {
            persisted = PersistedState(armed: true)
            lastHoldWantedAt = nil
        }
        do {
            try save()
        } catch {
            lock.withLock { persisted = PersistedState(armed: false) }
            throw error
        }
        return statusMessage()
    }

    /// Turns the mode off and restores lid sleep. Throws if the restore could
    /// not be confirmed; the mode is off either way and the restore is retried.
    @discardableResult
    public func disarm(cutoff reason: LidCutoffReason? = nil) throws -> String {
        operations.lock()
        defer { operations.unlock() }
        lock.withLock {
            desk = nil
            settlingUntil = nil
            persisted = PersistedState(armed: false, cutoffReason: reason, cutoffAt: reason == nil ? nil : now())
            lastHoldWantedAt = nil
        }
        // A storage problem must never delay the system restore.
        let saved = Result { try save() }
        lock.withLock { pendingDisarmSave = (try? saved.get()) == nil }
        try releaseNow()
        try saved.get()
        return statusMessage()
    }

    /// Restores lid sleep without changing whether the mode is on. For app quit.
    /// Does nothing unless the helper is holding for us.
    public func shutdown() throws {
        operations.lock()
        defer { operations.unlock() }
        guard lock.withLock({ helperHolding || restoreUnconfirmed }) else {
            return
        }
        try releaseNow()
    }

    /// A one-off request is never armed on disk. The helper also checks power
    /// and the original deadline independently, even if the app stops running.
    public func startDeskSession(until deadline: Date, sessions: Set<UUID>) throws {
        operations.lock()
        defer { operations.unlock() }
        guard !isArmed, !sessions.isEmpty, !observation.restoring, deadline > now(),
              deadline.timeIntervalSince(now()) <= Double(safetyProvider().maxLidClosedHours) * 3600 else {
            throw ClosedLidModeError.pmsetFailed("Check the time limit, automatic mode and current agent work.")
        }
        let request = Desk(id: UUID(), deadline: deadline, sessions: sessions)
        // Clear the previous time-limit latch. Never take over an unowned setting.
        let response = try helper.send(LidHelperRequest(command: .release))
        try recordRelease(response)
        guard response.sleepDisabled == 0 else {
            throw ClosedLidModeError.pmsetFailed("Couldn’t confirm normal lid sleep. Keep the lid open.")
        }
        lock.withLock { persisted = PersistedState(armed: false) }
        try save()
        lock.withLock {
            desk = request
            lastHoldWantedAt = now()
        }
        renew(beginDesk: true)
        guard observation.verifiedHold(at: now()) else {
            let failure = observation.status == .off
                ? "The helper didn’t confirm the desk session. Keep the lid open and try again."
                : statusMessage()
            if isArmed { _ = try? disarm() }
            throw ClosedLidModeError.pmsetFailed(failure)
        }
    }

    public func checkNow() {
        operations.lock()
        defer { operations.unlock() }
        if lock.withLock({ pendingDisarmSave }) { try? save() }
        if observation.restoring {
            try? releaseNow()
        } else if !isAgentWakeOwnedEnabled() {
            lock.withLock { lastOtherCheckAt = nil }
            refreshHeldByOther()
        }
    }

    public func reconcile(hold: AgentAggregateHoldState) {
        operations.lock()
        defer { operations.unlock() }
        if hold.isPaused || hold.isSafetyCutoffActive {
            if isArmed { _ = try? disarm() }
            reconcile(shouldHold: false, releaseImmediately: true)
            return
        }
        let allowed = lock.withLock { desk?.sessions }
        let work = allowed.map { !$0.isDisjoint(with: hold.deskSessionIDs) } ?? !hold.heldSessionIDs.isEmpty
        // Manual timers protect open-lid use only.
        reconcile(shouldHold: hold.shouldHold && work)
    }

    /// Keeps the helper's lease in step with whether anything is working.
    /// Call every few seconds and whenever the hold changes.
    public func reconcile(shouldHold: Bool, releaseImmediately: Bool = false) {
        operations.lock()
        defer { operations.unlock() }
        let timestamp = now()
        let (armed, holding, wantedAt, trip) = lock.withLock {
            (persisted.armed || desk != nil, helperHolding, lastHoldWantedAt, desk)
        }
        if let trip, trip.deadline <= timestamp {
            _ = try? disarm(cutoff: .timeLimit)
            return
        }
        guard armed else {
            if lock.withLock({ pendingDisarmSave }) { try? save() }
            if holding || observation.restoring {
                try? releaseNow()
            } else {
                refreshHeldByOther()
            }
            return
        }

        if shouldHold {
            lock.withLock { lastHoldWantedAt = timestamp; settlingUntil = nil }
            renew()
            return
        }

        // Nothing is working. Keep lid sleep off through the settle period, then restore it.
        let inSettle = !releaseImmediately
            && (wantedAt.map { timestamp.timeIntervalSince($0) < Self.releaseSettleSeconds } ?? false)
        if holding, inSettle {
            lock.withLock { settlingUntil = wantedAt?.addingTimeInterval(Self.releaseSettleSeconds) }
            renew()
        } else if trip != nil {
            _ = try? disarm()
        } else if holding || observation.restoring {
            try? releaseNow()
        } else {
            refreshHeldByOther()
        }
    }

    // MARK: - Helper traffic

    private func renew(beginDesk: Bool = false) {
        let trip = lock.withLock { desk }
        let safety = safetyProvider()
        let request = LidHelperRequest(
            command: trip == nil ? .hold : (beginDesk ? .beginDesk : .renewDesk),
            ttlSeconds: Self.leaseSeconds,
            batteryFloorPercent: safety.batteryFloorPercent,
            maxSeconds: Double(safety.maxLidClosedHours) * 3600,
            deskID: trip?.id,
            deadline: trip?.deadline
        )

        // An armed switch survives an app upgrade without going through
        // Turn On. Do not start a new lease with the previous helper.
        if !isAgentWakeOwnedEnabled(), helperInstallState() != .ready {
            lock.withLock { needsHelper = true }
            return
        }
        do {
            let response = try helper.send(request)
            if response.ok, response.holding, response.sleepDisabled == 1 {
                lock.withLock {
                    checkedAt = now()
                    checkedValue = 1
                    leaseExpiresAt = response.expiresAt
                    restoreUnconfirmed = false
                    helperHolding = response.holding
                    needsHelper = false
                    heldByOther = false
                    lastError = nil
                }
                return
            }

            lock.withLock {
                checkedValue = nil
                checkedAt = nil
                leaseExpiresAt = nil
                helperHolding = response.holding
                needsHelper = false
                heldByOther = response.refusal == .heldByOther
                lastError = response.refusal == .heldByOther ? nil : response.message
            }
            switch response.refusal {
            case .batteryFloor:
                _ = try? disarm(cutoff: .battery)
            case .timeLimit:
                _ = try? disarm(cutoff: .timeLimit)
            case .externalPower:
                _ = try? disarm(cutoff: .externalPower)
            case .powerCommandFailed where trip == nil:
                // A 0.4.x helper can refuse a renewal while still owning
                // the previous setting. Explicitly request restoration.
                if response.holding {
                    try? releaseNow()
                    lock.withLock {
                        if !restoreUnconfirmed { lastError = response.message }
                    }
                }
            default:
                if trip != nil { _ = try? disarm() }
            }
        } catch {
            if trip != nil { _ = try? disarm(); return }
            lock.withLock {
                // The command may have reached the helper even if its reply
                // didn't reach us. Never reuse an old positive reading.
                restoreUnconfirmed = true
                checkedAt = nil
                checkedValue = nil
                leaseExpiresAt = nil
                needsHelper = error is AgentWakeHelperError
                lastError = error.localizedDescription
            }
        }
    }

    private func releaseNow() throws {
        do {
            let response = try helper.send(LidHelperRequest(command: .release))
            try recordRelease(response)
        } catch AgentWakeHelperError.notInstalled {
            // A vanished socket is not evidence of restoration.
            let value = try? readDisablesleep()
            let pending = lock.withLock {
                checkedValue = value
                checkedAt = value == nil ? nil : now()
                restoreUnconfirmed = (helperHolding || restoreUnconfirmed) && value != 0
                helperHolding = false
                heldByOther = value == 1 && !restoreUnconfirmed
                lastError = value == nil ? "No lid sleep reading." : nil
                return restoreUnconfirmed
            }
            if pending { throw ClosedLidModeError.releaseFailed("The helper isn’t responding.") }
        } catch let error as ClosedLidModeError {
            throw error
        } catch {
            lock.withLock {
                lastError = error.localizedDescription
                restoreUnconfirmed = true
                checkedValue = nil
            }
            throw ClosedLidModeError.releaseFailed(error.localizedDescription)
        }
    }

    private func recordRelease(_ response: LidHelperResponse) throws {
        let uncertain = lock.withLock {
            let owed = helperHolding || restoreUnconfirmed
            helperHolding = response.holding
            needsHelper = false
            checkedValue = response.sleepDisabled
            checkedAt = response.sleepDisabled == nil ? nil : now()
            leaseExpiresAt = nil
            settlingUntil = nil
            restoreUnconfirmed = !response.ok || response.holding || (owed && response.sleepDisabled == nil)
            heldByOther = !response.holding && response.sleepDisabled == 1
            if !response.ok || response.holding {
                lastError = response.message
            } else {
                lastError = response.sleepDisabled == nil ? "macOS did not report the SleepDisabled setting." : nil
            }
            return restoreUnconfirmed
        }
        if uncertain {
            let reason = response.ok && !response.holding ? "macOS did not confirm the setting." : response.message
            throw ClosedLidModeError.releaseFailed(reason)
        }
    }

    /// Check for a setting we cannot attribute at most once a minute.
    private func refreshHeldByOther() {
        let timestamp = now()
        let due = lock.withLock { () -> Bool in
            if let last = lastOtherCheckAt, timestamp.timeIntervalSince(last) < 60 {
                return false
            }
            lastOtherCheckAt = timestamp
            return true
        }
        guard due else {
            return
        }
        if isArmed {
            let missingOrOutdated = helperInstallState() != .ready
            lock.withLock { needsHelper = missingOrOutdated }
        }
        do {
            let value = try readDisablesleep()
            lock.withLock {
                checkedValue = value
                checkedAt = now()
                heldByOther = value == 1 && !helperHolding
                lastError = nil
            }
        } catch {
            lock.withLock {
                checkedValue = nil
                checkedAt = nil
                heldByOther = false
                lastError = error.localizedDescription
            }
        }
    }

    private func save() throws {
        // 0.3's record lives in this file. It is the only note that lid sleep
        // is still owed a restore, so it is not overwritten until that is done.
        guard lock.withLock({ legacyRestoreValue == nil }) else {
            return
        }
        let state = lock.withLock { persisted }
        let data = try JSONEncoder().encode(state)
        try AtomicFileWriter.write(data, to: paths.closedLidModeStateURL)
        lock.withLock { pendingDisarmSave = false }
    }
}

/// A temperature reading used as advice. Lid-Closed Awake does not depend on it:
/// the sensor is not validated on every Mac, so a missing or unverified reading
/// never turns the mode off and never blocks turning it on.
public struct TemperatureSample: Equatable, Sendable {
    public var celsius: Double
    public var capturedAt: Date
    /// True only when every channel reported a unit the reader recognises.
    public var isScaleVerified: Bool

    public init(celsius: Double, capturedAt: Date, isScaleVerified: Bool = true) {
        self.celsius = celsius
        self.capturedAt = capturedAt
        self.isScaleVerified = isScaleVerified
    }
}

public enum TemperatureReading: Equatable, Sendable {
    case sample(TemperatureSample)
    case unavailable
    case parseFailed
    case unsupportedHardware
    case timedOut
}

public enum ThermalPressure: String, Equatable, Sendable {
    case nominal
    case fair
    case serious
    case critical

    public static func current() -> ThermalPressure? {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal:
            .nominal
        case .fair:
            .fair
        case .serious:
            .serious
        case .critical:
            .critical
        @unknown default:
            nil
        }
    }
}

public struct LidSafetyInput: Equatable, Sendable {
    public var isOnBattery: Bool?
    public var batteryPercent: Int?
    public var thermalPressure: ThermalPressure?
    public var temperature: TemperatureReading

    public init(
        isOnBattery: Bool?,
        batteryPercent: Int?,
        thermalPressure: ThermalPressure?,
        temperature: TemperatureReading
    ) {
        self.isOnBattery = isOnBattery
        self.batteryPercent = batteryPercent
        self.thermalPressure = thermalPressure
        self.temperature = temperature
    }
}

/// Decides when Lid-Closed Awake must turn itself off.
///
/// Three things can do it from the app: a low battery while unplugged, critical
/// thermal pressure from macOS, and a verified temperature reading that stays
/// above the cutoff. The helper separately enforces the battery floor, the
/// lease and the time limit, in case the app is not running to do this.
public struct LidSafetyEvaluator: Equatable, Sendable {
    /// A single hot sample right after closing the lid is not a trend.
    public static let hotReadingsNeeded = 3

    public private(set) var consecutiveHotReadings = 0

    public init() {}

    public mutating func evaluate(_ input: LidSafetyInput, settings: SafetySettings) -> LidCutoffReason? {
        if input.isOnBattery == true,
           let percent = input.batteryPercent,
           percent <= settings.batteryFloorPercent {
            return .battery
        }

        if input.thermalPressure == .critical {
            return .thermalPressure
        }

        if case .sample(let sample) = input.temperature,
           sample.isScaleVerified,
           sample.celsius >= Double(settings.temperatureCutoffCelsius) {
            consecutiveHotReadings += 1
        } else {
            consecutiveHotReadings = 0
        }
        return consecutiveHotReadings >= Self.hotReadingsNeeded ? .temperature : nil
    }

    public mutating func reset() {
        consecutiveHotReadings = 0
    }
}

/// Runs the safety checks and keeps the lid lease in step with the work.
public final class ClosedLidSafetyMonitor: AppLifecycleComponent, @unchecked Sendable {
    public let componentName = "ClosedLidSafetyMonitor"
    public var runState: ComponentRunState {
        queue.sync {
            storedRunState
        }
    }

    /// Called off the monitor's queue after the lid status may have changed.
    public var onChange: (@Sendable () -> Void)?

    private let settingsProvider: () -> AgentWakeSettings
    private let controller: ClosedLidModeController
    private let holdStateProvider: () -> AgentAggregateHoldState
    private let logStore: LogStore?
    private let inputProvider: (Date) -> LidSafetyInput
    private let now: () -> Date
    private let pollInterval: TimeInterval
    private let queue: DispatchQueue
    private var timer: DispatchSourceTimer?
    private var storedRunState: ComponentRunState = .stopped
    private var evaluator = LidSafetyEvaluator()
    private var lastStatus: ClosedLidStatus?

    public init(
        settingsProvider: @escaping () -> AgentWakeSettings,
        controller: ClosedLidModeController,
        holdStateProvider: @escaping () -> AgentAggregateHoldState,
        logStore: LogStore? = nil,
        inputProvider: @escaping (Date) -> LidSafetyInput = ClosedLidSafetyMonitor.systemInput,
        now: @escaping () -> Date = Date.init,
        pollInterval: TimeInterval = 10,
        queue: DispatchQueue = DispatchQueue(label: "wtf.vishal.agentwake.closed-lid-safety-monitor")
    ) {
        self.settingsProvider = settingsProvider
        self.controller = controller
        self.holdStateProvider = holdStateProvider
        self.logStore = logStore
        self.inputProvider = inputProvider
        self.now = now
        self.pollInterval = pollInterval
        self.queue = queue
    }

    public func start() {
        queue.sync {
            guard storedRunState == .stopped else {
                return
            }
            storedRunState = .started
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: pollInterval)
            timer.setEventHandler { [weak self] in
                self?.evaluateOnQueue()
            }
            timer.resume()
            self.timer = timer
        }
    }

    public func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            storedRunState = .stopped
        }
    }

    /// Runs one pass now and waits for it.
    public func evaluateNow() {
        queue.sync {
            evaluateOnQueue()
        }
    }

    /// Runs one pass soon without blocking the caller.
    public func evaluateSoon() {
        queue.async { [weak self] in
            guard let self, self.storedRunState == .started else { return }
            self.evaluateOnQueue()
        }
    }

    private func evaluateOnQueue() {
        let hold = holdStateProvider()

        // The limits guard a Mac that is being kept awake with its lid shut. They
        // apply only while that is happening or about to: an idle switch is not
        // turned off because the battery ran low during ordinary use.
        let agentWork = hold.shouldHold && !hold.heldSessionIDs.isEmpty
        let inEffect = controller.isArmed && (agentWork || controller.isAgentWakeOwnedEnabled())
        if inEffect {
            let settings = settingsProvider().safety
            let input = inputProvider(now())
            let lostPower = controller.observation.deskDeadline != nil && input.isOnBattery != false
            if let reason = lostPower ? .externalPower : evaluator.evaluate(input, settings: settings) {
                let outcome: String
                do {
                    outcome = try controller.disarm(cutoff: reason)
                } catch {
                    outcome = error.localizedDescription
                }
                evaluator.reset()
                logStore?.append(
                    kind: .safetyCutoff,
                    message: "Lid-Closed Awake turned off: \(reason.explanation)",
                    metadata: ["cutoff": reason.rawValue, "status": outcome]
                )
            }
        } else {
            evaluator.reset()
        }

        // A pause is the user asking for sleep now, so it skips the settle period.
        controller.reconcile(hold: hold)

        let status = controller.status()
        if status != lastStatus {
            lastStatus = status
            if let onChange {
                DispatchQueue.global(qos: .userInitiated).async(execute: onChange)
            }
        }
    }

    /// Reads the real battery, thermal pressure and temperature.
    public static func systemInput(at timestamp: Date) -> LidSafetyInput {
        let power = PowerSourceReader.snapshot()
        return LidSafetyInput(
            isOnBattery: power.source == .unknown ? nil : power.source == .battery,
            batteryPercent: power.batteryPercent,
            thermalPressure: ThermalPressure.current(),
            temperature: DirectTemperatureProvider().currentReading(capturedAt: timestamp)
        )
    }
}
