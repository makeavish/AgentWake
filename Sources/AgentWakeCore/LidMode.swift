import Foundation

/// Reads the system's lid-sleep setting. Needs no privileges.
public enum PmsetReader {
    public static func currentDisablesleep() throws -> Int {
        // `-g live` reports the effective value. `-g custom` omits the key when
        // it is at its default, so a missing key there means 0.
        for arguments in [["-g", "live"], ["-g", "custom"]] {
            if let output = try? run(arguments), let value = parseDisablesleepValue(from: output) {
                return value
            }
        }
        _ = try run(["-g", "live"])
        return 0
    }

    public static func parseDisablesleepValue(from output: String) -> Int? {
        let pattern = #"\b(?:disablesleep|SleepDisabled)\s+([01])\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
              let range = Range(match.range(at: 1), in: output) else {
            return nil
        }
        return Int(output[range])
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
    case thermalPressure
    case temperature
    case timeLimit

    public var explanation: String {
        switch self {
        case .battery:
            "the battery reached the floor you set"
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
    /// Lid sleep is disabled by something other than AgentWake.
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
    private let readDisablesleep: () throws -> Int
    private let safetyProvider: () -> SafetySettings
    private let now: () -> Date
    private let lock = NSLock()

    private var persisted: PersistedState
    private var helperHolding = false
    private var helperProblem: AgentWakeHelperError?
    private var heldByOther = false
    private var lastHoldWantedAt: Date?
    private var lastOtherCheckAt: Date?
    private var lastError: String?
    /// The value 0.3 meant to restore, while that restore is still owed.
    private var legacyRestoreValue: Int?

    public init(
        paths: AgentWakePaths = .defaultPaths(),
        helper: LidHelperClient = UnixLidHelperClient(),
        readDisablesleep: @escaping () throws -> Int = PmsetReader.currentDisablesleep,
        safetyProvider: @escaping () -> SafetySettings = { SafetySettings() },
        now: @escaping () -> Date = Date.init
    ) {
        self.paths = paths
        self.helper = helper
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
        lock.withLock { persisted.armed }
    }

    /// Whether the helper is holding lid sleep off for AgentWake right now.
    public func isAgentWakeOwnedEnabled() -> Bool {
        lock.withLock { helperHolding }
    }

    public func status() -> ClosedLidStatus {
        lock.withLock {
            if persisted.armed {
                if helperProblem != nil {
                    return .needsHelper
                }
                if heldByOther {
                    return .heldByOther
                }
                return helperHolding ? .active : .armedIdle
            }
            if helperHolding {
                return .active
            }
            if let reason = persisted.cutoffReason {
                return .cutoff(reason)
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
            return .off
        }
    }

    public func statusMessage() -> String {
        switch status() {
        case .off:
            return "Lid-Closed Awake is off."
        case .armedIdle:
            return "Lid-Closed Awake is on. No agent is working, so the Mac sleeps normally when you close the lid."
        case .active:
            return isArmed
                ? "Lid-Closed Awake is on and an agent is working. The Mac stays awake with the lid closed."
                : "Lid-Closed Awake is turning off. Restoring lid sleep."
        case .heldByOther:
            return "Lid sleep is disabled by another tool. AgentWake left it alone."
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
    /// disabled, or nil when nothing is owed. Reads `pmset`.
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
        save()
        return nil
    }

    // MARK: - Changing state

    /// Turns the mode on. Throws `helperNeeded` if the helper must be installed first.
    @discardableResult
    public func arm() throws -> String {
        do {
            // An explicit release clears any latched time limit in the helper
            // and proves the helper is reachable before we claim to be on.
            let response = try helper.send(LidHelperRequest(command: .release))
            lock.withLock {
                helperHolding = response.holding
                helperProblem = nil
            }
        } catch AgentWakeHelperError.notInstalled {
            throw ClosedLidModeError.helperNeeded(.notInstalled)
        } catch AgentWakeHelperError.outdated {
            throw ClosedLidModeError.helperNeeded(.outdated)
        } catch {
            throw ClosedLidModeError.helperNeeded(.unreachable(error.localizedDescription))
        }

        lock.withLock {
            persisted = PersistedState(armed: true)
            lastError = nil
            lastHoldWantedAt = nil
        }
        save()
        return statusMessage()
    }

    /// Turns the mode off and restores lid sleep. Throws if the restore could
    /// not be confirmed; the mode is off either way and the restore is retried.
    @discardableResult
    public func disarm(cutoff reason: LidCutoffReason? = nil) throws -> String {
        lock.withLock {
            persisted = PersistedState(armed: false, cutoffReason: reason, cutoffAt: reason == nil ? nil : now())
            lastHoldWantedAt = nil
        }
        save()
        try releaseNow()
        return statusMessage()
    }

    /// Restores lid sleep without changing whether the mode is on. For app quit.
    /// Does nothing unless the helper is holding for us.
    public func shutdown() throws {
        guard lock.withLock({ helperHolding }) else {
            return
        }
        try releaseNow()
    }

    /// Keeps the helper's lease in step with whether anything is working.
    /// Call every few seconds and whenever the hold changes.
    public func reconcile(shouldHold: Bool, releaseImmediately: Bool = false) {
        let timestamp = now()
        let (armed, holding, wantedAt) = lock.withLock { (persisted.armed, helperHolding, lastHoldWantedAt) }

        guard armed else {
            if holding {
                try? releaseNow()
            } else {
                refreshHeldByOther()
            }
            return
        }

        if shouldHold {
            lock.withLock { lastHoldWantedAt = timestamp }
            renew()
            return
        }

        // Nothing is working. Keep lid sleep off through the settle period, then restore it.
        let inSettle = !releaseImmediately
            && (wantedAt.map { timestamp.timeIntervalSince($0) < Self.releaseSettleSeconds } ?? false)
        if holding, inSettle {
            renew()
        } else if holding {
            try? releaseNow()
        } else {
            refreshHeldByOther()
        }
    }

    // MARK: - Helper traffic

    private func renew() {
        let safety = safetyProvider()
        let request = LidHelperRequest(
            command: .hold,
            ttlSeconds: Self.leaseSeconds,
            batteryFloorPercent: safety.batteryFloorPercent,
            maxSeconds: Double(safety.maxLidClosedHours) * 3600
        )

        do {
            let response = try helper.send(request)
            if response.ok {
                lock.withLock {
                    helperHolding = response.holding
                    helperProblem = nil
                    heldByOther = false
                    lastError = nil
                }
                return
            }

            lock.withLock {
                helperHolding = response.holding
                helperProblem = nil
                heldByOther = response.refusal == .heldByOther
                lastError = response.refusal == .heldByOther ? nil : response.message
            }
            switch response.refusal {
            case .batteryFloor:
                _ = try? disarm(cutoff: .battery)
            case .timeLimit:
                _ = try? disarm(cutoff: .timeLimit)
            default:
                break
            }
        } catch let error as AgentWakeHelperError {
            lock.withLock {
                helperProblem = error
                // The helper lets the lease lapse by itself when it stops hearing from us.
                helperHolding = false
            }
        } catch {
            lock.withLock { lastError = error.localizedDescription }
        }
    }

    private func releaseNow() throws {
        do {
            let response = try helper.send(LidHelperRequest(command: .release))
            lock.withLock {
                helperHolding = response.holding
                helperProblem = nil
                lastError = response.ok ? nil : response.message
            }
            if !response.ok || response.holding {
                throw ClosedLidModeError.releaseFailed(response.message)
            }
        } catch AgentWakeHelperError.notInstalled {
            // No helper, so nothing of ours can be applied.
            lock.withLock {
                helperHolding = false
            }
        } catch let error as ClosedLidModeError {
            throw error
        } catch {
            lock.withLock { lastError = error.localizedDescription }
            throw ClosedLidModeError.releaseFailed(error.localizedDescription)
        }
    }

    /// Notices lid sleep disabled by something else. This spawns `pmset`, so it
    /// runs at most once a minute.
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
        let value = try? readDisablesleep()
        lock.withLock {
            heldByOther = value == 1 && !helperHolding
        }
    }

    private func save() {
        // 0.3's record lives in this file. It is the only note that lid sleep
        // is still owed a restore, so it is not overwritten until that is done.
        guard lock.withLock({ legacyRestoreValue == nil }) else {
            return
        }
        let state = lock.withLock { persisted }
        guard let data = try? JSONEncoder().encode(state) else {
            return
        }
        try? AtomicFileWriter.write(data, to: paths.closedLidModeStateURL)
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
            self?.evaluateOnQueue()
        }
    }

    private func evaluateOnQueue() {
        let hold = holdStateProvider()

        // The limits guard a Mac that is being kept awake with its lid shut. They
        // apply only while that is happening or about to: an idle switch is not
        // turned off because the battery ran low during ordinary use.
        let inEffect = controller.isArmed && (hold.shouldHold || controller.isAgentWakeOwnedEnabled())
        if inEffect {
            let settings = settingsProvider().safety
            if let reason = evaluator.evaluate(inputProvider(now()), settings: settings) {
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
        controller.reconcile(shouldHold: hold.shouldHold, releaseImmediately: hold.isPaused)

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
