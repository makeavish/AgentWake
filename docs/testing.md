# Testing

Run the tests with:

```sh
scripts/test.sh
```

CI runs `swift build`, `scripts/test.sh` and a syntax check of the shell scripts.

## Unit tests

`Tests/AgentWakeCoreTests`:

- `LeaseEngineTests`: when a turn holds and when it lets go. Covers silence not
  ending a turn, one session's stop not releasing another, late and repeated
  events, a turn already running at launch, waiting on the user, background
  agents, subagents, and finding the agent process without its name.
- `EventPipelineTests`: the spool, the monitor, process exit, CPU evidence, and
  the kernel exit watcher against a real process.
- `LidModeTests`: the helper's lease, ledger, limits and refusals; the helper's
  socket against a real client, including silent and vanishing clients; the
  standing lid switch; the safety rules; and uninstall stopping on failure.
- `MenuBarModelTests`: what the menu shows in each state.
- `OrderedJSONTests`: editing a JSON file without disturbing the rest of it.
- `AssertionManagerTests`, `ControlServerTests`: power assertions and the CLI's
  control channel.

## Contract tests

`Tests/AgentWakeContractTests/IntegrationContractTests` covers what AgentWake
promises to the agents and to the user's files:

- The adapter reduces Claude Code, Codex, Antigravity Desktop and Antigravity CLI payloads to activity metadata.
- The built adapter binary, run as an agent would run it, carries a turn from
  hook to hold and back, prints nothing and always exits 0.
- A forwarded Codex `notify` program survives the adapter exiting.
- Installing into `settings.json` keeps the user's keys, order and numbers, is
  idempotent, and is undone exactly by removal.
- Installing into Codex `hooks.json` produces a stable command.
- A saved Codex delivery and legacy completion notifications leave the
  integration waiting until a work event arrives.
- Five finished conversations and three open processes yield three idle rows.
  Two active conversations in one process hold independently. A manual
  process hold survives the end of either conversation.
- Removing the pre-0.4 block from `config.toml` restores the previous `notify`,
  never defines it twice, and leaves the rest of the file byte for byte.
- Writes follow symlinks, keep permissions, and keep three backups.

## Onboarding and desk sessions

The setup tests use temporary agent directories. They cover unchanged
upgrades, selection, preview invalidation, symlink changes and backups.
The adapter contract runs each agent’s reviewed commands against temporary files and
checks that verification survives a settings reload. A start alone, a stop
from another turn and a legacy completion are insufficient.

For Antigravity Desktop, connect Desktop alone and start a local task on
**This Computer**. Check the test app's PID in `pmset -g assertions` while
the task runs. Cancel a running tool and keep Desktop open. Check that
AgentWake releases the hold, then sees a new prompt in the same conversation.
Leave a question waiting in one conversation while a second finishes.
Answer the question and confirm the last hold releases. With both connections
enabled, disconnect one and verify the other still works.

For a live Antigravity CLI check, use the same isolated
`AGENTWAKE_APP_SUPPORT_DIR` for the app and CLI. Follow
`realAdapterVerifiesOnlyTheConnectedAgent` in the contract tests to connect
`.antigravityCLI` with temporary install locations. The adapter ignores
events until the isolated settings record `antigravity-cli` as installed.
Copy the reviewed hooks into a disposable workspace’s `.agents/hooks.json`
and pass the reviewed CLI settings to `agy --no-server --sandbox --settings <file>`.
Check the test app’s PID in `pmset -g assertions` during generation, after Esc,
on an immediate follow-up and during a background command. A terminal at its prompt should
release the assertion once the last task ends. Repeat with `agy -p` and with
two overlapping conversations.

For T3 Code, start a local Antigravity thread before reviewing the connection.
Confirm that the profile hook file appears in the review. Send a new prompt
through T3 and check the app’s assertion by PID. Cancel a reply, deny a tool
and approve another. With the same ACP process still open, check that the
last hold releases and that a follow-up turn starts a new one. Disconnect
and check that unrelated profile hooks remain.

The desk tests use a simulated power backend and clock with the real helper
protocol. They cover no power reading, loss of power, a failed restore across a
helper restart, stale leases, fixed deadlines, mismatched IDs, manual timers,
unrelated sessions and timed pause. The application smoke test uses an
isolated directory with a disconnected helper.

## What the tests cannot show

These need a real Mac and, for some, an administrator password.

For 0.4.2, Codex CLI 0.178.0 running under T3 Code delivered live tool events
after approval. A separate run with isolated app data exercised the packaged
adapter with two overlapping turns, a legacy notification and a relaunch.

Other checks still require a hardware test.

- Installing, updating and removing the helper through the administrator prompt.
- The helper daemon under launchd: startup recovery, SIGTERM, and the socket's
  ownership when running as root.
- Whether clearing `pmset disablesleep` with the lid already shut puts the Mac
  to sleep without further action.
