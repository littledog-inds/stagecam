# Phase 1a Chunk 7 — Controller thermal evidence and rehearsal checks

## Goal and scope

Issue #217 adds evidence for #14, #29 and #39. These hardware checks stay open until the physical runs pass.

## Decisions and layout

- Use the existing thermal observer in `StageCamKit/Sources/StageCamKit/PreviewCoordinator.swift`. Record the first controller sample and each change in the Activity Log. Use the same provider when Woodstock opens.
- Keep the existing policy refresh on every notification. Add no polling, camera commands or changes to recording control.
- Check the log and preview policy in `StageCamKit/Tests/StageCamKitTests/TelemetryObservationIsolationTests.swift`. Keep raw logs, footage and Instruments traces outside Git.

## Acceptance criteria for #217

- The controller logs its initial thermal level and each transition once.
- Automated tests check the exported log and preview policy. Existing recording safety tests still pass.
- Separate procedures specify each kit, the disconnect steps, evidence and pass criteria.

## Collect evidence for each run

1. Record the build, iPad model, iPadOS, camera firmware, formats and planned duration. Use UTC for all times.
2. Check power, storage, the offline show network and the pre-show checklist. Check each camera's recording indicator against the controller.
3. Use **Preferences > Diagnostics, Catalog & Inventory > Export Session Log** before **Start All** and after **Stop All**. For both full shows, also export before each interruption and after recovery.
4. Compare `[thermal] [INFO] controller` entries with command times and memory warnings. Each new controller store logs `initial`. Later changes log `previous` and `current`. Silence during a controller outage gives no thermal evidence.
5. Add a summary to [project-notes.md](../project-notes.md) for each attempt. Include actual duration, the evidence below, missing data and the verdict. Omit device identifiers, addresses, credentials, locations and raw exports.

### Keep a continuous log without leaving Woodstock

Keep a private run folder outside Git. Set `RUN_DIR` to its absolute path. On the paired Mac, set `IPAD` to the device name and `BUNDLE_ID` to the development app's bundle identifier. Check that this command works before the run.

```sh
xcrun devicectl device copy from --device "${IPAD:?}" \
  --domain-type appDataContainer --domain-identifier "${BUNDLE_ID:?}" \
  --source "Library/Application Support/StageCam/session.log" \
  --destination "${RUN_DIR:?}/session-$(date -u +%Y%m%dT%H%M%SZ).log"
```

Copy the log every five minutes from the Mac. Keep Woodstock active during the A12 soak. The log retains about 128 KiB when it reaches 256 KiB. Check for overlapping entries and shorten the interval if needed. If a copy fails or logs have gaps, leave any unsupported result open. Keep these private copies local.

## Four DJI cameras on iPad mini 5 (A12) — #14

Use Pocket 4 Pro, Pocket 3, Action 6 and Osmo Nano. The A20 Pro run and the prior Pocket zoom checks in [#14](https://github.com/littledog-inds/stagecam/issues/14) leave the A12 and preset checks open.

1. With each camera confirmed stopped, apply a supported preset that changes format and color. Check resolution, frame rate and color against both the camera and fresh telemetry. Record both writes (`0x02/0x18` and `0x02/0x42`). `acceptedAwaitingReadback` alone leaves the result open.
2. Start Instruments on the iPad app. Record memory use and SwiftUI redraws during sustained four-pane Woodstock preview.
3. Use **Start All** and check that all four cameras record. Keep the streams active through the planned soak. Record thermal changes and any preview stalls or pauses.
4. Confirm **Stop All** against the current takes. Check all four bodies. Record each camera's start and stop latency in milliseconds and any link loss.

Pass the preset check only with both readbacks. Pass the thermal check only with sustained A12 evidence that throttling and pause preserve links, recordings and group control. Record which levels and controls the run exercised. Leave unobserved cases open. Never force overheating.

## Two consecutive full shows — #29 and #39

**Blocked on GO 3S enrollment.** The controller roster currently supports only DJI cameras and phones. See `ManagedCameraSession` and `StageControllerStore.allGroupSessions`. The GO 3S driver has a factory method but the app never calls it.

Stop unless the roster shows the exact kit and the button reads **Start All (4)**. The kit needs Pocket 4 Pro, Pocket 3, Insta360 GO 3S and an iPhone in Camera Node mode. Four DJI cameras cannot satisfy this gate.

Use the actual show duration for each run. Before the first run, check GO 3S endurance for both shows together. Use the Action Pod or a lower format that passed a separate endurance check. The [design notes](../design.md) cite about 29 minutes standalone and 110 minutes docked at 4K30 in still air. These estimates cannot prove endurance for this kit. Check offline reconnection after a DHCP address change and the manual IP fallback before the runs.

1. Use **Start All**. Check all four bodies and the start summary. Play the LTC chirp after all four start, with nobody performing.
2. Turn off Wi-Fi only on the iPad. Check continuous recording on each body. Rejoin the show network and check fresh recording states.
3. Force quit StageCam on the iPad only. Check all bodies again. Restart StageCam, reconnect and check fresh recording states. Record outage times, recovery times, stalls and unknown states for both interruptions.
4. Play the closing chirp while all four record and nobody performs. Confirm **Stop All** for the current takes. Check every body and the stop summary.
5. Repeat steps 1–4 immediately for the second full show. Use separate run IDs and preserve every split clip.

Never retry an uncertain GO 3S toggle. Keep unknown states unknown. Check the camera directly and record any manual intervention.

Use a separate folder outside the repository for each run. Keep all original clips in its `Footage` folder. Save every available take sidecar separately. A controller restart can interrupt the sidecar history.

Choose an unused output filename. Full audio analysis can need substantial memory on the Mac. From the repository root, run sync without a sidecar to check the original clips.

```sh
swift run --package-path StageCamSync stagecam-sync \
  --clips "${RUN_DIR:?}/Footage" --analysis-window full --out "$RUN_DIR/multicam.fcpxml" --json
```

Check both runs in Final Cut Pro. Record sync method, chirp decode results and measured offsets at the start, middle, end and each file split. Check each angle across both interruptions. Record any missing or misaligned footage. A successful export alone cannot prove sync.

Pass only after two consecutive full runs. Each run must meet all these conditions.

- Both interruptions occurred. Every camera reported a fresh recording state after each recovery.
- All four cameras recorded continuously and all footage synced cleanly.
- The controller started and stopped all four cameras without manual intervention or stop refusals.
- No stall or unknown state remained unresolved.

Record failures before starting a new pair. Check the remaining physical criteria in #39 separately.

## Review

- Xcode 27.3 (27C47). Five focused macOS tests passed across four suites. They cover thermal logs, preview policy, Action 6 recording safety, GO 3S disconnects and iPhone reconnects. The strict OpenCine pin check passed.
- Claude Code found four minor issues in the first review. The changes check refresh counts on unchanged notifications and preview policy on Woodstock activation, capture logs during the soak, require controller recovery and keep footage outside Git. The final patch extends an existing test, so the test count stays unchanged.
- A second Claude review found three rehearsal issues. The procedure now checks GO 3S endurance, uses full audio analysis and keeps Woodstock active during log capture. Local `devicectl` help supports the copy options. Device access remains untested.
- The sync command produced four FCPXML angles from four synthetic MOV files without a take sidecar. This checks the command only. Hardware runs, recovery of real footage and Final Cut Pro checks remain open.
