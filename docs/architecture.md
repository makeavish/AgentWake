# Architecture

How AgentWake decides to keep the Mac awake, and how the parts fit together.
This describes v0.5. See the [user guide](user-guide.md) for setup, recovery and helper permissions.

## The question

AgentWake answers one question: is a turn in progress right now?

"In progress" means an agent is working on something you asked for. An open
terminal sitting at its prompt is not work. A model thinking
for five minutes without calling a tool is.

## The parts

```
agent ──hook──▶ adapter ──file──▶ spool ──▶ monitor ──▶ lease engine
                                                │              │
                                    process exit watch    hold decision
                                                               │
                                    ┌──────────────────────────┤
                                    ▼                          ▼
                          sleep assertion (IOKit)     lid controller ──▶ helper (root)
```

| Part | File | Runs as | Job |
|---|---|---|---|
| Hook adapter | `AgentWakeHookAdapter`, `HookAdapter.swift` | you, per hook | Reduce the agent's payload to identifiers and drop one event file |
| Event spool | `EventSpool.swift` | — | A directory the adapter writes to and the app reads from |
| Agent monitor | `AgentMonitor.swift` | you | Feed the engine: spool events, process exits, periodic checks |
| Lease engine | `LeaseEngine.swift` | you | Decide whether anything is working |
| Assertion manager | `AssertionManager.swift` | you | Hold or release the idle-sleep assertion |
| Lid controller | `LidMode.swift` | you | Ask the helper for a lease while something is working |
| Safety monitor | `LidMode.swift` | you | Turn lid mode off on battery, thermal and temperature limits |
| Helper | `AgentWakeHelper`, `LidHelperCore.swift` | root | Own `pmset disablesleep` and always put it back |

## Leases

A turn is a lease, keyed by agent, session and turn. Claude Code supplies
`session_id` and `prompt_id`. Codex supplies `session_id` and `turn_id`.
Antigravity Desktop and CLI supply a conversation ID but no turn ID. Their synchronous
`PreInvocation` hook resets `invocationNum` to zero for each turn. AgentWake
uses that delivery’s ID for the new turn and ignores events stamped before
the latest start or end. Child conversations share their root’s lease.

| Event | Effect |
|---|---|
| Prompt submitted | Opens a lease. Closes any turn in the same session that never got its end signal |
| Tool start or finish, model request | Refreshes the lease. Opens one if the turn has not been seen, which is how a turn already running at launch is picked up |
| Permission prompt | Marks the turn as waiting. It holds for 15 minutes, then stops holding until work resumes |
| Stop, failure, interrupt | Closes the turn it names, or everything the session has open if it names none. Ignored if that turn already ended. Remembered even if it is the first event seen from a session |
| Idle notification, session end | Closes everything the session has open |
| Subagent start and stop | Hold while a subagent runs, including after its parent's turn ends |
| Agent process exits | Closes everything for that process, immediately |

A turn that has closed is remembered. Hooks run in the background and can
arrive out of order or more than once, so every event carries the time its hook
ran, and that time decides what a late event means:

- Codex can run `PostModelRequest` after the `Stop` for the same response.
  That delayed hook leaves the turn closed and the last work time unchanged.
  An optional boolean in the event identifies model responses. A new model
  request can reopen the turn, and subagent activity keeps its own hold alive.
- A tool event stamped before the turn's `Stop` is a straggler and is ignored.
- A tool event stamped after it reopens the turn. `Stop` is not always final:
  another Stop hook, or `/goal`, can send Claude Code back to work, and it keeps
  the same `prompt_id` while it does. This was checked against Claude Code 2.1.
- An end event for a turn that already ended is ignored instead of being
  applied to whatever is running now.
- A turn closed by the quiet backstop or the 24-hour ceiling reopens if it
  reports again: both are guesses that the turn was abandoned, and an event
  from it proves otherwise. A turn ended by a failure, an interrupt, Release
  Now, an idle notification, the session ending or its process exiting does not.
- A subagent's events never reopen its parent's turn. Its work is held as a
  subagent or as background work.

Because holds are keyed by session, one session's `Stop` cannot release
another's, even in the same process.

Claude Code's `Stop` reports the background tasks still running. Background
agents keep the session held; a background shell alone holds for 30 minutes.

