# Changelog

## v0.7.1 - 2026-12-26

- Keep the Mac awake when Antigravity Desktop resumes an interrupted task before its local status catches up. Cancelling a prompt before the first response still releases the request.

## v0.7.0 - 2026-12-26

- Connect **Antigravity Desktop** in **Settings → Agents**. AgentWake follows local work, questions and cancellations while the app stays open. Desktop and the CLI share one set of hooks. Connect, pause or disconnect each independently.

## v0.6.1 - 2026-12-26

- Detect Antigravity tasks in local T3 Code profiles. AgentWake follows approval prompts and cancellations even when the agent process stays open. If you already connected Antigravity CLI, use **Settings → Agents → Check Files → Review Repair…** to add T3’s hooks.

## v0.6.0 - 2026-12-26

- Connect Antigravity CLI (`agy`) from setup or **Settings → Agents**. Track local turns, background work and questions. AgentWake leaves custom status lines in place, which can limit detection of Esc and approval prompts.

## v0.5.2 - 2026-12-17

- See the start of your latest message under each active conversation in the menu and Activity. Enable **Show task previews** in General settings. Previews stay in memory and are off by default.
- Remove Step Away from the menu, Activity and Settings. Start Desk Session appears for current agent work when plugged in with automatic mode off. Pause AgentWake and End Closed-Lid Mode stay in the menu.
- Fix a race where a late Codex model response could keep the Mac awake after its turn ended.
- Check Lid Sleep opens the latest reading in Lid & Safety when paused or when a check is needed. Failed restores have a direct retry.
- Go straight from Welcome to choosing agents. The sample run and manual setup page are gone. **Keep Awake For** still offers timers in the menu.
- Choose **Open at login** during setup to start AgentWake in the menu bar when you sign in. Existing login preferences stay the same.
- Hover over menu commands for help.
- Switch between Activity and Last Run with standard Mac buttons. Opening the window with the mouse leaves the buttons unselected.

## v0.5.1 - 2026-12-17

- Fix a Swift 6.3.3 compiler crash when building the Open at login switch
  with Xcode 26.6. The switch, login preference and lid helper are unchanged.

## v0.5.0 - 2026-12-17

- Try a one-minute sample before connecting anything. First launch leaves
  agent files alone. Review commands, choose agents individually, and finish
  setup later from the menu bar.
- Verify each connection with a complete task. Keep existing connections on
  upgrade. Check, pause, repair or disconnect either agent in Settings.
- Keep the Codex work signal from 0.4.2. Settings shows the last work
  time, and the menu points to `/hooks` if only completions arrive.
- See active work, time left for a reply and recent endings in a redesigned
  menu and Activity window. Local input alerts are optional and off by default.
- See a single working agent in the menu heading. All pause durations
  are under Pause AgentWake. Settings keeps the standard Mac title bar
  and fits the selected pane.
- Use Step Away for a plugged-in desk session with a fixed end time. The
  helper checks external power independently. The cyan moon appears only
  after a fresh, successful check of the system setting.
- Pausing ends timers and Closed-Lid Mode. Resuming or reaching the end of
  a timed pause leaves automatic mode off until you turn it back on.
- The 0.4.1 and 0.4.2 helper remains compatible with automatic mode. A
  desk session requires the new helper and administrator approval. Open
  Settings → Lid & Safety to review it.
- If the helper can’t save a renewal, AgentWake requests restoration
  immediately and checks the result, including with a 0.4.2 helper.
- Preview a report without private paths or session IDs in Settings → Support.

## v0.4.2 - 2026-12-17

- Codex setup now explains how to approve AgentWake in `/hooks`. The menu
  points there while waiting for work. Settings and diagnostics show the time
  of the last work event. A completion notice or a saved status from 0.4.1
  can no longer make an unverified integration look healthy.
- Active conversations count separately, even when they share a process.
  The menu counts each idle process once and leaves finished conversations
  out of the list. A manual hold lasts until that process quits.
- The macOS download keeps the verified 0.4.1 lid helper. If you already
  installed that helper, this update requires no new administrator approval.

## v0.4.1 - 2026-12-17

A rewrite of how AgentWake detects work and how Lid-Closed Awake stays safe.
See [docs/architecture.md](docs/architecture.md).

Detection:

- A turn now ends only on a real end signal: the agent stops, fails, is
  interrupted or goes idle, the session ends, or the agent process exits. The
  90-second and 30-minute timers that released the Mac mid-turn are gone.
