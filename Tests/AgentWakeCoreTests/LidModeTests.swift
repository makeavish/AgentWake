import Darwin
import Foundation
import Testing
@testable import AgentWakeCore

struct PmsetReaderTests {
    private let missing = "System-wide power settings:\nCurrently in use:\n sleep 1\n"

    @Test func theSystemBooleanDoesNotDependOnPmsetOutput() throws {
        for disabled in [true, false] {
            let value = try PmsetReader.currentDisablesleep(systemValue: disabled) {
                Issue.record("An explicit system value needs no pmset subprocess")
                return missing
            }
            #expect(value == (disabled ? 1 : 0))
        }
    }

    @Test func aSuccessfulCommandWithoutAnExplicitValueIsNotZero() {
        for output in [missing, "", "SleepDisabled", "SleepDisabled\n0", "SleepDisabled 2",
                       "SleepDisabled 0.1", "SleepDisabled 0\nSleepDisabled 1", "ignored SleepDisabled 0"] {
            #expect(throws: ClosedLidModeError.self) {
                try PmsetReader.currentDisablesleep(systemValue: nil) { output }
            }
        }
    }

    @Test func aTransientCommandFailureUsesTheValueFromTheRetry() throws {
        var attempts = 0
        let value = try PmsetReader.currentDisablesleep(systemValue: nil) {
            attempts += 1
            if attempts == 1 { throw CocoaError(.fileReadUnknown) }
            return "System-wide power settings:\n SleepDisabled\t\t1\nCurrently in use:\n sleep 1\n"
        }
        #expect(attempts == 2)
        #expect(value == 1)
        #expect(try PmsetReader.currentDisablesleep(systemValue: nil) { " disablesleep  0\n" } == 0)
        #expect(throws: CocoaError.self) {
            try PmsetReader.currentDisablesleep(systemValue: nil) { throw CocoaError(.fileReadUnknown) }
        }
    }
}

/// The root helper's decisions, driven through a fake power backend.
struct LidHelperCoreTests {
    private let user: UInt32 = 501

    private func makeCore(
        _ power: FakePower = FakePower(),
        clock: TestClock = TestClock(),
        ledger: MemoryLedger = MemoryLedger()
    ) -> (LidHelperCore, FakePower, TestClock, MemoryLedger) {
        (LidHelperCore(backend: power, ledgerStore: ledger, allowedUID: user, now: { clock.now }), power, clock, ledger)
    }

    private func hold(ttl: Double = 90, floor: Int = 15, max: Double? = nil) -> LidHelperRequest {
        LidHelperRequest(command: .hold, ttlSeconds: ttl, batteryFloorPercent: floor, maxSeconds: max)
    }

    @Test func holdDisablesLidSleepAndReleaseRestoresIt() {
        let (core, power, _, ledger) = makeCore()
        let held = core.handle(hold(), peerUID: user)
        #expect(held.ok && held.holding)
        #expect(power.value == 1)
        #expect(ledger.stored?.priorDisablesleep == 0)

        let released = core.handle(LidHelperRequest(command: .release), peerUID: user)
        #expect(released.ok && !released.holding)
        #expect(power.value == 0)
        #expect(ledger.stored == nil)
        #expect(released.lastReleaseReason == .requested)
    }

    @Test func aLeaseThatIsNotRenewedExpiresByItself() {
        // This is what covers an app that crashed, hung or was force-quit.
        let (core, power, clock, _) = makeCore()
        _ = core.handle(hold(ttl: 90), peerUID: user)
        clock.advance(60)
        #expect(core.tick() == nil)
        _ = core.handle(hold(ttl: 90), peerUID: user)
        clock.advance(89)
        #expect(core.tick() == nil)
        #expect(power.value == 1)
        clock.advance(2)
        #expect(core.tick() == .leaseExpired)
        #expect(power.value == 0)
    }

    @Test func expiryWritesTheRestoreEvenIfAReadWouldAlreadyReportZero() {
        let (core, power, clock, ledger) = makeCore()
        #expect(core.handle(hold(), peerUID: user).ok)
        // The old helper believed a transient zero and discarded its only
        // record without ever asking macOS to restore lid sleep.
        power.readOverride = 0
        var writes: [Int] = []
        power.onSet = { writes.append($0) }
        clock.advance(91)
        #expect(core.tick() == .leaseExpired)
        #expect(writes == [0])
        #expect(power.value == 0)
        #expect(ledger.stored == nil)
    }

    @Test func expiryKeepsTheRecordUntilItCanReadBackTheRestore() {
        let (core, power, clock, ledger) = makeCore()
        #expect(core.handle(hold(), peerUID: user).ok)
        clock.advance(91)
        power.failReadsAfterNextSet = 1
        #expect(core.tick() == nil)
        #expect(ledger.stored != nil)
        #expect(core.handle(LidHelperRequest(command: .status), peerUID: user).lastReleaseReason == nil)

        // A matching read alone still cannot clear the record on retry.
        power.failSets = true
        #expect(core.tick() == nil)
        #expect(ledger.stored != nil)
        power.failSets = false
        #expect(core.tick() == .leaseExpired)
        #expect(ledger.stored == nil)
    }

    @Test func aMismatchedReadbackDoesNotClaimSuccess() {
        let (core, power, _, ledger) = makeCore()
        #expect(core.handle(hold(), peerUID: user).ok)
        power.readOverride = 1
        let response = core.handle(LidHelperRequest(command: .release), peerUID: user)
        #expect(!response.ok && response.holding)
        #expect(response.refusal == .powerCommandFailed)
        #expect(response.lastReleaseReason == nil)
        #expect(ledger.stored?.priorDisablesleep == 0)
        power.readOverride = nil
        #expect(core.handle(LidHelperRequest(command: .release), peerUID: user).ok)
        #expect(ledger.stored == nil)
    }