- Lid-closed behaviour across sleep, wake and reboot.
- The temperature cutoff on a Mac whose sensor units verify.

The sections below describe the shell harnesses under `scripts/`, written before v0.4. They are kept for reference and are not part of CI.

## Integration Checks

The V1 integration layer has both portable checks and contract fixtures:

- `HookAdapterMapper` reduces Claude Code hook stdin and Codex `notify` payloads to AgentWake's minimal event schema.
- Adapter output is host-safe and empty on success/no-op, including when AgentWake is not running.
- Claude Code patching preserves existing hook groups, adds only owned command handlers, and removes only handlers containing AgentWake's owner marker.
- Codex patching owns native hook groups for `SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, and `Stop`, keeps the top-level `notify` fallback, forwards a previous notify command through the adapter, preserves unrelated TOML and user hooks, and restores the previous notify line on removal.
- Native Codex hook stdin is reduced to AgentWake's minimal event schema without prompt text, raw cwd, transcript paths, tool input, tool output, or assistant text. See [codex-native-hooks.md](codex-native-hooks.md) for confidence transitions.
- Integration removal persists per-agent `doNotAutoInstall` suppression and writes a local audit event.

## Local App Launch

Launch the SwiftPM AppKit app as a real `.app` bundle for manual UI checks:

```sh
./script/build_and_run.sh --verify
```

The script builds `AgentWake`, stages `dist/AgentWake.app`, launches it with
`open -n`, and verifies the app process exists. Use this path for menu bar and
settings-window validation. Direct `swift run AgentWake` launches the raw
executable and is reserved for smoke tests such as:

```sh
swift run AgentWake --smoke-test
```

For repeatable local evidence that the staged app exposes a menu bar item to
macOS Accessibility, run:

```sh
scripts/app-ui-smoke.sh \
  --output-dir .build/app-ui-smoke/local-$(date -u +%Y%m%dT%H%M%SZ)
```

The smoke opens the staged app bundle, verifies the CLI can reach it, captures
the `AgentWake` status item and menu copy from the accessibility tree, presses
the `Settings…` menu item, and verifies that CoreGraphics reports an onscreen
`AgentWake Settings` window for the staged app process. This is still a local UI
smoke, not a substitute for a human visual pass on the target display
configuration.

For Settings changes, pair the smoke with a human click-through of the affected
controls. Recent regressions in popup-style controls were visible only through
manual interaction, so duration sheets, steppers, and launch-at-login copy
should be clicked after automated smoke passes.

For repeatable local evidence that the packaged app launches from a clean
install copy, run:

```sh
scripts/app-clean-install-smoke.sh \
  --output-dir .build/app-clean-install-smoke/local-$(date -u +%Y%m%dT%H%M%SZ)
```

The clean-install smoke builds an isolated app bundle, copies it into an
`Applications/AgentWake.app` path under the evidence directory, launches that
copy, verifies the exact installed-copy process, verifies the CLI can reach it,
and captures the `AgentWake` menu bar item from the accessibility tree. This is
not a Homebrew cask, package installer, upgrade, uninstall, Gatekeeper,
notarization, or helper-registration lifecycle proof.

For repeatable local evidence of app quit/relaunch, SIGTERM/relaunch, and
crash/relaunch behavior, run:

```sh
scripts/app-lifecycle-smoke.sh \
  --output-dir .build/app-lifecycle-smoke/local-$(date -u +%Y%m%dT%H%M%SZ)
```

The lifecycle smoke targets only the staged `dist/AgentWake.app` process for
this repository. It verifies CLI reachability while running, verifies CLI
not-running behavior after AppleEvent quit, SIGTERM, and a force-kill, and
verifies the staged app can relaunch after each path. The AppleEvent quit leg
requires the staged app to be the only `AgentWake` process before sending the
quit event. It does not reboot the machine or exercise Closed-Lid Mode while armed.

## Packaging Consent Audit

Run the packaging consent audit before treating package/cask semantics as
ready:

```sh
scripts/packaging-consent-audit.sh \
  --output-dir .build/packaging-consent-audit/local-$(date -u +%Y%m%dT%H%M%SZ) \
  --stage-app
