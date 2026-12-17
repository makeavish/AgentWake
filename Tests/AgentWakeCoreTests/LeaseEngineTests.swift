import Foundation
import Testing
@testable import AgentWakeCore

/// The rules that decide whether the Mac is held awake.
struct LeaseEngineTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let agentProcess = ProcessRef(pid: 4242, startTime: Date(timeIntervalSince1970: 1_799_990_000))

    private func at(_ seconds: TimeInterval) -> Date {
        start.addingTimeInterval(seconds)
    }

    private func event(
        _ kind: HookAdapterEventKind,
        agent: AgentKind = .claudeCode,
        session: String? = "session-1",
        turn: String? = "turn-1",
        subagent: String? = nil,
        tool: String? = nil,
        modelResponse: Bool? = nil,
        ancestry: [ProcessRef]? = nil,
        backgroundAgents: Int? = nil,
        backgroundOther: Int? = nil,
        occurredAt: Date? = nil
    ) -> HookAdapterEvent {
        HookAdapterEvent(
            agent: agent,
            host: agent.rawValue,
            event: kind,
            integrationSessionId: session,
            turnID: turn,
            subagentID: subagent,
            toolID: tool,
            isModelResponse: modelResponse,
            ancestry: ancestry ?? [agentProcess],
            backgroundAgentTasks: backgroundAgents,
            backgroundOtherTasks: backgroundOther,
            occurredAt: occurredAt
        )
    }

    private func holds(_ engine: LeaseEngine, _ seconds: TimeInterval) -> Bool {
        engine.aggregateHoldState(at: at(seconds)).shouldHold
    }

    // MARK: - A turn is a lease

    @Test func anOpenSessionIsNotWork() {
        let engine = LeaseEngine()
        engine.apply(event(.sessionStarted, turn: nil), at: at(0))
        engine.refresh(at: at(48 * 3600))
        #expect(!holds(engine, 48 * 3600))
    }

    @Test func aPromptOpensTheLeaseAndStopClosesIt() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted), at: at(0))
        #expect(holds(engine, 1))
        engine.apply(event(.toolStarted), at: at(30))
        engine.apply(event(.toolFinishedContinuing), at: at(40))
        #expect(holds(engine, 41))
        engine.apply(event(.turnFinished), at: at(60))
        #expect(!holds(engine, 60))
    }

    @Test func silenceIsNotAnEndSignal() {
        // A model can think for minutes without firing a hook. The old 90-second
        // rule dropped the hold here.
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted), at: at(0))
        let busy = ProcessEvidence(cpuSecondsInWindow: 3, windowSeconds: 300)
        for minute in stride(from: 1, through: 240, by: 1) {
            engine.refresh(at: at(Double(minute) * 60)) { _ in busy }
        }
        #expect(holds(engine, 240 * 60))
    }

    @Test func aTurnEndsWithoutStopOnlyWhenTheAgentIsAlsoQuiet() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted), at: at(0))
        let quiet = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 300)

        engine.refresh(at: at(29 * 60)) { _ in quiet }
        #expect(holds(engine, 29 * 60), "quiet but not for long enough")
        engine.refresh(at: at(31 * 60)) { _ in quiet }
        #expect(!holds(engine, 31 * 60))
        #expect(engine.sessions.first?.lastCloseReason == .stale)
    }

    @Test func aToolStillRunningKeepsASilentTurnOpen() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted), at: at(0))
        engine.apply(event(.toolStarted), at: at(10))
        // A child process started after the last hook is the tool call itself,
        // however little CPU it uses. `sleep 3600` is still work in flight.
        let toolRunning = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 300, newestDescendantStart: at(11))
        engine.refresh(at: at(3 * 3600)) { _ in toolRunning }
        #expect(holds(engine, 3 * 3600))

        // Long-lived children that predate the turn (MCP servers) do not count.
        let onlyOldChildren = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 300, newestDescendantStart: at(-600))
        engine.refresh(at: at(3 * 3600 + 1)) { _ in onlyOldChildren }
        #expect(!holds(engine, 3 * 3600 + 1))
    }

    @Test func withoutProcessEvidenceALongerWindowApplies() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, ancestry: []), at: at(0))
        engine.refresh(at: at(90 * 60))
        #expect(holds(engine, 90 * 60))
        engine.refresh(at: at(121 * 60))
        #expect(!holds(engine, 121 * 60))
    }

    @Test func noTurnOutlivesTheCeiling() {
        let engine = LeaseEngine(policy: LeasePolicy(maxTurnAge: 3600))
        engine.apply(event(.turnStarted), at: at(0))
        let busy = ProcessEvidence(cpuSecondsInWindow: 9, windowSeconds: 300)
        engine.refresh(at: at(3599)) { _ in busy }
        #expect(holds(engine, 3599))
        engine.refresh(at: at(3601)) { _ in busy }
        #expect(!holds(engine, 3601))
    }

    // MARK: - Identity

    @Test func oneSessionsStopDoesNotReleaseAnother() {
        // Two Codex threads share one process. Completing one used to release both.
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, agent: .codexCLI, session: "thread-A", turn: "turn-A"), at: at(0))
        engine.apply(event(.turnStarted, agent: .codexCLI, session: "thread-B", turn: "turn-B"), at: at(1))
        engine.apply(event(.turnFinished, agent: .codexCLI, session: "thread-A", turn: "turn-A"), at: at(2))
        #expect(holds(engine, 3), "thread B is still working")
        #expect(engine.aggregateHoldState(at: at(3)).heldSessionIDs.count == 1)
        engine.apply(event(.turnFinished, agent: .codexCLI, session: "thread-B", turn: "turn-B"), at: at(4))
        #expect(!holds(engine, 5))
    }

    @Test func aLateCompletionForAnOldTurnDoesNotEndTheNewOne() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, agent: .codexCLI, session: nil, turn: "turn-A"), at: at(0))
        engine.apply(event(.turnFinished, agent: .codexCLI, session: nil, turn: "turn-A"), at: at(5))
        engine.apply(event(.turnStarted, agent: .codexCLI, session: nil, turn: "turn-B"), at: at(6))
        // Codex's legacy notify repeats the completion for turn A, naming only the turn.
        engine.apply(event(.turnFinished, agent: .codexCLI, session: nil, turn: "turn-A", ancestry: []), at: at(7))
        #expect(holds(engine, 8))
    }

    @Test func endEventsArrivingLateOrTwiceDoNotTouchTheCurrentTurn() {
        // Hooks run in the background, so a Stop can land after the next prompt,
        // and some setups deliver each completion several times.
        let late = LeaseEngine()
        late.apply(event(.turnStarted, turn: "A"), at: at(0))
        late.apply(event(.turnStarted, turn: "B"), at: at(1))
        late.apply(event(.turnFinished, turn: "A"), at: at(2))
        #expect(holds(late, 3), "B is running; A's late Stop is not about B")
        late.apply(event(.toolStarted, turn: "B"), at: at(4))
        #expect(holds(late, 5))
        late.apply(event(.turnFinished, turn: "B"), at: at(6))
        #expect(!holds(late, 7))

        let repeated = LeaseEngine()
        repeated.apply(event(.turnStarted, turn: "A"), at: at(0))
        repeated.apply(event(.turnFinished, turn: "A"), at: at(1))
        repeated.apply(event(.turnStarted, turn: "B"), at: at(2))
        for offset in 0..<4 {
            repeated.apply(event(.turnFinished, turn: "A"), at: at(3 + Double(offset)))
        }
        #expect(holds(repeated, 8), "four repeats of A's completion leave B alone")

        // An end event for a turn never seen does not close a different open turn.
        let unknown = LeaseEngine()
        unknown.apply(event(.turnStarted, turn: "B"), at: at(0))
        unknown.apply(event(.turnFinished, turn: "never-seen"), at: at(1))
        #expect(holds(unknown, 2))
    }

    @Test func anEndEventWithoutATurnIdClosesTheSessionsOpenTurn() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, turn: "A"), at: at(0))
        engine.apply(event(.turnFinished, turn: nil), at: at(1))
        #expect(!holds(engine, 2))
    }

    @Test func anInterruptAlsoEndsSubagentsAndBackgroundWork() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, agent: .codexCLI, turn: "A"), at: at(0))
        engine.apply(event(.subagentStarted, agent: .codexCLI, turn: "A", subagent: "worker"), at: at(1))
        engine.apply(event(.turnInterrupted, agent: .codexCLI, turn: "A"), at: at(2))
        #expect(!holds(engine, 3))
    }

    @Test func delayedCodexModelResponseCannotReviveAStoppedTurn() {
        let engine = LeaseEngine()
        func send(_ kind: HookAdapterEventKind, _ turn: String, _ seconds: Double) {
            engine.apply(event(kind, agent: .codexCLI, turn: turn, modelResponse: kind == .activity ? true : nil,
                               occurredAt: at(seconds)), at: at(seconds))
        }
        send(.turnStarted, "A", 0)
        send(.turnFinished, "A", 1)
        send(.activity, "A", 1.264) // PostModelRequest can run after Stop.
        #expect(!holds(engine, 2))
        #expect(engine.sessions.first?.lastEventKind == .turnFinished)
        #expect(engine.lastEventAtByAgent[.codexCLI] == at(0))

        send(.turnStarted, "B", 3)
        send(.activity, "A", 20)
        #expect(engine.sessions.first?.turns.count == 1)
        #expect(engine.sessions.first?.turns["B"] != nil)
        send(.turnFinished, "B", 21)
        #expect(!holds(engine, 22))

        send(.toolStarted, "B", 23) // Genuine follow-up work still counts.
        #expect(holds(engine, 24))
        send(.turnFinished, "B", 25)
        #expect(!holds(engine, 26))
    }

    @Test func codexSubagentCanReportModelWorkAfterItsParentStops() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, agent: .codexCLI, occurredAt: at(0)), at: at(0))
        engine.apply(event(.subagentStarted, agent: .codexCLI, subagent: "worker", occurredAt: at(1)), at: at(1))
        engine.apply(event(.turnFinished, agent: .codexCLI, occurredAt: at(2)), at: at(2))
        engine.apply(event(.activity, agent: .codexCLI, subagent: "worker", modelResponse: true,
                           occurredAt: at(29 * 60)), at: at(29 * 60))
        let idle = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 300, newestDescendantStart: nil)
        engine.refresh(at: at(31 * 60)) { _ in idle }
        #expect(engine.sessions.first?.subagents["worker"] == at(29 * 60))
        #expect(engine.sessions.first?.turns.isEmpty == true)
        #expect(holds(engine, 31 * 60))
        engine.apply(event(.subagentFinished, agent: .codexCLI, subagent: "worker"), at: at(32 * 60))
        #expect(!holds(engine, 32 * 60))
    }

    @Test func lateResponseAfterTimestampFreeStopDoesNotReportNewWork() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, agent: .codexCLI), at: at(0))
        engine.apply(event(.turnFinished, agent: .codexCLI), at: at(1))
        engine.apply(event(.activity, agent: .codexCLI, modelResponse: true, occurredAt: at(2)), at: at(2))
        #expect(!holds(engine, 2))
        #expect(engine.lastEventAtByAgent[.codexCLI] == at(0))
        #expect(engine.sessions.first?.lastEventKind == .turnFinished)
    }

    @Test func codexModelResponseStillFindsUnseenAndTimedOutWork() {
        let engine = LeaseEngine()
        engine.apply(event(.activity, agent: .codexCLI, modelResponse: true, occurredAt: at(0)), at: at(0))
        #expect(holds(engine, 1))
        let idle = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 300, newestDescendantStart: nil)
        engine.refresh(at: at(31 * 60)) { _ in idle }
        #expect(!holds(engine, 31 * 60))
        engine.apply(event(.activity, agent: .codexCLI, modelResponse: true, occurredAt: at(32 * 60)), at: at(32 * 60))
        #expect(holds(engine, 32 * 60))
    }

    @Test func aLateToolEventCannotReopenAFinishedTurn() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted), at: at(0))
        engine.apply(event(.turnFinished), at: at(10))
        engine.apply(event(.toolFinishedContinuing), at: at(11))
        engine.apply(event(.toolStarted), at: at(500))
        #expect(!holds(engine, 501))
    }

    @Test func aLateToolEventWithoutATurnIdIsIgnoredJustAfterAStop() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, turn: nil), at: at(0))
        engine.apply(event(.turnFinished, turn: nil), at: at(10))
        engine.apply(event(.toolFinishedContinuing, turn: nil), at: at(12))
        #expect(!holds(engine, 13))
    }

    @Test func aRepeatedCompletionIsHarmless() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted), at: at(0))
        engine.apply(event(.turnFinished), at: at(10))
        engine.apply(event(.turnFinished), at: at(11))
        #expect(!holds(engine, 12))
        engine.apply(event(.turnStarted, turn: "turn-2"), at: at(20))
        #expect(holds(engine, 21), "the next turn in the same session holds again")
    }

    @Test func aTurnAlreadyRunningWhenTheAppStartsIsPickedUp() {
        // The app missed the prompt. The first tool event for an unseen turn opens the lease.
        let engine = LeaseEngine()
        engine.apply(event(.toolStarted, turn: "turn-in-flight"), at: at(0))
        #expect(holds(engine, 1))
        engine.apply(event(.turnFinished, turn: "turn-in-flight"), at: at(5))
        #expect(!holds(engine, 6))
    }

    @Test func aNewPromptReplacesATurnThatNeverGotItsEndSignal() {
        // Esc sends no Stop. The next prompt must not leave the old turn open forever.
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, turn: "turn-1"), at: at(0))
        engine.apply(event(.turnStarted, turn: "turn-2"), at: at(60))
        #expect(engine.sessions.first?.turns.keys.sorted() == ["turn-2"])
        engine.apply(event(.turnFinished, turn: "turn-2"), at: at(90))
        #expect(!holds(engine, 91))
    }

    // MARK: - End signals

    @Test func failureInterruptIdleAndSessionEndAllRelease() {
        for kind in [HookAdapterEventKind.turnFailed, .turnInterrupted, .sessionIdle, .sessionFinished] {
            let engine = LeaseEngine()
            engine.apply(event(.turnStarted), at: at(0))
            engine.apply(event(kind), at: at(10))
            #expect(!holds(engine, 11), "\(kind) should release")
        }
    }

    @Test func aConfirmedAgentProcessExitingReleasesAtOnce() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted), at: at(0))
        engine.apply(event(.toolStarted), at: at(1))
        #expect(engine.sessions.first?.processConfirmed == true)
        engine.processExited(agentProcess, at: at(2))
        #expect(!holds(engine, 3))
        #expect(engine.sessions.first?.lastCloseReason == .processExited)
    }

    // MARK: - Finding the agent process without knowing its name

    @Test func theAgentIsTheNearestAncestorEveryHookShares() {
        let wrapperOne = ProcessRef(pid: 9001, startTime: at(0))
        let wrapperTwo = ProcessRef(pid: 9002, startTime: at(1))
        let terminal = ProcessRef(pid: 100, startTime: at(-9999))
        let engine = LeaseEngine()

        engine.apply(event(.turnStarted, ancestry: [wrapperOne, agentProcess, terminal]), at: at(0))
        #expect(engine.sessions.first?.process == wrapperOne, "first guess")
        #expect(engine.sessions.first?.processConfirmed == false)

        engine.apply(event(.toolStarted, ancestry: [wrapperTwo, agentProcess, terminal]), at: at(1))
        #expect(engine.sessions.first?.process == agentProcess)
        #expect(engine.sessions.first?.processConfirmed == true)
        #expect(engine.watchedProcesses == [agentProcess])
    }

    @Test func anUnconfirmedFirstGuessExitingDoesNotEndTheTurn() {
        let wrapper = ProcessRef(pid: 9001, startTime: at(0))
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, ancestry: [wrapper, agentProcess]), at: at(0))
        engine.processExited(wrapper, at: at(1)) { $0 == agentProcess }
        #expect(holds(engine, 2))
        #expect(engine.sessions.first?.process == agentProcess)

        engine.processExited(agentProcess, at: at(3)) { _ in false }
        #expect(!holds(engine, 4))
    }

    @Test func aReusedPidIsNotMistakenForTheSameProcess() {
        let reused = ProcessRef(pid: agentProcess.pid, startTime: at(5000))
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted), at: at(0))
        engine.apply(event(.toolStarted, ancestry: [reused]), at: at(5001))
        #expect(engine.sessions.first?.process == reused)
        #expect(engine.sessions.first?.processConfirmed == false, "a different process tree starts again from a guess")
    }

    // MARK: - Waiting on the user

    @Test func waitingHoldsForAGracePeriodThenReleasesUntilWorkResumes() {
        let engine = LeaseEngine(policy: LeasePolicy(waitingGrace: 600))
        engine.apply(event(.turnStarted), at: at(0))
        engine.apply(event(.waitingForUser), at: at(10))
        #expect(holds(engine, 300))
        #expect(engine.activity(of: engine.sessions[0], at: at(300)) == .waitingForUser)
        #expect(!holds(engine, 700))
        #expect(engine.activity(of: engine.sessions[0], at: at(700)) == .waitingReleased)

        engine.apply(event(.toolFinishedContinuing), at: at(800))
        #expect(holds(engine, 801), "the user answered and the turn carried on")
    }

    @Test func anApprovedToolThatRunsQuietlyCountsAsWorkAgain() {
        // After the user approves, no hook fires until the tool finishes.
        let engine = LeaseEngine(policy: LeasePolicy(waitingGrace: 600))
        engine.apply(event(.turnStarted), at: at(0))
        engine.apply(event(.waitingForUser), at: at(10))
        let toolStarted = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 300, newestDescendantStart: at(20))
        engine.refresh(at: at(30)) { _ in toolStarted }
        #expect(holds(engine, 3000))
    }

    // MARK: - Work that continues after Stop

    @Test func backgroundAgentsKeepTheSessionHeldAfterStop() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted), at: at(0))
        engine.apply(event(.turnFinished, backgroundAgents: 1, backgroundOther: 0), at: at(10))
        #expect(holds(engine, 600))
        #expect(engine.activity(of: engine.sessions[0], at: at(600)) == .backgroundWork)

        // The background agent reports back, which starts a new turn that then ends clean.
        engine.apply(event(.turnStarted, turn: "turn-2"), at: at(700))
        engine.apply(event(.turnFinished, turn: "turn-2", backgroundAgents: 0, backgroundOther: 0), at: at(710))
        #expect(!holds(engine, 711))
    }

    @Test func aBackgroundShellAloneHoldsOnlyBriefly() {
        // A dev server left running is not a reason to stay awake all night.
        let engine = LeaseEngine(policy: LeasePolicy(backgroundShellGrace: 1800))
        engine.apply(event(.turnStarted), at: at(0))
        engine.apply(event(.turnFinished, backgroundAgents: 0, backgroundOther: 1), at: at(10))
        engine.refresh(at: at(1000))
        #expect(holds(engine, 1000))
        engine.refresh(at: at(1900))
        #expect(!holds(engine, 1900))
    }

    @Test func aSubagentKeepsTheHoldAfterItsParentStops() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted), at: at(0))
        engine.apply(event(.subagentStarted, subagent: "agent-1"), at: at(5))
        engine.apply(event(.turnFinished), at: at(10))
        #expect(holds(engine, 11))
        engine.apply(event(.subagentFinished, subagent: "agent-1"), at: at(60))
        #expect(!holds(engine, 61))

        // An end event for a subagent we never saw start (Claude's internal agents) is ignored.
        engine.apply(event(.subagentFinished, subagent: "unknown"), at: at(70))
        #expect(!holds(engine, 71))
    }

    // MARK: - User controls

    @Test func releaseNowEndsEveryHoldUntilANewTurn() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted), at: at(0))
        engine.holdWhileOpen(agent: .codexCLI, process: ProcessRef(pid: 7, startTime: at(-5)), at: at(1))
        engine.releaseAll(at: at(10))
        #expect(!holds(engine, 11))

        engine.apply(event(.toolStarted), at: at(20))
        #expect(!holds(engine, 21), "the released turn stays released")
        engine.apply(event(.turnStarted, turn: "turn-2"), at: at(30))
        #expect(holds(engine, 31))
    }

    @Test func anIdleProcessExitDoesNotPromoteItsDesktopHostToAnOpenAgent() {
        let engine = LeaseEngine()
        let host = ProcessRef(pid: 42)
        engine.apply(event(.sessionStarted, ancestry: [agentProcess, host]), at: at(0))
        engine.processExited(agentProcess, at: at(1)) { $0 == host }
        #expect(engine.watchedProcesses.isEmpty)
        #expect(engine.sessions.first?.process == nil)
    }

    @Test func holdWhileOpenLastsUntilTheProcessExits() {
        let process = ProcessRef(pid: 7, startTime: at(-5))
        let engine = LeaseEngine()
        #expect(engine.holdWhileOpen(agent: .codexCLI, process: process, at: at(0)))
        #expect(!engine.holdWhileOpen(agent: .codexCLI, process: process, at: at(1)), "already held")
        engine.refresh(at: at(72 * 3600))
        #expect(holds(engine, 72 * 3600))
        engine.processExited(process, at: at(72 * 3600 + 1))
        #expect(!holds(engine, 72 * 3600 + 2))
    }

    @Test func pauseKeepAwakeAndSafetyCutoffTakePrecedence() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted), at: at(0))

        engine.pauseAll(until: at(100))
        #expect(engine.aggregateHoldState(at: at(50)).isPaused)
        #expect(!holds(engine, 50))
        engine.clearPauseAll()
        #expect(holds(engine, 51))

        engine.setSafetyCutoffActive(true)
        #expect(engine.aggregateHoldState(at: at(52)).isSafetyCutoffActive)
        #expect(!holds(engine, 52))
        engine.setSafetyCutoffActive(false)

        engine.apply(event(.turnFinished), at: at(60))
        engine.applyManualOverrides([ManualOverride(id: "k", kind: ManualOverrideKind.keepAwake.rawValue, expiresAt: at(200))], at: at(61))
        #expect(engine.aggregateHoldState(at: at(62)).isManuallyKeepingAwake)
        engine.refresh(at: at(201))
        #expect(!holds(engine, 201))
    }

    // MARK: - Found in review

    @Test func workAfterAStopUnderTheSameTurnReopensIt() {
        // Another Stop hook, or `/goal`, can send Claude back to work. Claude
        // keeps the same prompt id for that work (seen with Claude Code 2.1).
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, occurredAt: at(0)), at: at(0))
        engine.apply(event(.toolStarted, occurredAt: at(2)), at: at(2))
        engine.apply(event(.turnFinished, occurredAt: at(10)), at: at(10))
        #expect(!holds(engine, 11))

        engine.apply(event(.toolStarted, occurredAt: at(12)), at: at(12))
        #expect(holds(engine, 13), "the agent went back to work")

        engine.apply(event(.turnFinished, occurredAt: at(20)), at: at(20))
        #expect(!holds(engine, 21))

        // A hook from before the last Stop that is only read now is a straggler.
        engine.apply(event(.toolFinishedContinuing, occurredAt: at(15)), at: at(22))
        #expect(!holds(engine, 23))
    }

    @Test func anEndEventSeenFirstKeepsItsLateStartFromOpeningAHold() {
        let engine = LeaseEngine()
        engine.apply(event(.turnFinished, occurredAt: at(5)), at: at(6))
        engine.apply(event(.turnStarted, occurredAt: at(0)), at: at(7))
        engine.apply(event(.toolFinishedContinuing, occurredAt: at(3)), at: at(8))
        #expect(!holds(engine, 9))
    }

    @Test func aTurnWaitingOnASilentToolIsNotCalledQuiet() {
        // The tool's process starts a moment before its hook is stamped and
        // read. It then sleeps for an hour with no CPU use and no hooks.
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, occurredAt: at(0)), at: at(0))
        engine.apply(event(.toolStarted, occurredAt: at(10)), at: at(10.4))
        let sleeping = ProcessEvidence(
            cpuSecondsInWindow: 0,
            windowSeconds: 300,
            newestDescendantStart: at(9.95)
        )
        for minute in stride(from: 1, through: 90, by: 1) {
            engine.refresh(at: at(Double(minute) * 60)) { _ in sleeping }
        }
        #expect(holds(engine, 90 * 60))

        // With the tool gone and nothing else running, the backstop applies.
        let idle = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 300, newestDescendantStart: nil)
        engine.refresh(at: at(91 * 60)) { _ in idle }
        #expect(!holds(engine, 91 * 60))
    }

    @Test func aSilentToolOutlivingOtherActivityKeepsTheTurnOpen() {
        // Tool A starts and goes quiet. Tool B, run alongside it, reports a
        // minute later, long after A's process started.
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, occurredAt: at(0)), at: at(0))
        engine.apply(event(.toolStarted, tool: "a", occurredAt: at(10)), at: at(10))
        engine.apply(event(.toolStarted, tool: "b", occurredAt: at(11)), at: at(11))
        engine.apply(event(.toolFinishedContinuing, tool: "b", occurredAt: at(70)), at: at(70))
        let toolAStillRunning = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 300, newestDescendantStart: at(9.95))
        for minute in stride(from: 2, through: 90, by: 1) {
            engine.refresh(at: at(Double(minute) * 60)) { _ in toolAStillRunning }
        }
        #expect(holds(engine, 90 * 60))

        // Once A reports too, an old child no longer counts as a running tool.
        engine.apply(event(.toolFinishedContinuing, tool: "a", occurredAt: at(91 * 60)), at: at(91 * 60))
        engine.refresh(at: at(125 * 60)) { _ in toolAStillRunning }
        #expect(!holds(engine, 125 * 60))
    }

    @Test func aQuickToolsHooksReadInEitherOrderDoNotDisturbASilentTool() {
        // A quick tool's start and finish hooks run at the same time, so the
        // finish can be read first.
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, occurredAt: at(0)), at: at(0))
        engine.apply(event(.toolStarted, tool: "a", occurredAt: at(10)), at: at(10))
        engine.apply(event(.toolFinishedContinuing, tool: "b", occurredAt: at(60.02)), at: at(60.02))
        engine.apply(event(.toolStarted, tool: "b", occurredAt: at(60.03)), at: at(60.03))
        #expect(engine.sessions.first?.turns["turn-1"]?.outstandingTools.keys.sorted() == ["a"])

        let toolAStillRunning = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 300, newestDescendantStart: at(9.95))
        for minute in stride(from: 1, through: 90, by: 1) {
            engine.refresh(at: at(Double(minute) * 60)) { _ in toolAStillRunning }
        }
        #expect(holds(engine, 90 * 60))
    }

    @Test func aSubagentWaitingOnASilentToolAfterItsParentStoppedIsHeld() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, occurredAt: at(0)), at: at(0))
        engine.apply(event(.subagentStarted, subagent: "bg", occurredAt: at(5)), at: at(5))
        engine.apply(event(.turnFinished, occurredAt: at(10)), at: at(10))
        engine.apply(event(.toolStarted, subagent: "bg", tool: "a", occurredAt: at(30)), at: at(30.3))
        let toolRunning = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 300, newestDescendantStart: at(29.95))
        for minute in stride(from: 1, through: 90, by: 1) {
            engine.refresh(at: at(Double(minute) * 60)) { _ in toolRunning }
        }
        #expect(holds(engine, 90 * 60))
    }

    @Test func aLateStopFromAnOlderTurnDoesNotClearNewerBackgroundWork() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, turn: "A", occurredAt: at(0)), at: at(0))
        engine.apply(event(.turnFinished, turn: "A", occurredAt: at(10)), at: at(10))
        engine.apply(event(.turnStarted, turn: "B", occurredAt: at(20)), at: at(20))
        engine.apply(event(.subagentStarted, turn: "B", subagent: "bg", occurredAt: at(21)), at: at(21))
        engine.apply(event(.turnFinished, turn: "B", backgroundAgents: 1, occurredAt: at(25)), at: at(25))
        // A's second Stop, from before B began, is only read now.
        engine.apply(event(.turnFinished, turn: "A", backgroundAgents: 0, occurredAt: at(12)), at: at(26))
        #expect(holds(engine, 27), "B's background agent is still running")
    }

    @Test func aChildFromBeforeThePromptIsNotARunningTool() {
        // An MCP server started with the session, three seconds before the prompt.
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, occurredAt: at(0)), at: at(0))
        let server = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 300, newestDescendantStart: at(-3))
        engine.refresh(at: at(31 * 60)) { _ in server }
        #expect(!holds(engine, 31 * 60))
    }

    @Test func aLaterStopSeenBeforeTheWorkItEndedStillEndsThatWork() {
        // Stop, continued work, final Stop; the work's hook is read last.
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, occurredAt: at(0)), at: at(0))
        engine.apply(event(.turnFinished, occurredAt: at(10)), at: at(10))
        engine.apply(event(.turnFinished, occurredAt: at(20)), at: at(20))
        engine.apply(event(.toolFinishedContinuing, occurredAt: at(15)), at: at(21))
        #expect(!holds(engine, 22))
    }

    @Test func releaseNowIsNotUndoneByWorkAfterAStop() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, occurredAt: at(0)), at: at(0))
        engine.apply(event(.turnFinished, backgroundAgents: 1, occurredAt: at(10)), at: at(10))
        #expect(holds(engine, 11), "a background agent is still running")
        engine.releaseAll(at: at(20))
        engine.apply(event(.toolStarted, occurredAt: at(25)), at: at(25))
        #expect(!holds(engine, 26))
    }

    @Test func aBackgroundSubagentsToolsDoNotReopenTheFinishedTurn() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, occurredAt: at(0)), at: at(0))
        engine.apply(event(.subagentStarted, subagent: "bg", occurredAt: at(5)), at: at(5))
        engine.apply(event(.turnFinished, backgroundAgents: 1, occurredAt: at(10)), at: at(10))
        engine.apply(event(.toolStarted, subagent: "bg", occurredAt: at(12)), at: at(12))
        #expect(engine.sessions.first?.turns.isEmpty == true)
        #expect(holds(engine, 13), "held as background work, not as a reopened turn")
        engine.apply(event(.subagentFinished, subagent: "bg", occurredAt: at(30)), at: at(30))
        engine.apply(event(.turnFinished, backgroundAgents: 0, occurredAt: at(31)), at: at(31))
        #expect(!holds(engine, 32))
    }

    @Test func aTurnClosedAsAbandonedReopensWhenItReportsAgain() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, occurredAt: at(0)), at: at(0))
        let idle = ProcessEvidence(cpuSecondsInWindow: 0, windowSeconds: 300, newestDescendantStart: nil)
        engine.refresh(at: at(31 * 60)) { _ in idle }
        #expect(!holds(engine, 31 * 60))

        engine.apply(event(.toolFinishedContinuing, occurredAt: at(40 * 60)), at: at(40 * 60))
        #expect(holds(engine, 40 * 60 + 1))
    }

    @Test func aTurnReleasedByTheUserStaysReleased() {
        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, occurredAt: at(0)), at: at(0))
        engine.releaseAll(at: at(5))
        engine.apply(event(.toolStarted, occurredAt: at(8)), at: at(8))
        #expect(!holds(engine, 9))
    }

    @Test func aResumeFromTheSameShellWatchesTheNewAgentNotTheShell() {
        let shell = ProcessRef(pid: 100, startTime: at(-5000))
        let firstAgent = ProcessRef(pid: 200, startTime: at(-100))
        let secondAgent = ProcessRef(pid: 300, startTime: at(50))
        func hook(_ pid: Int32) -> ProcessRef { ProcessRef(pid: pid, startTime: at(0)) }

        let engine = LeaseEngine()
        engine.apply(event(.turnStarted, ancestry: [firstAgent, shell]), at: at(0))
        engine.apply(event(.toolStarted, ancestry: [firstAgent, shell]), at: at(1))
        #expect(engine.sessions.first?.process == firstAgent)
        engine.processExited(firstAgent, at: at(10))
        #expect(!holds(engine, 11))

        engine.apply(event(.turnStarted, turn: "turn-2", ancestry: [secondAgent, shell]), at: at(60))
        engine.apply(event(.toolStarted, turn: "turn-2", ancestry: [secondAgent, shell]), at: at(61))
        #expect(engine.sessions.first?.process == secondAgent)

        engine.processExited(secondAgent, at: at(70))
        #expect(!holds(engine, 71), "the new agent crashed; the surviving shell is not the agent")
    }

    @Test func finishedSessionsAreForgottenAfterAWhile() {
        let engine = LeaseEngine(policy: LeasePolicy(idleSessionRetention: 600))
        for index in 0..<200 {
            engine.apply(event(.turnStarted, session: "s-\(index)", turn: "t"), at: at(Double(index)))
            engine.apply(event(.turnFinished, session: "s-\(index)", turn: "t"), at: at(Double(index) + 0.5))
        }
        engine.refresh(at: at(100))
        #expect(engine.sessions.count == 200, "recently finished sessions are kept so late events stay closed")
        engine.refresh(at: at(5000))
        #expect(engine.sessions.isEmpty)
    }
}
