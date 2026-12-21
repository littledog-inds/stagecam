# Phase 1a · Chunk 4 — Global Start/Stop All, Preferences, Battery Alerts/ETA, Firmware Check & Woodstock Mosaic

Design doc: `../design.md` ("Build plan" → Phase 1a, chunk 4; "Safety rules"; "Firmware watch").
Issue: `#4` · Branch: `chunk4-group-control`

## Goal

Turn StageCam's verified 4-camera DJI foundation (Chunk 2) into a real show-time controller:
1. **Group Start All & confirmed Stop All** powered by `OpenCineMulticam`'s `RecordPlan.make(.start / .stop, policy: .eligibleSubset, ...)` — separate buttons, never toggles, partial-failure isolated (never stops rolling cameras if one fails), with `RecordPlan.isCurrent(in:at:)` revalidation before Stop All executes.
2. **Per-camera battery alerts, remaining record time, and drain-rate ETA** — surface camera `0x02/0x80` remaining record time (`recordRemainingSec`), voltage, observed battery drain-rate ETA (`%/min`), and configurable low-battery warning/critical alerts (visual + one-shot haptic).
3. **Live firmware version & Current/Downlevel check** — send DJI DUML `GetVersion` (`0x00/0x00`) on datalink adopt, compare against a bundled per-model catalog (`FirmwareCatalog`), and flag if firmware changed since the camera's last 3 s capability test.
4. **Preferences screen & keep-awake** — centralize Show Wi-Fi settings, battery alert thresholds & haptics, screen keep-awake (`isIdleTimerDisabled`), Woodstock layout mode (asymmetric editorial vs. symmetric 2×2), and `session.log` export.
5. **Isolated stereo audio meters & Woodstock mosaic polish** — A12-safe isolated `AudioMeterBar` + asymmetric Woodstock split-screen layout matching Jim's editorial reference frames.

## Decisions

| Decision | Choice | Why |
|---|---|---|
| Group planning engine | Real `OpenCineMulticam.MulticamGroup` + `MulticamSnapshot` + `RecordPlan.make(..., policy: .eligibleSubset)` | Reuses OpenCine's battle-tested eligibility/exclusion/fingerprint logic; `.eligibleSubset` ensures 1 offline/unknown camera never blocks the other 3 healthy cameras. |
| Group dispatch | Evaluate `RecordPlan.make`, then dispatch `session.startRecording()` / `session.stopRecording()` concurrently via `withTaskGroup` | Preserves Chunk 2's hardened 10 ms receipt polling, `1200 ms` retransmit, duplicate-`0xDF` guard, and millisecond `Wire Log` while still using OpenCine's `RecordPlan` and `isCurrent` revalidation. |
| Stop All safety | Separate button → confirmation dialog showing target count, camera names, and exclusions → `plan.isCurrent(in:at:)` revalidation before dispatch | Prevents accidentally stopping a newly started/reconnected camera or acting on stale state. |
| Battery ETA | Pure monotonic `BatteryDrainEstimator` requiring ≥ 2% drop over ≥ 60 s while discharging; `nil` while charging or insufficient data | Honest evidence-only estimate; never invents fake minutes right after connect. |
| Low-battery alerts | Configurable warning (default 25%) and critical (default 15%) thresholds, suppressed while charging, one-shot haptic per threshold crossing per camera | Dark-auditorium-safe alerts without spamming haptics every telemetry tick. |
| Firmware query & catalog | Send `0x00/0x00` `GetVersion` on `adoptDatalink`; compare dot-separated numeric versions against bundled `FirmwareCatalog` + compare against `camera.firmwareWhenTested` | Works 100% offline on venue show Wi-Fi; flags surprise firmware changes before a show. |
| Preferences persistence | Stored inside `ShowKit.preferences` (`ControllerPreferences`) with custom `Decodable` defaults | Backwards-compatible with existing `show-kit.json` files on Jim's iPad (zero migration failure). |