- Holds are tracked per session and turn, so finishing one Codex thread no
  longer releases another in the same process.
- A late tool event can no longer bring back a hold after `Stop`. Work that
  really continues after a `Stop`, as with `/goal` or another tool's Stop hook,
  is held.
- The agent process is found from the hook's ancestors and watched for exit,
  instead of by matching binary names. This fixes Claude Code from the native
  installer and Codex hosted inside ChatGPT.app.
- Subagents, background agents and permission prompts are tracked. A turn
  waiting on you holds for 15 minutes.
- "Keep awake while open" is back in the menu for sessions that are open but
  not working.

Hooks and config files:

- Hooks run in the background, write one small file and exit. They no longer
  open a socket, so a hook cannot stall the agent or crash AgentWake.
- Codex hooks are installed in `~/.codex/hooks.json`. AgentWake no longer edits
  `config.toml`, apart from removing the block older versions wrote, and no
  longer wraps `notify`.
- Editing `~/.claude/settings.json` keeps your key order and number formatting.
- Symlinked config files are followed. Three backups are kept instead of one
  per write.
- An integration shows as working only once an event has arrived. For Codex,
  that means after you approve the hooks with `/hooks`.

Lid-Closed Awake:

- The helper always writes the saved sleep setting back and verifies it before
  deleting the recovery record. A missing reading no longer counts as zero.
  This fixes a lease expiry that could leave sleep disabled across a reboot.
- If sleep is disabled without a recovery record, AgentWake leaves the setting
  alone and reports that it cannot confirm who changed it.
- An already enabled switch checks for a helper update before the next hold.
- It is now a standing switch: lid sleep is disabled while an agent works,
  restored two minutes after, and disabled again for the next turn. You can
  turn it on before starting work.
- The helper holds a 90-second lease and restores lid sleep by itself if the
  app stops renewing, including after a crash. It records the previous setting
  before changing it and restores from that record at startup.
- The helper runs from a root-owned copy instead of from the app bundle, and
  accepts commands only from the user who installed it.
- New time limit, 12 hours by default.
- Critical thermal pressure turns it off again. The temperature sensor is now
  advisory unless its units can be verified, and one failed reading no longer
  turns the mode off.
- A battery cutoff no longer suppresses normal sleep protection afterwards.

Other:

- Uninstall stops at the first step that fails and keeps the app.
- The menu shows when macOS refused the request to stay awake.
- A pause from the command line can be resumed from the menu, and
  `release now` also ends a manual hold.
- Only one copy of the app runs per user.

