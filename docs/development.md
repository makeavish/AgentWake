# Development

AgentWake is a native macOS menu bar app built with SwiftPM.

## Requirements

- macOS 13 or newer
- Swift 6.0 or newer from Xcode or Command Line Tools

## Run Locally

```sh
./script/build_and_run.sh
```

This builds the app and hook adapter, stages
`dist/AgentWake.app`, and opens it as a real app bundle. Prefer this path for
menu bar, Settings, launch-at-login, and prompt behavior. Direct
`swift run AgentWake` runs the executable without the normal bundle context and
is only useful for narrow smoke/debug work.

The app starts as an accessory menu bar process. Normal sleep protection does
not require admin privileges. Closed-Lid Mode can prompt for administrator
approval because it changes `pmset disablesleep`.

## Check

```sh
swift build
scripts/test.sh
```

`scripts/test.sh` runs both test targets. With only the Command Line Tools
installed, SwiftPM does not always hand the Swift Testing macro plugin to the
compiler and a plain `swift test` fails with "plugin for module 'TestingMacros'
not found"; the script loads the plugin explicitly. With full Xcode selected,
`swift test` works too.

`scripts/validate.sh` is the older readiness harness for the shell tooling under
`scripts/`. It is not part of CI.

## Running a development copy safely

By default a development build uses the same data directory, agent
configuration and helper as an installed AgentWake. To keep it apart:

```sh
AGENTWAKE_APP_SUPPORT_DIR=/tmp/agentwake-dev swift run AgentWake
```

With that variable set, the app, CLI and hook adapter use the given directory,
the app does not install hooks into `~/.claude` or `~/.codex`, and it can run
alongside an installed copy. The development app disconnects from the privileged
helper. Open-lid samples and timers still make real, temporary power requests.

To send it events, run the adapter by hand with the same variable:

```sh
echo '{"hook_event_name":"UserPromptSubmit","session_id":"dev","prompt_id":"t1"}' |
  AGENTWAKE_APP_SUPPORT_DIR=/tmp/agentwake-dev \
  "$(swift build --show-bin-path)/AgentWakeHookAdapter" --mode claude-hook --agent claude-code
```

## Local Data

AgentWake stores local state under `~/Library/Application Support/AgentWake/`:

- `settings.json` contains versioned settings.
- `logs/audit.jsonl` contains bounded local audit events.
- `run/hook-token` is a per-launch adapter token and is removed when the control server stops.
- `cwd-hash-salt` is an app-local salt used to HMAC agent cwd values before they reach the state machine.

Settings covers launch at login, input alerts, connections, closed-lid limits
and support. The menu has timers and pause controls. The automatic preference
and helper recovery record are separate from onboarding state.

Startup leaves agent configuration untouched. Disconnecting an agent records a
suppression. The uninstall sheet can also clear saved settings. Use the
[guide](user-guide.md) for the current setup and recovery steps.

Config exports exclude logs, runtime tokens, helper ownership state, integration status paths, cwd hashes, and hook payloads. Custom executable paths can still reveal local machine details, so exported config should be shared carefully.