    @Test func aDelayedSystemUpdateRetriesOnlyTheRead() {
        let (core, power, _, ledger) = makeCore()
        #expect(core.handle(hold(), peerUID: user).ok)
        var writes: [Int] = []
        power.onSet = { writes.append($0) }
        power.pendingReads = [1, 1, 0]
        let response = core.handle(LidHelperRequest(command: .release), peerUID: user)
        #expect(response.ok && !response.holding)
        #expect(response.sleepDisabled == 0)
        #expect(ledger.stored == nil)
        #expect(writes == [0])
        #expect(power.pendingReads.isEmpty)
    }

    @Test func aHelperRestartPicksUpAnOldRecordAndRestores() {
        let ledger = MemoryLedger()
        let power = FakePower()
        let clock = TestClock()
        let (first, _, _, _) = makeCore(power, clock: clock, ledger: ledger)
        _ = first.handle(hold(), peerUID: user)
        #expect(power.value == 1)

        // The helper dies and comes back hours later, for example after a reboot.
        clock.advance(4 * 3600)
        let (second, _, _, _) = makeCore(power, clock: clock, ledger: ledger)
        #expect(second.tick() == .leaseExpired)
        #expect(power.value == 0)
        #expect(ledger.stored == nil)
    }

    @Test func theRecordIsWrittenBeforeTheSettingChanges() {
        let (core, power, _, ledger) = makeCore()
        power.onSet = { _ in
            #expect(ledger.stored != nil, "a crash at this point must leave a record to restore from")
        }
        _ = core.handle(hold(), peerUID: user)
    }

    @Test func aFailedEnableDoesNotLeaveTheSettingStuck() {
        // The write succeeds but reading it back fails: the old code lost the restore record here.
        let (core, power, _, ledger) = makeCore()
        power.failReadsAfterNextSet = 1
        let response = core.handle(hold(), peerUID: user)
        #expect(!response.ok)
        #expect(response.refusal == .powerCommandFailed)
        #expect(power.value == 0, "the previous value was put back")
        #expect(ledger.stored == nil)
    }

    @Test func aRestoreThatCannotBeConfirmedIsRetried() {
        let (core, power, clock, ledger) = makeCore()
        _ = core.handle(hold(), peerUID: user)
        power.failSets = true
        let failed = core.handle(LidHelperRequest(command: .release), peerUID: user)
        #expect(!failed.ok)
        #expect(ledger.stored != nil, "the record stays until the restore is confirmed")

        power.failSets = false
        clock.advance(200)
        #expect(core.tick() == .leaseExpired)
        #expect(power.value == 0)
    }

    @Test func someoneElsesSettingIsLeftAlone() {
        let (core, power, _, ledger) = makeCore()
        power.value = 1
        power.onSet = { _ in Issue.record("No ledger means no write, even on release") }
        let response = core.handle(hold(), peerUID: user)
        #expect(!response.ok)
        #expect(response.refusal == .heldByOther)
        #expect(ledger.stored == nil)
        _ = core.handle(LidHelperRequest(command: .release), peerUID: user)
        #expect(power.value == 1, "release never touches a setting the helper did not make")
    }

    @Test func aFailedLedgerRenewalReleasesImmediatelyAndNeverRestartsAnUnconfirmedRequest() {
        let (core, power, _, ledger) = makeCore()
        #expect(core.handle(hold(), peerUID: user).holding)
        ledger.failSaves = true
        power.failSets = true
        let refused = core.handle(hold(), peerUID: user)
        #expect(refused.refusal == .powerCommandFailed)
        #expect(refused.holding && ledger.stored != nil)
        power.failSets = false
        // Even a second failed write of the pending marker cannot lose
        // the in-memory retry or require waiting for the timer.
        #expect(core.handle(hold(), peerUID: user).refusal == .powerCommandFailed)
        #expect(power.value == 0 && ledger.stored == nil)
        #expect(!core.handle(hold(), peerUID: user).holding)
        #expect(power.value == 0)
        ledger.failSaves = false
        #expect(core.handle(hold(), peerUID: user).ok)
        ledger.failSaves = true
        let released = core.handle(hold(), peerUID: user)
        #expect(!released.ok && !released.holding)
        #expect(power.value == 0 && ledger.stored == nil)
    }

    @Test func onlyTheInstallingUserAndRootMayCommand() {
        let (core, power, _, _) = makeCore()
        let stranger = core.handle(hold(), peerUID: 502)
        #expect(!stranger.ok && stranger.refusal == .notAllowed)
        #expect(power.value == 0)
        #expect(core.handle(LidHelperRequest(command: .status), peerUID: 502).refusal == .notAllowed)
        #expect(core.handle(hold(), peerUID: 0).ok)

        let rootOnly = LidHelperCore(backend: FakePower(), ledgerStore: MemoryLedger(), allowedUID: nil)
        #expect(rootOnly.handle(hold(), peerUID: 501).refusal == .notAllowed)
    }

    @Test func anOlderProtocolIsRefused() {
        let (core, power, _, _) = makeCore()
        let response = core.handle(LidHelperRequest(protocolVersion: 1, command: .hold), peerUID: user)
        #expect(response.refusal == .wrongProtocol)
        #expect(power.value == 0)
    }

    @Test func lowBatteryRefusesAndReleases() {
        let (core, power, _, _) = makeCore()
        power.onBattery = true
        power.percent = 40
        #expect(core.handle(hold(floor: 15), peerUID: user).ok)

        power.percent = 15
        #expect(core.tick() == .batteryFloor)
        #expect(power.value == 0)
        #expect(core.handle(hold(floor: 15), peerUID: user).refusal == .batteryFloor)

        // Plugged in, the same level is fine.
        power.onBattery = false
        #expect(core.handle(hold(floor: 15), peerUID: user).ok)
    }