```

The audit is static and non-privileged. With `--stage-app`, it builds and stages
an isolated app bundle under the audit output directory without opening or
stopping AgentWake. It captures the bundle layout and `Info.plist`, scans
production app/build sources for privileged helper activation calls, and scans
known release workflow/package/cask files for install hooks. It does not install
a cask or package, register a helper, call `SMAppService`, open the app, or
mutate launchd state. A `result=pass` means the audited app bundle and known
release files have no detected install-time or launch-time privileged helper
activation path. Future builds that add helper LaunchDaemon assets, cask files,
package scripts, or new release automation paths still need real
install/upgrade/uninstall evidence before #120 can promote the final packaging
row.

## Coverage Status

- `automated`: covered by the current portable checks or SwiftPM tests.
- `fixtureSlot`: the contract-test slot exists now; behavior-level fixtures land with the feature.
- `pendingImplementation`: the required row is registered and should become executable as the owning implementation issue lands.
- `manualChecklist`: the row is intentionally gated on hardware validation.

## Power Snapshot Harness

Use the non-destructive snapshot harness before and after power-management experiments:

```sh
scripts/pmset-snapshot.sh
```

The harness captures `pmset` and power-state diagnostics without changing power settings. It must not be used as proof that AgentWake blocks clamshell sleep; it only records state for validation artifacts.

Use the normal assertion validation harness to capture `before`, `during`, and `after` snapshots around a temporary non-privileged IOPM hold:

```sh
scripts/normal-assertion-validation.sh
```

Use the timed idle harness for AC/battery idle behavior runs under the current machine power profile:

```sh
bash scripts/timed-idle-validation.sh
```

Use the timed idle preflight helper before a clean run to avoid spending a full hold window when the machine is not clean right now:

```sh
scripts/timed-idle-preflight.sh
```

Preflight is only a readiness check. It does not create validation evidence.
When it finds non-AgentWake blockers, it prints cleanup hints for common
assertions such as WindowServer `UserIsActive`, powerd display-on,
sharingd/Handoff, Slack/WebRTC, coreaudiod audio activity, and Codex/Electron.
#5 closed by explicit owner sign-off on the documented non-conclusive lifecycle
evidence.

See [power-validation.md](power-validation.md) for the current normal assertion policy, disk/display assertion status, timed-idle caveats, and hardware result matrix.

## Closed-Lid Mode Primitive Harness

Use the Closed-Lid Mode primitive harness for historical #7/#29 evidence and for
final app E2E carry-forward evidence in
[#120](https://github.com/makeavish/AgentWake/issues/120):

```sh
sudo scripts/closed-lid-primitive-validation.sh \
  --output-dir .build/power-validation/bag-mode-matrix/apple-silicon-battery-internal \
  --case-id apple-silicon-battery-internal \
  --apply \
  --i-understand-this-changes-power-settings
```

The default run is baseline-only and non-mutating. Mutating lid-close or reboot-held runs require root and explicit acknowledgement; attach or summarize the evidence directory and filled `manual-result.md` in final app E2E issue #120. For reboot-held evidence, add `--reboot-held`, follow `ROLLBACK_REQUIRED.txt`, capture `post-reboot/`, roll back, and capture `after-rollback/`.

Record every supported row or explicit N/A/deferred reason in a tab-separated manifest:

```tsv
caseId	status	evidenceDir	naReason
apple-silicon-battery-internal	evidence	apple-silicon-battery-internal	evidence attached
macos-13-intel	deferred		No Intel test host in scope for this run
external-display	n/a		No external display physically available
```

Use the matrix scaffold when starting a new local matrix package:

```sh
scripts/closed-lid-primitive-matrix-scaffold.sh \
  --output-dir .build/power-validation/bag-mode-matrix-$(date -u +%Y%m%dT%H%M%SZ)
```

The scaffold intentionally contains `TODO` manifest rows and should fail the
verifier until the rows are replaced with evidence, concrete N/A reasons, or
concrete deferrals.

To record whether external-display Closed-Lid Mode rows are physically available on the
current machine:

```sh
scripts/display-topology-proof.sh \
  --output-dir .build/display-topology-proof/local-$(date -u +%Y%m%dT%H%M%SZ)
```

The artifact writes `validation-config.txt`, `display-topology.tsv`,
`external-display-manifest.tsv`, and `summary.md`. It avoids serial/vendor
metadata by storing stable display labels, connection/display type, online/main
state, and resolution. If no external display is attached in
`SPDisplaysDataType`, the manifest marks AC and battery external-display rows
`n/a` with a concrete unavailable-hardware reason. This is availability/N/A
evidence only; it does not exercise lid-close or Closed-Lid Mode lifecycle behavior.

Before attaching a matrix evidence root, run:

```sh
scripts/closed-lid-primitive-matrix-verify.sh --manifest .build/power-validation/bag-mode-matrix/matrix-manifest.tsv
```

This checks manifest and evidence completeness only. The verifier also rejects
manifests with no evidence rows. It does not prove the primitive is reliable.
To generate an advisory row-by-row review before editing the manifest, run:

```sh
scripts/closed-lid-primitive-matrix-review.sh \
  --evidence-root .build/power-validation/bag-mode-matrix \
  --output .build/power-validation/bag-mode-matrix-review-candidates.tsv
