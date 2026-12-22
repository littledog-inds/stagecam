# StageCam

StageCam is a universal iPad and iPhone app that controls multiple cameras from different vendors on one screen. Switching between three or four separate vendor apps breaks down during live shoots. StageCam combines Bluetooth Wi-Fi onboarding, live multi-angle video, battery, storage, and firmware telemetry, frame-rate checks, wireless clip offload, coordinated recording, and per-take metadata in one dark-auditorium interface.

The app wraps a pinned revision of [OpenCine](https://github.com/erik-sutton95/OpenCine) inside a brand-neutral Swift 6 package (`StageCamKit`). Camera drivers stay isolated from the SwiftUI shell and recording safety rules so DJI, Insta360, iPhone, Android, and future audio/video drivers share one control surface. A local Mac post-production sync and editing pipeline (100% on-device, zero cloud uploads) is planned for Phase 2.

## Screenshots

| Full-screen Woodstock video mosaic | Controls (all 4 rolling) | Controls (ready) | Preferences |
|---|---|---|---|
| ![StageCam pure full-screen Woodstock multi-angle video mosaic](docs/screenshots/woodstock-mosaic.png) | ![StageCam controls with all four DJI cameras actively recording](docs/screenshots/woodstock-recording.png) | ![StageCam controls with four connected DJI cameras ready to record](docs/screenshots/woodstock-ready.png) | ![StageCam dark auditorium Preferences sheet](docs/screenshots/preferences.png) |

Captured on the iPad mini Simulator with `scripts/screenshots.sh`, which drives `StageControllerStore` using a Debug-only DUML telemetry fixture. The four live-club camera frames shown inside the Woodstock mosaic screenshot are **AI-generated demo stills** (`docs/screenshots/demo-stills/`, marked `DEMO · AI-GENERATED STILLS`) staged only during Simulator screenshot runs; they never ship in Release binaries or appear on physical hardware.

## Current status

StageCam `v0.2.0` runs on an iPad mini 5 (`iPadOS 26`) controlling four DJI cameras simultaneously with live multi-angle video previews.

Shipped on `main` (`v0.2.0`):
- Universal iOS/iPadOS 26 Swift 6 app (`StageCam`) and `StageCamKit` package pinned to exact OpenCine commit `936570cc3841`, verified by `macos-26` CI.
- Router- and SSID-agnostic DJI Wi-Fi station mode, globally serialized Bluetooth provisioning (`BluetoothSerialGate`), automatic BLE-to-Wi-Fi re-join after camera reboots, automatic `0x07/0x48 00` AP-reset recovery, two-phase `Connect All` (parallel LAN fast path, then serial BLE fallback), and live Wi-Fi subnet mismatch warnings (`ShowSubnetAudit` + `NWPathMonitor`).
- Pure full-screen Woodstock live HEVC/AVC video mosaic (`WoodstockCinemaLayout` edge-to-edge panes, persistent `Role · Camera` cell labels, tap-to-reveal HUD, `AVSampleBufferDisplayLayer` zero-copy decode, A12 `PreviewThermalPolicy`), plus a persistent hardware `VTDecompressionSession` warm decoder for Osmo Pocket 3 so live video renders both idle and mid-recording with zero camera commands sent while recording.
- Coordinated `Start All` and confirmed `Stop All`, saved DJI pre-roll presets (`0x02/0x18`, `0x02/0x42`), capability-gated live zoom (`0x02/0xB8`), and pre-roll Frame Rate Mismatch warnings with one-tap FPS alignment, harmonic 2x/4x/8x slow-motion awareness, and explicit overrides.
- Battery voltage and discharge ETA, configurable low-battery alerts, prominent camera storage fill bars and `LOW`/`FULL` alerts (plus DUML `0xD8` SD-card full error mapping), bundled DJI firmware catalog checks with re-test drift warnings, stereo audio meters, screen keep-awake, Preferences, and an in-app About StageCam & third-party licenses screen.
- Per-take metadata sidecars (`show-take.json`, GPX 1.1 `track.gpx`, Final Cut Pro `take.fcpxml` v1.11), live `Mark` cue markers, strictly opt-in CoreLocation GPS tagging (off by default), lossless QuickTime/MP4 passthrough metadata injection, and wireless clip / `.LRF` proxy offload to Apple Photos (iCloud Photos), Files / iCloud Drive, or USB-C SSD with hard recording-safety guards.

Planned next (`v0.3.0`, `v0.4.0`, and `Phase 2`):
- Insta360 GO 3S Bluetooth control (`#26`), iPhone camera node mode (`#27`), custom iOS SMPTE 12M LTC audio sync chirp and pre-show checklist (`#28`), and two full-length 4-camera endurance rehearsals (`#29`).
- Controls polish, inline Controls live previews (`#52`), Woodstock direct gestures, custom preset CRUD, Auditorium Dim Mode, expanded OpenCine DJI controls, multi-lens selector, and tally LED / beep mute (`#15` to `#20`, `#30`).
- Android Camera2 companion node (`#31`), Zoom BTA-1 BLE driver (`#32`), extra Insta360 models (`#33`), gear inventory (`#34`), and local Mac post-production sync, FCPXML multicam export, and on-device AI editing (`#35` to `#37`).

See [ROADMAP.md](ROADMAP.md) for release milestones, [docs/plans/README.md](docs/plans/README.md) for the chunk tracker, and [GitHub Issues](https://github.com/littledog-inds/stagecam/issues) for active work.

## Supported hardware

| Device | Role | Transport | Status |
|---|---|---|---|
| DJI Osmo Pocket 4 Pro | Camera | BLE onboarding + 5 GHz Wi-Fi station mode | Hardware verified (control + live HEVC) |
| DJI Osmo Pocket 3 | Camera | BLE onboarding + 5 GHz Wi-Fi station mode | Hardware verified (control + warm hardware AVC) |
| DJI Osmo Nano | Camera | BLE onboarding + 5 GHz Wi-Fi station mode | Hardware verified (control + live AVC) |
| DJI Osmo Action 6 | Camera | BLE onboarding + 5 GHz Wi-Fi station mode | Hardware verified (control + live AVC) |
| Insta360 GO 3S | Camera | Bluetooth (`CE80` GPS Remote peripheral) | Planned (`v0.3.0`) |
| iPhone (iOS 26+) | Camera node | Local Wi-Fi control + fragmented local capture | App skeleton verified; camera mode planned (`v0.3.0`) |
| Android phone (Samsung / Pixel) | Camera node | Companion app over local Wi-Fi | Planned (`v0.4.0`) |
| Zoom H4 / Q8n-4K (BTA-1) | Audio / video recorder | Bluetooth LE (BTA-1) | Research (`docs/reference-repos.md`) |
| iPad (iPadOS 26+) | Controller | Runs StageCam controller UI (tested on iPad mini 5) | Hardware verified |

StageCam works with any 5 GHz WPA2 router on a clean non-DFS channel, as long as client isolation (AP isolation) is disabled so the iPad can reach each camera directly on the LAN. Use channels 149 to 165 in the US because the Osmo Nano requires 5.725 to 5.850 GHz, and disable 802.11k/v fast roaming to prevent live-preview drops. Enter your SSID and password in StageCam; the password stays in the iOS Keychain rather than in `show-kit.json`. If you use a GL.iNet Mudi 7 (GL-E5800), [scripts/configure-mudi7.sh](scripts/configure-mudi7.sh) verifies or applies this 5 GHz profile.

DJI cameras cannot cold-wake over Bluetooth once powered completely off. Keep Auto Power Off disabled or run cameras on USB-C power during shows.

## What the app does

### Connection, subnet checks, and recovery

StageCam pairs with each DJI camera over Bluetooth, sends your show Wi-Fi credentials, closes the BLE link before LAN discovery, and waits for the camera to appear on the local network. `BluetoothSerialGate` serializes all BLE commissioning operations so tapping multiple offline cameras never triggers CoreBluetooth contention. `ShowSubnetAudit` watches the iPad's active Wi-Fi interface with `NWPathMonitor` and warns when the iPad's IPv4 `/24` subnet differs from your saved cameras' last-known `/24` prefix (for example, after falling back to a home router on another subnet; two routers sharing the same `/24` prefix cannot be distinguished by IP alone).

Tapping `Connect All` connects offline cameras in two phases: a parallel LAN fast path for cameras already on the network, followed by a serial Bluetooth fallback for cameras that rebooted or lost their Wi-Fi session. If a camera stalls in a stale station-mode session and stops answering Bluetooth identity probes (seen on the Osmo Pocket 3), StageCam sends a Bluetooth AP-reset command (`0x07/0x48 00`), pauses briefly, and retries the Wi-Fi join.

### Live Woodstock mosaic, presets, and zoom

Tap `Woodstock` in the toolbar to open a full-screen multi-angle video view. Live preview runs both while stopped (pre-roll framing) and while recording. Connected cameras fill the screen edge to edge in asymmetric boxes (`62% / 38%` top and `38% / 62%` bottom for four cameras) separated by `2 pt` black seams. Every cell displays a compact persistent `Role · Camera` pill (with a red tally dot while rolling, an amber `?` if recording state is unknown, and a persistent orange/red remaining-capacity pill when storage runs low or `FULL` when the card fills). Tap anywhere to show an auto-hiding HUD for `Connect All`, `Start All`, confirmed `Stop All`, `Mark` cue markers, pre-roll presets, live zoom, or returning to Controls.

Periodic-GOP cameras (Pocket 4 Pro, Action 6, Osmo Nano) decode HEVC/AVC streams straight into `AVSampleBufferDisplayLayer`. Because the Osmo Pocket 3 sends one opening AVC IDR at connection with zero periodic GOPs, StageCam keeps a bounded hardware `VTDecompressionSession` warm on Pocket 3 from connect until disconnect, preserving the H.264 reference chain across Woodstock toggles with zero commands sent while recording. If the iPad heats up, `PreviewThermalPolicy` drops secondary periodic-GOP panes to keyframes at `.serious` and pauses all preview decoders at `.critical` without closing datalinks or stopping recording. Live-view stall recovery never runs while a camera is recording or unknown.

In Controls view (single-column or mosaic), each camera card displays:
- Recording state, monotonic take timer, and hardware camera silhouette icon.
- Wi-Fi link health, signal quality, and live transfer rate sampled at 1 Hz.
- Battery percentage, cell voltage, discharge ETA (calculated only after at least a 2% drop over 60 seconds), and low-battery warnings with optional haptics.
- Remaining card space and record time, a storage fill bar, and `LOW`/`FULL` alerts (including DUML `0xD8` `"Storage full or missing SD card"` reporting).
- Live stereo audio level bars and pre-roll Frame Rate Mismatch indicators (with one-tap FPS alignment, harmonic 2x/4x/8x slow-motion awareness, and explicit overrides).
- Installed firmware version checked against a bundled DJI catalog, plus a re-test warning if firmware changes after capability verification.
- Saved DJI pre-roll presets (resolution, frame rate, and Normal / D-Log M / HLG color mode, blocked while recording or unknown) and capability-gated live zoom (`0x02/0xB8`).

### Group control, cue markers, sidecars, and wireless offload

`Start All (N)` starts every connected, idle, hardware-verified camera concurrently using OpenCine's `RecordPlan.make(.eligibleSubset)`. If any wireless clip offload is active, StageCam cancels and drains camera playback mode before sending record commands. If one camera fails to start, StageCam reports the error on that card and leaves every rolling camera untouched.

`Stop All (M)` sends stop commands concurrently after a confirmation dialog bound to the exact active takes (`connectionGeneration` and `recordingEpoch`), so a stale dialog cannot stop a new take. If one camera refuses Stop, the others still stop cleanly and the refusing camera stays flagged for individual stop.

Every take writes an atomic local sidecar folder under `Library/Application Support/StageCam/Takes/` containing `show-take.json` (show title, UTC start/stop timestamps, camera nicknames, roles, models, firmware, timecode, and live tapped `Mark` cues) and a Final Cut Pro `take.fcpxml` (v1.11). When you opt in to GPS tagging in Preferences (off by default), StageCam also writes a GPX 1.1 `track.gpx` and includes coordinates in `show-take.json`. `LosslessVideoMetadataInjector` embeds those tags into `.mov` or `.mp4` clips via `AVAssetExportPresetPassthrough` without re-encoding.

Between takes, open **Offload** to browse connected DJI cameras over local Wi-Fi and pull full-resolution clips or lightweight `.LRF` proxies directly to Apple Photos (syncing to iCloud Photos once back online), Files / iCloud Drive, or a USB-C SSD. Offload reserves aggregate iPad disk headroom, validates downloaded files, matches take sidecars when available, and refuses to browse or download whenever any connected camera is recording or unknown.

StageCam writes connection, group-control, storage, and recovery events to a rolling 256 KB UTF-8 `session.log` file, exportable from Preferences through the system share sheet.

## Safety guarantees

StageCam enforces five non-negotiable rules across `StageCamKit` and `App`:

1. Never stop recording on disconnect. Wi-Fi drops, thermal throttling, app backgrounding, controller crashes, and relaunches leave rolling cameras writing to their own cards.
2. Unknown state stays unknown. When StageCam loses contact with a camera, it marks recording state as unknown instead of guessing idle or recording.
3. Separate Start and Stop controls. Recording buttons never toggle, and `Stop All` always requires confirmation bound to the active take epochs.
4. Hardware-verified capability gate. Group recording excludes any camera until it completes a 3-second test recording (started by tapping its `Unverified` badge).
5. No secrets or private data in git. Wi-Fi passwords stay in the iOS Keychain, GPS tagging defaults to off, and your Apple Team ID and bundle-ID prefix stay in the gitignored `Config/Local.xcconfig`.

## Requirements

- macOS with Xcode 26 or later (verified on Xcode 27.3 and CI `macos-26` Xcode 26.6).
- An iPad simulator runtime on iPadOS 26 or later (required by `scripts/test.sh`).
- An Apple Developer Team ID only if you deploy to a physical iPad or iPhone. Simulator builds and tests need no signing setup.
- `bash`, `python3`, and `sed` for helper scripts.

## Quick start

Clone the repository and run the full build and test suite on your Mac:

```sh
git clone https://github.com/littledog-inds/stagecam.git
cd stagecam
scripts/build.sh
scripts/test.sh
```

`scripts/build.sh` resolves Swift packages, verifies the pinned OpenCine commit (`936570cc38416701be5669f7d33c838b574d478f`), builds Debug for the iOS Simulator, and builds an unsigned Release binary for `arm64` iOS devices. `scripts/test.sh` runs the `StageCamKit` Swift Testing suite (75 tests across 9 suites) on macOS and on the newest available iPad simulator running iOS 26 or later.

### Running on a physical iPad or iPhone

1. Copy the local signing template:

```sh
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

2. Edit `Config/Local.xcconfig` with your 10-character Apple Team ID and a reverse-DNS bundle-ID prefix you own:

```xcconfig
DEVELOPMENT_TEAM = ABCDE12345
BUNDLE_ID_PREFIX = com.yourname
```

3. Open `StageCam.xcodeproj`, choose your iPad or iPhone target, and click Run.

Do not pick a team in Xcode's Signing & Capabilities pane. That writes your Team ID directly into `StageCam.xcodeproj/project.pbxproj`, and `scripts/check-pin.sh` rejects the build until you revert it.

### Optional GL.iNet Mudi 7 router setup

If your kit uses a GL.iNet Mudi 7, inspect the planned changes or audit a live router without modifying anything:

```sh
scripts/configure-mudi7.sh --dry-run
scripts/configure-mudi7.sh --verify
```

To apply the 5 GHz profile while keeping the existing Wi-Fi key:

```sh
scripts/configure-mudi7.sh --ssid YOUR_NETWORK --channel 149 --keep-key
```

The script never writes passwords to disk or passes them on the command line.

## Repository layout

```text
App/                     Thin SwiftUI shell (ControllerView, WoodstockMosaicView, MediaOffloadView,
                         PreferencesView, AboutView, StageCamApp, PrivacyInfo.xcprivacy)
StageCamKit/             Local Swift 6 package holding all camera, video, offload, metadata, and store logic
  Sources/StageCamKit/   CameraSessionController seam, DJI station transport, LiveVideoStreamController,
                         BluetoothSerialGate, ShowSubnetAudit, FrameRateAudit, MediaOffloadService,
                         GroupRecordCoordinator, BatteryDrainEstimator, FirmwareCatalog,
                         LocationTaggingProvider, ShowTakeMetadata, ShowKitStore, SessionLogStore,
                         AboutInfo, StageControllerStore
  Tests/StageCamKitTests/ Swift Testing suites (75 tests across 9 suites; macOS host + iPad Simulator)
Config/                  Shared, Debug, Release, and gitignored Local xcconfig files
StageCam.xcodeproj/      Universal iOS/iPadOS 26 Xcode project
scripts/                 Pin verification, build, test, screenshot, and Mudi 7 scripts
docs/                    Design doc, development workflow, chunk plans, screenshots, protocol refs, future work
```

`App/` stays thin so transport state machines, video parsing, offload safety checks, metadata export, and group-control logic run under `swift test` on macOS without UI dependencies.

## Scripts and CI

| Command | Purpose |
|---|---|
| `scripts/check-pin.sh --strict` | Verifies that `StageCamKit/Package.swift`, `OpenCinePin.swift`, and both `Package.resolved` files match the exact OpenCine SHA, and checks that no Team ID leaked into `project.pbxproj`. |
| `scripts/build.sh` | Runs package resolution, strict pin check, Simulator Debug build, and unsigned Device Release build. |
| `scripts/test.sh` | Runs `check-pin.sh`, macOS host `swift test`, and iPad Simulator `xcodebuild test`. |
| `scripts/configure-mudi7.sh` | Audits or applies a 5 GHz show Wi-Fi profile on a GL.iNet Mudi 7 over SSH. |
| `scripts/screenshots.sh` | Builds StageCam (Debug), stages AI-disclosed demo stills into the Simulator sandbox, and captures updated iPad Simulator PNGs into `docs/screenshots/`. |

GitHub Actions (`.github/workflows/ci.yml`) runs `scripts/check-pin.sh --strict`, `scripts/build.sh`, and `scripts/test.sh` on `macos-26` for every code pull request and push to `main`.

## Documentation

- [Roadmap](ROADMAP.md): release milestones from `v0.1.0` through Phase 2 post-production.
- [Changelog](CHANGELOG.md): versioned release notes and `[Unreleased]` changes.
- [Contributing](CONTRIBUTING.md): local setup, safety rules, and pull request checklist.
- [Security policy](SECURITY.md): private vulnerability reporting and credential boundaries.
- [Privacy](PRIVACY.md): local-only storage, Keychain policy, opt-in GPS rules, and data removal.
- [Code of Conduct](CODE_OF_CONDUCT.md): community participation standards.
- [Design document](docs/design.md): architecture, camera matrix, timecode and audio plan, proof-test checklist, and phased roadmap.
- [Development guide](docs/development.md): chunk workflow, OpenCine pin policy, Swift 6.2 CI rules, and GitHub conventions.
- [Build plan status](docs/plans/README.md): phase gates and links to individual chunk plans.
- [Project notes](docs/project-notes.md): hardware notes, router tips, and live test logs.
- [Future work](docs/future-work.md): deferred backlog items outside the active chunk.
- [Reference repositories](docs/reference-repos.md): verified protocol docs for DJI, Insta360, Zoom, iPhone/Android, and Blackmagic Camera.
- [Third-party notices](THIRD_PARTY_NOTICES.md): upstream license, attribution, AI demo still disclosure, and trademark notes.

## License and third-party code

StageCam is released under the [MIT License](LICENSE). It links [OpenCine](https://github.com/erik-sutton95/OpenCine) (Apache License 2.0) at pinned commit `936570cc38416701be5669f7d33c838b574d478f`; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for binary distribution notice requirements.

StageCam is an independent open-source project and is not affiliated with, endorsed by, or sponsored by DJI, Insta360, Zoom, GL.iNet, Samsung, Blackmagic Design, or Apple. All product names and trademarks belong to their respective owners.

Last reviewed: 2026-12-22