    @Test func theTimeLimitEndsTheHoldAndStaysEndedUntilTheUserActs() {
        let (core, power, clock, _) = makeCore()
        #expect(core.handle(hold(ttl: 90, max: 3600), peerUID: user).ok)
        for _ in 0..<59 {
            clock.advance(60)
            #expect(core.handle(hold(ttl: 90, max: 3600), peerUID: user).ok)
        }
        clock.advance(61)
        #expect(core.tick() == .timeLimit)
        #expect(power.value == 0)

        // An app that simply keeps asking does not get a fresh window.
        #expect(core.handle(hold(ttl: 90, max: 3600), peerUID: user).refusal == .timeLimit)
        #expect(power.value == 0)

        // Turning the mode off and on again is the user's consent to continue.
        _ = core.handle(LidHelperRequest(command: .release), peerUID: user)
        #expect(core.handle(hold(ttl: 90, max: 3600), peerUID: user).ok)
    }

    @Test func requestedLimitsAreClamped() {
        let (core, _, _, ledger) = makeCore()
        _ = core.handle(hold(ttl: 99_999, floor: 0, max: 99_999_999), peerUID: user)
        let stored = ledger.stored
        #expect(stored.map { $0.expiresAt.timeIntervalSince($0.appliedAt) } == LidHelperCore.ttlRange.upperBound)
        #expect(stored.map { $0.hardDeadline.timeIntervalSince($0.appliedAt) } == LidHelperCore.maxSecondsRange.upperBound)
        #expect(stored?.batteryFloorPercent == LidHelperCore.batteryFloorRange.lowerBound)
    }

    @Test func renewingReassertsASettingThatWasResetUnderneath() {
        let (core, power, clock, _) = makeCore()
        _ = core.handle(hold(), peerUID: user)
        power.value = 0
        clock.advance(30)
        #expect(core.handle(hold(), peerUID: user).ok)
        #expect(power.value == 1)
    }

    @Test func anUnreadableRecordIsTreatedAsAnExpiredHold() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agentwake-ledger-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileLidHelperLedgerStore(url: directory.appendingPathComponent("ledger.json"))
        #expect(store.load() == nil)

        let ledger = LidHelperLedger(priorDisablesleep: 0, ownerUID: 501, appliedAt: Date(), expiresAt: Date(), hardDeadline: Date(), batteryFloorPercent: 15)
        try store.save(ledger)
        #expect(store.load()?.ownerUID == 501)
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)

        try Data("garbage".utf8).write(to: store.url)
        let power = FakePower()
        power.value = 1
        let core = LidHelperCore(backend: power, ledgerStore: store, allowedUID: 501)
        #expect(core.tick() == .leaseExpired)
        #expect(power.value == 0)
        #expect(store.load() == nil)
    }

    @Test func installAndUninstallScriptsAreValidShell() throws {
        let install = AgentWakePrivilegedHelperManager.installScript(
            bundledHelperPath: "/Applications/Agent Wake's.app/Contents/Library/PrivilegedHelperTools/AgentWakeHelper",
            expectedSHA256: String(repeating: "a", count: 64),
            allowedUID: 501
        ).joined(separator: " && ")
        let uninstall = AgentWakePrivilegedHelperManager.uninstallScript().joined(separator: " && ")

        for script in [install, uninstall] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-n", "-c", script]
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "script does not parse: \(script)")
        }

        // The scripts reach root through AppleScript. Compile, without running,
        // the exact text osascript would be given, so a quoting mistake shows up here.
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agentwake-osa-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        for (index, lines) in [
            AgentWakePrivilegedHelperManager.installScript(
                bundledHelperPath: "/Applications/Agent \"Wake's\".app/Contents/Library/PrivilegedHelperTools/AgentWakeHelper",
                expectedSHA256: String(repeating: "a", count: 64),
                allowedUID: 501
            ),
            AgentWakePrivilegedHelperManager.uninstallScript()
        ].enumerated() {
            let source = AgentWakePrivilegedHelperManager.administratorAppleScript(lines, prompt: "AgentWake wants to \"install\" its helper.")
            let compile = Process()
            compile.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
            compile.arguments = ["-e", source, "-o", scratch.appendingPathComponent("script-\(index).scpt").path]
            compile.standardError = FileHandle.nullDevice
            try compile.run()
            compile.waitUntilExit()
            #expect(compile.terminationStatus == 0, "AppleScript does not compile: \(source)")
        }

        #expect(install.contains("shasum -a 256"), "the copy is checked before it is trusted")
        #expect(install.contains("--allow-uid</string><string>501"))
        #expect(install.contains("/Library/PrivilegedHelperTools/"))
        #expect(!install.contains("\n"))
        let plist = AgentWakePrivilegedHelperManager.launchDaemonPlist(allowedUID: 501)
        let parsed = try PropertyListSerialization.propertyList(from: Data(plist.utf8), format: nil) as? [String: Any]
        #expect(parsed?["Label"] as? String == AgentWakeHelperConstants.label)
        #expect((parsed?["ProgramArguments"] as? [String])?.first == AgentWakeHelperConstants.installedHelperPath)
    }
}

/// The helper's socket, run unprivileged against a real client.
struct LidHelperSocketTests {
    private func startServer(timeoutSeconds: Int = 1) throws -> (LidHelperSocketServer, UnixLidHelperClient, FakePower, String) {
        // Unix socket paths are short, so this lives directly under /tmp.
        let path = "/tmp/aw-helper-\(UUID().uuidString.prefix(8)).sock"
        let power = FakePower()
        let core = LidHelperCore(backend: power, ledgerStore: MemoryLedger(), allowedUID: getuid())
        let server = LidHelperSocketServer(
            socketPath: path,
            core: core,
            coreQueue: DispatchQueue(label: "test.helper.core"),
            socketOwnerUID: getuid(),
            timeoutSeconds: timeoutSeconds
        )
        try server.start()
        return (server, UnixLidHelperClient(socketPath: path, timeoutSeconds: 5), power, path)
    }