```

The review report maps only structurally verified case directories and leaves
missing physical/lifecycle rows as `keep-todo`.
After a matrix run is complete, attach or summarize the evidence in #120 and
update the readiness docs if the final app E2E conclusion changes.

## Temperature Provider Harness

Use the non-destructive temperature-provider harness for historical #7
safety-source checks and #120 final app E2E carry-forward evidence:

```sh
scripts/temperature-provider-validation.sh --output-dir .build/temperature-provider-validation/local-$(date -u +%Y%m%dT%H%M%SZ)
```

The harness writes `validation-config.txt`, command outputs, command status files, and `summary.md`. It never uses sudo and must not mark `bagModeTemperatureProviderReady=true`; production provider readiness requires the no-membership helper follow-up.

Use the helper-equivalent preflight before attempting root/helper
`powermetrics` sampling:

```sh
scripts/temperature-provider-helper-readiness.sh --output-dir .build/temperature-provider-helper-readiness/local-$(date -u +%Y%m%dT%H%M%SZ)
```

This preflight is non-mutating and never prompts for sudo; it uses `sudo -n`
only to classify whether helper-equivalent sampling is available without a
user-visible authorization path. It must always record
`providerProofReady=false` because it does not prove freshness, cadence,
closed-bag coverage, fail-closed behavior, or provider reliability.

Thermal cutoff and fail-closed behavior are tested with mocked provider inputs through `BagModeSafetyPolicy`. These tests cover warning, cutoff, stale, unavailable, permission-denied, parse-failed, helper-crashed, unsupported-hardware, timeout, missing/invalid battery, battery floor, and hysteresis transitions without intentionally heating hardware.

To generate an attachable fail-closed policy artifact for #120:

```sh
scripts/temperature-provider-fail-closed-proof.sh \
  --output-dir .build/temperature-provider-fail-closed-proof/local-$(date -u +%Y%m%dT%H%M%SZ)
```

The artifact writes `validation-config.txt`, `fail-closed-cases.tsv`, and
`summary.md`. It proves the mocked safety-policy contract only:
unsupported/stale/malformed/timed-out provider states and missing/invalid
battery states block arming or release Closed-Lid Mode if already armed. The TSV
also records the user-facing diagnostic title, detail, and recovery action for
each warning or fail-closed row, including unsupported provider states. It is not
helper-owned provider freshness, cadence, closed-bag
hardware coverage, or numeric scale proof.

Use the helper provider proof verifier before attaching or summarizing provider
evidence in final app E2E issue #120:

```sh
scripts/temperature-provider-proof-verify.sh \
  --manifest .build/temperature-provider-proof/<case-id>/provider-manifest.tsv
```

To run a no-prompt `powermetrics` proof attempt package:

```sh
scripts/temperature-provider-powermetrics-proof.sh \
  --output-dir .build/temperature-provider-proof/powermetrics-attempt-$(date -u +%Y%m%dT%H%M%SZ)
```

The proof-attempt harness is non-mutating and uses `sudo -n` only. On machines
without helper/root-equivalent authorization, it records permission evidence and
leaves the real proof rows as `TODO`, so verifier failure is expected.

To inventory non-`powermetrics` source candidates for future helper-owned
sampling without sudo:

```sh
scripts/temperature-provider-alt-source-probe.sh \
  --output-dir .build/temperature-provider-proof/alt-source-probe-$(date -u +%Y%m%dT%H%M%SZ)
```

This records local SMC, PMU temperature sensor, NVMe temperature sensor, die
temperature controller, HID service, native IOHID service properties, and
native IOReport samples with raw and decoded unit/scale metadata. It also writes
`evidence/numeric-temperature-candidates.txt` so reviewers can see the exact
labeled numeric temperature-like lines without promoting generic `die-id` or
`*-temp` identifiers, and `evidence/rejected-temperature-candidates.txt` for
battery-context lines that look numeric but are not cutoff candidates. The
`hidutil` inventory is also discovery-only: PMU `tdev`/`tdie` names are sensor
leads, not current readings. NVMe `NAND ... temp` product names are likewise
inventory, not scalar readings. The native IOHID probe checks common
current-value property keys, and the SMC sensor-dispatcher capture records
whether `smctempsensor0`, `AppleSMCSensorDispatcher`, and its user client are
visible without sudo. These are discovery evidence only: `providerProofReady`
and `numericCutoffSource` stay `false` until helper-owned numeric output,
freshness, cadence, timeout behavior, and closed-bag coverage are proven.

To build the no-membership `SMAppService` provider candidate without changing
helper registration state:

```sh
scripts/temperature-provider-smappservice-proof.sh \
  --output-dir .build/temperature-provider-proof/smappservice-prepare-$(date -u +%Y%m%dT%H%M%SZ)
