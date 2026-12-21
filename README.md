# StageCam

StageCam is a universal iPad and iPhone app for controlling multiple cameras from different vendors on one screen. Setting up, configuring, and monitoring three or four cameras while switching between separate vendor apps breaks down during live shoots. StageCam brings Bluetooth Wi-Fi onboarding, battery and firmware telemetry, simultaneous multi-angle layout, and coordinated recording into one dark-auditorium interface.

The app wraps a pinned revision of [OpenCine](https://github.com/erik-sutton95/OpenCine) inside a brand-neutral Swift 6 package (`StageCamKit`), keeping camera drivers separate from the SwiftUI interface and recording safety rules so DJI, Insta360, iPhone, and future camera drivers share the same controls. A Mac post-production sync and local editing pipeline (100% on-device, never uploading footage to cloud APIs) is planned for Phase 2.

## Screenshots

| Full-screen Woodstock video mosaic | Controls (all 4 rolling) | Controls (ready) | Preferences |
|---|---|---|---|
| ![StageCam pure full-screen Woodstock multi-angle video mosaic](docs/screenshots/woodstock-mosaic.png) | ![StageCam controls with all four DJI cameras actively recording](docs/screenshots/woodstock-recording.png) | ![StageCam controls with four connected DJI cameras ready to record](docs/screenshots/woodstock-ready.png) | ![StageCam dark auditorium Preferences sheet](docs/screenshots/preferences.png) |

Captured on the iPad mini Simulator using `scripts/screenshots.sh` (a Debug-only fixture feeding real DUML telemetry frames through `StageControllerStore`).

## Current status

Phase 1a is under hardware validation on an iPad mini 5 (`iPadOS 26`) with four DJI cameras.

Working on hardware today:
- Project skeleton, CI, and pinned OpenCine integration (Chunk 1).
- Router-agnostic DJI Wi-Fi station mode, Bluetooth provisioning, automatic BLE-to-Wi-Fi re-join after power cycles, Keychain Wi-Fi password storage, and rolling diagnostic logs (Chunk 2).
- Coordinated `Start All` and confirmed `Stop All`, Woodstock-style mosaic and single-column control layouts, battery voltage and discharge ETA, low-battery warnings, bundled firmware catalog checks with re-test drift warnings, audio level meters, screen keep-awake, and the Preferences sheet (Chunk 4, verified on hardware).
- Pure full-screen Woodstock live video mosaic (`AVSampleBufferDisplayLayer` zero-copy HEVC/AVC decode with A12 thermal guardrails and a tap-to-reveal HUD), saved DJI pre-roll presets (`0x02/0x18`, `0x02/0x42`), and model-gated live zoom (`0x02/0xB8`) (`v0.2.0`, built and unit-tested; ready for 4-camera live hardware soak).

Planned next:
- Insta360 GO 3S Bluetooth control (Chunk 3) and extra Bluetooth cameras such as X6 (Chunk 8).
- iPhone camera mode with fragmented local recording and remote control (Chunk 5).
- Custom iOS LTC audio chirp and pre-show kit checklist (Chunk 6).
- Two consecutive full-length 4-camera home rehearsals with deliberate controller disconnects (Chunk 7, Phase 1a gate).
- Mac post-production sync, FCPXML multicam export, and local editing workflow (Phase 2).

See [docs/plans/README.md](docs/plans/README.md) for the chunk-by-chunk tracker and [docs/future-work.md](docs/future-work.md) for deferred items such as Zoom H4 and Q8n-4K BTA-1 Bluetooth research.

## Supported hardware

| Device | Role | Transport | Status |
|---|---|---|---|
| DJI Osmo Pocket 4 Pro | Camera | BLE onboarding + 5 GHz Wi-Fi station mode | Hardware verified |
| DJI Osmo Pocket 3 | Camera | BLE onboarding + 5 GHz Wi-Fi station mode | Hardware verified |
| DJI Osmo Nano | Camera | BLE onboarding + 5 GHz Wi-Fi station mode | Hardware verified |
| DJI Osmo Action 6 | Camera | BLE onboarding + 5 GHz Wi-Fi station mode | Hardware verified |
| Insta360 GO 3S | Camera | Bluetooth (GPS Remote peripheral) | Planned (Chunk 3) |
| iPhone (iOS 26+) | Camera node | Local Wi-Fi control + fragmented local capture | App skeleton verified on iPhone 15 Pro Max; camera mode planned (Chunk 5) |
| iPad (iPadOS 26+) | Controller | Runs StageCam controller UI (tested on iPad mini 5) | Hardware verified |

StageCam does not tie you to a specific router or SSID. Any 5 GHz WPA2 router on a clean non-DFS channel works, provided client isolation (AP isolation) is disabled so the iPad can reach each camera directly on the LAN. Use channels 149 to 165 in the US because the Osmo Nano requires 5.725 to 5.850 GHz. Enter your network name and password in the app, and StageCam stores the password in the iOS Keychain rather than in `ShowKit` JSON. If you use a GL.iNet Mudi 7 (GL-E5800), [scripts/configure-mudi7.sh](scripts/configure-mudi7.sh) can verify or apply a clean 5 GHz profile.

Note on camera power: DJI cameras cannot cold-wake over Bluetooth once fully powered off. Keep Auto Power Off disabled or run cameras on USB-C power during shows.

## What the app does

### Connection and recovery

StageCam pairs with each DJI camera over Bluetooth, sends your show Wi-Fi credentials, and waits for the camera to join the local network. When a camera loses its Wi-Fi session after a reboot, tapping Connect runs the Bluetooth join path again automatically. If a camera gets stuck in a stale station-mode session and stops answering Bluetooth identity probes (observed on the Osmo Pocket 3), StageCam sends a Bluetooth AP-reset command (`0x07/0x48 00`), pauses briefly, and retries the Wi-Fi join.

### Monitoring, Woodstock live mosaic, and presets

Tap **Woodstock** from the toolbar to open a pure full-screen multi-angle video view: connected cameras fill the screen edge to edge in asymmetric split-screen boxes (`62% / 38%` top and `38% / 62%` bottom for four cameras) separated by `2 pt` black seams, with no permanent controls over the video. Tap anywhere to reveal an auto-hiding HUD for `Start All`, confirmed `Stop All`, pre-roll presets, live zoom (on zoom-capable models such as the Pocket 4 Pro and Pocket 3), optional camera labels, or returning to Controls.

Live HEVC and AVC streams decode straight into `AVSampleBufferDisplayLayer`. If the iPad heats up, `PreviewThermalPolicy` drops secondary panes to keyframes at `.serious` and pauses preview decode at `.critical` without closing datalinks or stopping recording.

In Controls view (single-column or mosaic), each camera tile displays:
- Recording state and monotonic take timer.
- Wi-Fi link health, signal quality, and live transfer rate sampled at 1 Hz.
- Battery percentage, cell voltage, remaining card record time, and a discharge ETA calculated only after at least a 2% drop over 60 seconds.
- Live audio level bars and low-battery warnings with optional haptics.
- Installed firmware version checked against a bundled DJI catalog, plus an independent re-test warning if firmware changes after a camera passes its capability check.
- Saved DJI pre-roll presets (resolution, frame rate, and Normal / D-Log M / HLG color mode, blocked while recording or unknown) and model-gated live zoom (`0x02/0xB8`).

### Group control and diagnostics

`Start All (N)` starts every connected, idle, hardware-verified camera concurrently using OpenCine's `RecordPlan.make(.eligibleSubset)`. If one camera fails to start, StageCam reports the error on that tile and never stops any camera that started rolling.

`Stop All (M)` sends stop commands concurrently after a confirmation dialog bound to the exact active takes (`connectionGeneration` and `recordingEpoch`) so a stale dialog cannot stop a new take. If one camera rejects Stop, the other cameras still stop cleanly and the refusing camera stays flagged so you can stop it individually.

StageCam writes structured connection, group-control, and recovery events to a rolling UTF-8 `session.log` file, exportable from Preferences via the system share sheet.

## Safety guarantees

StageCam enforces five rules across `StageCamKit` and `App`:

1. Never stop recording on disconnect. Wi-Fi drops, app backgrounding, controller crashes, and relaunches leave every rolling camera recording locally to its card.
2. Unknown state stays unknown. If StageCam loses contact with a camera, it marks the recording state as unknown instead of guessing idle or recording.
3. Separate Start and Stop controls. Recording buttons never toggle, and `Stop All` always asks for confirmation.
4. Hardware-verified capability gate. Group recording excludes any camera until it completes a 3-second test recording (triggered by tapping its `Unverified` badge).
5. No secrets or personal signing data in git. Wi-Fi passwords stay in Keychain, and your Apple Team ID and bundle-ID prefix stay in the gitignored `Config/Local.xcconfig`.

## Requirements

- macOS with Xcode 26 or later (verified on Xcode 27.3).
- An iPad simulator runtime on iPadOS 26 or later (needed for `scripts/test.sh`).
- An Apple Developer Team ID only if you want to deploy to a physical iPad or iPhone. Simulator builds and tests require no signing setup.
- `bash`, `python3`, and `sed` for the helper scripts.

## Quick start

Clone the repository and run the full build and test suite on your Mac:

```sh
git clone https://github.com/littledog-inds/stagecam.git
cd stagecam
scripts/build.sh
scripts/test.sh
```

`scripts/build.sh` resolves Swift packages, verifies the pinned OpenCine commit (`936570cc38416701be5669f7d33c838b574d478f`), builds Debug for the iOS Simulator, and builds an unsigned Release binary for `arm64` iOS devices. `scripts/test.sh` runs the `StageCamKit` Swift Testing suite (43 tests across 4 suites) on macOS and on the newest available iPad simulator running iOS 26 or later.

### Running on a physical iPad or iPhone

1. Copy the local signing template:

```sh
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

2. Edit `Config/Local.xcconfig` with your 10-character Apple Team ID and a reverse-DNS bundle-ID prefix you control:

```xcconfig
DEVELOPMENT_TEAM = ABCDE12345
BUNDLE_ID_PREFIX = com.yourname
```

3. Open `StageCam.xcodeproj`, choose your iPad or iPhone target, and click Run.

Do not pick a team in Xcode's Signing & Capabilities pane. That writes your Team ID directly into `StageCam.xcodeproj/project.pbxproj`, and `scripts/check-pin.sh` will reject the build until you revert it.

### Optional GL.iNet Mudi 7 router setup

If your show kit uses a GL.iNet Mudi 7, inspect the planned changes or check a live router without modifying anything:

```sh
scripts/configure-mudi7.sh --dry-run
scripts/configure-mudi7.sh --verify
```

To apply the 5 GHz profile while keeping the existing Wi-Fi key:

```sh
scripts/configure-mudi7.sh --ssid YOUR_NETWORK --channel 149 --keep-key
```

The script never stores passwords on disk or passes them on the command line.

## Repository layout

```text
App/                     Thin SwiftUI shell (ControllerView, WoodstockMosaicView, PreferencesView, StageCamApp)
StageCamKit/             Local Swift 6 package with all camera, video preview, preset, and store logic
  Sources/StageCamKit/   Brand-neutral CameraSessionController seam, DJI station transport,
                         LiveVideoStreamController, GroupRecordCoordinator, BatteryDrainEstimator,
                         FirmwareCatalog, ShowKitStore, SessionLogStore, StageControllerStore
  Tests/StageCamKitTests/ Swift Testing suites (43 tests; runs on macOS and iPad Simulator)
Config/                  Shared, Debug, Release, and gitignored Local xcconfig files
StageCam.xcodeproj/      Universal iOS/iPadOS 26 Xcode project
scripts/                 Pin verification, build, test, screenshot, and Mudi 7 scripts
docs/                    Design doc, development workflow, chunk plans, screenshots, and future work
```

`App/` stays intentionally thin so business logic, transport state machines, and group-control safety checks can be unit-tested in `StageCamKit` without UI dependencies.

## Scripts and CI

| Command | Purpose |
|---|---|
| `scripts/check-pin.sh --strict` | Verifies that `StageCamKit/Package.swift`, `OpenCinePin.swift`, and both `Package.resolved` files agree on the exact OpenCine commit, and checks that no Team ID leaked into `project.pbxproj`. |
| `scripts/build.sh` | Runs package resolution, strict pin check, Simulator Debug build, and unsigned Device Release build. |
| `scripts/test.sh` | Runs `check-pin.sh`, macOS host `swift test`, and iPad Simulator `xcodebuild test`. |
| `scripts/configure-mudi7.sh` | Audits or applies a 5 GHz show Wi-Fi profile on a GL.iNet Mudi 7 over SSH. |
| `scripts/screenshots.sh` | Builds StageCam (Debug) and captures updated iPad Simulator PNGs into `docs/screenshots/`. |

GitHub Actions (`.github/workflows/ci.yml`) runs `scripts/check-pin.sh --strict`, `scripts/build.sh`, and `scripts/test.sh` on `macos-26` for every pull request and push to `main`.

## Documentation

- [Roadmap](ROADMAP.md): milestone plan from `v0.1.0` through Phase 2 post-production.
- [Changelog](CHANGELOG.md): versioned release notes and upgrade highlights.
- [Contributing](CONTRIBUTING.md): local setup, safety rules, and pull request checklist.
- [Security policy](SECURITY.md): private vulnerability reporting and credential boundaries.
- [Privacy](PRIVACY.md): local-only data storage, Keychain policy, and how to wipe app data.
- [Code of Conduct](CODE_OF_CONDUCT.md): community participation standards.
- [Design document](docs/design.md): architecture, camera matrix, timecode and audio plan, proof-test checklist, and phased roadmap.
- [Development guide](docs/development.md): chunk workflow, OpenCine pin policy, build commands, and GitHub conventions.
- [Build plan status](docs/plans/README.md): phase gates and links to individual chunk plans.
- [Project notes](docs/project-notes.md): hardware notes, router tips, and live test logs.
- [Future work](docs/future-work.md): tracked backlog items outside the current chunk.
- [Reference repositories](docs/reference-repos.md): upstream projects studied for camera protocols.
- [Third-party notices](THIRD_PARTY_NOTICES.md): upstream license, attribution, and trademark notes.

## License and third-party code

StageCam is released under the [MIT License](LICENSE). It links [OpenCine](https://github.com/erik-sutton95/OpenCine) (Apache License 2.0) at pinned commit `936570cc38416701be5669f7d33c838b574d478f`; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for attribution requirements when distributing binaries.

StageCam is an independent open-source project and is not affiliated with, endorsed by, or sponsored by DJI, Insta360, Zoom, GL.iNet, or Apple. All product names and trademarks belong to their respective owners.

Last reviewed: 2026-12-21
