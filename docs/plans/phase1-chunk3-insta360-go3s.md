# Phase 1a Chunk 3: Insta360 GO 3S Bluetooth (`CE80` GPS Remote) driver

Tracked in GitHub issue `#26` (Epic `#39`, milestone `v0.3.0`).

## Goal

Implement a clean-room MIT Insta360 `CE80` GPS Remote BLE peripheral driver inside `StageCamKit` behind `CameraSessionController` and `GroupRecordableSession`, enforcing strict unknown-state safety for toggle-style shutters and coexisting cleanly with DJI `CBCentralManager` and Wi-Fi station sessions.

## Key decisions

1. **Clean-room `CE80` peripheral architecture:** Advertise GATT service `CE80` (`CE81` camera writes, `CE82` remote notifications, `CE83` remote info `[0x01, 0x02]`) using `CBPeripheralManager` on `.main` so ATT read/write responses are synchronous and never contend with OpenCine's DJI `CBCentralManager` queue. Lazy initialization ensures DJI-only rigs incur zero peripheral overhead, and omitting `CBPeripheralManagerOptionRestoreIdentifierKey` by default prevents iOS background-mode crashes in foreground-only builds.
2. **Strict unknown-state shutter gate:** Because `CE82` shutter (`FC EF FE 86 <seq> 03 01 02 00`) is a toggle trigger, `startRecording()` refuses (`.notSent`, zero BLE packets sent) whenever `telemetry.recording != .stopped`, and `stopRecording()` refuses whenever `!telemetry.recording.isConfirmedRecording`. Any timeout or disconnect after a toggle transitions recording state to `.unknown` and starts a post-toggle cooldown.
3. **Honest `CE81` display parsing:** Active recording is confirmed only from explicit elapsed recording timers (`.HH:MM:SS`, `.MM:SS`, or `REC HH:MM:SS`). Idle state is confirmed only from explicit capture-mode display frames (video format like `4K|30`, photo like `72MP`, timelapse). Bare remaining-runtime timers (`01:45:00`), shot counts, and `0x02` heartbeats never fabricate `.recording` or `.stopped`.
4. **Multi-vendor `GroupRecordCoordinator`:** Generalize `GroupRecordCoordinator` via `GroupRecordableSession` (preserving concrete `[DJIStationSession]` overloads) so `Insta360GPSRemoteSession` participates safely alongside DJI cameras in `Start All` and confirmed `Stop All` via `OpenCineMulticam.RecordPlan.make(.eligibleSubset)` with `TargetTakeToken` binding.
5. **Opt-in GPS injection:** `isGPSInjectionEnabled` defaults to `false`; zero `0x83` NMEA `$GPRMC` frames are built or transmitted unless explicitly enabled, and coordinates are never logged.

## Layout

- `StageCamKit/Sources/StageCamKit/Insta360CE80Protocol.swift`: pure Foundation `CE80` wire codec, button sequence counter, optional opt-in GPS `$GPRMC` frame codec, and strict `CE81` camera notification/timer parser.
- `StageCamKit/Sources/StageCamKit/Insta360GPSRemoteTransport.swift`: platform-neutral `Insta360BLEPeripheralTransport` protocol + `#if canImport(CoreBluetooth)` `Insta360CoreBluetoothPeripheralTransport`.
- `StageCamKit/Sources/StageCamKit/Insta360GPSRemoteSession.swift`: `@MainActor @Observable` session conforming to `CameraSessionController` and `GroupRecordableSession`.
- `StageCamKit/Sources/StageCamKit/GroupRecordCoordinator.swift`: `GroupRecordableSession` generalization for multi-vendor Start All / confirmed Stop All.
- `StageCamKit/Tests/StageCamKitTests/Insta360GPSRemoteTests.swift`: comprehensive Swift Testing suite covering wire framing, malformed packets, unknown-state safety, telemetry transitions, disconnect/staleness safety, generation-bound 3 s capability test, opt-in GPS, and multi-vendor group control.