```

The default mode builds an ad-hoc signed app/helper bundle whose LaunchDaemon
helper runs one timeout-bounded `powermetrics` sample after registration and
approval. New artifacts default to `powermetrics --show-initial-usage -n 1 -i
1000 --samplers thermal`; set
`AGENTWAKE_TEMPERATURE_PROVIDER_SHOW_INITIAL_USAGE=false` only for comparison
runs against the earlier command shape. Set
`AGENTWAKE_TEMPERATURE_PROVIDER_POWERMETRICS_SAMPLERS=<samplers>` before
creating the artifact to compare root-owned sampler variants such as `all`,
`default`, `cpu_power`, or `thermal,cpu_power`. The local
`thermal,cpu_power` diagnostic completed from the approved helper under a 5
second diagnostic timeout, but still emitted no numeric temperature candidates,
so treat it as comparison evidence only. Set
`AGENTWAKE_TEMPERATURE_PROVIDER_SOURCE=ioreg-smc` to run the diagnostic
`/usr/sbin/ioreg -r -c AppleSMCKeysEndpoint -l` source from the approved helper.
Set `AGENTWAKE_TEMPERATURE_PROVIDER_SOURCE=ioreg-pmu` to run the PMU inventory
candidate `/usr/sbin/ioreg -r -c AppleARMPMUTempSensor -l`; current local
evidence can run this source from the approved helper as root, but still sees
PMU sensor names without numeric reading candidates.
Set `AGENTWAKE_TEMPERATURE_PROVIDER_SOURCE=ioreg-smc-dispatcher` to run the SMC
sensor-dispatcher inventory candidate
`/usr/sbin/ioreg -r -c AppleSMCSensorDispatcher -l` from the approved helper.
Set `AGENTWAKE_TEMPERATURE_PROVIDER_SOURCE=thermal-levels` to run the root-gated
`/usr/bin/thermal levels` command from the approved helper as a diagnostic
source candidate.
Set `AGENTWAKE_TEMPERATURE_PROVIDER_SOURCE=ioreport-ans2` to bundle and run the
native `AgentWakeIOReportTemperatureProbe` from the approved helper. Current
local evidence captures helper-owned numeric ANS2/MSP samples under the 1s
deadline, but the refreshed direct probe reports undefined IOReport unit
metadata for those channels (`IOReportChannelUnit=0`). Scale,
freshness/cadence, coverage, and fail-closed proof remain required before
promoting it to production provider proof.
The helper writes provider stdout/stderr to temporary files and reads back at
most 2,000,000 bytes per stream so large I/O Registry output cannot block the
child process on a full pipe. That mode is candidate-source evidence only until it has bounded
parsing, freshness, cadence, timeout, coverage, and fail-closed proof. New artifacts derive a unique
SMAppService bundle/helper identity from the output path to avoid stale
approval/code-signing state; set
`AGENTWAKE_TEMPERATURE_PROVIDER_ID_SUFFIX=<lettersAndDigits>` only when a
deterministic comparison identity is needed. Mutating registration uses the
same prepared artifact and requires:

```sh
scripts/temperature-provider-smappservice-proof.sh \
  --output-dir .build/temperature-provider-proof/<same-smappservice-provider-artifact> \
  --register \
  --i-understand-this-registers-provider
```

After approval, wait at least 15 seconds, then append non-mutating provider
output from the same artifact with:

```sh
scripts/temperature-provider-smappservice-proof.sh \
  --output-dir .build/temperature-provider-proof/<same-smappservice-provider-artifact> \
  --capture-post-approval
```

The append mode captures helper runtime context, provider output/status,
`launchctl`, and unified logs. It does not promote manifest rows automatically;
review the captured output before mapping it to provider proof rows.

After cleanup approval, unregister the same prototype helper with:

```sh
scripts/temperature-provider-smappservice-proof.sh \
  --output-dir .build/temperature-provider-proof/<same-smappservice-provider-artifact> \
  --capture-unregister \
  --i-understand-this-registers-provider
```

This calls `unregister()` from the existing app bundle and records follow-up
status, `launchctl`, and unified log output.

Use the non-mutating provider proof scaffold when starting a new #120 provider evidence
package:

```sh
scripts/temperature-provider-proof-scaffold.sh \
  --output-dir .build/temperature-provider-proof/local-$(date -u +%Y%m%dT%H%M%SZ)
```

The scaffold is not evidence. It intentionally omits `validation-config.txt`
and `manual-result.md`, and required manifest rows start as `TODO`, so it should
fail the verifier until real helper/root provider evidence is captured.

The verifier checks that `validation-config.txt`, `manual-result.md`, and the
TSV manifest contain rows/fields for helper-owned numeric provider evidence,
freshness within 10s, 5s/30s cadence, 1s timeout, prompt-free sampling,
ProcessInfo as supplemental-only, closed-bag coverage, fail-closed cases, logs,
and conditional combined-signal evidence. It is a structural gate only; it does
not select a provider or run privileged sampling.

## Helper Service Readiness Harness

Use the non-mutating helper readiness harness before attempting a helper prototype:

```sh
scripts/helper-service-readiness.sh --output-dir .build/helper-service-readiness/local-$(date -u +%Y%m%dT%H%M%SZ)
```

The harness records code-signing identity count and local tool availability. It
also distinguishes the active `xcode-select` developer directory from a full
Xcode install discovered under `/Applications`, because Xcode can be installed
while the active developer directory still points at Command Line Tools. It does
not install, register, approve, unregister, or run a helper.

Use the helper prototype evidence verifier before attaching or summarizing helper
evidence in final app E2E issue #120:

```sh
scripts/helper-service-prototype-verify.sh \
  --manifest .build/helper-service-prototype/<case-id>/prototype-manifest.tsv