    private func rawConnection(to path: String) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        try UnixSocketIO.withAddress(path: path) { address, length in
            guard connect(descriptor, address, length) == 0 else {
                throw UnixSocketIO.Failure(message: "connect failed")
            }
        }
        return descriptor
    }

    @Test func aRealClientCanHoldAndRelease() throws {
        let (server, client, power, path) = try startServer()
        defer { server.stop() }

        let mode = (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600, "only the owner can connect")

        let held = try client.send(LidHelperRequest(command: .hold, ttlSeconds: 90))
        #expect(held.ok && held.holding)
        #expect(power.value == 1)
        #expect(try client.send(LidHelperRequest(command: .status)).holding)
        #expect(try client.send(LidHelperRequest(command: .release)).holding == false)
        #expect(power.value == 0)
    }

    @Test func aSilentClientIsDroppedInsteadOfBlockingEveryoneElse() throws {
        let (server, client, _, path) = try startServer(timeoutSeconds: 1)
        defer { server.stop() }

        // Connect and say nothing. The old helper waited on this forever.
        let silent = try rawConnection(to: path)
        defer { close(silent) }

        let started = Date()
        let response = try client.send(LidHelperRequest(command: .status))
        #expect(response.ok)
        #expect(Date().timeIntervalSince(started) < 4)
    }

    @Test func aClientThatLeavesEarlyDoesNotKillTheHelper() throws {
        let (server, client, _, path) = try startServer()
        defer { server.stop() }

        for _ in 0..<5 {
            // Connect and close at once, and send a request then vanish before the reply.
            close(try rawConnection(to: path))
            let leaver = try rawConnection(to: path)
            try UnixSocketIO.write(try JSONEncoder().encode(LidHelperRequest(command: .status)), to: leaver)
            close(leaver)
        }
        #expect(try client.send(LidHelperRequest(command: .status)).ok, "still serving after ten abrupt disconnects")
    }

    @Test func nonsenseIsRefusedAndAMissingHelperIsReportedAsSuch() throws {
        let (server, client, power, path) = try startServer()
        let garbage = try rawConnection(to: path)
        try UnixSocketIO.write(Data("{not a request".utf8), to: garbage)
        shutdown(garbage, SHUT_WR)
        let reply = try JSONDecoder().decode(LidHelperResponse.self, from: UnixSocketIO.read(from: garbage, maxBytes: 4096))
        close(garbage)
        #expect(reply.refusal == .badRequest)
        #expect(power.value == 0)

        server.stop()
        #expect(throws: AgentWakeHelperError.notInstalled) {
            try client.send(LidHelperRequest(command: .status))
        }
    }
}

