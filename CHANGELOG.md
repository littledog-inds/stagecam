# Changelog

All notable changes to StageCam are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and StageCam adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-22

Hardware-verified 4-camera live Woodstock multi-angle video monitoring (including Osmo Pocket 3 warm hardware decode while recording), wireless clip and proxy offload, pre-roll frame-rate mismatch protection, camera storage alerts, per-take metadata sidecars, and serialized BLE/subnet safety hardening.

### Highlights

- Simultaneous 4-camera live Woodstock HEVC/AVC mosaic on iPad mini 5 with persistent `Role · Camera` pane labels, A12 thermal guardrails, and a warm hardware `VTDecompressionSession` decoder so Osmo Pocket 3 renders live video both idle and mid-recording with zero camera commands sent while rolling (#13, #61).
- Wireless clip and `.LRF` proxy offload to Apple Photos (iCloud Photos), Files / iCloud Drive, or USB-C SSD with hard recording-safety guards, aggregate storage headroom reservation, and automatic take-sidecar matching (#50).
- Pre-roll Frame Rate Mismatch guard with one-tap FPS alignment, harmonic 2x/4x/8x slow-motion awareness, explicit overrides, camera storage fill bars and `LOW`/`FULL` alerts, serialized BLE commissioning, and Wi-Fi subnet mismatch warnings (#46, #48, #61).
- Per-take metadata sidecars (`show-take.json`, GPX 1.1 `track.gpx`, Final Cut Pro `take.fcpxml` v1.11), live `Mark` cue markers, strictly opt-in GPS tagging, lossless QuickTime/MP4 passthrough metadata injection, and an in-app About StageCam screen (#22, #45).

### Added

- Full-screen `WoodstockMosaicView` (`WoodstockCinemaLayout` edge-to-edge split panes with `2 pt` black seams, persistent `Role · Camera` labels, tap-to-reveal HUD, persistent partial-failure banners) and `LiveVideoStreamController` with `PreviewThermalPolicy` (#13, #61).
- Persistent hardware `VTDecompressionSession` warm decoder (`WarmHardwareVideoDecoder`) for no-periodic-GOP cameras (Osmo Pocket 3) with bounded pending frame queues, handshake AU buffering, codec-aware standalone AVC IDR detection, and `0x41` idle priming (#61).
- Wireless clip and `.LRF` proxy offload (`MediaOffloadService`, `MediaOffloadView`, `App/PrivacyInfo.xcprivacy`) supporting Photos, Files / iCloud Drive, and USB-C SSD export while blocking browse/download whenever any connected camera is recording or unknown (#50).
- Pre-roll `FrameRateAudit` mismatch warning banner, one-tap FPS alignment, harmonic 2x/4x/8x quiet mode, explicit per-camera or global intentional override, and custom camera form-factor silhouettes (#46, #48).
- Prominent camera storage indicators (`StorageAlertLevel`, tile fill bars, `LOW`/`FULL` badges, top-bar counts, critical storage banner, persistent Woodstock pills) and DUML `0xD8` `"Storage full or missing SD card"` refusal mapping (#61).
- Global `BluetoothSerialGate` serializing concurrent BLE commissioning and `ShowSubnetAudit` (`NWPathMonitor`) warning when the iPad is on a different Wi-Fi subnet than saved cameras (#48).
- Saved DJI pre-roll presets (`0x02/0x18`, `0x02/0x42`, ACK-verified while confirmed stopped), `DJICaptureCapabilityProfile`-gated live zoom (`0x02/0xB8`), and two-phase `Connect All` (#13).
- Per-take metadata sidecars (`ShowTakeMetadata`, `FileShowTakeSidecarStore`, `GPXTrackExporter`, `FCPXMLTakeExporter`), live `Mark` cue marker button, strictly opt-in `CoreLocationTaggingProvider`, and `LosslessVideoMetadataInjector` (`AVAssetExportPresetPassthrough`) (#22).
- Dark-auditorium `AboutView` and `AboutInfo` displaying app version, pinned OpenCine SHA, safety summary, safe diagnostic copy, and third-party licenses (#45).
- Verified DJI, Insta360, Zoom, iPhone/Android, and Blackmagic Camera protocol catalog in `docs/reference-repos.md` (#24).

### Changed

- Moved `ProcessInfo.thermalStateDidChangeNotification` monitoring into `StageControllerStore` so thermal pause protects Pocket 3 warm decode even outside Woodstock and newly added sessions inherit the active thermal level (#61).
- Filtered 1 Hz `flip:` and `feed: delivery` trace lines out of `session.log` so four active cameras no longer roll the 256 KB diagnostic log every two minutes (#13).
- Updated `PRIVACY.md` and `Config/Shared.xcconfig` (`NSLocationWhenInUseUsageDescription`, `NSPhotoLibraryAddUsageDescription`) for strictly opt-in location tagging and add-only Photos export (#22, #50).
- Refreshed `README.md`, `ROADMAP.md`, `SECURITY.md`, `THIRD_PARTY_NOTICES.md`, `docs/project-notes.md`, `docs/plans/README.md`, and iPad Simulator screenshots (with AI-disclosed small-club Woodstock demo stills staged only during Debug Simulator capture) (#43).

### Fixed

- Preserved Osmo Pocket 3's opening AVC IDR across connection and Woodstock toggles via warm hardware decode, switched Pocket 3 idle `09/A8` enable to receiver `0x41`, preserved the VT session on non-error dropped/interrupted frames, and decoupled stall detection from recovery command permissions (#61).
- Closed the Pocket 3 BLE link right after Wi-Fi join succeeds and before LAN discovery, and trimmed `0x07/0x07` verification timeout to 8 seconds (#13).
- Blocked live-view stall recovery and `reRegister()` whenever a camera is recording or unknown, capped preview recovery to two attempts, and never called `reRegister()` on Pocket 3 (#22, #61).
- Replaced a closure-literal `async` default parameter on `DJIStationSession.init` with OpenCineCore's named `hostSleep(for:)` to avoid the Xcode 26.6 Swift 6.2 `swift_task_dealloc` crash in CI (#13).

### Internal

- Expanded the `StageCamKit` Swift Testing suite to 75 tests across 9 suites running on macOS host and iPad Simulator with zero compiler warnings (#13, #22, #45, #46, #48, #50, #61).
- Completed multi-round independent Codex `gpt-6.3-astra` High adversarial reviews across every `v0.2.0` feature PR (#13, #22, #45, #46, #48, #50, #61).

## [0.1.0] - 2026-12-21

First public milestone of StageCam, delivering 4-camera DJI station-mode control, coordinated group recording, Woodstock-style mosaic monitoring, battery and firmware telemetry, and full `StageCam` project and open-source hardening.

> [!IMPORTANT]
> **Bundle ID cutover:** `PRODUCT_BUNDLE_IDENTIFIER` changed from `$(BUNDLE_ID_PREFIX).multicam` to `$(BUNDLE_ID_PREFIX).stagecam` prior to `v0.1.0` (#6). Early development builds on physical devices install alongside the previous build; delete the old app and enter your Show Wi-Fi settings once.

### Highlights

- Control up to four hardware-verified DJI cameras (Osmo Pocket 4 Pro, Osmo Pocket 3, Osmo Nano, Osmo Action 6) simultaneously from one iPad over any 5 GHz WPA2 show Wi-Fi network (#2, #4).
- Separate `Start All` and confirmed `Stop All` orchestration built on OpenCine `RecordPlan.make(.eligibleSubset)` with take-epoch protection and partial-failure isolation (#4).
- Dark-auditorium Woodstock mosaic and single-column UI displaying live Wi-Fi link health, stereo audio meters, battery voltage and discharge ETA, remaining card time, and bundled firmware catalog checks (#4).

### Added

- Brand-neutral `CameraSessionController` seam and DJI station-mode driver in `StageCamKit` pinned to OpenCine commit `936570cc38416701be5669f7d33c838b574d478f` (#2).
- Router- and SSID-agnostic Bluetooth Wi-Fi onboarding, automatic BLE-to-Wi-Fi re-join after camera power cycles, and automatic `0x07/0x48 00` AP-reset recovery when a camera stalls in a stale station session (#2, #4).
- Coordinated `Start All (N)` and confirmed `Stop All (M)` via `GroupRecordCoordinator` gated on per-camera 3-second hardware capability verification (#4).
- Evidence-only `BatteryDrainEstimator` (`>= 2%` drop over `>= 60 s`), `0x0D/0x02` cell voltage decoding, `0x02/0x80` remaining card record time, and configurable low-battery warning/critical alerts with one-shot haptics (#4).
- Live DUML `0x00/0x00` firmware queries compared against bundled `FirmwareCatalog`, plus independent re-test drift warnings if firmware changes after verification (#4).
- Dark-auditorium `PreferencesView` (Show Wi-Fi, battery thresholds, haptic alerts, screen keep-awake, Woodstock asymmetric layout toggle, and `session.log` share sheet) (#4).
- Rolling UTF-8 `session.log`, automated iPad Simulator screenshot script (`scripts/screenshots.sh`), and optional GL.iNet Mudi 7 configuration script (`scripts/configure-mudi7.sh`) (#2, #4).
- MIT `LICENSE`, `SECURITY.md`, `PRIVACY.md`, `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `ROADMAP.md`, `.gitleaks.toml`, `renovate.json`, `.githooks/pre-commit`, issue/PR templates, and `littledog-inds` security workflows (#8).

### Changed

- Renamed the Swift package, Xcode project, scheme, app entry point, bundle identifier, scripts, CI, and GitHub repository from `Multicam` to `StageCam` (`StageCamKit`, `StageCam.xcodeproj`, `StageCamApp.swift`) (#6).
- Wrapped narrow Woodstock tile telemetry rows in `ViewThatFits` so battery ETA, remaining card time, and firmware badges never truncate (#4).

### Fixed

- Ignored late `0xDF` replies on retransmitted `startRecording` packets after `0x00` ACK (fixing false refusals on Osmo Pocket 4 Pro and Osmo Action 6) and raised default UDP retransmit delay to `1200 ms` (#2).
- Prevented Osmo Pocket 3 elapsed-second jitter (`0x02/0x80` vs `0x00/0x99`) from bumping `recordingEpoch` and blocking `Stop All` (#4).
- Protected already-connected and actively recording cameras from accidental Bluetooth re-commissioning and added bounded BLE teardown retry during AP reset (#4).

### Security

- Stored Show Wi-Fi passwords exclusively in the iOS Keychain (`AfterFirstUnlockThisDeviceOnly`), never in `show-kit.json`, logs, or git (#2).
- Added strict OpenCine commit-SHA pinning and tracked `DEVELOPMENT_TEAM` leak guards in `scripts/check-pin.sh --strict`, CI, and `.githooks/pre-commit` (#6, #8).

### Internal

- 37 Swift Testing unit tests across 3 suites running on macOS host and iPad Simulator in `.github/workflows/ci.yml` (`macos-26`) (#4, #6).
- Completed independent adversarial code reviews (including Codex `gpt-6.3-astra` High) across Chunks 1, 2, 4, and the StageCam rename (#4, #6).

[Unreleased]: https://github.com/littledog-inds/stagecam/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/littledog-inds/stagecam/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/littledog-inds/stagecam/releases/tag/v0.1.0