```

To build the no-membership `SMAppService` candidate package without changing
helper registration state:

```sh
scripts/helper-service-smappservice-prototype.sh \
  --output-dir .build/helper-service-prototype/smappservice-prepare-$(date -u +%Y%m%dT%H%M%SZ)
```

The default mode is intentionally incomplete evidence: it builds an ad-hoc
signed app/helper bundle and captures layout/signing/status outputs plus
dry-run command parser smoke output for `status`, `enableBagMode`,
`disableBagMode`, `repair`, and `uninstall`, but leaves the required
`fixed-command-api`, registration, approval, reboot, update, uninstall, and
installed-helper/fallback failure-case rows incomplete. Registration requires an explicit acknowledgement flag:
`--register --i-understand-this-registers-helper`.
The current no-membership `SMAppService` helper bootstrap evidence is recorded
at
`.build/helper-service-prototype/smappservice-register-stdout-20260513T040749Z`.
The initial register attempt returned `SMAppServiceErrorDomain Code=1` /
`Operation not permitted` while moving to `requiresApproval`, but the later
post-approval capture reached raw `1` (`enabled`). That artifact does not prove
which System Settings UI, if any, was shown before enablement. `launchctl`
found the ServiceManagement-managed daemon with
`runs = 1` and `last exit code = 0`; helper stdout recorded `uid=0`, `euid=0`,
and a mirrored `bagModeHelperLedgerSample` JSON event. A later
`--capture-unregister` run on the same artifact recorded
`unregisterResult=success`, status raw `1 -> 0`, follow-up status raw `0`, and
`launchctl` service-not-found. Treat this as local SMAppService root-bootstrap
and unregister evidence, not complete final E2E evidence. The manifest still needs
deliberate promotion only after reviewing admin-approval/password-flow,
reboot, update, production restore conflict behavior, production
repair/uninstall behavior, installed-helper/fallback failure-case, and helper-owned Closed-Lid Mode state cleanup
captures. The local post-approval
status/bootstrap/launchctl/stdout-log/unified-log boundary and dry-run
root-ledger schema/ownership boundary are reviewed through the current
SMAppService artifacts.

To make the human-reviewed approval/password-flow and root-ledger decision
repeatable, rerun the capture-review report with explicit review flags:

```sh
scripts/helper-service-prototype-review-captures.sh \
  --artifact-dir .build/helper-service-prototype/smappservice-reboot-20260513T134512Z \
  --i-reviewed-operator-approval-flow \
  --i-reviewed-root-ledger-evidence \
  --output .build/helper-service-prototype/smappservice-reboot-20260513T134512Z/review-candidates-reviewed.tsv
```

Those flags do not affect update, repair/conflict, CLI attachment, production
uninstall behavior, or helper-owned Closed-Lid Mode cleanup rows.
The reviewed fixed-command API artifacts are recorded at:

- `.build/helper-service-prototype/smappservice-register-stdout-20260513T040749Z`
- `.build/helper-service-prototype/smappservice-command-enableBagMode-pending-20260513T051953Z`
- `.build/helper-service-prototype/smappservice-command-disableBagMode-approved-20260513T060113Z`
- `.build/helper-service-prototype/smappservice-command-repair-approved-20260513T060213Z`
- `.build/helper-service-prototype/smappservice-command-uninstall-approved-20260513T060308Z`

They record approved dry-run dispatch for `status`, `enableBagMode`,
`disableBagMode`, `repair`, and `uninstall`. Each artifact reached status raw
`1`, produced root helper stdout with the expected `commandJson`, emitted a
mirrored `bagModeHelperLedgerSample`, and then unregistered cleanly back to raw
`0` with launchctl service-not-found. Treat them as fixed-command API evidence
and dry-run ledger schema evidence only, not as proof of production Closed-Lid Mode
state mutation, production repair/uninstall behavior, or restore conflict
handling.

To consolidate the reviewed command artifacts into one advisory fixed-command
report, run:

```sh
scripts/helper-service-prototype-review-fixed-commands.sh \
  --command-artifact status=.build/helper-service-prototype/smappservice-register-stdout-20260513T040749Z \
  --command-artifact enableBagMode=.build/helper-service-prototype/smappservice-command-enableBagMode-pending-20260513T051953Z \
  --command-artifact disableBagMode=.build/helper-service-prototype/smappservice-command-disableBagMode-approved-20260513T060113Z \
  --command-artifact repair=.build/helper-service-prototype/smappservice-command-repair-approved-20260513T060213Z \
  --command-artifact uninstall=.build/helper-service-prototype/smappservice-command-uninstall-approved-20260513T060308Z \
  --output .build/helper-service-prototype/fixed-command-review-$(date -u +%Y%m%dT%H%M%SZ).tsv