If you use a local 0.4.0 build, turn off Lid-Closed Awake before upgrading so
the old helper can finish its hold. Turn it back on to install the new helper.
If the old build lost its recovery record, see
[Restoring lid sleep](README.md#restoring-lid-sleep).

Upgrading from 0.3: Codex will ask you to approve the hooks again. The old
helper is removed the first time the new version starts or you turn on
Lid-Closed Awake, which asks for your password once. If 0.3 quit unexpectedly
while its closed-lid mode was on and left lid sleep disabled, the new version
asks for your password at launch to turn lid sleep back on.

## v0.3.0 - 2026-06-02

- Handles Claude Code `PostToolUseFailure` and `StopFailure` hooks so failed
  tool calls and API-error turn endings do not leave stale wake holds behind.
- Expires stale Claude Code tool activity after a conservative timeout, leaving
  the still-open VS Code extension process visible only as detected.

## v0.2.8 - 2026-05-31

- Makes Lid-Closed Awake session-scoped: it can only be turned on while
  AgentWake is already keeping the Mac awake, and AgentWake restores normal
  sleep when that protection ends.
- Bundles an installed privileged helper for Lid-Closed Awake so automatic
  restore does not re-prompt for an administrator password after approval.

## v0.2.7 - 2026-05-20

- Prevents startup/resume-only Claude Code and Codex sessions from keeping the
  Mac awake without real turn or tool activity.
- Expires stale turn-start holds when no later tool or completion hook arrives,
  leaving the still-open agent process visible only as detected.

## v0.2.6 - 2026-05-20

- Shows the AgentWake app version and build number in Settings.

## v0.2.5 - 2026-05-19

- Aligns Claude Code and Codex CLI completion behavior so `Stop` releases the
  protected turn immediately for both agents.
- Allows a later Claude Code prompt in the same native session to start a fresh
  AgentWake turn, while `SessionEnd` remains terminal.
- Reduces the default fallback release window to 1 minute and migrates the
  legacy 15-minute default.
- Wires Lid-Closed Awake safety to a direct IOReport temperature provider for
  cutoff preflight/release when samples are usable, with fail-closed handling for
  untrusted provider output.

## v0.2.4 - 2026-05-19

- Fixes the Settings window so long content scrolls inside the window instead
  of extending off-screen.
- Keeps the Settings window within the visible screen area on smaller displays.

## v0.2.3 - 2026-05-19

- Replaces the visible detected-session manual protection control with a
  duration-based Keep Mac Active control.
- Adds manual Mac-active choices for 30 minutes, 1 hour, 4 hours, and
  indefinitely, plus an explicit stop action.
- Fixes Lid-Closed Awake status on Macs where `pmset -g live` reports
  `SleepDisabled=1` but `pmset -g custom` omits `disablesleep`.

## v0.2.2 - 2026-05-18

Settings and safety polish release:

- Adds configurable Lid-Closed Awake safety thresholds in Settings.
- Enforces release-only battery floor and direct temperature cutoffs while
  Lid-Closed Awake is active.
- Replaces the Settings pause dropdown with an explicit duration sheet.
- Fixes safety controls so they are clickable and use one-step increments.
- Clarifies launch-at-login status copy and hides misleading off-state text.
- Makes uninstall remove hooks, restore AgentWake-owned Lid-Closed Awake state,
  move the app bundle to Trash, and quit.
- Aligns local build bundle versions with the latest release tag for better
  diagnostics.

## v0.2.1 - 2026-05-17

Menu bar and first-run UX polish release:

- Replaces the static menu bar wordmark with glanceable state icons.
- Keeps menu actions enabled in the menu bar app.
- Uses adaptive menu bar icon tint so the icon remains visible across menu bar
  appearances.
- Clarifies session copy, including detected sessions that can also be kept
  awake.
- Adds first-run onboarding, integration details, per-agent enable toggles, and
  pause/resume controls.
- Explains Lid-Closed Awake administrator permission before macOS asks for it.
- Shows Lid-Closed Awake safety warnings while battery and thermal cutoffs are
  still pending.
- Keeps onboarding and permission prompts frontmost when other apps are active.

## v0.2.0 - 2026-05-15

Session and UX polish release:

- Adds concise menu/settings copy: `found`, `keeping awake`, `Keep Awake`,
  and `Stop Keeping Awake`.
- Detects the primary Codex Desktop app-server after AgentWake starts, while
  still treating it as found-only until trusted activity or manual action.
- Reuses Codex process-backed sessions across new turn IDs to avoid duplicate
  session rows.
- Releases Codex protection on `Stop`/completion, and expires stale
  `PostToolUse` holds when Codex does not send a completion hook.
- Adds `Stop Keeping Awake` to release current sleep protection from the menu.
- Hides installed integration rows from the short menu and shows repair only
  when an integration needs attention.
- Refreshes the Settings window while it is visible.
- Removes success popups for routine menu/settings actions.

## v0.1.0 - 2026-05-15

First public release scope:

- Keeps the Mac awake through validated normal sleep-prevention paths while
  Claude Code or Codex CLI sessions are active.
- Can manually protect already-running detected sessions until those processes
  exit.
- Shows current hold state from the menu bar app and CLI.
- Installs and reports first-class Claude Code and Codex CLI integrations where
  their local configuration surfaces are available.
- Releases sleep prevention when watched agent sessions finish, expire their
  grace window, or the user pauses/releases AgentWake.
- Includes local-only logs and status surfaces for integration setup, helper
  fallback outcomes, and release decisions.

Closed-Lid Mode status:

- Closed-Lid Mode can be enabled or disabled for local testing with macOS
  administrator approval.
- The implementation toggles `pmset disablesleep`, records the prior value, and
  restores that value when disabled.
- In this first release, live temperature-provider cutoff automation was
  deferred; users should treat this as an explicit local/admin-approved mode.
- The CLI accepts the product-facing `agentwake closed-lid status|enable|disable`
  path.

Release notes:

- No Apple Developer Program membership is required for the v1 normal
  sleep-prevention scope.
- Normal runtime/use does not require admin privileges.
- The product rename uses fresh AgentWake local state under
  `~/Library/Application Support/AgentWake/`; pre-release state is not migrated,
  and integration patchers only manage current AgentWake-owned hooks.
- Any future Closed-Lid Mode helper/admin approval flow is outside this release
  and is tracked separately in the post-v1 readiness issue.
