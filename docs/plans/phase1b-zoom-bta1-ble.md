# Phase 1b · Zoom H4essential & Q8n-4K BTA-1 BLE Driver

Design doc: `../design.md` ("Microphones and audio" → Zoom recorders; "Safety rules").
Protocol doc: `../protocols/zoom-bta1.md`
Issue: `#32` · Branch: `feat/zoom-bta1-ble-driver`

## Goal

Establish a clean-room, MIT-licensed Zoom BTA-1 Bluetooth LE protocol guide and driver (`ZoomBLEDriver` / `ZoomBTA1Session`) in `StageCamKit` that integrates behind `CameraSessionController` and `GroupRecordableSession` alongside active DJI Wi-Fi station-mode cameras, while strictly guarding uncaptured hardware opcodes until physical PacketLogger / Android HCI snoop captures are recorded.

1. **Honest clean-room protocol documentation (`docs/protocols/zoom-bta1.md`):** Document known Zoom BTA-1 ecosystem facts (from `docs/reference-repos.md` and vendor docs), standard Bluetooth SIG metadata services, provisional vendor GATT/opcode tables for Zoom H4essential and Zoom Q8n-4K, and a reproducible macOS PacketLogger / Android HCI snoop capture workflow with strict `wire-confirmed` vs `provisional-awaiting-capture` tags.
2. **Provisional opcode guard (`ZoomBTA1Protocol.swift`):** Prevent any uncaptured/provisional profile from transmitting blind command bytes to a recorder, and reject any profile whose Start and Stop opcodes are identical (never toggle blindly).
3. **Platform-neutral BLE transport seam + CoreBluetooth adapter (`ZoomBTA1Transport.swift`):** Decouple BLE scanning, GATT discovery, characteristic reads/writes, and notifications from session state so macOS `swift test` exercises every state transition deterministically while iOS/macOS CoreBluetooth runs cleanly beside DJI Wi-Fi sessions.
4. **Hard-safety `ZoomBTA1Session` (`ZoomBLEDriver`) + heterogeneous group seam (`ZoomBTA1Session.swift`):** Implement `CameraSessionController` and `GroupRecordableSession`, separate Start/Stop commands, telemetry decoding (recording timer, battery + observed drain ETA, SD media/storage, audio levels, firmware), disconnect-never-stops safety, unknown-state isolation, independent 3-second hardware capability verification, and `OpenCineMulticam` `RecordPlan.make(.eligibleSubset)` group control alongside `DJIStationSession`.

## Decisions

| Decision | Choice | Why |
| --- | --- | --- |
| Evidence honesty | Default H4essential and Q8n-4K profiles ship as `.provisionalAwaitingCapture` with `nil` vendor UUIDs/opcodes; `ZoomBTA1CommandGuard` blocks all transport writes until a `.wireConfirmed` profile is supplied | Zero fabricated hardware claims and zero risk of blasting guessed bytes at an uncaptured recorder. |
| Codec extensibility | `ZoomBTA1FrameCodec` protocol + clean-room `ZoomBTA1StandardCodec` | Lets future wire-confirmed H4essential and Q8n-4K captures plug in exact framing/TLV decoders without changing session safety logic. |
| Group-control seam | Define `GroupRecordableSession: CameraSessionController`, conform `DJIStationSession` and `ZoomBTA1Session`, and add heterogeneous `[any GroupRecordableSession]` overloads in an extension on `GroupRecordCoordinator` | Keeps edits to existing shared files minimal/zero while proving real mixed DJI Wi-Fi + Zoom BLE `OpenCineMulticam.RecordPlan.make(.eligibleSubset)` group recording. |
| BLE concurrency with DJI | Dedicated `CBCentralManager(queue: .main)` in `ZoomBTA1CoreBluetoothTransport` preserving BLE packet ordering; optional `BluetoothSerialGate` acquired only during connect/reconnect and released immediately | Zoom BLE connections stay live alongside DJI 5 GHz station Wi-Fi links without blocking DJI BLE commissioning or reordering notifications. |
| Swift 6.2 CI rule | Use OpenCineCore's named `hostSleep(for:)` default parameter instead of closure-literal `async` defaults | Avoids `swiftlang/swift#92017` `swift_task_dealloc` crash on Xcode 26.6 (`macos-26` CI). |
| Camera family modeling | Add minimal `case zoomBTA1` to `CameraFamily` (`CameraModels.swift`) and `.audioRecorder` badge handling in `ControllerView.swift` | Keeps `KitCamera.family` domain-accurate without misclassifying Zoom recorders as DJI/Insta360. |

## Layout

```
docs/
  protocols/zoom-bta1.md                    Clean-room GATT/opcode map, evidence tags, PacketLogger & HCI snoop workflow
  plans/phase1b-zoom-bta1-ble.md            This implementation plan & review log

StageCamKit/Sources/StageCamKit/
  CameraModels.swift                        Minimal 1-line addition: `CameraFamily.zoomBTA1`
  ZoomBTA1Protocol.swift                    Models, evidence tags, GATT profiles, provisional opcode guard, frame codec
  ZoomBTA1Transport.swift                   Platform-neutral BLE transport/link protocols + CoreBluetooth implementation
  ZoomBTA1Session.swift                     `ZoomBTA1Session` (`ZoomBLEDriver`), `GroupRecordableSession`, heterogeneous `GroupRecordCoordinator` extension

App/
  ControllerView.swift                      Minimal `CameraBrandBadge` `.zoomBTA1` case & recorder glyph

StageCamKit/Tests/StageCamKitTests/
  ZoomBTA1DriverTests.swift                 Unit tests covering codec, provisional guard, telemetry, disconnect safety, unknown-state isolation, 3 s gate, and mixed DJI+Zoom group control
```