## Acceptance criteria (`#26`)

- `StageCamKit` implements a `CE80` BLE peripheral transport behind `CameraSessionController` without breaking active DJI BLE central/Wi-Fi station sessions.
- Start/stop commands enforce the hard unknown-state rule: never guess stopped or send a second toggle when recording state is unconfirmed.
- Recording timer telemetry drives confirmed `.recording` state and participates safely in `Start All` and confirmed `Stop All`.
- Unit tests cover state transitions, disconnect-never-stops safety, and unknown-state isolation; physical GO 3S hardware verification alongside DJI cameras remains pending physical bench access.

## Out of scope

- UI integration in `ControllerView.swift` / `StageControllerStore.swift` (kept untouched for parallel PR merge cleanliness).
- Direct `BE80` / TCP `6666` Insta360 X-series/Luna control (tracked in `#33`).
- Wake-on-BLE iBeacon advertisement rotation (future enhancement once physical GO 3S bench captures confirm wake behavior).

## Review

- **Toolchain:** `Xcode 27.3` (`Build version 27C47`), macOS host `swift test` + iPad Simulator `xcodebuild test` (`73 tests in 8 suites`, including 15 new tests in `Chunk 3 Insta360 GO 3S CE80 GPS Remote`), `scripts/check-pin.sh --strict`, and `scripts/build.sh` (Simulator Debug + unsigned arm64 Device Release WMO) all pass.
- **Adversarial review (Codex CLI `gpt-6.3-astra`, `high` reasoning effort):**
  - **Round 1 (8 P1, 3 P2 — all resolved):** kept elapsed-second timer ticks from bumping `admissionRevision` / invalidating `Stop All`; enforced telemetry freshness directly at command dispatch and group snapshot evaluation; gated connection/telemetry/control on expected `CE81 0x07` camera identifier; generated distinct per-instance `CameraSessionID`; bound capability-test Stop to `recordingEpoch`; rejected ambiguous display frames carrying malformed recording markers; processed state changes immediately after toggle confirmation (and armed pending toggle before `sendNotification`); prevented caching GPS frames in readable `CE82` payload; tore down GATT service on `stopAdvertising()` for clean local reconnect; excluded Photo mode from Start/capability/group Start All; started staleness monitor automatically on Bluetooth radio recovery.
  - **Round 2 (6 P1, 3 P2, 1 P3 — all resolved):** bound hardware verification to the physical camera that passed (`bleIdentifier` + `bleAdvertisedName`); treated significant backwards timer jumps as replacement takes bumping `recordingEpoch`; expired stale prior telemetry before applying fresh timer packets; pinned capability test to initial confirmed take epoch; cleared stale idle state on ambiguous recording markers; tightened idle mode parser to strict vocabulary tokens; invalidated cached mode/recording state after `cycleMode()`; reset prior advertising on repeated `connect()`; checked `central.maximumUpdateValueLength` before `updateValue`; carried rounded GPS minutes (`60.0000` -> next degree) in NMEA `$GPRMC`.
  - **Round 3 (5 P1, 4 P2 — all resolved):** tightened timer parser to reject conflicting extra words (`ERROR REC 00:00:05`, `NOT REC 00:00:05`); rejected `PHOTO TIMELAPSE` regardless of token order; checked `Task.isCancelled` before transmitting shutter/mode packets; enforced `commandConfirmationTimeout` deadline inside `applyStatusUpdate`; invalidated take tokens on `1 -> 0` timer resets; preserved uncertain-toggle cooldown across reconnects; cleared stale `.photo` mode when a recording timer arrives; stopped late `didStartAdvertising` callbacks after local disconnect; isolated cached `CE82` read payloads per central.
- **Physical hardware check:** Not run on physical Insta360 GO 3S hardware in this session; tracked explicitly as unchecked on `#26`.