## Layout

```
MulticamKit/Sources/MulticamKit/
  CameraModels.swift              Add ControllerPreferences, BatteryAlertLevel, FirmwareStatus,
                                  CameraTelemetry.recordRemainingSeconds / batteryMilliVolts /
                                  batteryEstimatedMinutesRemaining; embed preferences in ShowKit
  FirmwareCatalog.swift           Bundled per-model known-latest DJI firmware table + numeric version
                                  comparator + FirmwareStatus evaluation + drift check
  BatteryDrainEstimator.swift     Pure monotonic battery drain-rate ETA estimator (evidence-only)
  GroupRecordCoordinator.swift    OpenCineMulticam RecordPlan.make(.eligibleSubset) builder,
                                  human-readable exclusions, Stop All plan revalidation,
                                  and concurrent partial-failure-isolated dispatch
  DJIStationSession.swift         Send 0x00/0x00 GetVersion on adoptDatalink, decode recordRemainingSec
                                  + batteryMilliVolts, track BatteryDrainEstimator, persist
                                  firmwareWhenTested on capability test pass
  StageControllerStore.swift      Expose preferences update, group Start All / prepareStopAll /
                                  confirmStopAll, group summary state, and active camera busy guards

App/
  ControllerView.swift            Bottom global Start All / Stop All bar + group banner, asymmetric
                                  Woodstock editorial mosaic option, isolated AudioMeterBar, battery
                                  ETA & low-battery alert styling + one-shot haptics, FW status pill,
                                  keep-awake wiring (`UIApplication.shared.isIdleTimerDisabled`)
  PreferencesView.swift           Dark auditorium Preferences sheet (Show Wi-Fi, battery thresholds,
                                  haptic alert, keep awake, Woodstock layout, session.log ShareLink)

MulticamKit/Tests/MulticamKitTests/
  GroupControlAndTelemetryTests.swift  Tests for RecordPlan.make(.eligibleSubset), partial failure
                                       isolation, Stop All revalidation, BatteryDrainEstimator,
                                       BatteryAlertLevel, FirmwareCatalog comparison & drift,
                                       and backwards-compatible ShowKit preferences decoding
```

## Acceptance criteria

1. Group recording uses `OpenCineMulticam.RecordPlan.make(.start/.stop, policy: .eligibleSubset, ...)` with separate Start All and confirmed Stop All (never toggles, never blocks healthy cameras when one is offline/unknown, never stops rolling cameras on partial failure, revalidates plan via `isCurrent` before Stop All).
2. Per-camera telemetry surfaces `recordRemainingSeconds` (`0x02/0x80 @17`), `batteryMilliVolts`, observed `batteryEstimatedMinutesRemaining`, and configurable warning/critical `BatteryAlertLevel` (suppressed when charging) with auditorium-safe UI + one-shot haptic.
3. `DJIStationSession` queries `0x00/0x00` (`GetVersion`) on connect and `FirmwareCatalog` evaluates Current / Downlevel / Unknown + flags drift since `firmwareWhenTested`.
4. `PreferencesView` consolidates Show Wi-Fi, battery warning/critical thresholds & haptics, keep-awake (`isIdleTimerDisabled`), Woodstock layout mode, and `session.log` export.
5. `ControllerView` provides separate global Start All / confirmed Stop All bar, partial-failure summary, isolated `AudioMeterBar`, and asymmetric Woodstock mosaic layout.
6. `scripts/check-pin.sh --strict`, `scripts/build.sh`, and `scripts/test.sh` pass with zero warnings and comprehensive unit tests.
7. Independent adversarial review (Codex `gpt-6.3-astra` High) completed with all in-scope findings fixed, and live 4-camera Start All / Stop All verified on Jim's iPad mini 5.

## Review