```

The report requires each artifact to have matching `daemonCommand`, successful
post-approval helper stdout capture, root `uid=0`/`euid=0`, the expected
`commandJson`, mirrored ledger JSON for that command, successful unregister,
and service-not-found cleanup evidence. It does not edit any verifier package.
`AgentWakeCoreChecks` and
`ControlServerTests.cliParsesCommandsAndSendsThroughClient` plus
`ControlServerTests.controlRouterSurfacesHelperCommandOutcomes` cover the CLI
helper-command outcome boundary: `agentwake helper status`, `agentwake helper
enable`, `agentwake helper disable`, `agentwake helper repair`, `agentwake
helper uninstall`, `agentwake closed-lid status`, `agentwake closed-lid enable`,
`agentwake closed-lid disable`, and `agentwake uninstall --remove-helper
--remove-integrations` parse and route through `ControlServer`. The current
app-level helper responses remain explicit no-production-helper messages.
Closed-Lid Mode toggling is routed only through the product `closed-lid`
commands, which use macOS administrator approval, update `pmset disablesleep`,
and record restore state.

To capture that CLI row as an attachable evidence package, run:

```sh
scripts/helper-service-cli-outcome-proof.sh \
  --output-dir .build/helper-service-prototype/cli-outcome-proof-$(date -u +%Y%m%dT%H%M%SZ)
```

The harness uses the full Xcode developer directory at
`/Applications/Xcode.app/Contents/Developer` by default and runs both
`swift test --filter cliParsesCommandsAndSendsThroughClient` and
`swift test --filter controlRouterSurfacesHelperCommandOutcomes`. The resulting
package records the focused test output, a status file, source references, and
`helperCliOutcomeProofReady=true` only when both CLI parsing and router outcome
tests pass.
New artifacts derive a unique SMAppService bundle/helper identity from the
output path, and write it to `appBundleIdentifier`, `helperLabel`, and
`identitySuffix` in `validation-config.txt`. Set
`AGENTWAKE_HELPER_PROTOTYPE_ID_SUFFIX=<lettersAndDigits>` only when a
deterministic comparison identity is needed.
New artifacts also default the approved LaunchDaemon command to `status`. Set
`AGENTWAKE_HELPER_PROTOTYPE_DAEMON_COMMAND=<fixed-command>` before creating an
artifact to probe `enableBagMode`, `disableBagMode`, `repair`, or `uninstall`
as dry-run root-owned command dispatch after approval.
Set `AGENTWAKE_HELPER_PROTOTYPE_GENERATION=<positive-integer>` before creating
an artifact when preparing generation N/N+1 helper-update evidence. The
generation is recorded in `validation-config.txt`, helper stdout, and the
mirrored dry-run ledger JSON; update verifier rows still require real installed
helper update evidence.

After capturing generation N and generation N+1 artifacts with the same
deterministic identity suffix, compare them with:

```sh
scripts/helper-service-prototype-review-update.sh \
  --old-artifact .build/helper-service-prototype/<generation-N-artifact> \
  --new-artifact .build/helper-service-prototype/<generation-N-plus-1-artifact> \
  --output .build/helper-service-prototype/helper-update-review-$(date -u +%Y%m%dT%H%M%SZ).tsv
```

The report only promotes update rows when the same SMAppService identity moved
to a newer helper generation, `launchctl` points at the new artifact binary, and
both generations emit mirrored ledger samples with the same owner token hash.
If same-label `register()` leaves `launchctl` pointing at the old artifact, or
an unregister/register replacement reaches the new path but fails to spawn, keep
the update rows as `keep-todo`.

To combine the reviewed capture, fixed-command, update, and CLI proof reports
into one gap table without editing any evidence package, run:

```sh
scripts/helper-service-prototype-review-summary.sh \
  --capture-review .build/helper-service-prototype/smappservice-reboot-20260513T134512Z/review-candidates-reviewed.tsv \
  --fixed-command-review .build/helper-service-prototype/fixed-command-review-latest.tsv \
  --update-review .build/helper-service-prototype/helper-update-review-hupdate20260514042913.tsv \
  --update-review .build/helper-service-prototype/helper-update-review-hupdate20260514042913-reinstall.tsv \
  --cli-proof .build/helper-service-prototype/cli-outcome-proof-local \
  --output .build/helper-service-prototype/review-summary-current.tsv