/// The app side of Lid-Closed Awake.
struct LidModeTests {
    private func makeController(
        helper: FakeHelper = FakeHelper(),
        clock: TestClock = TestClock()
    ) throws -> (ClosedLidModeController, FakeHelper, TestClock, AgentWakePaths) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agentwake-lid-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let paths = AgentWakePaths(applicationSupportDirectory: directory)
        let controller = ClosedLidModeController(
            paths: paths,
            helper: helper,
            readDisablesleep: { helper.systemValue },
            safetyProvider: { SafetySettings(batteryFloorPercent: 20, maxLidClosedHours: 6) },
            now: { clock.now }
        )
        return (controller, helper, clock, paths)
    }

    @Test func turningItOnDoesNothingUntilAnAgentWorks() throws {
        let (controller, helper, _, _) = try makeController()
        try controller.arm()
        #expect(controller.status() == .armedIdle)
        controller.reconcile(shouldHold: false)
        #expect(helper.systemValue == 0, "no work, so lid sleep is untouched")

        controller.reconcile(shouldHold: true)
        #expect(controller.status() == .active)
        #expect(helper.systemValue == 1)
        #expect(helper.lastHold?.batteryFloorPercent == 20)
        #expect(helper.lastHold?.maxSeconds == Double(6 * 3600))
    }

    @Test func itFollowsTheWorkAndRearmsForTheNextTurn() throws {
        // The old mode switched itself off at the first gap and never came back.
        let (controller, helper, clock, _) = try makeController()
        try controller.arm()
        controller.reconcile(shouldHold: true)
        #expect(helper.systemValue == 1)

        // Work ends. Lid sleep stays off through the settle period, then returns.
        clock.advance(10)
        controller.reconcile(shouldHold: false)
        #expect(helper.systemValue == 1)
        clock.advance(ClosedLidModeController.releaseSettleSeconds)
        controller.reconcile(shouldHold: false)
        #expect(helper.systemValue == 0)
        #expect(controller.status() == .armedIdle, "still on, waiting for the next turn")

        controller.reconcile(shouldHold: true)
        #expect(helper.systemValue == 1)
    }

    @Test func aPauseReleasesWithoutWaiting() throws {
        let (controller, helper, _, _) = try makeController()
        try controller.arm()
        controller.reconcile(shouldHold: true)
        controller.reconcile(shouldHold: false, releaseImmediately: true)
        #expect(helper.systemValue == 0)
    }

    @Test func turningItOffRestoresLidSleepAtOnce() throws {
        let (controller, helper, _, _) = try makeController()
        try controller.arm()
        controller.reconcile(shouldHold: true)
        try controller.disarm()
        #expect(helper.systemValue == 0)
        #expect(controller.status() == .off)
        controller.reconcile(shouldHold: true)
        #expect(helper.systemValue == 0, "off means off, whatever is working")
    }

    @Test func aFailedRestoreIsReportedAndRetried() throws {
        let (controller, helper, _, _) = try makeController()
        try controller.arm()
        controller.reconcile(shouldHold: true)
        helper.failRelease = true
        #expect(throws: ClosedLidModeError.self) {
            try controller.disarm()
        }
        #expect(!controller.isArmed)
        #expect(controller.status() == .active, "it does not claim to be off while lid sleep is still disabled")

        helper.failRelease = false
        controller.reconcile(shouldHold: false)
        #expect(helper.systemValue == 0)
        #expect(controller.status() == .off)
    }

    @Test func turningOnCannotHideAFailedRestore() throws {
        let (controller, helper, _, _) = try makeController()
        helper.failRelease = true
        #expect(throws: ClosedLidModeError.releaseFailed("pmset failed")) {
            try controller.arm()
        }
        #expect(!controller.isArmed)
    }

    @Test func anArmedSwitchDoesNotClaimNormalSleepWhenTheSettingCannotBeRead() throws {
        let (controller, helper, clock, paths) = try makeController()
        try controller.arm()
        let relaunched = ClosedLidModeController(
            paths: paths, helper: helper,
            readDisablesleep: { throw ClosedLidModeError.pmsetFailed("No reading") },
            now: { clock.now }
        )
        relaunched.reconcile(shouldHold: false)
        #expect(relaunched.status() == .unknown(reason: "No reading"))
        helper.refuseHoldWith = .powerCommandFailed
        relaunched.reconcile(shouldHold: true)
        #expect(relaunched.status() == .unknown(reason: "refused"))
        helper.refuseHoldWith = nil
        relaunched.reconcile(shouldHold: true)
        #expect(relaunched.status() == .active)
    }

    @Test func anArmedSwitchDoesNotResumeWorkWithAnOutdatedHelper() throws {
        let (controller, helper, _, paths) = try makeController()
        try controller.arm()
        var installed = LidHelperInstallState.outdated
        let relaunched = ClosedLidModeController(
            paths: paths, helper: helper, helperInstallState: { installed },
            readDisablesleep: { helper.systemValue }
        )
        relaunched.reconcile(shouldHold: false)
        #expect(relaunched.status() == .needsHelper, "Offer an upgrade before work starts")
        relaunched.reconcile(shouldHold: true)
        #expect(relaunched.status() == .needsHelper)
        #expect(helper.lastHold == nil)
        installed = .ready
        relaunched.reconcile(shouldHold: true)
        #expect(relaunched.status() == .active)
    }

    @Test func anUnreadableReleaseStatusIsNotReportedAsNormalSleep() throws {
        let (_, _, _, paths) = try makeController()
        let controller = ClosedLidModeController(paths: paths, helper: FixedStatusClient())
        try controller.arm()
        guard case .unknown = controller.status() else {
            Issue.record("A successful no-op release is not proof of normal sleep")
            return
        }
    }

    @Test func theSwitchSurvivesARestartButTheHoldDoesNot() throws {
        let helper = FakeHelper()
        let (controller, _, clock, paths) = try makeController(helper: helper)
        try controller.arm()
        controller.reconcile(shouldHold: true)
        try controller.shutdown()
        #expect(helper.systemValue == 0, "quitting restores lid sleep")

        let relaunched = ClosedLidModeController(paths: paths, helper: helper, readDisablesleep: { helper.systemValue }, now: { clock.now })
        #expect(relaunched.isArmed)
        #expect(relaunched.status() == .armedIdle)
    }

    // MARK: - Upgrade from 0.3

    /// What 0.3 left on disk when it died with its closed-lid mode on.
    private func writeLegacyRecord(at paths: AgentWakePaths, phase: String = "active") throws {
        let url = paths.closedLidModeStateURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let record = #"{"previousDisablesleep":0,"enabledAt":786000000,"phase":"\#(phase)"}"#
        try Data(record.utf8).write(to: url)
    }

    @Test func lidSleepLeftDisabledByAnOlderVersionIsRestoredNotCalledAnotherTools() throws {
        let helper = FakeHelper()
        let (_, _, clock, paths) = try makeController(helper: helper)
        try writeLegacyRecord(at: paths)
        helper.systemValue = 1

        let controller = ClosedLidModeController(paths: paths, helper: helper, readDisablesleep: { helper.systemValue }, now: { clock.now })
        controller.reconcile(shouldHold: false)
        #expect(controller.lidSleepLeftDisabledByOlderVersion() == 0)
        if case .unknown(let reason) = controller.status() {
            #expect(reason.contains("earlier version"))
        } else {
            Issue.record("expected the leftover setting to be reported, got \(controller.status())")
        }

        // The prompt was cancelled: nothing changes and it is still owed.
        let refusing = RecordingHelperManager()
        refusing.restoreError = AgentWakeHelperError.unavailable("cancelled")
        #expect(throws: AgentWakeHelperError.self) {
            try AgentWakeServices.restoreLidSleepLeftByOlderVersion(controller: controller, helperManager: refusing)
        }
        #expect(helper.systemValue == 1)
        #expect(controller.lidSleepLeftDisabledByOlderVersion() == 0)

        let manager = RecordingHelperManager()
        manager.onRestore = { helper.systemValue = $0 }
        #expect(try AgentWakeServices.restoreLidSleepLeftByOlderVersion(controller: controller, helperManager: manager))
        #expect(helper.systemValue == 0)
        #expect(controller.status() == .off)

        // 0.3's record is gone, so a relaunch owes nothing.
        let relaunched = ClosedLidModeController(paths: paths, helper: helper, readDisablesleep: { helper.systemValue }, now: { clock.now })
        #expect(relaunched.lidSleepLeftDisabledByOlderVersion() == nil)
        #expect(try !AgentWakeServices.restoreLidSleepLeftByOlderVersion(controller: relaunched, helperManager: manager))
        #expect(manager.restoredValues == [0])
    }

    @Test func turningOffOrUninstallingDoesNotLoseAnOlderVersionsRecord() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agentwake-legacy-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AgentWakePaths(applicationSupportDirectory: directory)
        try writeLegacyRecord(at: paths)
        let helper = FakeHelper()
        helper.systemValue = 1
        // The new helper is not installed yet, as on a fresh upgrade.
        helper.error = .notInstalled
        let manager = RecordingHelperManager()
        manager.restoreError = AgentWakeHelperError.unavailable("cancelled")
        func makeServices() -> AgentWakeServices {
            AgentWakeServices(
                lidHelperClient: helper,
                privilegedHelperManager: manager,
                lidSafetyInputProvider: { _ in
                    LidSafetyInput(isOnBattery: false, batteryPercent: 100, thermalPressure: .nominal, temperature: .unavailable)
                },
                readDisablesleep: { helper.systemValue },
                paths: paths
            )
        }

        // The administrator prompt is cancelled each time.
        let services = makeServices()
        #expect(throws: (any Error).self) { try services.disableClosedLidMode() }
        #expect(throws: UninstallFailure.self) { try services.uninstall(removeSettings: true) }
        #expect(manager.unregisterCount == 0)
        // Even a direct turn-off leaves 0.3's record for the next launch.
        _ = try? services.closedLidModeController.disarm()
        #expect(helper.systemValue == 1)

        let relaunched = makeServices()
        #expect(relaunched.closedLidModeController.lidSleepLeftDisabledByOlderVersion() == 0)

        manager.restoreError = nil
        manager.onRestore = { helper.systemValue = $0 }
        let summary = try relaunched.uninstall(removeSettings: true)
        #expect(summary.first == "Lid sleep restored")
        #expect(helper.systemValue == 0)
        #expect(manager.restoredValues == [0])
    }

    @Test func anOlderVersionsRecordIsDroppedWhenLidSleepIsAlreadyBack() throws {
        let helper = FakeHelper()
        let (_, _, clock, paths) = try makeController(helper: helper)
        try writeLegacyRecord(at: paths)

        let controller = ClosedLidModeController(paths: paths, helper: helper, readDisablesleep: { helper.systemValue }, now: { clock.now })
        let manager = RecordingHelperManager()
        #expect(try !AgentWakeServices.restoreLidSleepLeftByOlderVersion(controller: controller, helperManager: manager))
        #expect(manager.restoredValues.isEmpty, "no prompt when there is nothing to restore")
        #expect(controller.status() == .off)
    }

    @Test func legacyRestoreAllowsTimeForTheSettingToPropagate() throws {
        let (_, helper, _, paths) = try makeController()
        try writeLegacyRecord(at: paths)
        var readings = [1, 1, 0]
        let controller = ClosedLidModeController(
            paths: paths, helper: helper, readDisablesleep: { readings.removeFirst() }
        )
        let manager = RecordingHelperManager()
        #expect(try AgentWakeServices.restoreLidSleepLeftByOlderVersion(controller: controller, helperManager: manager))
        #expect(manager.restoredValues == [0])
        #expect(controller.status() == .off)
    }

    @Test func anotherToolsSettingIsNotMistakenForAnOlderVersions() throws {
        let helper = FakeHelper()
        let (_, _, clock, paths) = try makeController(helper: helper)
        try writeLegacyRecord(at: paths, phase: "pending")
        helper.systemValue = 1

        let controller = ClosedLidModeController(paths: paths, helper: helper, readDisablesleep: { helper.systemValue }, now: { clock.now })
        controller.reconcile(shouldHold: false)
        #expect(controller.lidSleepLeftDisabledByOlderVersion() == nil)
        #expect(controller.status() == .heldByOther)
    }

    @Test func aRefusedRenewalFromAnOlderHelperExplicitlyReleasesTheSetting() throws {
        let (controller, helper, _, _) = try makeController()
        try controller.arm()
        controller.reconcile(shouldHold: true)
        #expect(helper.systemValue == 1)
        helper.refuseHoldWith = .powerCommandFailed
        controller.reconcile(shouldHold: true)
        #expect(helper.requests.last?.command == .release)
        #expect(helper.systemValue == 0)
        #expect(controller.observation.needsAttention)
        #expect(!controller.isAgentWakeOwnedEnabled())
        #expect(!controller.observation.verifiedHold(at: Date()))
    }

    @Test func quittingWithNothingHeldDoesNotTouchTheHelper() throws {
        let (controller, helper, _, _) = try makeController()
        try controller.shutdown()
        #expect(helper.requests.isEmpty)
    }

    @Test func aMissingOrOutdatedHelperIsReportedNotHidden() throws {
        let (controller, helper, _, _) = try makeController()
        helper.error = .notInstalled
        #expect(throws: ClosedLidModeError.helperNeeded(.notInstalled)) {
            try controller.arm()
        }
        #expect(controller.status() == .off)

        helper.error = nil
        try controller.arm()
        helper.error = .outdated
        controller.reconcile(shouldHold: true)
        #expect(controller.status() == .needsHelper)
        #expect(!controller.isAgentWakeOwnedEnabled())
    }

    @Test func helperRefusalsTurnTheModeOffWithAReason() throws {
        for (refusal, reason) in [(LidHelperRefusal.batteryFloor, LidCutoffReason.battery), (.timeLimit, .timeLimit)] {
            let (controller, helper, _, _) = try makeController()
            try controller.arm()
            helper.refuseHoldWith = refusal
            controller.reconcile(shouldHold: true)
            #expect(controller.status() == .cutoff(reason))
            #expect(!controller.isArmed)
        }
    }

    @Test func anotherToolsSettingIsShownAndLeftAlone() throws {
        let (controller, helper, _, _) = try makeController()
        helper.systemValue = 1
        controller.reconcile(shouldHold: false)
        #expect(controller.status() == .heldByOther)

        try controller.arm()
        helper.refuseHoldWith = .heldByOther
        controller.reconcile(shouldHold: true)
        #expect(controller.status() == .heldByOther)
        #expect(helper.systemValue == 1)
        let message = try controller.disarm()
        #expect(message.contains("cannot confirm"))
        #expect(!message.contains("another tool"))
        #expect(helper.systemValue == 1)
    }

    @Test func safetyRulesMatchWhatTheUserIsTold() {
        let settings = SafetySettings(temperatureCutoffCelsius: 95, batteryFloorPercent: 15)
        func input(battery: Bool? = false, percent: Int? = 80, pressure: ThermalPressure? = .nominal, temperature: TemperatureReading = .unavailable) -> LidSafetyInput {
            LidSafetyInput(isOnBattery: battery, batteryPercent: percent, thermalPressure: pressure, temperature: temperature)
        }
        func verified(_ celsius: Double) -> TemperatureReading {
            .sample(TemperatureSample(celsius: celsius, capturedAt: Date(), isScaleVerified: true))
        }

        var evaluator = LidSafetyEvaluator()
        #expect(evaluator.evaluate(input(), settings: settings) == nil)
        #expect(evaluator.evaluate(input(battery: true, percent: 15), settings: settings) == .battery)
        #expect(evaluator.evaluate(input(battery: false, percent: 5), settings: settings) == nil, "plugged in, a low battery is charging")
        #expect(evaluator.evaluate(input(pressure: .critical), settings: settings) == .thermalPressure)
        #expect(evaluator.evaluate(input(pressure: .serious), settings: settings) == nil)

        // A sensor that is missing, slow or unverified never turns the mode off.
        for reading in [TemperatureReading.unavailable, .timedOut, .parseFailed, .unsupportedHardware,
                        .sample(TemperatureSample(celsius: 120, capturedAt: Date(), isScaleVerified: false))] {
            var fresh = LidSafetyEvaluator()
            for _ in 0..<10 {
                #expect(fresh.evaluate(input(temperature: reading), settings: settings) == nil)
            }
        }

        // A verified hot reading needs to persist; one spike is not enough.
        var hot = LidSafetyEvaluator()
        #expect(hot.evaluate(input(temperature: verified(99)), settings: settings) == nil)
        #expect(hot.evaluate(input(temperature: verified(99)), settings: settings) == nil)
        #expect(hot.evaluate(input(temperature: verified(80)), settings: settings) == nil, "cooled off: the count starts again")
        #expect(hot.evaluate(input(temperature: verified(99)), settings: settings) == nil)
        #expect(hot.evaluate(input(temperature: verified(99)), settings: settings) == nil)
        #expect(hot.evaluate(input(temperature: verified(99)), settings: settings) == .temperature)
    }

    @Test func theMonitorCutsOffAndDoesNotResumeByItself() throws {
        let (controller, helper, _, _) = try makeController()
        try controller.arm()
        let hold = AgentAggregateHoldState(shouldHold: true, heldSessionIDs: [UUID()])
        let battery = Box(80)
        let monitor = ClosedLidSafetyMonitor(
            settingsProvider: { AgentWakeSettings() },
            controller: controller,
            holdStateProvider: { hold },
            inputProvider: { _ in
                LidSafetyInput(isOnBattery: true, batteryPercent: battery.value, thermalPressure: .nominal, temperature: .unavailable)
            }
        )

        monitor.evaluateNow()
        #expect(helper.systemValue == 1)

        battery.value = 10
        monitor.evaluateNow()
        #expect(helper.systemValue == 0)
        #expect(controller.status() == .cutoff(.battery))

        battery.value = 90
        monitor.evaluateNow()
        #expect(helper.systemValue == 0, "a cutoff is release-only; the user turns it back on")
    }

    @Test func limitsDoNotTurnOffASwitchThatIsOnlyWaiting() throws {
        // Lid mode is on but no agent is working, so nothing is being kept awake.
        // Running the battery down during ordinary use must not disarm it.
        let (controller, helper, _, _) = try makeController()
        try controller.arm()
        let hold = Box(AgentAggregateHoldState(shouldHold: false, heldSessionIDs: []))
        let monitor = ClosedLidSafetyMonitor(
            settingsProvider: { AgentWakeSettings() },
            controller: controller,
            holdStateProvider: { hold.value },
            inputProvider: { _ in
                LidSafetyInput(isOnBattery: true, batteryPercent: 5, thermalPressure: .critical, temperature: .unavailable)
            }
        )

        monitor.evaluateNow()
        #expect(controller.status() == .armedIdle)
        #expect(helper.systemValue == 0)

        // A manual timer can hold idle sleep without using this switch.
        hold.value = AgentAggregateHoldState(shouldHold: true, heldSessionIDs: [])
        monitor.evaluateNow()
        #expect(controller.status() == .armedIdle)
        #expect(helper.systemValue == 0)

        // The moment it would take effect, the limits apply.
        hold.value = AgentAggregateHoldState(shouldHold: true, heldSessionIDs: [UUID()])
        monitor.evaluateNow()
        #expect(controller.status() == .cutoff(.battery))
        #expect(helper.systemValue == 0)
    }

    @Test func anInstalledHelperFromADifferentBuildIsReplaced() throws {
        let bundle = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agentwake-bundle-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: bundle) }
        let bundled = bundle.appendingPathComponent(AgentWakeHelperConstants.bundledHelperRelativePath)
        try FileManager.default.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("helper build 2".utf8).write(to: bundled)
        let bundledHash = try #require(AgentWakePrivilegedHelperManager.sha256(of: bundled))

        let client = FixedStatusClient()
        let manager = AgentWakePrivilegedHelperManager(client: client, bundleURL: bundle)

        client.build = bundledHash
        #expect(manager.installState() == .ready)
        // SHA-256 of Contents/Library/PrivilegedHelperTools/AgentWakeHelper
        // in both the published v0.4.1 and v0.4.2 macOS ZIPs.
        client.build = "fbc18c6f9096f295f2895e19e243817342aacc0e010cdf971d2a269c4d89b10e"
        #expect(manager.automaticInstallState() == .ready)
        #expect(manager.installState() == .outdated)
        client.build = "some-older-build"
        #expect(manager.automaticInstallState() == .outdated)
        #expect(manager.installState() == .outdated, "same protocol, different binary: a fix must reach installed users")
        client.build = nil
        #expect(manager.installState() == .outdated, "a desk session requires a verified build")
    }

    @Test func aSettingOwnedByAnotherAppDoesNotPreventHelperRemovalOrUninstall() throws {
        for fullUninstall in [true, false] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aw-remove-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let helper = FakeHelper()
            helper.systemValue = 1
            let manager = RecordingHelperManager()
            let services = AgentWakeServices(
                lidHelperClient: helper, privilegedHelperManager: manager,
                paths: AgentWakePaths(applicationSupportDirectory: directory)
            )
            if fullUninstall {
                try services.uninstall(removeSettings: true)
            } else {
                try services.removeLidHelper()
            }
            #expect(manager.unregisterCount == 1)
            #expect(helper.systemValue == 1)
        }
    }

    @Test func uninstallStopsBeforeRemovingAnythingIfLidSleepCannotBeRestored() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agentwake-uninstall-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = FakeHelper()
        let manager = RecordingHelperManager()
        let services = AgentWakeServices(
            lidHelperClient: helper,
            privilegedHelperManager: manager,
            lidSafetyInputProvider: { _ in
                LidSafetyInput(isOnBattery: false, batteryPercent: 100, thermalPressure: .nominal, temperature: .unavailable)
            },
            paths: AgentWakePaths(applicationSupportDirectory: directory)
        )

        try services.closedLidModeController.arm()
        services.closedLidModeController.reconcile(shouldHold: true)
        helper.failRelease = true

        #expect(throws: ClosedLidModeError.self) { try services.removeLidHelper() }
        #expect(manager.unregisterCount == 0)
        #expect(throws: UninstallFailure.self) {
            try services.uninstall(removeSettings: true)
        }
        #expect(manager.unregisterCount == 0, "the helper is the only thing that can still restore lid sleep")

        helper.failRelease = false
        let summary = try services.uninstall(removeSettings: true)
        #expect(summary.first == "Lid sleep restored")
        #expect(manager.unregisterCount == 1)
        #expect(helper.systemValue == 0)
    }
}