### Round 1 (2026-12-21 — Codex `gpt-6.3-astra` High adversarial review)
Found **16 concrete findings** (2 blockers, 10 majors, 4 minors) — **all 16 fixed**:
- **Stop All safety (Blockers & Major):** Captured `approvedPlan` synchronously inside the confirmation button action before SwiftUI dismisses `isStopAllDialogPresented`; bound `PendingGroupStopPlan` to per-target `TargetTakeToken(connectionGeneration, recordingEpoch)` so stopping and starting a new take while the dialog is open rejects cleanly; re-checked each target's approved token right before dispatch inside each task.
- **Hardware capability gate & banner accuracy (Majors):** Excluded unverified cameras (`!isHardwareVerified`) from group Start All / Stop All with plain-English prompt to tap **Unverified**; tracked explicit `lastGroupOutcomeSucceeded` so partial failures and stale Stop All plans display an orange warning icon instead of green.
- **Layout & telemetry honesty (Majors & Minors):** Replaced `GeometryReader` inside `ScrollView` with a custom SwiftUI `Layout` (`AsymmetricWoodstockRowLayout`) measuring each row's true natural height; cleared connection-scoped battery/firmware telemetry on teardown; updated `BatteryDrainEstimator` strictly on `0x0D/0x02` battery frames (expiring stale ETAs after 180 s); surfaced battery voltage (`V`) on tiles; displayed `< 60 s` remaining record time in seconds (`5s`, not `1m`).
- **Firmware catalog & drift (Majors & Minors):** Returned `.unlisted(reported:)` instead of `.current` for models missing from the catalog or non-strict formats (like `-beta` or mismatched segment counts); preserved `firmwareWhenTested` on failed capability retests; displayed `"· Re-test"` drift warnings independently of catalog status.
- **Observation & tests (Minors):** Added `admissionRevision` on `DJIStationSession` and unified `groupEligibility` single-context evaluation on `StageControllerStore`; expanded unit tests to cover unverified, connected-unknown, take-change Stop All rejection, dialog-dismissal capture, `0x0D/0x02` voltage + ETA freshness, unlisted/beta firmware, and failed-retest baseline preservation (`35/35` tests passing).

### Live hardware verification & Round 2 review (2026-12-21 — iPad mini 5 + 4 DJI cameras + Codex `gpt-6.3-astra` High)
- **Pocket 3 elapsed-second jitter fix (`d7fffb5`):** Live testing caught Pocket 3 emitting `0x02/0x80` and `0x00/0x99` elapsed times out of phase (`14 → 13 → 0`), falsely bumping `recordingEpoch` and blocking Stop All. Fixed so `recordingEpoch` advances only on non-recording → `.recording` transitions and displayed elapsed stays monotonic within a take (`36/36` tests).
- **Automatic BLE `0x07/0x48 00` AP-reset recovery:** Live testing showed a DJI camera stuck in a stale station-mode session ignores BLE `0x07/0x07` identity probes (12.2 s timeout) until `0x07/0x48 00` (`restoreAccessPoint`) resets its Wi-Fi chip. Added automatic model-agnostic `0x07/0x48 00` reset + retry in `DJIAppleStationTransport.commissionToStation`.
- **Codex `gpt-6.3-astra` High review of transport recovery & `README.md` (5 findings, all fixed):**
  - Protected active/recording sessions in `StageControllerStore.addCameraByCommissioning` from being re-commissioned over BLE (regression test added; `37/37` tests).
  - Added a single bounded retry on `restoreAccessPoint` after a 2 s BLE teardown settle to avoid `CBError 7` races if iOS takes > 1 s to close the first BLE link.
  - Corrected `README.md` Stop All partial-failure semantics, iPad-only controller role, and router client-isolation requirement.
- **4-camera hardware sign-off:** Verified live on Jim's iPad mini 5 with Pocket 4 Pro, Pocket 3, Osmo Nano, and Osmo Action 6 — Pocket 3 auto-recovered via `0x07/0x48 00`, and both **Start All (4)** and **Stop All (4)** succeeded across all 4 cameras.

