# Phase 1a · Chunk 2 — DJI cameras on Mudi 7 `SHOW` network

Design doc: `../design.md` ("Camera drivers and capabilities", "Add-a-camera flow", "Build plan" → Phase 1a, chunk 2).

## Goal

Wrap OpenCine's DJI station-mode stack behind a brand-neutral driver seam in `MulticamKit` so
**StageCam** can commission, connect, reconnect, monitor telemetry, and explicitly start/stop DJI
cameras on the Mudi 7 `SHOW` 5 GHz network (Pocket 4P, Pocket 3, and Osmo Nano — all three verified
stable on `SHOW` channel 149 in Phase 0), backed by a minimal saved kit and Keychain-stored `SHOW`
credentials.

This chunk tests **per-camera** station control and reliability (1 Pocket → both Pockets + Nano)
and diagnoses Pocket 3's intermittent Multiview start-record confirmation timeout observed in
Phase 0. Group Start All / Stop All (`RecordPlan.make`) comes in Chunk 4.

## Root-cause findings from pinned OpenCine (`936570cc`)

1. **No Hotspot Configuration or Location entitlement needed for station mode:**
   - `DJIStationCommissioner` moves cameras onto `SHOW` over BLE while the iPad stays on `SHOW`
     (and automatically sends `Commands.session5310` to wake the Osmo Nano's Wi-Fi).
   - `DjiAppleNetworkDiscovery` reads `DjiAppleSharedWiFiPath.address(hotspot: false)` via
     `getifaddrs("en0")` and probes TCP `7001` across the `/24` subnet — no `CNCopyCurrentNetworkInfo`
     or `NEHotspotConfigurationManager` call required.
   - Only `NSBluetoothAlwaysUsageDescription` and `NSLocalNetworkUsageDescription` are needed in
     `Config/Shared.xcconfig` (`docs/future-work.md` #1, #2).
2. **Pocket 3 intermittent Multiview start-record timeout (`"No confirmation · check camera"`):**
   - In pinned OpenCine `DJICameraSessionAdapter.swift:171-178`, `readbackTimeout = .seconds(3)`
     and `wireTimeout = .seconds(4)` carry the author note:
     `// ponytail: hand-picked; tune against Pocket 3 / Pocket 4 record telemetry on hardware.`
   - When `0x02/0x80` status telemetry lags behind the `0x02/0x02` record ACK on Pocket 3, the
     3 s readback window expires as `.outcomeUnknown` / `.timedOut`.
   - Chunk 2 sets configurable readback/wire timeouts (default `6 s` readback, `5 s` wire) and
     records millisecond stage timestamps (`sent` → `acknowledged` → `confirmed`/`refused`/`unconfirmed`)
     per command so real Pocket 3 hardware runs show exact ACK and telemetry latency.

## Decisions

| Decision | Choice | Why |
|---|---|---|
| Driver architecture | Brand-neutral `CameraDriver` / `CameraSessionController` seam in `MulticamKit`, with `DJIStationSession` implementing it over `DJIControlPort` + `DJICameraSessionAdapter` | Keeps all UI and later `RecordPlan` logic reading capabilities/state, never model names; lets macOS `swift test` exercise full session/reconnect/safety logic with fake transports. |
| Transport split | Platform-neutral `DJIStationTransport` protocol + `#if os(iOS)` `DJIAppleStationTransport` over OpenCine's `DjiAppleBluetoothLink`, `DJIStationCommissioner`, `DjiAppleNetworkDiscovery`, `DjiAppleDatalink`, and `07/07` LAN identity verification | Strict Swift 6 concurrency, deterministic headless tests on macOS, zero OpenCine internal symbol access. |
| Show network secrets | `SecretStore` protocol + `KeychainSecretStore` (`kSecClassGenericPassword`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) | `SHOW` Wi-Fi password never touches UserDefaults, JSON files, logs, or git (`docs/future-work.md` #9). |
| Minimal saved kit | JSON-backed `ShowKitStore` holding saved cameras (`id`, `nickname`, `role`, `family`, `modelName`, `modelId`, `bleIdentifier`, `lastKnownHost`, `capabilities`, `firmwareWhenTested`, `lastTestedAt`) + non-secret `showNetworkSSID` | Enough to persist the recital kit across app restarts and track evidence-based capabilities without building the full catalog yet (Chunk 9). |
| Reconnect & DHCP tolerance | Bounded backoff (`1 s → 2 s → 4 s → 8 s`, max 4 attempts per drop), trying `lastKnownHost` first, then `DjiAppleNetworkDiscovery` subnet probe (excluding hosts in use by sibling cameras), plus manual IP fallback | Survives offline LAN and Mudi 7 DHCP address changes; **never** sends `recordStop()` on disconnect, reconnect, error, or close. |
| Record commands | Explicit `startRecording()` (`Commands.recordStart()`) and `stopRecording()` (`Commands.recordStop()`) via `DJICameraSessionAdapter`, never toggle; unknown state stays `.unknown` | Matches hard safety rules; avoids toggling an unknown state and records stage latencies for Pocket 3 tuning. |
| UI theme | Dark auditorium palette (`Color.black` background, muted high-contrast surfaces/labels) from Chunk 2 onward | Honor the dark/low-brightness auditorium rule on every controller screen from the start. |

## Layout

```
MulticamKit/Sources/MulticamKit/
  CameraModels.swift              CameraCapability, CapabilitySupport, RecordingState,
                                  CameraLinkStatus, CameraTelemetry, CommandTimingEntry,
                                  CameraFamily, KitCamera, ShowKit, CameraSessionController
  ShowKitStore.swift              File/in-memory JSON store for ShowKit + SecretStore / KeychainSecretStore
  DJIStationTransport.swift       Platform-neutral transport protocol + fake-friendly event types
  DJIStationSession.swift         @MainActor DJI session controller over DJIControlPort + DJICameraSessionAdapter
                                  (status decode, explicit start/stop, sequence-matched ACK + 300 ms single UDP
                                  retransmit, no-stop-on-disconnect, bounded reconnect, capability verification)
  DJIAppleStationTransport.swift  #if os(iOS) OpenCineDJIApple implementation (BLE scan, DJIStationCommissioner,
                                  post-join DHCP wait + 07/07 LAN identity check, DjiAppleNetworkDiscovery,
                                  DjiAppleDatalink + 1 Hz keepalive)
  StageControllerStore.swift      @MainActor app controller holding saved kit, active DJI sessions,
                                  show-network config, BLE scan/commissioning flow, manual IP add

MulticamKit/Tests/MulticamKitTests/
  DJIStationSessionTests.swift    Unit tests with deterministic fake transport & clock:
                                  connect/status decode, unknown-state preservation, no-stop-on-disconnect,
                                  explicit start/stop + slow Pocket 3 readback timing, bounded reconnect +
                                  DHCP-IP-change fallback, capability probe, ShowKitStore round-trip

App/
  MulticamApp.swift               Launches ControllerView on iPad, SkeletonView (Camera placeholder) on iPhone
  ControllerView.swift            Dark-mode controller UI: SHOW network sheet, Add DJI Camera sheet
                                  (BLE scan + station join or manual IP), per-camera telemetry & explicit
                                  Start / Stop / Reconnect / Restore AP controls + wire diagnostics

Config/Shared.xcconfig            Add INFOPLIST_KEY_NSBluetoothAlwaysUsageDescription and
                                  INFOPLIST_KEY_NSLocalNetworkUsageDescription
```

## Acceptance criteria

1. Brand-neutral models (`CameraCapability`, `CapabilitySupport`, `RecordingState`, `CameraTelemetry`, `KitCamera`, `ShowKit`), `ShowKitStore`, and `KeychainSecretStore` compile under Swift 6 strict concurrency with unit tests.
2. `DJIStationSession` wraps OpenCine's `DJICameraSessionAdapter` + `DJIControlPort`:
   - Never sends `recordStop` on link loss, disconnect, reconnect, or close.
   - Leaves recording state `.unknown` until the camera reports `0x02/0x80` (`recordingReported == true`), and resets to `.unknown` on disconnect (never fabricates `.stopped`).
   - Sends explicit start/stop commands with configurable readback/wire timeouts and stage-timing diagnostics (for Pocket 3 timeout diagnosis).
   - Reconnects with bounded backoff, trying last known IP first, then subnet discovery (excluding hosts already claimed by sibling cameras), with manual IP override.
3. `#if os(iOS)` `DJIAppleStationTransport` implements BLE discovery (waiting for Bluetooth powered-on), `DJIStationCommissioner` station join (including Nano Wi-Fi wake, post-join DHCP wait + `07/07` LAN identity verification, and AP restore), `DjiAppleNetworkDiscovery` subnet probing, and `DjiAppleDatalink` UDP session (`model.pairingToken`, 1 Hz keepalive, sequence-matched record ACKs + single 300 ms UDP retransmit) without touching OpenCine internal symbols or requiring Hotspot Configuration / Location entitlements.
4. `Config/Shared.xcconfig` includes `NSBluetoothAlwaysUsageDescription` and `NSLocalNetworkUsageDescription`; `SHOW` password is stored only in Keychain.
5. Dark, low-brightness `ControllerView` on iPad supports configuring `SHOW` credentials, adding a DJI camera via BLE station join or manual IP, running explicit per-camera Start / Stop / Reconnect / Restore AP, and viewing live telemetry + command timing diagnostics.
6. `scripts/check-pin.sh --strict`, `scripts/build.sh` (Debug Simulator + Release unsigned Device), and `scripts/test.sh` (macOS + iPad Simulator) all pass with zero warnings.
7. Independent adversarial review completed and all in-scope findings fixed.
8. Hardware verification (on Jim's iPad mini 5 + Mudi 7 `SHOW`): 1 Pocket → both Pockets (+ Osmo Nano) join/reconnect on `SHOW`, show telemetry, start/stop cleanly on physical camera bodies, and keep recording when the iPad disconnects.

## Out of scope (later chunks)

- Group **Start All** / confirmed **Stop All** (`RecordPlan.make`) and keep-awake (`isIdleTimerDisabled`) — Chunk 4.
- GO 3S BLE peripheral driver — Chunk 3.
- iPhone camera mode — Chunk 5.
- LTC chirp & pre-show checklist — Chunk 6.
- Full multi-brand device catalog, accessory links, and firmware watch — Chunk 9.
- Live video previews — Phase 3.

## Review

Verified on `Xcode 27.3 (Build version 27C47)` with `iOS 27.3 Simulator (24C64)`:
- `scripts/check-pin.sh --strict`: `OK (OpenCine 936570cc3841)`
- `scripts/build.sh`: `OK` (Debug Simulator + Release unsigned arm64 Device, 0 warnings)
- `scripts/test.sh`: `OK` (`20/20` tests in `Skeleton` + `DJI Station Session` on macOS host in `0.298 s` and iPad Simulator in `0.220 s`)

### Round 1 (2026-12-21 — independent `adversarial-reviewer`)
Found 4 blockers, 8 majors, 5 minors, 1 nit — **all 18 fixed**:
- Blockers: `adapter.linkDidChange()` → `adapter.sessionDidChange()` on inbound status frames; `scanBLE()` now awaits `waitUntilPoweredOn()` before `link.scan()` and surfaces `unavailableReason`; `openDatalink` passes `model.pairingToken`; `scheduleReconnect` tracks `expectedGen` across retry attempts so attempts 2–4 execute and exhaustion settles to `.disconnected`.
- Majors: added post-join DHCP wait + `07/07` LAN identity check and persisted `stationIdentity`; `openVerifiedDatalink` excludes sibling-claimed hosts before probing `preferred`; sequence/flags/cmdId-matched record ACKs + single `300 ms` UDP retransmit; `runCapabilityTest()` refuses unless `.stopped` and marks uncertain outcomes `.unknown`; reentrancy guard + `PortBridge.isBusy`; `AddDJICameraSheet` shows progress/errors and upserts by `bleIdentifier`; `storageReadout` preserves `0 MB` full-card readouts and Nano internal storage; `restoreAccessPoint` passes `bleAdvertisedName ?? modelName`.
- Minors/Nits: `ShootingMode.fromStatus`; `@Observable` equality diffing for A12; `CameraSessionController` protocol + dead-code removal; `@Observable localStationIP` refreshed on `scenePhase == .active` + non-destructive Keychain read errors; strict ASCII `isValidIPv4`; Remove Camera + Restore AP confirmation dialogs + app-level `StageControllerStore`.

### Round 2 (2026-12-21 — independent `adversarial-reviewer` re-review)
Found 1 blocker, 4 majors, 6 minors (all 11 fixed) and 2 out-of-scope nits (filed in `docs/future-work.md` #11–#12):
- Blocker: `verifyIdentity` drops non-`07/07` frames until identity matches, and `handleInboundFrame` requires `datalink != nil` (plus teardown on failed/cancelled `connect()`) so another camera's telemetry can never contaminate recording state.
- Majors: `submitRecordingCommand` clears `activeRecordAttempt` in `defer` so cancelled commands never lock `PortBridge.isBusy`; `openVerifiedDatalink` tries `preferred` directly before falling back to subnet sweep; `stopBLEScan()` finishes the active `AsyncStream` continuation; `verifyIdentity` checks `Task.checkCancellation()` and throwaway `probeForIdentity` sockets no longer send `completeRegistration()`.
- Minors: `connect()` resets to `.disconnected` on cancellation; `scheduleReconnect` guards `reconnectTask = nil`; `isTestingCapabilities` disables Start/Stop during 3 s hold and treats `.notSent` as `.unknown`; `ShowNetworkSheet` shows `lastError` and writes Keychain before JSON; `AddDJICameraSheet` disables interactive dismiss while busy and `addCameraByManualIP` deduplicates by host; DHCP polling retries across transient subnet errors; `audioLevels` split into its own `@Observable` property and `0x04/0x05` skips `syncTelemetry`; added 5 new unit tests (`20/20` total).

Hardware verification (AC8 — iPad mini 5 + Mudi 7 `SHOW` with Pocket 4P / Pocket 3 / Osmo Nano): pending live run on deployed build.
