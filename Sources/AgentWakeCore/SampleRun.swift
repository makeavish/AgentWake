import Foundation
import IOKit.pwr_mgt

/// Independent of the lease engine, persisted timers and privileged lid service.
/// powerd also enforces the bound if the UI thread stops processing events.
public final class SampleRun: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case running(seconds: Int)
        case finished
        case declined
        case releaseUnconfirmed

        public var holding: Bool {
            if case .running = self { return true }
            return self == .releaseUnconfirmed
        }
    }

    public static let duration: TimeInterval = 60
    private let lock = NSLock()
    private var id: IOPMAssertionID?
    private var began = ContinuousClock.now
    private var state: State = .idle
    private let create: () -> IOPMAssertionID?
    private let held: (IOPMAssertionID) -> Bool
    private let release: (IOPMAssertionID) -> Bool

    public convenience init() {
        self.init(create: {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithDescription(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                "AgentWake one-minute sample" as CFString, nil, nil, nil,
                Self.duration, "TimeoutActionRelease" as CFString, &id
            )
            return result == kIOReturnSuccess ? id : nil
        }, held: { id in
            guard let info = IOPMAssertionCopyProperties(id)?.takeRetainedValue() as? [String: Any],
                  let level = info["AssertLevel"] as? NSNumber else { return false }
            return level.intValue == kIOPMAssertionLevelOn
        }, release: { IOPMAssertionRelease($0) == kIOReturnSuccess })
    }

    init(create: @escaping () -> IOPMAssertionID?, held: @escaping (IOPMAssertionID) -> Bool,
         release: @escaping (IOPMAssertionID) -> Bool) {
        self.create = create
        self.held = held
        self.release = release
    }

    deinit { finish() }

    @discardableResult
    public func start() -> State {
        lock.withLock {
            guard id == nil else { return state }
            began = .now
            guard let newID = create() else {
                state = .declined
                return state
            }
            id = newID
            guard held(newID) else {
                return releaseLocked(then: .declined)
            }
            state = .running(seconds: Int(Self.duration))
            return state
        }
    }

    public var snapshot: State { snapshot(at: .now) }

    func snapshot(at time: ContinuousClock.Instant) -> State {
        lock.withLock {
            guard id != nil else { return state }
            let remaining = Int(Self.duration) - Int(began.duration(to: time).components.seconds)
            if remaining <= 0 || state == .releaseUnconfirmed { return releaseLocked(then: .finished) }
            state = .running(seconds: min(Int(Self.duration), remaining))
            return state
        }
    }

    @discardableResult
    public func finish() -> State {
        lock.withLock { releaseLocked(then: .finished) }
    }

    private func releaseLocked(then outcome: State) -> State {
        guard let id else { return state }
        if release(id) || !held(id) {
            self.id = nil
            state = outcome
        } else {
            state = .releaseUnconfirmed
        }
        return state
    }
}