// MARK: - Fakes

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date {
        lock.withLock { value }
    }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { value = value.addingTimeInterval(seconds) }
    }
}

final class Box<T>: @unchecked Sendable {
    var value: T

    init(_ value: T) {
        self.value = value
    }
}

final class FakePower: LidHelperPowerBackend {
    var value = 0
    var readOverride: Int?
    var pendingReads: [Int] = []
    var percent: Int? = 100
    var onBattery: Bool? = false
    var failSets = false
    var failReadsAfterNextSet = 0
    var onSet: ((Int) -> Void)?
    private var failingReads = 0

    func currentDisablesleep() throws -> Int {
        if failingReads > 0 {
            failingReads -= 1
            throw CocoaError(.fileReadUnknown)
        }
        if !pendingReads.isEmpty { return pendingReads.removeFirst() }
        return readOverride ?? value
    }

    func setDisablesleep(_ newValue: Int) throws {
        onSet?(newValue)
        if failSets {
            throw CocoaError(.fileWriteUnknown)
        }
        value = newValue
        failingReads = failReadsAfterNextSet
        failReadsAfterNextSet = 0
    }

    func batteryPercent() -> Int? {
        percent
    }

    func isOnBattery() -> Bool? {
        onBattery
    }
}

final class MemoryLedger: LidHelperLedgerStore {
    var stored: LidHelperLedger?
    var failSaves = false