### When no end signal arrives

Antigravity CLI 1.6.4 can send `Stop` with `fullyIdle: false` before a
background command ends. This starts a bounded background hold. The CLI’s
[status line](https://antigravity.google/docs/cli/statusline/) also reports
permission waits and returns to idle after Esc. AgentWake keeps only the
latest status per conversation. It can update existing work, never open a
lease or change its process. Idle with active tasks or subagents leaves the
hold intact. The adapter checks the product directory in `transcriptPath`
without opening the transcript or saving its path.

Antigravity Desktop 2.43.1 can cancel a tool without sending `Stop`.
For an open Desktop turn, AgentWake reads the run status and idle flag in
`~/.gemini/antigravity/conversation_summaries.db`. Only a fully idle row
for the same conversation, product and at least the hook’s initial step
count can release the hold. A restart can reuse the previous idle row’s
step count. AgentWake waits one polling interval after a Desktop hook
before trusting the database again. A native `Stop` still takes effect
immediately. A question from `ask_question` waits for a
reply. This Desktop version has no separate flag for tool approval waits.

T3 Code runs `agy acp` in a separate profile without a terminal status line.
The hook keeps T3’s opaque profile ID and the turn’s first step count.
For that profile and an open conversation, AgentWake checks the run status
and waiting and idle flags in `antigravity-acp/conversation_summaries.db`
read-only. It matches the conversation ID and ignores earlier steps using
the hook’s `initialNumSteps`. It never requests message or summary text.
An idle row can release a cancelled turn but cannot verify a connection.
If the database is busy or incompatible, normal hook, process exit and quiet
checks still apply.

Claude Code sends no `Stop` when you press Esc. A crash sends nothing at all.
Three things cover that:

1. **Process exit.** The kernel reports the agent process exiting.
2. **Idle notification.** Claude Code reports when it has been idle at its
   prompt for about a minute. Codex has an `Interrupt` hook.
3. **Quiet backstop.** A turn with no hook events for 30 minutes is closed only
   if its process tree used almost no CPU over the last five minutes and has no
   child process that started after the last hook. A running tool is such a
   child, however little CPU it uses. While a tool has been reported as started
   and not yet as finished, a child started since that tool's hook counts too,
   however long ago other activity moved on. A tool's process starts a moment
   before its hook is stamped, so five seconds of slack are allowed there.

There is deliberately no short timer. Measured over 4,567 past Claude Code turns
on the author's machine, 47% contained a stretch of more than 90 seconds with
nothing written to the transcript, and 15% a stretch of more than 15 minutes.
Those figures include time waiting on prompts and time asleep, so they rule out
short timers without justifying any particular long one. The 30-minute window
is a starting point to be tuned, and it only ever applies together with the
process evidence.

Every turn has a 24-hour ceiling.

### Finding the agent process

The adapter reports the process IDs of its ancestors, with leading shells
removed. Each hook run has its own shell; the agent is the nearest ancestor that
every run shares. After two events agree, the process is confirmed and its exit
closes the session.

Nothing here depends on what the agent's binary is called, so it works for a
native installer that names the binary after its version, for an agent hosted
inside another app, and for wrappers.

A separate scan by binary name still exists. It only lists open agents in the
menu and offers "keep awake while open". It never decides a hold.

The menu takes one snapshot of the hold state and the available processes.
It shows each active conversation and one row per remaining idle process.
Finished turns stay in memory for late events. A completion alone cannot add
a process to the menu. A manual process hold has its own lease so that closing
one of several conversations cannot release it.

## Delivery

A hook must never slow down or fail the agent. The adapter therefore opens no
connection and waits for no reply:

1. Read the payload from stdin.
2. Reduce the event to identifiers, timing and activity metadata.
3. Write one file into `~/Library/Application Support/AgentWake/events/` with a
   temporary name, then rename it into place.
4. Exit 0 with no output.

Hooks are installed with `async: true`, so the agent does not wait even for
that. The app watches the directory and also drains it every two seconds.
Events written while the app is not running are read at the next launch; events
older than six hours are ignored. If nobody is reading, the adapter stops
writing after 2,000 pending files.

### Optional task previews

The saved event schema contains no message text. With **Show task previews** enabled, the running app opens a private FIFO in its runtime directory. The adapter checks the saved opt-in and agent permissions independently. Only the start of a top-level turn with a conversation ID can supply a preview. Claude Code and Codex send `UserPromptSubmit`. Antigravity Desktop and CLI send `PreInvocation` with `invocationNum` set to zero. The adapter takes up to 60 characters of the first nonempty line and sends one nonblocking, atomic write before publishing the event file. A missing reader or a full pipe drops the excerpt without dropping the event.

The filename ties each excerpt to one delivery, even for conversations on the same process. The monitor briefly buffers unmatched frames to allow concurrent file renames. The lease engine keeps a matched preview only on its open turn. Only the live UI asks for previews. Ending the turn, disabling previews or stopping the monitor clears them. Previews play no role in wake decisions or verification.

The CLI still uses a Unix socket to reach the app. That socket serves each
client on its own worker with a deadline and ignores SIGPIPE.

## Closed-Lid Mode

Open-lid assertions alone do not control lid sleep. The optional root helper
changes the system-wide `pmset disablesleep` setting. Reading that setting back
does not prove that a particular Mac will stay awake with the lid closed.

### The helper is the safety authority

The app requests a 90-second lease every 10 seconds during work. Automatic
mode sends `hold`. A desk session starts with `beginDesk` and uses `renewDesk`
with an ephemeral session ID. These separate commands prevent an older helper
from accepting a desk request without its power and deadline checks.

During a lease, the helper performs the following checks.

- writes the previous `disablesleep` value to a root-owned ledger, then sets 1
- restores the previous value when the lease lapses, on `release`, at the time
  limit, or when the battery is at or below the floor while unplugged
- checks the ledger at startup and every five seconds, including after a restart
- refuses desk renewals with a different session ID or an expired lease
- ends a desk session if external power is absent or unknown, records a failed
  restore for retry and keeps the original deadline even after a fresh renewal
- always writes the recorded value on release, even if a prior read matched it,
  and clears the ledger only after a successful write and matching readback
- refuses to start if `disablesleep` is already 1, leaving another tool's
  setting alone
- after a time-limit release, refuses further holds until an explicit `release`,
  which the app sends only when the user turns the mode off or on
- reports the SHA-256 of its executable so the app can check compatibility

The reader uses the `SleepDisabled` Boolean that macOS publishes on
`IOPMrootDomain`. If that is unavailable it requires an explicit 0 or 1 from
`pmset -g live`. The per-power-source profiles in `pmset -g custom` omit this
system-wide setting even when it is enabled. An unknown value blocks a new
hold and leaves a pending restore on disk for retry.

If the app crashes with the lid shut, the lease expires within 90 seconds.
The helper retries unconfirmed restores on subsequent checks.

### The app follows the work

The automatic switch persists across launches. Desk requests keep their set
of eligible conversation IDs in memory. Only hook-driven work in those
conversations can extend the desk request. A process hold or manual timer by
itself cannot. Both modes allow up to two minutes for work to resume, subject
to the original deadline. A pause releases immediately and clears the switch.

Desk requests require the bundled helper build. Automatic mode also accepts
the exact verified helper published in 0.4.1 and 0.4.2. The UI displays a
positive result only after a successful readback of 1, while the lease is
current and the check is at most 30 seconds old. Desk results also require
current external power.

A wrong release with the lid shut cannot be undone until the lid is opened, so
the settle period errs toward staying awake. A wrong hold is bounded by the
helper's limits.

### Cutoffs

| Cutoff | Enforced by | Notes |
|---|---|---|
| Lease not renewed | Helper | Covers the app quitting, crashing or hanging |
| External power lost or unknown | Helper | Desk sessions only |
| Battery at or below floor, unplugged | Helper and app | |
| Time limit | Helper | 12 hours by default, 1 to 24 |
| Critical thermal pressure | App | From `ProcessInfo.thermalState` |
| Temperature above cutoff | App | Only when the sensor's units verify, and only after three readings in a row |

The temperature sensor is advisory. On the Mac this was developed on, none of
its four channels reported a verifiable unit, so its reading is displayed and
never acted on. A missing or failed reading never turns lid mode off.

After a cutoff, the switch turns off and stays off until the user turns it on
again. The limits are checked only while lid mode is in effect, meaning
something is working or the helper is holding. A switch that is on and waiting
is not turned off because the battery ran low during ordinary use.

### Trust without a Developer ID

AgentWake is ad-hoc signed, so the helper cannot check its caller's code
signature. The boundary it enforces instead:

- It runs from `/Library/PrivilegedHelperTools`, root-owned. The copy in the app
  bundle is never executed as root. During install, root copies the bundled
  helper and checks the copy's SHA-256 against the value the app computed.
- Its socket is owned by the installing user with mode 0600, and it checks the
  peer's user ID on every request.
- Its only capability is `disablesleep` 0 or 1, bounded by the lease, the time
  limit and the battery floor.

So any process running as the user can ask for the lid to stay awake, within
those bounds, and nothing more.

Installing the helper is a separate boundary, and a weaker one. The app checks
its own code-signature seal before asking for the password, which catches a
corrupted or casually modified copy. It does not stop a process already running
as the user from replacing and re-signing the app before an install: an ad-hoc
signature names no identity to pin. The administrator prompt is the gate. With a Developer ID this would become an XPC
service that checks the caller's signature, which is what the original design
called for.

## Integrations

The Antigravity app and CLI share a command. The hook adapter uses the
product directory in the supplied path to distinguish them, then checks
the saved connection before publishing an event or preview. Connecting
both writes the shared file once. Disconnecting one preserves the other's
hooks. Desktop alone never changes the CLI status line or T3 profiles.

| Agent | File | How |
|---|---|---|
| Claude Code | `~/.claude/settings.json` | Edited with `OrderedJSON`, which keeps key order and number text |
| Codex | `~/.codex/hooks.json` | Same editor. Deleted on removal if nothing else is in it |
| Antigravity Desktop and CLI | `~/.gemini/config/hooks.json` | Named `AgentWake` group of [native hooks](https://antigravity.google/docs/hooks/). Only marked commands are removed |
| Antigravity CLI | `~/.gemini/antigravity-cli/settings.json` | Adds a silent `statusLine` command if the user has none |
| Antigravity in T3 Code | `~/.t3/userdata/providers/antigravity/<profile>/config/hooks.json` | Same named hooks for existing local ACP profiles |
| Codex, pre-0.4 | `~/.codex/config.toml` | Removal only: the marked block is cut out and the previous `notify` restored |

Startup never installs or repairs agent files. The setup review records each
resolved target and a digest of the input file. The manager validates the
selection before writing and checks each file again before replacement.
Setup persists the current page and selection, never approval to modify a file.

AgentWake owns only handlers whose command carries its owner marker. The command
string is stable across releases, because Codex asks the user to approve a hook
again whenever its definition changes.

Earlier versions wrapped Codex's `notify` program. Another tool doing the same
led to the two wrapping each other repeatedly. AgentWake no longer installs a
`notify` entry. The adapter still accepts being called as one and forwards to
whatever it wraps, because existing chains on users' machines call it.

Claude Code remembers the first hook delivery after installation. For Codex,
older versions also saved completion notifications as successful deliveries.
AgentWake ignores that saved value for Codex and reports the time of the last
work event observed during this run, dated when the hook ran. Session starts
and completions alone leave the `/hooks` guidance visible. A legacy `notify`
can still close a named turn even when it runs under a different host.

Setup additionally verifies a full native turn for each agent. The start and
finish must match the session and turn, arrive through the adapter spool,
and belong to the current installation. A reinstall after a file change resets
this proof. Activity tracks recent endings in memory only.

## Where this departs from the original design

- **No stale timeout after a prompt.** The original ended a turn that showed no
  tool activity. That is the common case for a thinking model.
- **CPU is used**, but only as one of the conditions for the 30-minute backstop.
- **Hooks do not use the control socket.** They use the spool.
- **Process scanning does not decide holds.**
- **The helper uses a Unix socket with a user-ID check**, not XPC with a
  signature check, for the reason above.
- **The temperature sensor does not gate lid mode.**

## Not done

- No detection without hooks. If Codex's hooks are not approved, Codex work is
  not detected; the menu says so and offers "keep awake while open".
- Nothing here has been run on hardware with the lid closed. See
  [testing.md](testing.md#what-the-tests-cannot-show).
