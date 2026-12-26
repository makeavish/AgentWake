import Foundation

/// Only the page and agent choices survive a close. Never persist an approval,
/// proposed file contents, or anything that can replay a write.
public struct SetupProgress: Codable, Equatable, Sendable {
    public enum Page: String, Codable, Sendable {
        case welcome, choose, review, verify

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            // A 0.5.0 or 0.5.1 user may have closed the old timers page.
            if value == "manual" {
                self = .choose
            } else if let page = Self(rawValue: value) {
                self = page
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown setup page")
            }
        }
    }

    public var page: Page
    public var selected: [AgentKind]

    public init(_ page: Page, selected: [AgentKind] = []) {
        self.page = page
        self.selected = AgentKind.allCases.filter(selected.contains)
    }

    public func pending(in settings: AgentWakeSettings) -> [AgentKind] {
        selected.filter {
            guard let state = settings.integrationStates[$0.id], state.status == .installed else { return true }
            return state.verifiedTurnAt == nil
        }
    }

    public func menuTitle(in settings: AgentWakeSettings) -> String {
        if page == .verify {
            let missing = pending(in: settings)
            if missing.isEmpty { return "Finish Setup…" }
            if missing.count == 1 { return "Finish \(missing[0].displayName) Setup…" }
        }
        return page == .review ? "Review Agent Changes…" : "Finish Setup…"
    }
}

/// Only a native turn start and a matching final Stop count.
/// SessionStart, tool activity, legacy notify and a stop on its own prove less.
struct TurnCheck {
    struct Key: Hashable {
        let session: String
        let turn: String?
    }

    private var installation: Date?
    private var starts = [Key: Date]()
    private(set) var lastCompletedAt: Date?
    private(set) var mismatchedStop = false

    var waitingForStop: Bool { !starts.isEmpty }

    mutating func accept(_ event: HookAdapterEvent, installedAt: Date, now: Date) -> Bool {
        if installation != installedAt {
            self = TurnCheck()
            installation = installedAt
        }
        guard event.schemaVersion == HookAdapterEvent.currentSchemaVersion,
              event.subagentID == nil,
              let time = event.occurredAt, time >= installedAt, time <= now,
              let session = event.integrationSessionId, !session.isEmpty else { return false }

        let key = Key(session: session, turn: event.turnID)
        starts = starts.filter { now.timeIntervalSince($0.value) < 86_400 }
        if event.isAntigravityStatus {
            // Esc can interrupt verification without a native Stop. A delayed
            // terminal update must not cancel verification of a newer prompt.
            if event.event == .sessionIdle, let start = starts[key], time >= start { starts[key] = nil }
            return false
        }
        guard event.pid != nil else { return false }
        switch event.event {
        case .turnStarted:
            if starts.count >= 64, let oldest = starts.min(by: { $0.value < $1.value }) {
                starts[oldest.key] = nil
            }
            starts[key] = time
            mismatchedStop = false
        case .turnFinished:
            if event.agent == .antigravityCLI, event.backgroundOtherTasks != 0 { return false }
            // Some Claude versions include prompt_id only on submit. An
            // unnamed Stop is evidence only with one unambiguous start in
            // that session. Never use it to match a different explicit ID.
            let candidates = starts.keys.filter { $0.session == session }
            let match = event.turnID == nil && candidates.count == 1 ? candidates[0] : key
            guard (event.turnID != nil || candidates.count == 1),
                  let start = starts[match], time >= start else {
                mismatchedStop = !starts.isEmpty
                return false
            }
            starts[match] = nil
            mismatchedStop = false
            lastCompletedAt = time
            return true
        case .turnFailed, .turnInterrupted:
            if event.turnID == nil {
                starts = starts.filter { $0.key.session != session }
            } else {
                starts[key] = nil
            }
        case .sessionIdle, .sessionFinished:
            starts = starts.filter { $0.key.session != session }
        default:
            break
        }
        return false
    }

    func progress(for installedAt: Date) -> ConnectionCheck {
        guard installation == installedAt else { return .waiting }
        if let lastCompletedAt { return .verified(lastCompletedAt) }
        return waitingForStop ? .started(otherStop: mismatchedStop) : .waiting
    }
}

public enum ConnectionCheck: Equatable, Sendable {
    case waiting
    case started(otherStop: Bool)
    case verified(Date)
}
