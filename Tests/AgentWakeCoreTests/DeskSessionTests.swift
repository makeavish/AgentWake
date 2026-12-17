import Foundation
import Testing
@testable import AgentWakeCore

/// Exercise the actual helper protocol and ledger without changing machine power.
private final class DeskHarness: LidHelperClient, @unchecked Sendable {
    let power: FakePower
    let ledger: MemoryLedger
    let clock: TestClock
    let core: LidHelperCore
    let paths: AgentWakePaths
    var requests: [LidHelperRequest] = []
    var failNextRenewal = false
    var lostReply = false
    private let lock = NSLock()

    init() {
        let power = FakePower(), ledger = MemoryLedger(), clock = TestClock()
        self.power = power
        self.ledger = ledger
        self.clock = clock
        self.core = LidHelperCore(backend: power, ledgerStore: ledger, allowedUID: 501, now: { clock.now })
        paths = AgentWakePaths(applicationSupportDirectory:
            FileManager.default.temporaryDirectory.appendingPathComponent("aw-desk-\(UUID().uuidString)"))
    }

    func controller() -> ClosedLidModeController {
        ClosedLidModeController(paths: paths, helper: self, readDisablesleep: { [power] in power.value },
                                now: { [clock] in clock.now })
    }

    func send(_ request: LidHelperRequest) throws -> LidHelperResponse {
        try lock.withLock {
            requests.append(request)
            if request.command == .renewDesk && failNextRenewal {
                failNextRenewal = false
                throw AgentWakeHelperError.unavailable("no response")
            }
            let reply = core.handle(request, peerUID: 501)
            if request.command == .beginDesk && lostReply {
                throw AgentWakeHelperError.unavailable("lost acknowledgement")
            }
            return reply
        }
    }

    deinit { try? FileManager.default.removeItem(at: paths.applicationSupportDirectory) }
}

struct DeskSessionTests {
    @Test func powerMustBeKnownAndExternalAtStartAndEveryTick() throws {
        for source: Bool? in [true, nil] {
            let h = DeskHarness()
            let begin = LidHelperRequest(command: .beginDesk, deskID: UUID(), deadline: h.clock.now.addingTimeInterval(600))
            h.power.onBattery = source
            #expect(try h.send(begin).refusal == .externalPower)
            #expect(h.power.value == 0 && h.ledger.stored == nil)
            h.power.onBattery = false
            #expect(try h.send(begin).holding)
            h.power.onBattery = source
            #expect(h.core.tick() == .externalPower)
            #expect(h.power.value == 0 && h.ledger.stored == nil)
            h.power.onBattery = false
            var renew = begin
            renew.command = .renewDesk
            #expect(try h.send(renew).refusal == .externalPower)
            #expect(h.power.value == 0)
        }
    }

    @Test func renewalsCannotExtendTheApprovedTimeEvenAfterAHelperRestart() throws {
        let h = DeskHarness()
        let end = h.clock.now.addingTimeInterval(120)
        var request = LidHelperRequest(command: .beginDesk, ttlSeconds: 90, deskID: UUID(), deadline: end)
        #expect(try h.send(request).ok)
        #expect(h.ledger.stored?.hardDeadline == end)
        let encoded = try JSONEncoder().encode(h.ledger.stored)
        h.ledger.stored = try JSONDecoder().decode(LidHelperLedger.self, from: encoded)
        let next = LidHelperCore(backend: h.power, ledgerStore: h.ledger, allowedUID: 501, now: { h.clock.now })
        h.clock.advance(60)
        request.command = .renewDesk
        request.deadline = end.addingTimeInterval(900)
        #expect(next.handle(request, peerUID: 501).expiresAt == end)
        #expect(next.handle(.init(command: .hold), peerUID: 501).refusal == .badRequest)
        h.clock.advance(60)
        #expect(next.tick() == .timeLimit)
        #expect(h.power.value == 0)
        #expect(next.handle(request, peerUID: 501).refusal == .timeLimit)
        #expect(next.handle(.init(command: .release), peerUID: 501).ok)
        #expect(!next.handle(request, peerUID: 501).ok)
        #expect(h.power.value == 0)
    }

    @Test func reconnectingDuringAFailedRestoreCannotReopenTheSession() throws {
        let h = DeskHarness()
        var request = LidHelperRequest(command: .beginDesk, deskID: UUID(), deadline: h.clock.now.addingTimeInterval(600))
        #expect(try h.send(request).holding)
        h.power.onBattery = true
        h.power.failSets = true
        #expect(h.core.tick() == nil)
        #expect(h.ledger.stored?.pendingRelease == .externalPower)
        h.power.onBattery = false
        let restart = LidHelperCore(backend: h.power, ledgerStore: h.ledger, allowedUID: 501, now: { h.clock.now })
        request.command = .renewDesk
        #expect(restart.handle(request, peerUID: 501).refusal == .externalPower)
        h.power.failSets = false
        #expect(restart.tick() == .externalPower)
        #expect(!restart.handle(request, peerUID: 501).ok)
        #expect(h.power.value == 0 && h.ledger.stored == nil)
    }

    @Test func aWholeProcessHoldCannotExtendACompletedConversation() throws {
        let h = DeskHarness(), c = h.controller(), id = UUID()
        try c.startDeskSession(until: h.clock.now.addingTimeInterval(600), sessions: [id])
        let processOnly = AgentAggregateHoldState(shouldHold: true, heldSessionIDs: [id], deskSessionIDs: [])
        h.clock.advance(45)
        c.reconcile(hold: processOnly)
        #expect(c.observation.settlingUntil != nil)
        h.clock.advance(45)
        c.reconcile(hold: processOnly)
        h.clock.advance(31)
        c.reconcile(hold: processOnly)
        #expect(!c.isArmed && h.power.value == 0)
    }