```

The summary marks rows as `ready`, `needs-review`, `missing`, or
`not-applicable`. It is a tracker/gap report only; it never mutates
`prototype-manifest.tsv` or `manual-result.md`, and `missing` rows still require
new lifecycle evidence in final app E2E issue
[#120](https://github.com/makeavish/AgentWake/issues/120).
The validation gate covers app/helper disagreement reconciliation by requiring
helper-side readiness alone to leave the app/CLI helper outcome row `missing`;
`cli-helper-status-repair-uninstall` becomes ready only with a current CLI proof
artifact.
The config records `rootLedgerPath=runtime/helper-ledger.jsonl`, and the
LaunchDaemon passes the resolved absolute artifact path. The post-approval
capture records ledger permissions and contents when readable without
auto-promoting the verifier rows. Approved helpers may write root-owned `0600`
log and ledger files; the helper also mirrors dry-run ledger JSON to
`runtime/helper.stdout.log` so the post-approval capture can retain reviewable
output without requiring non-interactive sudo.

Default prepare artifacts now also capture local helper-auth failure probes for
unpaired caller, bundle/label mismatch, wrong effective user, stale helper
generation, and denied/revoked approval state. These populate the corresponding
failure-case manifest rows with dry-run evidence from the generated helper. They
are local auth-model evidence only; production installed-helper and fallback
failure behavior still need separate lifecycle proof.
This covers the registered issue #9 `helper-auth-failure-artifacts` power
snapshot row; it does not cover installed-helper/fallback runtime failures.

After any required System Settings approval, append non-mutating status evidence
to the same artifact directory:

```sh
scripts/helper-service-smappservice-prototype.sh \
  --output-dir .build/helper-service-prototype/<same-smappservice-register-artifact> \
  --capture-post-approval
```

The append mode captures controller status, `launchctl` state, helper runtime
logs, helper stdout/stderr, and unified logs. It does not call `register()` or
`unregister()`, and it does not promote manifest rows automatically; review the
captured output before turning any `TODO` row into evidence.

To make that review repeatable without editing the evidence package, generate a
promotion-candidate report:

```sh
scripts/helper-service-prototype-review-captures.sh \
  --artifact-dir .build/helper-service-prototype/<same-smappservice-register-artifact> \
  --output .build/helper-service-prototype/<same-smappservice-register-artifact>/review-candidates.tsv
```

The report emits every required verifier row plus optional package/fallback
rows. It marks mechanically recognizable rows as `promote-candidate`, rows that
still need human confirmation as `review-needed`, rows that must stay
incomplete as `keep-todo`, and unused optional rows as `not-applicable`. It
never edits `prototype-manifest.tsv` or `manual-result.md`.

After rebooting the machine with the same approved helper artifact, append
non-mutating reboot evidence to that artifact:

```sh
scripts/helper-service-smappservice-prototype.sh \
  --output-dir .build/helper-service-prototype/<same-smappservice-register-artifact> \
  --capture-post-reboot
```

This captures post-reboot controller status, `launchctl`, runtime logs,
stdout/stderr, and unified logs without promoting the
`post-reboot-helper-bootstrap` row automatically.

After cleanup approval, append mutating unregister evidence to the same artifact
directory:

```sh
scripts/helper-service-smappservice-prototype.sh \
  --output-dir .build/helper-service-prototype/<same-smappservice-register-artifact> \
  --capture-unregister \
  --i-understand-this-registers-helper
```

This cleanup mode calls `unregister()` from the existing app bundle, then
captures follow-up `status`, `launchctl`, and unified log evidence. It does not
promote manifest rows automatically. The current artifact proves the unregister
call removed the ServiceManagement job; keep helper-owned Closed-Lid Mode state cleanup
as a separate required evidence row until a real helper-owned Closed-Lid Mode state is
created and removed.

Use the non-mutating prototype scaffold when starting a new #120 helper evidence
package:

```sh
scripts/helper-service-prototype-scaffold.sh \
  --output-dir .build/helper-service-prototype/local-$(date -u +%Y%m%dT%H%M%SZ)
```

The scaffold is not evidence. It intentionally omits `validation-config.txt`
and `manual-result.md`, and required manifest rows start as `TODO`, so it should
fail the verifier until real helper evidence is captured.

The verifier checks `validation-config.txt`, `manual-result.md`, and the TSV
manifest for the required app/helper signing or local auth model, `SMAppService` or fallback install path, approval,
bootstrap, reboot, update, uninstall, failure-case, `launchctl`, and log
evidence rows. It is a structural gate only; it does not sign, install,
register, approve, unregister, or run a helper.

## Manual Hardware Checklist

Hardware validation is gated and must be run intentionally on supported machines. Do not intentionally overheat hardware; thermal cutoff validation uses mocks or simulated sensor providers.

- AC lid close
- Battery lid close
- Reboot while held
- App crash while held
- Helper crash and restart
- Helper upgrade mid-hold
- Concurrent power setting changes by the user or system

For each manual case, attach:

- Exact command or build used
- macOS version
- CPU architecture
- Power source
- Display topology
- Lid state and reopen recovery result
- Lifecycle condition under test
- `pmset -g custom`
- `pmset -g assertions`
- Relevant IORegistry state if available
- Whether lid-close sleep was actually blocked
- Rollback command
- State after reboot, when applicable
