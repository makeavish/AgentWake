# Closed-Lid Mode Readiness

> **Historical.** This records work done before v0.4. Parts of it describe code that has since been replaced; see [architecture.md](architecture.md) for how AgentWake works now.

This page preserves the Closed-Lid Mode readiness evidence gathered for issue #7.
The remaining manual hardware and app-level validation now lives in the single
final E2E tracker: [#120](https://github.com/makeavish/AgentWake/issues/120).

## Current Status

As of the May 14, 2026 owner decision, the split readiness/prototype issues are
no longer separate execution blockers. Keep the evidence below as carry-forward
context for final app E2E validation in #120:

| Issue | Current local state | Next operator action |
|---|---|---|
| [#29](https://github.com/makeavish/AgentWake/issues/29) primitive matrix | `.build/power-validation/bag-mode-matrix/apple-silicon-ac-internal-20260513T115058Z` is verified Apple Silicon AC/internal evidence, but the operator reported lid-close sleep-block `inconclusive`. `.build/power-validation/bag-mode-matrix/apple-silicon-battery-internal-20260513T162945Z` is verified Apple Silicon battery/internal evidence: the harness applied `/usr/bin/pmset disablesleep 1`, observed `SleepDisabled 1`, rolled back to `0`, and the operator reported closed-lid battery blocking plus clean reopen recovery. The laptop sleeping after rollback is expected normal behavior because `SleepDisabled` was restored to `0`. | Carry remaining primitive/app lifecycle rows into #120: other physically available display states, open/closed paths beyond reopen recovery, app quit/crash, and reboot-held lifecycle evidence. |
| [#27](https://github.com/makeavish/AgentWake/issues/27) no-membership helper prototype | `.build/helper-service-readiness/recheck-20260512T105510Z` records full Xcode/tooling available, Developer ID Application identities = 0, Developer ID Installer identities = 0, and `signedPrototypeReady=false`. `.build/helper-service-prototype/smappservice-register-stdout-20260513T040749Z` records a fresh ad-hoc `SMAppService` helper reaching enabled status, launchd `runs = 1`, root helper stdout with `uid=0`/`euid=0`, mirrored `bagModeHelperLedgerSample` JSON, root ledger `0600`, and unregister cleanup to status raw `0` / launchctl service-not-found. Reviewed fixed-command API artifacts now cover approved dry-run dispatch for `status`, `enableBagMode`, `disableBagMode`, `repair`, and `uninstall`; each recorded root execution, emitted mirrored ledger JSON, and unregistered cleanly. `.build/helper-service-prototype/smappservice-reboot-20260513T134512Z` records post-reboot append-capture evidence: the approved helper was still enabled after reboot, launchd was still managing the ServiceManagement daemon, root stdout appeared after reboot with mirrored ledger JSON, and unregister cleanup returned raw `0` / service-not-found. The May 14 helper-update attempt is negative evidence: same-label generation 2 `register()` did not move launchd off the generation 1 binary, while unregister/register replacement moved launchd to generation 2 but failed to spawn with `OS_REASON_CODESIGNING`; cleanup returned raw `0`. Post-approval status, launchctl, stdout-log, unified-log, root-ledger schema/ownership, post-reboot append-capture, and negative update evidence are reviewed for the local dry-run helper boundary, but no artifact is a verifier-complete package. CLI helper status/enable/disable/repair/uninstall command routing is automated as control-socket outcome evidence. Local dry-run failure-case probes are now captured by new prepare artifacts. Developer ID membership is intentionally deferred. | Carry remaining helper lifecycle rows into #120: admin approval/password flow, final manifest/manual promotion, update, production restore conflict behavior, enable/disable/repair/uninstall behavior, failure cases, and helper-owned Closed-Lid Mode state cleanup. |
| [#25](https://github.com/makeavish/AgentWake/issues/25) thermal provider proof | The unique no-membership `SMAppService` helper artifacts provide root-runtime evidence after approval, but are not verifier-accepted provider proof. `powermetrics`, `ioreg-smc`, `ioreg-pmu`, `ioreg-smc-dispatcher`, `thermal-levels`, HID, IOHID, and NVMe discovery attempts either produced no accepted non-battery numeric source or only metadata/battery-context values. The new `.build/temperature-provider-proof/ioreport-ans2-smappservice-20260514T052521Z` artifact is the first strong candidate: a bundled native `libIOReport` ANS2/MSP probe ran from the approved helper as root, completed under the 1s timeout, exited `0`, and captured four non-battery numeric temperature-like samples with no truncation. The refreshed `.build/temperature-provider-proof/alt-source-ioreport-unit-field-20260514T075756Z` direct probe records `unitFieldPresent=true`, `unitRaw=0x0`, `unitQuantity=0`, and `ioreportTemperatureScaleVerified=false`, so scale remains unverified. | Carry remaining provider/fail-closed rows into #120: scale validation or feature gate, freshness, cadence, closed-bag coverage, timeout, and fail-closed behavior. |

Readiness harnesses, scaffolds, and verifier success are support evidence only.
They feed final app E2E validation in #120.

## Latest #120 Support Evidence

The app exposes an explicit local/admin-approved Closed-Lid Mode toggle using
the `pmset disablesleep` primitive. It now has release-only runtime safety for
the configured battery floor, direct IOReport temperature cutoff for usable
samples, and provider fail-closed states. Final E2E still needs scale/coverage
evidence before broad hardware claims, but those fields are no longer an arm-time
gate. The following support slices are now covered on `main`:

| Area | Current support evidence | Still open in #120 |
|---|---|---|
| App launch and UI | Staged app launch, clean-install copy launch, Accessibility-visible menu bar ownership, Settings window opening, lifecycle relaunch after quit/SIGTERM/SIGKILL, Settings safety controls, duration-based pause sheet, launch-at-login copy, and product copy showing `Closed-Lid Mode` controls are covered by local smoke plus the local admin-approved controller slice. | Human visual confirmation on target display configurations, reboot behavior for the full app, and final release package behavior. |
| Integrations and helper CLI surface | Codex CLI owned-block recovery, helper command routing, uninstall routing, helper dry-run auth failure probes, and helper/app disagreement gating are covered by PRs #123, #124, #136, and #137. | Installed-helper enable/disable/repair/uninstall behavior, production repair conflicts, helper-owned Closed-Lid Mode cleanup, and final verifier-complete helper package. |
| Primitive lifecycle | Battery/internal closed-lid reopen recovery passed in final E2E artifacts. AC/internal remains structurally complete but operator-inconclusive for lid-close sleep blocking. Reboot-held, app-quit while held, and app-crash while held passed for Apple Silicon battery/internal open-lid lifecycle artifacts. | External-display/no-external-display rows where physically available, broader hardware coverage, and any final manual release sign-off rows. |
| Provider and safety gate | Safety policy fail-closed behavior is covered. Runtime release is wired for configured battery floor, direct IOReport temperature cutoff when samples are usable, and provider failure states. | Live provider scale, freshness, cadence, closed-bag coverage, timeout behavior, and final provider verifier success before broad direct-temperature hardware claims. |
| Packaging consent | Static staged-app/repo audit proves no detected silent privileged-helper activation path in the current sources and staged bundle. | Real Homebrew cask/package install, upgrade, uninstall, Gatekeeper/quarantine, and helper-consent lifecycle evidence. |

## Primitive Validation

`pmset disablesleep` is the local/admin-approved primitive used by the current
Closed-Lid Mode toggle. It is still treated as not verifier-complete for the
broader automated helper/safety matrix. Start validation with a baseline-only
capture:

Current artifact: [Closed-Lid Mode Primitive Matrix](closed-lid-mode-primitive-matrix.md).

PR #22 added the primitive validation harness, but the candidate primitive is not proven across the full app matrix. The first verified real apply artifact is `.build/power-validation/bag-mode-matrix/apple-silicon-ac-internal-20260513T115058Z`: it is structurally complete and inconclusive for the AC/internal/reopen-recovery case. The follow-up `.build/power-validation/bag-mode-matrix/apple-silicon-battery-internal-20260513T162945Z` artifact is structurally complete and passed for the battery/internal/reopen-recovery normal lifecycle case. Remaining primitive/app lifecycle validation is tracked in [#120](https://github.com/makeavish/AgentWake/issues/120).

```sh
scripts/closed-lid-primitive-validation.sh --case-id apple-silicon-battery-internal
```

The baseline run does not change power settings. It creates:

- `validation-config.txt`
- `manual-result.md`
- `before/` power snapshot

Only run the mutating lid-close window when the target hardware scenario is ready:

```sh
sudo scripts/closed-lid-primitive-validation.sh \
  --case-id apple-silicon-battery-internal \
  --hold-seconds 300 \
  --apply \
  --i-understand-this-changes-power-settings
```

Mutating mode requires root so rollback cannot stall on an expired sudo prompt. It records the prior `disablesleep` value, applies `/usr/bin/pmset disablesleep 1`, captures `during-applied/`, waits for the manual lid-close/reopen window, captures `after-lid-window/`, and restores the prior `disablesleep` value. On macOS versions where `pmset -g custom` omits the `disablesleep` row until it is customized, the harness treats the missing row as the default/off value `0` for rollback.

If you started with a baseline-only directory, rerun that exact directory:

```sh
sudo scripts/closed-lid-primitive-validation.sh \
  --output-dir .build/power-validation/<baseline-case-dir> \
  --case-id apple-silicon-battery-internal \
  --hold-seconds 300 \
  --apply \
  --continue \
  --i-understand-this-changes-power-settings
```

The harness preserves the original `before/` snapshot, refreshes
`validation-config.txt` to `mode=apply` with the captured prior `disablesleep`
value, replaces the baseline README with the mutating run handoff, and then
writes the remaining apply-mode snapshots.

For reboot-while-held scenarios, use a dedicated evidence directory and run the explicit reboot mode:

```sh
sudo scripts/closed-lid-primitive-validation.sh \
  --case-id apple-silicon-battery-reboot-held \
  --apply \
  --reboot-held \
  --i-understand-this-changes-power-settings
```

The script writes `ROLLBACK_REQUIRED.txt` before exiting and intentionally does not roll back before reboot. After the Mac restarts, capture state before rollback, restore the prior value listed in that file, and capture rollback state:

```sh
AGENTWAKE_PMSET_REDACT_METADATA=1 scripts/pmset-snapshot.sh <evidence-dir>/post-reboot
sudo /usr/bin/pmset disablesleep <prior value>
AGENTWAKE_PMSET_REDACT_METADATA=1 scripts/pmset-snapshot.sh <evidence-dir>/after-rollback
```

The harness redacts host/user metadata by default. Fill in `manual-result.md`
and attach or summarize new evidence in final app E2E issue
[#120](https://github.com/makeavish/AgentWake/issues/120). Every primitive
matrix case must include reboot state or an explicit `N/A` reason in
`manual-result.md`.

## Required Matrix

| Dimension | Required coverage |
|---|---|
| macOS | 13, 14, 15+ where available |
| CPU | Apple Silicon and Intel if Intel support remains in scope |
| Power | AC and battery |
| Display | Internal only, external display, no external display |
| Lid | Open, closed, reopen recovery |
| Primitive lifecycle now | app quit, app crash, reboot while held |
| Helper lifecycle carried into #120 | helper restart, helper upgrade mid-hold |

Each case must record the exact command applied, rollback command, `pmset -g custom`, `pmset -g assertions`, available IORegistry state, lid-close result, and reboot state when relevant.

## Helper Spike

The helper proof must answer whether Closed-Lid Mode can use a local/admin-approved
helper without Apple Developer Program membership. `SMAppService` LaunchDaemon
is still the preferred first target; the latest ad-hoc no-membership helper
artifact reached enabled status and bootstrapped as root, so fallback
LaunchDaemon evidence is not justified by the earlier approval-pending register
state alone. Homebrew cask install/upgrade/uninstall semantics are a related
packaging gate unless the prototype is exercised through a cask-installed app.

Current artifact: [Helper Service Readiness](helper-service-readiness.md).

The May 12, 2026 source/readiness check kept `SMAppService` as the source-backed
first target to prototype. Full Xcode is now detected from
`/Applications/Xcode.app` even when the active `xcode-select` directory points
at Command Line Tools, but this local environment has no Developer ID signing
identities and the product plan defers Apple Developer Program membership until
traction or donations justify it. The May 13, 2026 no-membership
`SMAppService` helper artifact
`.build/helper-service-prototype/smappservice-register-stdout-20260513T040749Z`
reached enabled status, was submitted by ServiceManagement, recorded root
execution, and wrote a readable stdout mirror containing
`bagModeHelperLedgerSample`. A
later cleanup capture called `unregister()` successfully, moved status from raw
`1` to raw `0`, and left `launchctl` unable to find the daemon. A follow-up
command-specific artifact,
`.build/helper-service-prototype/smappservice-command-enableBagMode-pending-20260513T051953Z`,
also reached enabled status and ran `enableBagMode` once as root in dry-run
mode with `uid=0`, `euid=0`, launchd `runs = 1`, exit code `0`, mirrored
ledger JSON, and clean unregister evidence. After waiting at least 15 seconds
for approval propagation, follow-up artifacts for `disableBagMode`, `repair`,
and `uninstall` also reached enabled status, ran once as root in dry-run mode,
emitted mirrored ledger JSON, and unregistered cleanly back to raw `0`. The
reviewed command set now covers the fixed-command API row boundary for dry-run
dispatch only. The status, launchctl, stdout-log, and unified-log captures also
cover the local post-approval bootstrap boundary. The mirrored
`bagModeHelperLedgerSample` plus root-owned `0600` ledger file evidence covers
the dry-run root-ledger schema/ownership boundary. Final app E2E issue
[#120](https://github.com/makeavish/AgentWake/issues/120) still needs the rest
of the lifecycle evidence rather than another bootstrap-only, dry-run-command,
ledger-shape-only, or unregister-only capture. The May 15, 2026 support run
captured a fresh helper approval artifact and the operator confirmed the macOS
approval/password/System Settings prompt was shown and approved, but the same
run was not verifier-complete because post-reboot persistence, update or
replacement, production repair conflicts, and helper-owned Closed-Lid Mode cleanup
remain open.

Before attaching a helper prototype package, run:

```sh
scripts/helper-service-prototype-verify.sh \
  --manifest .build/helper-service-prototype/<case-id>/prototype-manifest.tsv
```

This verifies evidence structure only. The prototype still requires a real
app/helper bundle or fallback helper install package, production restore
conflict behavior, production repair/uninstall behavior, final post-reboot
manifest/manual promotion, update, installed-helper failure-case, helper-owned
Closed-Lid Mode state cleanup, and optional cask/package evidence. CLI helper
status/enable/disable/repair/uninstall command outcomes are covered by the CLI
parser and control-router tests, but production helper-backed behavior remains
open.

For the reboot row, keep the same approved SMAppService artifact and run the
non-mutating append capture after the machine restarts:

```sh
scripts/helper-service-smappservice-prototype.sh \
  --output-dir .build/helper-service-prototype/<same-smappservice-register-artifact> \
  --capture-post-reboot
```

This records post-reboot `SMAppService` status, `launchctl`, runtime log,
stdout/stderr, and unified-log evidence without auto-promoting the verifier row.
The current `.build/helper-service-prototype/smappservice-reboot-20260513T134512Z`
append capture has been reviewed as local dry-run evidence, but final verifier
promotion remains part of #120.

Helper-generation preparation can be captured by creating separate artifacts
with `AGENTWAKE_HELPER_PROTOTYPE_GENERATION=<positive-integer>`. Those artifacts
make generation N/N+1 outputs reviewable, but update rows still require a real
installed-helper update run before they can move out of TODO state.
The current May 14 update attempt deliberately stays TODO: same-label
`register()` kept launchd on generation 1, and unregister/register replacement
failed code-signing at daemon spawn time.

Required notes:

- Bundle layout and launchd label
- App/helper local signing/auth model, and Developer ID designated requirements only when available
- XPC or Mach service name
- Caller audit-token validation result
- Install, update, uninstall, and repair commands tested
- What happens when the caller is unsigned, wrong bundle id, wrong user, or stale app version
- Root-owned ledger path, owner, file mode, schema, and sample contents
- Restore behavior when current values match `expectedCurrentValues`
- Conflict behavior when user/system settings changed after AgentWake
- App launch reconciliation against a stale helper ledger
- Helper launch reporting for stale-held state
- Helper upgrade mid-hold behavior
- `agentwake helper status`, `agentwake helper enable`, `agentwake helper disable`, `agentwake helper repair`, `agentwake helper uninstall`, and `agentwake uninstall --remove-helper --remove-integrations` outcomes

Non-Developer-ID public builds may expose Closed-Lid Mode only after the local/ad-hoc signed and hash/pairing-pinned helper path passes real validation and the UI labels the local helper trust model clearly. Truly unsigned helper experiments stay development-only.

## Temperature Provider Spike

The provider proof must choose a fresh, permission-compatible temperature source for Closed-Lid Mode.

Current artifact: [Temperature Provider Check](temperature-provider-check.md).

The May 12, 2026 non-root source check did not select a production provider. `ProcessInfo.thermalState` remains a supplemental coarse signal, `pmset -g therm` did not provide current numeric temperature evidence, and AppleSmartBattery temperature did not prove closed-bag coverage or freshness. Later no-membership `SMAppService` provider runs proved that an ad-hoc helper can launch as root on this machine. The tested `powermetrics`, bounded `ioreg-smc`, explicit `ioreg-pmu`, `thermal-levels`, `ioreg-smc-dispatcher`, HID, native IOHID, NVMe, and SMC-dispatcher paths did not produce an accepted non-battery numeric cutoff source. The May 14 `ioreport-ans2` SMAppService run did produce helper-owned non-battery numeric ANS2/MSP samples under the 1 second deadline, so it became the runtime source candidate. Runtime now calls the provider directly and uses valid fresh temperature plus battery state as the arm/release gate. IOReport scale, freshness, cadence, timeout behavior, and closed-bag coverage still need final E2E evidence in [#120](https://github.com/makeavish/AgentWake/issues/120).

Before attempting helper/root sampling, run the non-mutating preflight:

```sh
scripts/temperature-provider-helper-readiness.sh \
  --output-dir .build/temperature-provider-helper-readiness/<case-id>
```

The preflight records whether helper-equivalent `powermetrics` sampling can run
without a user-visible prompt. It does not prove provider freshness, cadence,
closed-bag coverage, fail-closed behavior, or reliability.

To create a no-prompt `powermetrics` proof-attempt package, run:

```sh
scripts/temperature-provider-powermetrics-proof.sh \
  --output-dir .build/temperature-provider-proof/powermetrics-attempt-$(date -u +%Y%m%dT%H%M%SZ)
```

This records the command path, helper/root-equivalent permission behavior,
timeout behavior, ProcessInfo supplemental state, and numeric output when
available. If non-interactive root/helper authorization is unavailable, the
artifact is intentionally incomplete and should fail the structural verifier
until real helper/root samples, cadence, coverage, and fail-closed evidence are
attached.

To inventory non-`powermetrics` source candidates without sudo, run:

```sh
scripts/temperature-provider-alt-source-probe.sh \
  --output-dir .build/temperature-provider-proof/alt-source-probe-$(date -u +%Y%m%dT%H%M%SZ)
```

This captures SMC, PMU temperature sensor, NVMe temperature sensor, die
temperature controller, HID service/dump, and IOReport-style discovery
evidence. It separates accepted numeric candidates from rejected
battery-context candidates. PMU `tdev`/`tdie` names in HID output, HID
temperature-service NDJSON/dump metadata, and NVMe `NAND ... temp` product
names are inventory only. The probe does not prove helper ownership or select a
numeric cutoff source.

To build the no-membership `SMAppService` provider candidate without changing
helper registration state, run:

```sh
scripts/temperature-provider-smappservice-proof.sh \
  --output-dir .build/temperature-provider-proof/smappservice-prepare-$(date -u +%Y%m%dT%H%M%SZ)
```

New artifacts default to `powermetrics --show-initial-usage -n 1 -i 1000
--samplers thermal` for reproducible comparison with existing evidence. On this
machine, the tested `powermetrics` variants have not produced a trustworthy
numeric cutoff source under the provider contract, so treat further
`powermetrics` runs as comparison/diagnostic work. To compare root-owned sampler
variants without hand-editing the helper, set
`AGENTWAKE_TEMPERATURE_PROVIDER_POWERMETRICS_SAMPLERS=<samplers>` before
creating the artifact, for example `all`, `default`, `cpu_power`, or
`thermal,cpu_power`.

To test the helper-owned I/O Registry SMC diagnostic source, create the artifact
with `AGENTWAKE_TEMPERATURE_PROVIDER_SOURCE=ioreg-smc`. That mode runs
`/usr/sbin/ioreg -r -c AppleSMCKeysEndpoint -l` from the approved helper. The
current SMAppService artifact runs that bounded source as root within the 1
second timeout, but the observed numeric candidates are under
`AppleSmartBattery`. New proof attempts reject those candidates for production
cutoff evidence; final app E2E must promote a better helper-owned source or
prove feature-gated fail-closed behavior.

To test the PMU I/O Registry inventory path, create the artifact with
`AGENTWAKE_TEMPERATURE_PROVIDER_SOURCE=ioreg-pmu`. That mode runs
`/usr/sbin/ioreg -r -c AppleARMPMUTempSensor -l`. On this machine the direct
generated-helper run completed within the timeout with
`numericTemperatureCandidateCount=0`, and the approved SMAppService PMU run
also launched as root with `numericTemperatureCandidateCount=0`.

To test the helper-owned SMC sensor-dispatcher inventory path, create the
artifact with `AGENTWAKE_TEMPERATURE_PROVIDER_SOURCE=ioreg-smc-dispatcher`.
That mode runs `/usr/sbin/ioreg -r -c AppleSMCSensorDispatcher -l` from the
approved helper as source-selection evidence only.

To test the root-gated `thermal` command path, create the artifact with
`AGENTWAKE_TEMPERATURE_PROVIDER_SOURCE=thermal-levels`. That mode runs
`/usr/bin/thermal levels` from the approved helper. Treat it as diagnostic
source evidence only until it returns a usable numeric cutoff signal on target
hardware.

To test the native IOReport candidate, create the artifact with
`AGENTWAKE_TEMPERATURE_PROVIDER_SOURCE=ioreport-ans2`. That mode bundles
`AgentWakeIOReportTemperatureProbe` and runs it from the approved helper. The
current local artifact produced four helper-owned numeric ANS2/MSP samples. A
direct refresh of the same probe now records the raw
`IOReportChannelInfo.IOReportChannelUnit` field and reports `unitRaw=0x0` /
undefined unit quantity for those channels, so scale remains unverified. The
candidate still needs scale validation, freshness/cadence, closed-bag coverage,
and fail-closed proof in final app E2E issue
[#120](https://github.com/makeavish/AgentWake/issues/120).

Each artifact also gets a unique SMAppService identity derived from its output
path so repeated ad-hoc attempts do not reuse stale approval/code-signing state.

Mutating registration uses the same prepared artifact and requires:

```sh
scripts/temperature-provider-smappservice-proof.sh \
  --output-dir .build/temperature-provider-proof/<same-smappservice-provider-artifact> \
  --register \
  --i-understand-this-registers-provider
```

After macOS approval, wait at least 15 seconds, then append helper-owned provider
output to the same artifact with:

```sh
scripts/temperature-provider-smappservice-proof.sh \
  --output-dir .build/temperature-provider-proof/<same-smappservice-provider-artifact> \
  --capture-post-approval
```

The append mode captures helper runtime context, provider output/status,
`launchctl`, and unified logs without auto-promoting manifest rows.

After cleanup approval, unregister the same prototype helper with:

```sh
scripts/temperature-provider-smappservice-proof.sh \
  --output-dir .build/temperature-provider-proof/<same-smappservice-provider-artifact> \
  --capture-unregister \
  --i-understand-this-registers-provider
```

This records follow-up status, `launchctl`, and unified log output for cleanup.

The safety contract is covered in `BagModeSafetyPolicy` and
`AgentWakeCoreChecks`: warning, cutoff, stale, unavailable,
permission-denied, parse-failed, helper-crashed, unsupported-hardware, timeout,
insufficient closed-bag coverage, missing/invalid battery, battery floor, direct
temperature release, and hysteresis transitions are executable checks. Runtime
release is wired for the configured battery floor, direct IOReport temperature
cutoff for usable samples, provider fail-closed states, and macOS critical
thermal pressure. Final provider proof still needs the #120 hardware evidence
rows.

Before attaching helper provider proof, run:

```sh
scripts/temperature-provider-proof-verify.sh \
  --manifest .build/temperature-provider-proof/<case-id>/provider-manifest.tsv
```

This verifies evidence structure only. The provider still needs real
helper/helper-equivalent samples for source, freshness, cadence, timeout,
permission behavior, fail-closed behavior, and closed-bag coverage.

Required notes:

- Numeric cutoff source tested: `ioreg-smc`, SMC, `powermetrics`, IOReport, or other helper-owned source
- `ProcessInfo.thermalState` role: supplemental-only
- Permission prompt or root requirement
- Reading freshness and timeout behavior
- Parse failure behavior
- Whether the reading covers closed-bag thermal risk well enough
- Recorded max reading age against the 10 second freshness requirement
- 1 second command timeout behavior
- Feasibility of 5 second active sampling and 30 second idle sampling
- Stale, unavailable, permission-denied, and parse-failed cases
- Evidence that fail-closed behavior blocks Closed-Lid Mode before arming or releases it when armed
- Evidence that configured battery floor and macOS thermal-pressure release
  remain visible in the product UI and audit log

Thermal cutoff tests must use mocks or simulated providers. Do not intentionally overheat hardware.

## Codex Early Signal Recheck

Re-check Codex source/docs for any supported signal before `notify`. If no earlier lifecycle signal exists, keep the current process-detected semantics with `notify` only marking turn completion.

Current artifact: [Codex Early Signal Check](codex-early-signal-check.md).

The May 12, 2026 source check found upstream Codex hook events before legacy `notify`: `SessionStart`, `UserPromptSubmit`, and tool hooks provide earlier native lifecycle signals, while `Stop` is a native completion signal before legacy `notify`. AgentWake now installs redaction-safe native Codex hooks while preserving legacy `notify` and process detection as fallback paths. See [Codex Native Hooks](codex-native-hooks.md).

Required artifact:

- Source/docs URLs or repository commit checked
- Check date
- Search terms and files inspected
- Observed `notify` semantics
- Any candidate earlier lifecycle signal found or rejected
- Final conclusion
- Linked TDD update or follow-up issue, if behavior changed or remains blocked

## Issue #7 Closeout

Issue #7 is closed because every failed or inconclusive primitive, helper,
temperature, or Codex assumption now has either:

- an updated TDD finding, or
- a linked follow-up issue with the blocking evidence.

The remaining manual and app-level validation rows are consolidated in
[#120](https://github.com/makeavish/AgentWake/issues/120).
