# AgentWake

Close the lid. The agent keeps running.

AgentWake is a macOS menu bar app for long-running Claude Code and Codex work.
It keeps the Mac awake while an agent is working and lets it sleep when the work
is done.

- **Automatic.** It knows a turn is in progress from the agent's own hooks. You
  do not start or stop anything.
- **Scoped to the work.** An agent sitting idle at its prompt does not keep the
  Mac awake. A turn that is thinking, running a tool, or running a subagent does.
- **Lid closed, if you ask.** With Lid-Closed Awake on, the Mac stays awake with
  the lid shut while an agent works, then sleeps about two minutes after it
  finishes.
- **Manual controls.** Keep the Mac awake for a set time, or pause AgentWake
  when you want the Mac to sleep regardless.

## What works today

| | Claude Code | Codex |
|---|---|---|
| Detects work | Hooks | Hooks, once you approve them in Codex with `/hooks` |
| Idle sleep prevented while working | Yes | Yes |
| Lid-Closed Awake | Yes, with the helper installed | Yes, with the helper installed |
| Subagents and background agents | Held until they finish | Held until they finish |
| Waiting on a permission prompt | Held for 15 minutes, then released | Held for 15 minutes, then released |

Other agents are not supported yet.

## How it decides

A turn is a lease. It opens when you submit a prompt and closes only on a real
end signal:

- the agent reports that it stopped, failed or was interrupted
- the agent reports that it is idle at its prompt
- the session ends
- the agent process exits

A lack of events is not an end signal. Models think for minutes without firing a
hook, so AgentWake never ends a turn on a short timer. A turn with no hook
events for 30 minutes is closed only if the agent's process tree has also been
idle and has no tool still running. Every turn has a 24-hour ceiling.

AgentWake identifies the agent process as the ancestor that every hook run
shares, and watches that process for exit. It does not match binary names, so it
works however the agent was installed or wrapped.

The menu counts active conversations separately. Two Codex threads sharing
one process can finish independently. When both finish, the idle process
appears once. **Keep Awake While This Process Is Open** keeps the Mac awake
between turns until the process quits. A shared host can outlive a chat tab.

## Lid-Closed Awake

macOS sleeps when the lid closes, whatever an app asks for. The only supported
way around that is the system-wide `pmset disablesleep` setting, which needs
administrator rights. AgentWake installs a small helper for this, once, with one
administrator prompt.

Lid-Closed Awake is a standing switch. While it is on:

- lid sleep is disabled whenever an agent is working
- lid sleep is restored about two minutes after the last agent stops
- the next turn disables it again

The helper is the safety authority, and it does not trust the app to stay alive:

- It disables lid sleep only while the app renews a 90-second lease. If the app
  quits, crashes or hangs, the helper restores lid sleep by itself.
- It writes the previous setting to a root-owned file before changing anything,
  and checks the file at startup. It writes the saved setting back and keeps
  the file until macOS confirms the change.
- It refuses to hold when the battery is at or below your floor while
  unplugged, and it stops after your time limit (12 hours by default).
- If lid sleep was already disabled by another tool, it leaves that alone.

The app adds two more cutoffs: critical thermal pressure from macOS, and a
temperature reading above your cutoff three times in a row. The temperature
cutoff applies only on Macs where the sensor's units can be verified. Copy
Diagnostic Info in Settings shows whether yours can; where it cannot, the
reading is shown for information and never turns the mode off.

After any cutoff, Lid-Closed Awake stays off until you turn it on again. The
limits are checked only while lid sleep is actually disabled, so leaving the
switch on does not cost you anything while no agent is working.

A closed Mac cannot cool itself well in a bag. For long runs, leave it on a hard
surface and plugged in.

### Restoring lid sleep

If the menu says **Lid sleep is disabled**, AgentWake cannot confirm who
changed the setting. Another app may need it, or a local 0.4.0 build may
have lost its recovery record. AgentWake leaves the setting alone in either
case.

To recover from 0.4.0, open the lid and turn off Lid-Closed Awake. Check that
no other app needs to keep the lid awake. If `pmset -g live` still shows
`SleepDisabled 1`, run `sudo pmset disablesleep 0` in Terminal and check that
it now shows `SleepDisabled 0`. The menu can take a minute to refresh.
Turn Lid-Closed Awake back on to install the updated helper.

### What the helper can and cannot do

AgentWake is not signed with an Apple Developer ID, so the helper cannot verify
its caller by code signature. Instead:

- It runs from a root-owned copy in `/Library/PrivilegedHelperTools`, never from
  the app bundle, so a process running as you cannot replace it.
- It accepts commands only from the user ID recorded when it was installed, over
  a socket only that user can open.
- It does one thing: set `pmset disablesleep` to 1 for a bounded time and put
  the previous value back.

Any process running as you can therefore ask the helper to keep the lid awake,
within the limits above. It cannot ask for anything else.

## Integrations

AgentWake adds hooks to two files and shows you the change before it makes it:

- `~/.claude/settings.json` for Claude Code. Key order and number formatting in
  the rest of the file are preserved.
- `~/.codex/hooks.json` for Codex. AgentWake does not edit `config.toml`, except
  to remove the block that versions before 0.4 wrote there.

The hooks run in the background, open no connection and wait for nothing. Each
one writes a small event file and exits, so a hook cannot slow down or fail the
agent, whether or not AgentWake is running.

Codex skips new hooks until you review them. In Codex, run `/hooks`, approve
the AgentWake entries and start a task. Look for **Last work event** in
AgentWake Settings. After a relaunch, AgentWake waits for fresh evidence of
work. If a task is running and the menu still says **Waiting for work**, check
that the AgentWake hooks are enabled and approved in Codex.

A backup is taken before each change, and the three most recent are kept.
Symlinked config files are followed, not replaced.

## Privacy

Everything stays on your Mac. There is no telemetry and no account.

A hook receives the agent's full payload, including your prompt. The adapter
keeps only these fields and discards the rest before anything is written:

- which agent, and which event
- the session, turn and subagent identifiers
- the process IDs of the hook's ancestors
- a salted hash of the working directory
- how many background tasks were running when a turn ended

Prompts, tool names, tool input and output, file paths, transcript paths and
model names are never stored.

## Install

Download the latest ZIP from
[GitHub Releases](https://github.com/makeavish/AgentWake/releases/latest),
unzip it, and move `AgentWake.app` to `/Applications`.

Releases are ad-hoc signed and not notarized, so macOS blocks the first launch.
Right-click the app and choose Open. Turning on Lid-Closed Awake asks for an
administrator password once, to install the helper.

Uninstall from Settings. It restores lid sleep, removes the hooks and the
helper, and moves the app to Trash. If any step fails, it stops and keeps the
app so you can try again.

## Command line

```sh
agentwake status
agentwake list
agentwake pause 30m
agentwake release now
agentwake closed-lid status|enable|disable
agentwake doctor
```

## Development

```sh
swift build
scripts/test.sh
```

`scripts/test.sh` runs the test suite. See
[docs/architecture.md](docs/architecture.md) for how the parts fit together and
[docs/development.md](docs/development.md) for running a development copy
without touching your real configuration.

## License

MIT