## Acceptance Criteria

1. `docs/protocols/zoom-bta1.md` documents the clean-room Zoom BTA-1 GATT/opcode map, capture workflow (macOS PacketLogger / Android HCI snoop), and honest `wire-confirmed` vs `provisional-awaiting-capture` evidence tags without fabricating hardware captures.
2. `ZoomBLEDriver` (`ZoomBTA1Protocol.swift`, `ZoomBTA1Transport.swift`, `ZoomBTA1Session.swift`) conforms to `CameraSessionController` and `GroupRecordableSession`, supports BLE discovery/connection alongside DJI Wi-Fi, explicit non-toggle Start/Stop commands, telemetry decoding, provisional opcode guarding, disconnect-never-stops safety, unknown-state isolation, and a 3-second hardware verification gate.
3. `StageCamKitTests/ZoomBTA1DriverTests.swift` thoroughly tests mock BLE frames, telemetry parsing, provisional opcode blocking, disconnect-never-stops safety, unknown-state isolation, capability verification gate, and heterogeneous DJI + Zoom partial-failure-isolated group control.
4. `scripts/check-pin.sh --strict`, `scripts/test.sh`, and `scripts/build.sh` pass with zero errors and zero warnings.
5. Independent Codex adversarial review (`gpt-6.3-astra`, high reasoning) completed with all confirmed P1/P2 findings resolved and re-verified.

## Out of Scope

- Physical Zoom H4essential and Zoom Q8n-4K PacketLogger / Android HCI snoop captures (tracked as remaining physical hardware criterion on Issue `#32`).
- Atomos UltraSync BLUE / AirGlu BT proprietary BLE timecode integration (mutually exclusive with Zoom remote control; proprietary SDK prohibited).
- Full UI Add-a-Camera Zoom wizard and data-driven gear inventory (`#34`).

## Review

- **Toolchain:** `Xcode 27.3 (Build version 27C47)`
- **Verification gates:**
  - `./scripts/check-pin.sh --strict`: `OK (OpenCine 936570cc3841)`
  - `./scripts/test.sh`: `109/109` tests passing across `12` suites on both macOS host (`swift test`) and iPad Simulator (`xcodebuild test`), including `10` tests in `Zoom BTA-1 BLE Driver`
  - `./scripts/build.sh`: iOS Simulator Debug + unsigned arm64 iOS Device Release build passing with zero errors and zero warnings
- **Adversarial review (2026-12-22 — independent read-only `adversarial-reviewer` subagent; local `codex review` permission prompt timed out unattended):**
  Found **13 findings (6 P1, 6 P2, 1 P3 bundle) — all 13 fixed and regression-tested:**
  - **Group-control Stop All safety (P1 #1, #2):** Excluded `hasRecorderError` recorders from `OpenCineMulticam.RecordPlan.make` via `.unavailable(.notReady)` so an errored Zoom never lands in `Stop All` targets and rejects Stop for rolling sibling cameras; gated `mediaState` unavailability only when NOT actively recording so a rolling Zoom whose SD fills/errors mid-take can still be stopped by `Stop All`.
  - **Command ACK race & write timeout (P1 #3, #5):** Registered `awaitingAckKeys` BEFORE awaiting `handle.writeCommand` so synchronous/fast ACK/NACK notifications ahead of ATT Write Response are never dropped; enforced `TimingPolicy.wireTimeout` around BLE writes; added cancellation handlers to `connect()`, `waitForResolvedBluetoothState`, `writeCommand`, and `readCharacteristic`; verified characteristic `.write` / `.writeWithoutResponse` properties before writing.
  - **CoreBluetooth token isolation & UUID safety (P1 #4, #6; P2 #7, #11; P3 #13):** Token-guarded `scanRecorders`, `PendingConnection`, and `ZoomBTA1CoreBluetoothHandle` so stale cancel/termination/close callbacks cannot tear down live replacement operations; added strict 16/32/128-bit hex Bluetooth UUID validation before `CBUUID(string:)`; scoped required TX/RX characteristics strictly to `requiredServiceUUID` and awaited `didUpdateNotificationStateFor` CCCD confirmation before exposing the link handle; surfaced UltraSync BLUE advertisements before the name filter; added dedicated `.connectionFailed` error case.
  - **Reconnect, 3 s gate, staleness & codec hardening (P2 #8, #9, #10, #12):** Acquired `BluetoothSerialGate` during `scheduleReconnect` and retired the dropped generation immediately on link loss; verified `recordingEpoch == testStartEpoch` after the 3 s hold so an early self-stop cannot falsely pass Stop verification; cleared `isRecorderTransitioning` and `hasRecorderError` on stale telemetry expiration; clamped storage fields to `UInt32.max - 1`, collapsed whitespace-only ACK detail to `nil`, and excluded legacy non-BTA-1 `"H4n"` names from `.h4Essential` resolution.
  - **Docs accuracy (P3 #13):** Added `stagecam-architecture` evidence tag and complete ATT discovery response / Find Information opcodes (`0x04`/`0x05`/`0x09`/`0x11`) to `docs/protocols/zoom-bta1.md`, and matched `CBCentralManager(queue: .main)` in this plan.
