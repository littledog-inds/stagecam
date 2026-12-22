# Changelog

All notable changes to StageCam are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and StageCam adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Highlights

- Pure full-screen Woodstock live HEVC/AVC multi-angle video mosaic with zero-copy `AVSampleBufferDisplayLayer` decode, A12 thermal guardrails, saved DJI pre-roll presets, capability-gated live zoom, and two-phase `Connect All` (#13).
- Per-take metadata sidecars (`show-take.json`, GPX 1.1 `track.gpx`, Final Cut Pro `take.fcpxml` v1.11), live `Mark` cue markers, strictly opt-in GPS location tagging, lossless passthrough QuickTime/MP4 metadata injection, and hardware-diagnosed Pocket 3 live-view and stop stability fixes (#22).

### Added

- Pure full-screen `WoodstockMosaicView` (`WoodstockCinemaLayout` asymmetric split panes with `2 pt` black seams, tap-to-reveal auto-hiding HUD, persistent partial-failure banners) and `LiveVideoStreamController` with `isReadyForDisplay` picture confirmation and `PreviewThermalPolicy` (#13).
- Saved DJI pre-roll presets (`0x02/0x18`, `0x02/0x42`, ACK-verified and command-serialized while confirmed stopped) and `DJICaptureCapabilityProfile`-gated live zoom (`0x02/0xB8`) (#13).
- Two-phase `Connect All` (`connectAllOffline()`: parallel LAN fast path, then serial BLE fallback) in Controls and Woodstock HUD (#13).
- Per-take metadata sidecars (`ShowTakeMetadata`, `FileShowTakeSidecarStore`, `GPXTrackExporter`, `FCPXMLTakeExporter`), live `Mark` cue marker button, strictly opt-in `CoreLocationTaggingProvider` (off by default, rejecting stale or pre-consent fixes), and `LosslessVideoMetadataInjector` (`AVAssetExportPresetPassthrough` with atomic staging) (#22).
- `PreferencesView` controls for Show Title, opt-in GPS tagging, and per-take sidecar export (`Show All Takes` toggle) (#22).
- Verified DJI, Insta360, Zoom, iPhone/Android, and Blackmagic Camera protocol catalog in `docs/reference-repos.md` (#24).

### Changed

- Filtered 1 Hz `flip:` and `feed: delivery` trace lines out of `session.log` so four active cameras no longer roll the 256 KB diagnostic log every two minutes (#13).
- Updated `PRIVACY.md` and `Config/Shared.xcconfig` (`NSLocationWhenInUseUsageDescription`) for strictly opt-in location tagging (#22).

### Fixed

- Closed the Pocket 3 BLE link right after Wi-Fi join succeeds and before the 30-second LAN discovery sweep, and trimmed `0x07/0x07` verification timeout to 8 seconds (#13).
- Stopped running live-view stall recovery or `reRegister()` while a camera is recording, capped preview recovery to two attempts, never called `reRegister()` on Pocket 3, and sent Kaze's hardware-verified `01/01 START -> 09/A8 -> 01/01 IDLE` live-view startup sequence on Pocket 3 (#22).
- Replaced a closure-literal `async` default parameter on `DJIStationSession.init` with OpenCineCore's named `hostSleep(for:)` to avoid the `Xcode 26.6` Swift 6.2 `swift_task_dealloc` crash in CI (#13).

### Internal

- Expanded the `StageCamKit` Swift Testing suite to 46 tests across 5 suites covering live HEVC/AVC parsing, thermal throttling, pre-roll presets, opt-in GPS gating, GPX/FCPXML export, and lossless `.mov` metadata injection (#13, #22).
- Refreshed all four iPad Simulator screenshots (`woodstock-mosaic.png`, `woodstock-ready.png`, `woodstock-recording.png`, `preferences.png`) (#13).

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

[Unreleased]: https://github.com/littledog-inds/stagecam/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/littledog-inds/stagecam/releases/tag/v0.1.0
