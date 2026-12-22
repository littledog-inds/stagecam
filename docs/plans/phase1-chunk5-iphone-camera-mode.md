# Phase 1a Chunk 5: iPhone Camera Mode with Fragmented Local Recording & LAN Control

Issue: `#27` (Epic `#39`, Milestone `v0.3.0`)

## Goal

Enable the universal StageCam iOS/iPadOS app to run on an iPhone as a local-LAN Camera Node that records crash-safe fragmented QuickTime movies (`movieFragmentInterval`) directly on-device, advertises over Bonjour (`_stagecam._tcp`) with manual `IP:port` fallback, streams live telemetry and optional low-bitrate preview frames, exposes physical rear lens selection, and participates alongside DJI cameras in `Start All` and confirmed `Stop All`.

## Key decisions

- **Clean MIT local-LAN protocol (`PhoneCameraProtocol.swift`):** 10-byte length-prefixed binary framing (`STCM` magic, protocol version `1`, frame kind `0x01` JSON control / `0x02` binary JPEG preview, 2 MB payload cap) over TCP advertised via Bonjour `_stagecam._tcp` with TXT metadata (`nodeID`, `name`, `model`, `port`) and optional Keychain-stored LAN passcode validated in constant time.
- **Hard recording safety:** `startRecording` and `stopRecording` are strictly separate idempotent commands (never a toggle). Disconnecting a controller, losing Wi-Fi, or stopping the LAN server never stops an active recording on the iPhone node. Reconnecting re-syncs `.recording` state immediately from the node's `welcome(status:)` frame. Unknown recording state stays `.unknown` until explicit confirmation.
- **Crash-safe fragmented recording (`App/PhoneCameraRecorder.swift`):** Uses `AVCaptureSession` + `AVCaptureMovieFileOutput` with `movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)` (configurable 2 s / 5 s / 10 s) so a dead battery, thermal shutdown, or app kill preserves footage up to the last written fragment. Physical lens switches and format changes are blocked while recording to prevent AVFoundation input-swap interruptions.
- **Multi-vendor group integration (`GroupRecordSession`):** Both `DJIStationSession` and `PhoneCameraSession` project onto `OpenCineCore.CameraSnapshot` so `OpenCineMulticam.RecordPlan.make(.eligibleSubset)` and `isCurrent(in:at:)` coordinate DJI and iPhone cameras uniformly with per-take `(connectionGeneration, recordingEpoch)` stop-token binding.
- **Low-glare auditorium UI, inline preview & role override:** `App/PhoneCameraView.swift` provides live preview, pitch-black Dim mode (keeping `isIdleTimerDisabled = true`), tally header, lens pills, telemetry, local manual Start/confirmed Stop, and clip export. On the controller, `WoodstockPhoneCameraTile` offers an immediate `Show Live Preview` / `Hide Preview` toggle and expandable single-camera preview sheet right on the main Controls screen (independent of full-screen Woodstock mosaic). `DeviceRoleOverride` (`Auto` / `Controller` / `Camera Node`) lives in Preferences and Camera Node Settings (disabled while recording).
- **Info.plist & privacy hygiene:** Added `Config/Info.plist` (`NSBonjourServices` `_stagecam._tcp`) merged with `Config/Shared.xcconfig` (`NSCameraUsageDescription`, `NSMicrophoneUsageDescription`, `NSLocalNetworkUsageDescription`) and updated `PRIVACY.md`.

## Layout

- `StageCamKit/Sources/StageCamKit/PhoneCameraProtocol.swift` — framing codec, incremental decoder, separate commands/events, telemetry/lens models, constant-time auth helper
- `StageCamKit/Sources/StageCamKit/PhoneCameraTransport.swift` — testable client & server transport protocols
- `StageCamKit/Sources/StageCamKit/PhoneCameraAppleTransport.swift` — `NWBrowser` / `NWConnection` / `NWListener` implementation
- `StageCamKit/Sources/StageCamKit/PhoneCameraServer.swift` — Camera Node TCP server, auth gating, telemetry push, backpressure-safe preview fan-out
- `StageCamKit/Sources/StageCamKit/PhoneCameraSession.swift` — controller-side driver conforming to `CameraSessionController` & `GroupRecordSession`
- `StageCamKit/Sources/StageCamKit/DeviceRole.swift`, `CameraModels.swift`, `GroupRecordCoordinator.swift`, `StageControllerStore.swift` — backward-compatible role override, `KitCamera` optional LAN fields, mixed-vendor group control & Bonjour discovery
- `App/PhoneCameraRecorder.swift`, `App/PhoneCameraView.swift`, `App/StageCamApp.swift`, `App/ControllerView.swift`, `App/PreferencesView.swift`, `App/WoodstockMosaicView.swift`
- `StageCamKit/Tests/StageCamKitTests/PhoneCameraTests.swift`

## Acceptance criteria

- [x] iPhone camera mode records locally using `AVCaptureSession` + `AVCaptureMovieFileOutput` with `movieFragmentInterval` set (default 2 s) so a battery drop or app kill preserves footage up to the last fragment.
- [x] Controller iPad discovers iPhone nodes over Bonjour (`_stagecam._tcp`) with manual IP:port fallback and reconnect without interrupting an active recording.
- [x] iPhone camera mode exposes lens selection (Ultra Wide / Wide / Telephoto), live preview feed, battery/storage/thermal telemetry, and `Start All` / confirmed `Stop All` integration.
- [x] Includes `NSCameraUsageDescription`, `NSMicrophoneUsageDescription`, `NSBonjourServices`, device role override in Preferences, `PRIVACY.md` update, and unit tests for protocol/reconnect safety.

## Out of scope

- Physical multi-hour iPhone endurance soak & Final Cut Pro drift check (tracked in Chunk 7 `#29`).
- Android Camera2 companion node speaking the same protocol (tracked in `#31`).

## Review

- **Toolchain:** `Xcode 27.3` (`Build 27C47`), `scripts/check-pin.sh --strict`, `scripts/build.sh` (iOS Simulator Debug + unsigned arm64 iOS Device Release), `scripts/test.sh` (66 tests in 9 suites passing on both macOS host and iPad Simulator).
- **Codex Adversarial Review (`gpt-6.3-astra`, `high` reasoning effort):**
  - **Round 1 (7 P1, 6 P2):** Fixed `admissionRevision` stability across 1 Hz elapsed-time ticks, `expectedTakeID` binding on remote `stopRecording`, capability-test take-ID guard, local Stop confirmation take binding, strict Bonjour UUID identity isolation, `isRecordingTransitionInFlight` gating, actual hardware capture format readback, single-pass wire-order status application, async `NWListener` failure propagation, thermal reapplication of preview demand, clearing stale preview frames on thermal pause, full clip export pagination, and unique UTC+takeID `.mov` output filenames.
  - **Round 2 (5 P1, 7 P2):** Fixed `requireStopped` guard so capability tests never hijack an operator's active take, bound individual tile Stop dialogs to `expectedTakeID`, rejected conflicting server commands while `isRecordingTransitionInFlight`, gave every `PhoneCameraSession` a distinct `CameraSessionID`, marked recording `.unknown` on unconfirmed command timeouts, restarted telemetry on listener recovery, removed synthetic wall-clock timecode until real `AVCaptureTimecodeGenerator` track support lands, applied `AVCaptureDevice.RotationCoordinator` orientation to movies and previews, required video input + movie output before marking `isConfigured`, scoped DJI manual IP deduplication to `.djiStation`, subscribed `ControllerView` to thermal notifications for inline previews, and bound Bonjour stream termination cleanup to the owning `NWBrowser` instance.