    func load() -> LidHelperLedger? {
        stored
    }

    func save(_ ledger: LidHelperLedger) throws {
        if failSaves { throw CocoaError(.fileWriteUnknown) }
        stored = ledger
    }

    func clear() throws {
        stored = nil
    }
}

/// Stands in for the helper: a real `LidHelperCore` behind the client protocol,
/// with switches to make it fail.
final class FakeHelper: LidHelperClient, @unchecked Sendable {
    private let power = FakePower()
    private let core: LidHelperCore
    private let lock = NSLock()
    var error: AgentWakeHelperError?
    var failRelease = false
    var refuseHoldWith: LidHelperRefusal?
    private(set) var requests: [LidHelperRequest] = []

    init() {
        core = LidHelperCore(backend: power, ledgerStore: MemoryLedger(), allowedUID: 501)
    }

    var systemValue: Int {
        get { lock.withLock { power.value } }
        set { lock.withLock { power.value = newValue } }
    }

    var lastHold: LidHelperRequest? {
        lock.withLock { requests.last { $0.command == .hold } }
    }

    func send(_ request: LidHelperRequest) throws -> LidHelperResponse {
        try lock.withLock {
            requests.append(request)
            if let error {
                throw error
            }
            if request.command == .hold, let refusal = refuseHoldWith {
                let held = core.handle(LidHelperRequest(command: .status), peerUID: 501).holding
                return LidHelperResponse(ok: false, message: "refused", refusal: refusal, sleepDisabled: power.value, holding: held)
            }
            if request.command == .release, failRelease {
                return LidHelperResponse(ok: false, message: "pmset failed", refusal: .powerCommandFailed, holding: true)
            }
            return core.handle(request, peerUID: 501)
        }
    }
}

final class FixedStatusClient: LidHelperClient, @unchecked Sendable {
    var build: String?

    func send(_ request: LidHelperRequest) throws -> LidHelperResponse {
        LidHelperResponse(ok: true, message: "Helper running", helperBuild: build)
    }
}

final class RecordingHelperManager: AgentWakePrivilegedHelperManaging, @unchecked Sendable {
    private(set) var unregisterCount = 0
    private(set) var restoredValues: [Int] = []
    var restoreError: Error?
    var onRestore: ((Int) -> Void)?

    func restoreLidSleep(to value: Int) throws {
        if let restoreError {
            throw restoreError
        }
        restoredValues.append(value)
        onRestore?(value)
    }

    func installState() -> LidHelperInstallState {
        .ready
    }

    func statusMessage() -> String {
        "Helper: running"
    }

    func repair() throws -> String {
        "Helper: running"
    }

    func unregister() throws -> String {
        unregisterCount += 1
        return "Helper: removed"
    }
}
