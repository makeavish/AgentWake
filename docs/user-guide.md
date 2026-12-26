# AgentWake user guide

[Get started](../README.md#first-run) · [Closed-Lid Mode](#closed-lid-mode) · [Restore lid sleep](#restore-lid-sleep) · [Local data](#local-data) · [Command line](#command-line)

## Connect a local agent

Open the moon in the menu bar. Choose **Finish Setup** or go to **Settings → Agents**. If you can’t find the moon, open AgentWake again from Applications. **Settings → General → Show Welcome** replays the introduction.

From Welcome, click **Choose Agents**. To skip connecting for now, click **Set Up Later**. You can connect later in **Settings → Agents**.

We recommend turning on **Open at login** so AgentWake is ready when you sign in. It’s off by default and works independently of agent connections. If macOS asks for approval, choose **Review Login Items** and allow AgentWake. You can change this anytime in **Settings → General**.

Each connection adds commands to the agent’s own hook configuration. Review the proposed commands and file locations before you connect.

- Claude Code uses `~/.claude/settings.json`.
- Codex uses `~/.codex/hooks.json`. A migration from a release before 0.4 can also remove AgentWake’s legacy block from `~/.codex/config.toml` and restore the previous `notify` command.
- Antigravity Desktop and Antigravity CLI (`agy`) share the `AgentWake` group in `~/.gemini/config/hooks.json`. Choose each connection separately. The shared command uses the original `antigravity-cli` identifier even when you connect only Desktop. AgentWake ignores the standalone IDE and any product you haven't connected. Disconnecting the last Antigravity connection removes the shared hooks.
- T3 Code runs Antigravity with separate profiles. AgentWake includes each existing local profile’s `~/.t3/userdata/providers/antigravity/<profile>/config/hooks.json` in the preview. Start a local Antigravity thread in T3 to create the profile. If you add a profile after connecting, use **Settings → Agents → Check Files → Review Repair…** and review the new path.
- In `~/.gemini/antigravity-cli/settings.json`, AgentWake adds a silent status command alongside the built-in display. If you already use a custom status line, AgentWake leaves it alone. In that case some permission prompts may look like work, and pressing Esc may leave a request active. Exit the local CLI process or use `scripts/agentwake release now` to release all current requests.
- If AgentWake receives an absolute `CLAUDE_CONFIG_DIR` or `CODEX_HOME` in its environment, it uses that directory instead. An app opened from Finder may have a different environment from your shell. Check the paths in the preview. AgentWake remembers the approved location across launches. To switch directories, disconnect first, then connect again from the new environment.

The editor follows symlinks and preserves unrelated hooks. Before changing an existing nonempty file it saves a backup next to the target, keeping the last three. If the file or its target changes after the preview, review the new version. Closing setup saves your place and choices. It never saves permission to write a file later.

### Verify the connection

In Claude Code or Codex, start a fresh local session. Open `/hooks` and compare the installed command with the one in AgentWake. In Codex, approve the matching entries, including `UserPromptSubmit` and `Stop`. Ask the agent a short question and wait for the reply to finish.

In **Antigravity Desktop**, select **This Computer** and start a new conversation. Ask a short question and let the answer finish. Leaving the window open should let your Mac sleep. Local tasks count separately even when they share a worker. AgentWake checks the active conversation’s local run status to detect cancellation. If that status is unavailable, a cancelled task can take longer to release. Some tool approval prompts can look like ongoing work. Tested with Antigravity 2.43.1.

In Antigravity CLI, look under `PreInvocation`, `PreToolUse`, `PostToolUse` and `Stop`. Use a local session for the check. An interrupted reply or a reply with work still running in the background won’t verify the connection. Tested with `agy` 1.6.4.

In T3 Code, send a new prompt to the connected Antigravity provider and let it finish. The provider can stay open while idle. During a task, AgentWake checks its local run status to detect approvals and cancellations. If that status is unavailable, cancellation can take longer to release. Use `scripts/agentwake release now` to end current requests.

AgentWake looks for both events from the same turn after installation. A session launch or a completion message alone can’t verify a connection. During first setup, **Finish Later** leaves the check in the menu. Choose **Don’t Remind Me** to keep the connection and leave the check in Settings only. If the check stalls, use **Settings → Agents → Check Files**. Codex can withdraw hook approvals between launches. AgentWake shows **Waiting for work** until a work event arrives in this run, even if a previous check succeeded. Settings shows the time of the last work event. A completion notification alone won’t update it.

Turn off monitoring for an agent to ignore its events while leaving its commands installed. **Disconnect** removes its AgentWake hooks. A future launch won’t silently reinstall them.

## What keeps the Mac awake

With the lid open, AgentWake asks macOS to prevent idle system sleep. The display may turn off. A turn stays open while the agent thinks, uses a tool or runs a subagent. Completion, failure, interruption, an idle signal or process exit can end a turn. If the agent reports that it needs your input, its request lasts up to 15 minutes while it waits. Other ongoing work can still keep the Mac awake.

Two conversations in one process count separately. **Keep Awake For** also lets you keep a detected process awake between turns. Closing a chat tab may leave its host process running. A manual timer by itself never starts Closed-Lid Mode.

For one working agent the menu names the agent directly, for example **Awake for Codex**. With several tasks open, each gets its own row. Open **Show Activity** for current work or **Show Last Run** for recent endings since launch. The last 20 endings are kept in memory. See [how the engine handles quiet or abandoned turns](architecture.md).

Hover over a menu command for a short explanation. In **Last run**, choose **Show Activity** to return to live tasks.

### Tell conversations apart

Enable **Settings → General → Show task previews** to see the start of your latest message under each active conversation. The menu shows one line. **Show Activity** has room for the full excerpt, up to 60 characters from the first nonempty line. People viewing a shared screen can see it too.

Previews start with your next message in a connected agent. AgentWake never reads transcripts to fill in a missing message. If the agent only reports tool activity or a running process, you’ll still see its status.

## Closed-Lid Mode

For one session, plug in your Mac, leave it on a hard surface with airflow and start a task in a connected agent. With automatic mode off, choose **Start Desk Session** from the moon menu. If the command is missing, open **Settings → Lid & Safety** to see what’s needed.

<p align="center">
  <img src="assets/desk-session.png" width="430" alt="The Desk Session window shows a 90-minute request for two active Codex tasks. Keep the lid open until the check succeeds." />
</p>

Choose a duration, then select **Start Desk Session**. If prompted, review and install the helper first. Installing the helper leaves lid sleep unchanged. Wait for **Lid sleep is off** before closing the lid.

- A desk session follows the conversations active when you requested it. Starting unrelated work won’t extend it. The helper ends the request on loss of external power, even if the app stops responding.
- For ongoing use, **Settings → Lid & Safety → Automatic mode** follows agent work across sessions and restarts. It can work on battery down to your chosen floor. Turn off automatic mode to request a single desk session.
- Both modes normally allow about two minutes after work ends for the next turn to start. The approved deadline and safety limits still apply. **End Closed-Lid Mode** asks for restoration immediately.
- In **Pause AgentWake**, pick a duration or **Until I Resume**. Pausing ends both kinds of closed-lid request and stops timers. When a pause ends, monitoring resumes with the lid open. Turn automatic mode back on separately if you want it.

The check confirms a system setting. It can’t predict physical sleep, power loss or the behavior of an external display. Before travelling, choose **Pause AgentWake → Until I Resume**, then **Check Lid Sleep**. Lid & Safety shows the latest reading and whether AgentWake released its requests. Check that your Mac actually sleeps.

### Limits and upgrades

The helper renews a 90-second lease at the app’s request. If the app exits unexpectedly, the helper checks for expiry every five seconds and retries an unconfirmed restore. It enforces the time limit (12 hours by default) and battery floor (15% by default). The app can end the request under critical thermal pressure or after three consecutive hot readings with verified sensor units. Some Macs don’t provide those units.

The helper distributed with 0.4.1 and 0.4.2 can continue automatic mode. A desk session requires the new helper because it enforces external power and a fixed deadline independently. End any current hold before updating the helper in **Lid & Safety**. macOS asks for administrator approval.

### Restore lid sleep

Open the lid, choose **End Closed-Lid Mode**, then open **Settings → Lid & Safety → Check Lid Sleep**. If the app can’t confirm restoration, keep the lid open and choose **Retry Restoring Lid Sleep** in the moon menu. A failed renewal triggers an immediate restore attempt. If the helper repeatedly fails to save a request, end the mode and check **Lid & Safety** for an update. AgentWake retains its recovery record until it confirms the change. If another tool disabled lid sleep, or no ownership record remains, AgentWake leaves the setting alone.

For a Mac affected by the old 0.4.0 recovery bug, first check that no other app needs the setting. Run `pmset -g live`. If `SleepDisabled 1` remains after turning off Closed-Lid Mode and you know the setting should be off, run `sudo pmset disablesleep 0`. This changes the system setting for the entire Mac. Run `pmset -g live` again to check. A missing row is inconclusive.

### Helper permissions

Ordinary use with the lid open needs no helper. The optional helper runs as a root-owned service from `/Library/PrivilegedHelperTools`. Its Unix socket checks the installing user’s ID. Any program running as that user can request a bounded change to `pmset disablesleep`. The ad-hoc signature cannot identify a trusted caller. See [the permission model](architecture.md#trust-without-a-developer-id).

## Local data

AgentWake sends no telemetry. A hook receives the agent’s full event. Saved events omit the prompt, tool input and output, model name and transcript path.

- Task previews are optional and off by default. They pass straight to the running app in memory and disappear when the turn ends, you turn previews off or you quit. They stay out of Last Run, notifications, logs, CLI output and support reports. Importing settings preserves this Mac’s choice.
- Events can include the agent, host, event type and time, session, turn, subagent, tool and process identifiers, ancestor process start times, task counts and a salted working-directory hash.
- `~/Library/Application Support/AgentWake/` holds preferences, connection paths and timestamps, a local salt, a bounded audit log, runtime state and pending events. Hooks can queue events while AgentWake is closed. On launch it ignores events older than six hours. The adapter stops writing at 2,000 pending files.
- Hook configuration backups can contain the rest of your agent settings. Treat them as private. A local log may include paths and errors.
- Input alerts are optional. They name the agent without including a prompt. The report in **Settings → Support** omits raw errors, paths and session identifiers. Preview it before copying.

## Command line

The [source checkout](development.md) includes a wrapper that runs the Swift command-line client. With the app running, use it from the repository root.

```sh
scripts/agentwake status
scripts/agentwake list
scripts/agentwake integrations status
scripts/agentwake closed-lid status
scripts/agentwake helper status
scripts/agentwake doctor
```

`scripts/agentwake pause 30m` pauses protection. `scripts/agentwake release now` ends current requests. `scripts/agentwake closed-lid enable` turns on automatic mode and can prompt for administrator approval. `scripts/agentwake closed-lid disable` ends the mode.

## Uninstall

In **Settings → Support**, choose **Uninstall**. You can also remove saved settings. AgentWake first tries to restore lid sleep, then removes its hooks and helper, disables launch at login, and moves the app to Trash. If a step fails, the app stays in place so you can fix the problem and retry.