    @Test func wrongSessionOrExpiredLeaseCannotBeRevived() throws {
        let h = DeskHarness()
        let id = UUID()
        let end = h.clock.now.addingTimeInterval(500)
        #expect(try h.send(.init(command: .beginDesk)).refusal == .badRequest)
        #expect(try h.send(.init(command: .beginDesk, deskID: id, deadline: h.clock.now)).refusal == .badRequest)
        #expect(try h.send(.init(command: .beginDesk, deskID: id, deadline: end)).ok)
        #expect(try !h.send(.init(command: .renewDesk, deskID: UUID(), deadline: end)).ok)
        #expect(h.ledger.stored?.deskID == id)
        h.clock.advance(95)
        #expect(try !h.send(.init(command: .renewDesk, deskID: id, deadline: end)).ok)
        #expect(h.power.value == 0 && h.ledger.stored == nil)
    }

    @Test func deadlineAndSessionSetAreFixedAndDeskModeNeverBecomesAutomatic() throws {
        let h = DeskHarness(), original = UUID(), unrelated = UUID()
        let controller = h.controller()
        let deadline = h.clock.now.addingTimeInterval(3600)
        try controller.startDeskSession(until: deadline, sessions: [original])
        #expect(controller.observation.verifiedHold(at: h.clock.now))
        #expect(!controller.observation.automatic)
        #expect(!h.controller().isArmed)
        #expect(throws: ClosedLidModeError.self) { try controller.arm() }
        let originalID = try #require(h.ledger.stored?.deskID)
        for _ in 0..<4 {
            h.clock.advance(45)
            controller.reconcile(hold: .init(shouldHold: true, heldSessionIDs: [original, unrelated]))
            #expect(h.ledger.stored?.deskID == originalID)
            #expect(h.ledger.stored?.hardDeadline == deadline)
        }
        let other = AgentAggregateHoldState(shouldHold: true, heldSessionIDs: [unrelated])
        h.clock.advance(45)
        controller.reconcile(hold: other)
        #expect(controller.observation.settlingUntil != nil)
        h.clock.advance(45)
        controller.reconcile(hold: other)
        h.clock.advance(31)
        controller.reconcile(hold: other)
        #expect(!controller.isArmed && h.power.value == 0)
        controller.reconcile(hold: .init(shouldHold: true, heldSessionIDs: [original]))
        #expect(h.power.value == 0)
    }

    @Test func anUnplugOrMissingAcknowledgementEndsTheRequest() throws {
        let h = DeskHarness(), session = UUID(), c = h.controller()
        let deadline = h.clock.now.addingTimeInterval(3600)
        let work = AgentAggregateHoldState(shouldHold: true, heldSessionIDs: [session])
        try c.startDeskSession(until: deadline, sessions: [session])
        h.power.onBattery = true
        c.reconcile(hold: work)
        #expect(c.status() == .cutoff(.externalPower))
        #expect(h.power.value == 0 && !c.isArmed)
        h.power.onBattery = false
        h.lostReply = true
        #expect(throws: ClosedLidModeError.self) { try c.startDeskSession(until: deadline, sessions: [session]) }
        #expect(h.power.value == 0 && !c.isArmed)
        h.lostReply = false
        try c.startDeskSession(until: deadline, sessions: [session])
        h.failNextRenewal = true
        c.reconcile(hold: work)
        #expect(h.power.value == 0 && !c.isArmed)
        #expect(!c.observation.verifiedHold(at: h.clock.now))
    }

    @Test func pauseDisarmsBothModesWithoutResumingOnExpiry() throws {
        for automatic in [true, false] {
            let h = DeskHarness(), session = UUID(), c = h.controller()
            let work = AgentAggregateHoldState(shouldHold: true, heldSessionIDs: [session])
            if automatic {
                try c.arm()
                c.reconcile(hold: work)
            } else {
                try c.startDeskSession(until: h.clock.now.addingTimeInterval(3600), sessions: [session])
            }
            #expect(c.observation.verifiedHold(at: h.clock.now))
            c.reconcile(hold: .init(shouldHold: false, heldSessionIDs: [], isPaused: true))
            #expect(!c.isArmed && !h.controller().isArmed)
            #expect(h.power.value == 0)
            h.clock.advance(3600)
            c.reconcile(hold: work)
            #expect(h.power.value == 0)
        }
    }

    @Test func manualTimersDoNotDemandTheLidAndFailedRestorationStaysVisible() throws {
        let h = DeskHarness(), c = h.controller()
        try c.arm()
        c.reconcile(hold: .init(shouldHold: true, heldSessionIDs: [], isManuallyKeepingAwake: true))
        #expect(h.power.value == 0)
        c.reconcile(hold: .init(shouldHold: true, heldSessionIDs: [UUID()]))
        #expect(h.power.value == 1)
        h.power.failSets = true
        #expect(throws: ClosedLidModeError.self) { try c.disarm() }
        #expect(c.observation.restoring && !c.observation.verifiedHold(at: h.clock.now))
        #expect(h.ledger.stored != nil)
        h.power.failSets = false
        c.checkNow()
        #expect(!c.observation.restoring && h.power.value == 0)
        #expect(h.ledger.stored == nil)
    }

    @Test func anotherToolsValueIsNeverAdoptedOrCleared() throws {
        let h = DeskHarness(), c = h.controller()
        h.power.value = 1
        #expect(throws: ClosedLidModeError.self) {
            try c.startDeskSession(until: h.clock.now.addingTimeInterval(300), sessions: [UUID()])
        }
        #expect(c.status() == .heldByOther && !c.isArmed)
        #expect(h.power.value == 1 && h.ledger.stored == nil)
    }
}
