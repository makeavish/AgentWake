<div align="center">

<img src="docs/assets/icon.png" width="84" alt="" />

<h1>AgentWake</h1>

<p><strong>Keep your Mac awake while Claude Code or Codex works. Let it sleep when the work ends.</strong></p>

<p>A menu bar app for local agent sessions. No account, no telemetry.<br/>
Your display can turn off while your agent keeps going.</p>

<p>
  <a href="https://github.com/makeavish/AgentWake/releases/latest"><strong>Download for Mac</strong></a> ·
  <a href="#first-run"><strong>Get started</strong></a> ·
  <a href="https://github.com/makeavish/AgentWake/issues/new"><strong>Report a bug</strong></a>
</p>

<p>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-46505b" alt="MIT license" /></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-131e28" alt="macOS 13 or later" />
  <a href="https://github.com/makeavish/AgentWake/releases/latest"><img src="https://img.shields.io/github/v/release/makeavish/AgentWake?color=006a88&amp;label=release" alt="Latest release" /></a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/welcome-dark.png" />
  <img src="docs/assets/welcome-light.png" width="636" alt="AgentWake’s welcome window offers a one-minute sample or a shortcut to setup." />
</picture>

</div>

## Walk away from a long task

Ask Claude Code to run your test suite, start a refactor in Codex, and leave the lid open.
AgentWake keeps your Mac awake until **both** tasks finish. You can leave the terminals open.

- **Tell your tasks apart.** Open the moon in the menu bar to see which conversations are still running. Turn on **Settings → General → Show task previews** to see the beginning of your latest message under each task.
- **Catch a question.** When an agent asks for input, AgentWake gives you 15 minutes to respond. Enable local notifications in Settings to see when an agent needs you.
- **Use a timer instead.** Choose **Keep Awake For** without connecting either agent.
- **Take your Mac with you.** Choose **Pause AgentWake → Until I Resume**, then **Check Lid Sleep**. Pausing ends timers and turns off automatic mode. Your agents can keep running until macOS sleeps.

## Install

1. [Download the latest ZIP](https://github.com/makeavish/AgentWake/releases/latest) for Apple silicon and macOS 13 or later.
2. Unzip it, move **AgentWake.app** to **Applications**, then open it. The hooks use the app’s location.
3. The release is ad-hoc signed and hasn’t been notarized by Apple. If macOS blocks it, verify the download and follow [Apple’s instructions for opening an app you trust](https://support.apple.com/guide/mac-help/mh40616/mac).

### First run

Choose **Try a Sample Run** to see the moon change for one minute. It makes a real request to prevent idle sleep with the lid open. You can end it early. It leaves your agent files alone.

We recommend turning on **Open at login** during setup so AgentWake is ready for your first task after you sign in. It’s optional. You can change it later in **Settings → General**.

1. Select Claude Code, Codex, or both. **Review Changes** shows the files and commands before anything is written.
2. Connect your selection. In a new local session, check `/hooks`. In Codex, approve only the AgentWake entries that match the preview.
3. Run a short task in each agent. AgentWake checks for the start and finish of the same turn. **Finish Later** leaves a shortcut in the menu bar.

Already using AgentWake? Your connections and automatic mode preference carry over. Open **Settings → Agents** to check files, verify a connection, or disconnect one agent.

## Working with the lid closed

Keep the lid open for normal use. For a one-time session, plug in your Mac, leave it on a hard surface with airflow and start a task. Choose **Start Desk Session** from the moon menu and set an end time. This covers only the conversations already running.

For ongoing use, enable **Settings → Lid & Safety → Automatic mode**. Both modes need an administrator-approved helper.

Wait for **Lid sleep is off** before closing the lid. The cyan moon confirms the macOS setting. Other hardware and power conditions can still interrupt a task. Unplugging, a safety limit, or the end of work can end the request early.

[Desk sessions, automatic mode and lid sleep recovery](docs/user-guide.md#closed-lid-mode)

## Privacy

The app and its hooks run locally. The adapter receives the full event and saves only identifiers, timing and activity metadata. It leaves out prompts and tool input and output. Recent activity clears when you quit.

**Task previews are off by default.** When enabled, the menu and Activity can show up to 60 characters of your latest message while a turn is open. Anyone viewing your screen can see them. AgentWake keeps previews in memory and drops them when the turn ends, you turn previews off or you quit.

[What’s stored on your Mac](docs/user-guide.md#local-data) · [Helper permissions](docs/user-guide.md#helper-permissions) · [Uninstall](docs/user-guide.md#uninstall)

## Under the hood

AgentWake is a native SwiftUI and AppKit app. Local hooks report work and macOS power assertions prevent idle sleep. The optional helper manages a short, renewable lease on the system lid setting.

```sh
swift build
scripts/test.sh
```

[Development setup](docs/development.md) · [How work is detected](docs/architecture.md) · [Command line](docs/user-guide.md#command-line) · [Changelog](CHANGELOG.md)

## Reporting a problem

[Open an issue](https://github.com/makeavish/AgentWake/issues/new) with your macOS version, agent, and what the moon showed. **Settings → Support → Preview** lets you inspect a report before sharing it. Keep prompts and raw logs private.

Contributions are welcome. Please include a test for changes to sleep or hook behavior.

[MIT license](LICENSE)
