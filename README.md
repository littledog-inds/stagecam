# StageCam

StageCam is a universal iPad and iPhone app that controls cameras from multiple vendors on one dark-auditorium screen. Juggling separate vendor apps breaks down during live shoots. StageCam combines Bluetooth Wi-Fi onboarding, multi-angle live video, battery, storage, and firmware telemetry, frame-rate checks, live director switching, cue logging, wireless clip offload, and local macOS post-production sync and AI editing in one repository.

The iOS app wraps a pinned revision of [OpenCine](https://github.com/erik-sutton95/OpenCine) inside a brand-neutral Swift 6 package (`StageCamKit`). Camera drivers stay isolated from the SwiftUI shell and recording safety rules so DJI, Insta360, iPhone, Android, and Zoom BTA-1 devices share one control surface. Two standalone macOS Swift packages (`StageCamSync` and `StageCamAI`) handle deterministic multicam sync, FCPXML v1.11 export, and on-device Apple Silicon rough cuts with zero cloud uploads.

## Screenshots

| Full-screen Woodstock video mosaic | Controls (all 4 rolling) | Controls (ready) | Preferences |
|---|---|---|---|
| ![StageCam pure full-screen Woodstock multi-angle video mosaic](docs/screenshots/woodstock-mosaic.png) | ![StageCam controls with all four DJI cameras actively recording](docs/screenshots/woodstock-recording.png) | ![StageCam controls with four connected DJI cameras ready to record](docs/screenshots/woodstock-ready.png) | ![StageCam dark auditorium Preferences sheet](docs/screenshots/preferences.png) |

Captured on the iPad mini Simulator with `scripts/screenshots.sh`, which drives `StageControllerStore` using a Debug-only DUML telemetry fixture. The four small-club camera frames inside the Woodstock mosaic screenshot are AI-generated demo stills (`docs/screenshots/demo-stills/`, marked `DEMO · AI-GENERATED STILLS`) staged only during Simulator screenshot runs. They never ship in Release binaries or appear on physical hardware.

## Current status

StageCam `v0.5.0` runs on an iPad mini 5 (`iPadOS 26`) controlling four DJI cameras simultaneously with live multi-angle video previews, and adds multi-vendor camera drivers, broadcast control-room tools, an Android Camera2 companion app, and local macOS post-production CLIs.

Current on `main` (`v0.5.0` plus unreleased updates):
- Universal iOS/iPadOS 26 Swift 6 app (`StageCam`) and `StageCamKit` package pinned to exact OpenCine commit `eb302d290a2f` (`v0.5.0` shipped on `936570cc3841`), verified by `macos-26` CI (439 Swift tests across 43 suites on macOS host and iPad Simulator).
- DJI connectivity and Wi-Fi workflows (Osmo Pocket 4 Pro, Pocket 3, Osmo Nano, Action 6): globally serialized BLE commissioning (`BluetoothSerialGate`), automatic BLE-to-Wi-Fi re-join, `0x07/0x48 00` AP-reset recovery, two-phase `Connect All`, Wi-Fi subnet checks (`ShowSubnetAudit`), structured LAN discovery diagnostics with shared sweeps and USB-C Ethernet iPad routes (`DJILANDiscovery`), Direct Camera Wi-Fi SoftAP mode (`DirectSoftAPSheet`), and Bring All Cameras to Current Wi-Fi with a per-SSID Keychain vault (`BringToCurrentWiFiSheet`).
- DJI protocol safety and camera controls: Pocket 4 Pro sleeping BLE `0x00/0x2B` wake, Action 6 Voice Control pre-show kill-switch (`0x02/0x8E` PID `0x000A`), dual-protocol pre-roll wall-clock sync (`0x00/0x6A` and Pocket 3 `0x00/0x4A`), recording-only R SDK highlight mirror (`0xAA 00/11`), capability-gated DJI Camera Inspector (27-byte `AudioDspBlob` preservation, Pocket 4 Pro `-62` to `+218` degree pan clamp, readback-before-confirm state, tap-to-focus, virtual stick, ActiveTrack), robotic Shot Recall Presets, smooth PPM audio meters, and capability-gated Auditorium Stealth UI (marked `Unverified DUML` with zero bytes transmitted until physical captures complete).
- Multi-vendor drivers behind `CameraSessionController`: universal iPhone Camera Node mode (fragmented local QuickTime capture + Bonjour/LAN control, wired into the iPad controller), an open-source Kotlin Android Camera2 companion app (`AndroidCompanion/`) speaking the same LAN protocol, plus tested `StageCamKit` library drivers for Insta360 GO 3S, X3/X4/X5/X6 (`CE80` GPS Remote BLE), OpenCine Luna, and Zoom BTA-1 BLE (transmit-guarded until physical GATT capture; controller UI integration and bench verification pending).
- Pure full-screen Woodstock live HEVC/AVC video mosaic with solo angle expansion, inline pinch/slider zoom, drag-to-swap layout, persistent `Role · Camera` labels, REC timer, Osmo Pocket 3 warm hardware `VTDecompressionSession` decoding (with sustained-output warm-prime budget reset and hardened format-poke recovery), and A12 thermal guardrails (`PreviewThermalPolicy`).
- Broadcast Control Room workflows: Virtual Live Switcher (Director Mode) logging live `CUT` and `AUTO` switches to `show-take.json` and FCPXML v1.11, EVS-style Highlight & Typed Cue Pad (`Mark`, `Highlight`, `Slo-Mo`, `Segment`, `Bad Take`), inline per-camera live preview toggle on Controls, flattened tally cards, labeled `Controls | Woodstock` toolbar switcher, custom pre-roll preset manager, Auditorium Dim Mode, scrollable Activity Log with configurable toast lifespan (`Off`, `3s`, `5s`, `10s`, `Stay`), brand-neutral multi-lens optical selector, SMPTE 12M LTC audio sync chirp, pre-show readiness checklist, OpenCine `TimecodeJam` pre-roll sync, data-driven camera catalog and owned-unit gear inventory, and embedded Git and GitHub Actions build metadata in About.
- Per-take sidecars (`show-take.json`, GPX 1.1 `track.gpx`, Final Cut Pro `take.fcpxml` v1.11), strictly opt-in GPS tagging (off by default), lossless QuickTime/MP4 passthrough metadata injection, and wireless clip / `.LRF` proxy offload to Photos, Files / iCloud Drive, or USB-C SSD with exclusive playback ownership and HTTP `Content-Range` integrity checks.
- Local Apple Silicon macOS post-production packages: `StageCamSync` (`stagecam-sync`, 28 tests across 5 suites) for deterministic hybrid timecode, LTC, and audio waveform multicam sync to FCPXML v1.11, and `StageCamAI` (`stagecam-edit`, 16 tests across 2 suites) for offline Vision and SoundAnalysis rough cuts.

Open physical hardware gates:
- `#14`: Sustained 4-camera live HEVC Woodstock soak telemetry on iPad mini 5 (memory, thermal state, command latency) plus physical preset/zoom sign-off.
- `#29`: Two consecutive full-length 4-camera endurance rehearsals with deliberate controller disconnects and app restarts (Phase 1a reliability gate).
- `#79`: Isolated physical packet capture to verify DJI DUML tally LED and system beep mute bytes on Osmo camera bodies.
- `#107`: Physical camera and iPad bench verification for Action 6 Voice Control kill-switch, OpenCine `eb302d29` station reuse, Pocket 4 Pro sleeping BLE wake, dual-protocol clock sync and R SDK highlight mirror, Direct Camera Wi-Fi SoftAP offload, Bring All Cameras to Current Wi-Fi, and Activity Log toast behavior.

See [ROADMAP.md](ROADMAP.md) for milestone status, [docs/plans/README.md](docs/plans/README.md) for the chunk tracker, and [GitHub Issues](https://github.com/littledog-inds/stagecam/issues) for active work.

## Supported hardware

| Device | Role | Transport | Status |
|---|---|---|---|
| DJI Osmo Pocket 4 Pro | Camera | BLE onboarding + 5 GHz Wi-Fi station mode | Hardware verified (control + live HEVC) |
| DJI Osmo Pocket 3 | Camera | BLE onboarding + 5 GHz Wi-Fi station mode | Hardware verified (control + warm hardware AVC) |
| DJI Osmo Nano | Camera | BLE onboarding + 5 GHz Wi-Fi station mode | Hardware verified (control + live AVC) |
| DJI Osmo Action 6 | Camera | BLE onboarding + 5 GHz Wi-Fi station mode | Hardware verified (control + live AVC) |
| Insta360 GO 3S | Camera | Bluetooth (`CE80` GPS Remote peripheral) | `StageCamKit` library driver unit tested; controller wiring and physical bench check pending |
| Insta360 X3 / X4 / X5 / X6 & Luna | Camera | `CE80` BLE (X-series) / OpenCine Luna adapter | `StageCamKit` library drivers unit tested; controller wiring and physical bench check pending |
| iPhone (iOS 26+) | Camera node | Local Wi-Fi LAN (`_stagecam._tcp`) + fragmented local capture | Controller-integrated & unit tested; physical endurance soak tracked in `#29` |
| Android phone (Samsung / Pixel, Android 9+) | Camera node | `AndroidCompanion/` Camera2 app over local Wi-Fi | Protocol-compatible with controller Phone Camera Node (16 Kotlin unit tests + Swift wire tests); APK bench check pending |
| Zoom H4essential / Q8n-4K (BTA-1) | Audio / video recorder | Bluetooth LE (BTA-1) | `StageCamKit` library driver & protocol spec implemented; controller wiring pending and transmit-blocked until physical GATT capture (`docs/protocols/zoom-bta1.md`) |
| iPad (iPadOS 26+) | Controller | Runs StageCam controller UI (tested on iPad mini 5 and iPad mini A20 Pro) | Hardware verified |

StageCam works with any 5 GHz WPA2 router on a clean non-DFS channel, as long as client isolation (AP isolation) is disabled so the iPad reaches each camera directly on the LAN. Use channels 149 to 165 in the US because the Osmo Nano requires 5.725 to 5.850 GHz, and disable 802.11k/v fast roaming to prevent live-preview drops. Enter your SSID and password in StageCam; the password stays in the iOS Keychain rather than in `show-kit.json`. If you use a GL.iNet Mudi 7 (GL-E5800), [scripts/configure-mudi7.sh](scripts/configure-mudi7.sh) verifies or applies this 5 GHz profile.

DJI cameras cannot cold-wake over Bluetooth once powered completely off, so keep Auto Power Off disabled or run cameras on USB-C power during shows. Folded, sleeping Osmo Pocket 4 Pro units respond to StageCam's `0x00/0x2B` BLE wake reply (`#90`).

## What the app does

### Connection, subnet checks, and recovery

StageCam pairs with each DJI camera over Bluetooth, sends your show Wi-Fi credentials, closes the BLE link before LAN discovery, and waits for the camera to appear on the local network. `BluetoothSerialGate` serializes all BLE commissioning operations so tapping multiple offline cameras avoids CoreBluetooth contention. `ShowSubnetAudit` watches the iPad's active Wi-Fi interface with `NWPathMonitor` and warns when the iPad's IPv4 `/24` subnet differs from your saved cameras' last-known `/24` prefix (two routers sharing the same `/24` prefix cannot be distinguished by IP alone).

Tapping `Connect All` connects offline cameras in two phases: a shared parallel LAN sweep (with bounded lower-concurrency retry and support for non-`en0` iPad USB-C Ethernet routes) for cameras already on the network, followed by a serial Bluetooth fallback for cameras that rebooted or lost their Wi-Fi session. If a camera stalls in a stale station-mode session and stops answering Bluetooth identity probes (seen on the Osmo Pocket 3), StageCam sends a Bluetooth AP-reset command (`0x07/0x48 00`), pauses briefly, and retries the Wi-Fi join. Local Network permission denials and unsupported subnets surface explicitly in both the UI and `session.log`.

Two additional Wi-Fi workflows handle off-kit shoots without touching saved `SHOW` credentials:
- **Direct Camera Wi-Fi (SoftAP)**: Connect straight to a single camera's own Wi-Fi access point via BLE Auto-Join (`NEHotspotConfigurationManager`) or manual join (`192.168.2.1` for DJI, `192.168.42.1` for Insta360 Luna) for single-hop post-show media offload or quick bench checks. Entry is blocked whenever any camera is recording, and disconnecting removes the temporary hotspot configuration cleanly.
- **Bring All Cameras to Current Wi-Fi**: Detect the controller's active Wi-Fi SSID with `NEHotspotNetwork.fetchCurrent()`, prompt once for an unfamiliar network's password, store it in a separate per-SSID iOS Keychain vault, skip cameras already reachable on the current subnet, and commission remaining BLE cameras onto that network without overwriting your saved `SHOW` kit profile.

### Live Woodstock mosaic, Controls polish, and preview-first cards

Switch between `Controls` and **Woodstock** from the labeled segmented control in the top toolbar. Live preview runs both while stopped (pre-roll framing) and while recording, and preview-capable cameras automatically open their inline live preview on connect under healthy thermal headroom (`Auto-Show Preview on Connect` in Preferences, on by default).

**Why "Woodstock"?** The name pays tribute to Michael Wadleigh's landmark 1970 documentary *Woodstock* (edited by Thelma Schoonmaker and Martin Scorsese), celebrated for its multi-panel split-screen montage that showed the same live concert simultaneously from multiple camera vantage points, all locked to one synchronized audio track.

In `Woodstock`, connected cameras fill the screen edge to edge in asymmetric panes (`62% / 38%` top and `38% / 62%` bottom for four cameras) separated by `2 pt` black seams. Double-tap a pane to expand it solo, pinch or slide to adjust live zoom on supported cameras, and drag panes to swap layout slots. Every cell displays a compact persistent `Role · Camera` pill (with a red tally dot while rolling, an amber `?` if recording state is unknown, and a persistent orange/red remaining-capacity pill when storage runs low or `FULL` when the card fills). Tap anywhere to reveal the auto-hiding HUD for `Connect All`, `Start All`, confirmed `Stop All`, cue markers, pre-roll presets, live zoom, Director Mode, or returning to Controls.

Periodic-GOP cameras (Pocket 4 Pro, Action 6, Osmo Nano) decode HEVC/AVC streams straight into `AVSampleBufferDisplayLayer`. Because the Osmo Pocket 3 sends one opening AVC IDR at connection with zero periodic GOPs, StageCam keeps a bounded hardware `VTDecompressionSession` warm on Pocket 3 from connect until disconnect, preserving the H.264 reference chain across Woodstock toggles with zero commands sent while recording. If the iPad heats up, `PreviewThermalPolicy` drops secondary periodic-GOP panes to keyframes at `.serious` and pauses all preview decoders at `.critical` without closing datalinks or stopping recording. Live-view stall recovery never runs while a camera is recording or unknown.

In `Controls` (Asymmetric or List layout, plus one-tap Auditorium Dim Mode from the toolbar), each preview-first camera card keeps primary actions compact in the title bar (`Connect`, circular red-circle-to-square record shutter button with Stop confirmation, info toggle, and `…` menu) and gives the card body to live video. Tap the info icon or swipe from the right edge of the preview to slide out a smoked-glass Camera Info overlay, and customize exactly which telemetry items appear (recording status/timecode, format/zoom, firmware, Wi-Fi performance, IP address, audio levels, battery/storage) under **Preferences → Camera Card Visible Info**. Each card supports:
- Recording state, monotonic take timer, and hardware camera silhouette icon.
- Compact metadata and zoom pills (`4K30`, color mode, live zoom factor), plus an inline `Preview` toggle to monitor a single camera's live video inside its Controls card with thermal/bandwidth caps.
- Wi-Fi link health, signal quality, and live transfer rate sampled at 1 Hz.
- Battery percentage, cell voltage, discharge ETA (calculated only after at least a 2% drop over 60 seconds), and low-battery warnings with optional haptics.
- Remaining card space and record time, a storage fill bar, and `LOW`/`FULL` alerts (including DUML `0xD8` `"Storage full or missing SD card"` reporting).
- Smooth stereo PPM audio level bars (handling DJI's raw 14/15 level cliff with ballistics) and pre-roll Frame Rate Mismatch indicators (with one-tap FPS alignment, harmonic 2x/4x/8x slow-motion awareness, and explicit overrides).
- Multi-lens optical selector pill bar (`0.5x`, `1x`, `3x`, `5x` where supported by the camera profile), DJI Camera Inspector sheet (`0x02/0x8E` parameters, tap-to-focus, gimbal virtual stick, ActiveTrack), robotic gimbal and lens Shot Recall Presets, and capability-gated Auditorium Stealth controls (currently marked `Unverified DUML` with onboard checklist guidance).
- Installed firmware version checked against a bundled DJI catalog, plus a re-test warning if firmware changes after capability verification.

### Group control, Virtual Live Switcher, Typed Cue Pad, and wireless offload

`Start All (N)` starts every connected, idle, hardware-verified camera concurrently using OpenCine's `RecordPlan.make(.eligibleSubset)`. If any wireless clip offload is active, StageCam cancels and drains camera playback mode before sending record commands. If one camera fails to start, StageCam reports the error on that card and leaves every rolling camera untouched.

`Stop All (M)` sends stop commands concurrently after a confirmation dialog bound to the exact active takes (`connectionGeneration` and `recordingEpoch`), so a stale dialog cannot stop a new take. If one camera refuses Stop, the others still stop cleanly and the refusing camera stays flagged for individual stop.

While recording, tap the EVS-style Typed Cue Pad (`Mark`, `Highlight -10/+5s`, `Slo-Mo -5/+5s`, `Segment`, `Bad Take`) or switch angles in Virtual Live Switcher (Director Mode) with `CUT` and `AUTO` transitions. Live switcher decisions log non-destructively to `show-take.json` and export to editable Final Cut Pro FCPXML v1.11 multicam timelines without ever interrupting camera recording.

Before rolling, open `Preferences > Pre-Show Checklist & LTC Chirp` to step through readiness checks, disable Osmo Action 6 Voice Control (`0x02/0x8E` PID `0x000A` with GET readback so stage speech cannot trigger "Stop Recording" or "Shut Down"), or run dual-protocol pre-roll wall-clock sync (`0x00/0x6A` and Pocket 3 `0x00/0x4A` with `0x00/0x4B` readback) and OpenCine `TimecodeJam` from the Director sheet. Once all cameras are recording, play the pure-Swift SMPTE 12M LTC audio sync chirp over the iPad speaker so every camera records the chirp into its audio track for `StageCamSync` to decode in post-production. On actively recording Action 6 units, tapping a highlight also mirrors a recording-only R SDK `0xAA 00/11` in-camera marker with `0x02/0xFF` readback.

Every take writes an atomic local sidecar folder under `Library/Application Support/StageCam/Takes/` containing `show-take.json` (show title, UTC start/stop timestamps, camera nicknames, roles, models, firmware, timecode, typed cue markers, and Director Mode cuts) and a Final Cut Pro `take.fcpxml` (v1.11). When you opt in to GPS tagging in Preferences (off by default), StageCam also writes a GPX 1.1 `track.gpx` and includes coordinates in `show-take.json`. `LosslessVideoMetadataInjector` embeds those tags into `.mov` or `.mp4` clips via `AVAssetExportPresetPassthrough` without re-encoding.

Between takes, open **Offload** to browse connected DJI cameras over local Wi-Fi (or Direct SoftAP) and pull full-resolution clips or lightweight `.LRF` proxies directly to Apple Photos (syncing to iCloud Photos once back online), Files / iCloud Drive, or a USB-C SSD. Offload enforces exclusive camera playback ownership, verifies fresh post-exit `0x02/0x80` state before re-enabling recording, validates HTTP `Content-Range` responses and exact file sizes, reserves aggregate iPad disk headroom, matches take sidecars when available, and refuses to browse or download whenever any connected camera is recording or unknown.

StageCam writes redacted connection, discovery, group-control, storage, and recovery events to a rolling 256 KB UTF-8 `session.log` file, viewable in-app through the scrollable **Activity Log** sheet and exportable from Preferences through the system share sheet. Informational toasts on Controls and Woodstock auto-dismiss on your chosen Preferences lifespan (`Off`, `3s`, `5s`, `10s`, or `Stay`), while warnings and critical alerts stay pinned until resolved.

## Mac post-production tools (`StageCamSync` and `StageCamAI`)

Both macOS tools run 100% locally on Apple Silicon with zero cloud uploads and zero GPL/LGPL dependencies.

### `stagecam-sync` (`StageCamSync/`)

Deterministic multicam alignment and Final Cut Pro FCPXML v1.11 exporter. It aligns clips automatically across four fallback layers: embedded QuickTime `tmcd` and BWF `bext` timecode, pure-Swift SMPTE 12M LTC chirp decoding (with crystal drift estimation), and Accelerate FFT audio waveform cross-correlation. It also consumes live Director Mode cuts and Typed Cue Pad markers from `show-take.json`.

```sh
swift test --package-path StageCamSync
swift run --package-path StageCamSync stagecam-sync \
  --take Take01/show-take.json --clips Take01/Footage --out Take01/multicam.fcpxml
```

### `stagecam-edit` (`StageCamAI/`)

Local on-device AI rough-cut planner using Apple Silicon `Vision`, `SoundAnalysis`, and `AVFoundation`. It enforces editorial guardrails (minimum and maximum shot floors, audio-led phrase cuts, wide-angle safety fallback on blur/occlusion/shake, live cue priority, and ignoring `Bad Take` cues for automatic cuts while preserving them as incomplete FCPXML review markers for manual inspection), rejects any remote URL at runtime, and exports non-destructive FCPXML v1.11.

```sh
swift test --package-path StageCamAI
swift run --package-path StageCamAI stagecam-edit \
  --take show-take.json \
  --angles wide=cam1_wide.mov,closeup=cam2_p4p.mov \
  --min-shot 2.5 --out recital-ai-edit.fcpxml
```

## Android Companion (`AndroidCompanion/`)

An open-source Kotlin + Android Camera2 companion app (`minSdk 28`, `targetSdk 35`) that turns Samsung Galaxy (`0.6x`/`1x`/`3x`/`5x`), Google Pixel (`0.5x`/`1x`/`5x`), and other Android 9+ phones into StageCam local-LAN Camera Nodes speaking the open [StageCam Camera Node LAN Protocol](docs/protocols/stagecam-camera-node.md). See [AndroidCompanion/README.md](AndroidCompanion/README.md) for Gradle build and unit test instructions (JDK 17 and Android SDK 35 required).

## Safety guarantees

StageCam enforces five non-negotiable rules across `StageCamKit`, `App`, and `AndroidCompanion`:

1. Never stop recording on disconnect. Wi-Fi drops, thermal throttling, app backgrounding, controller crashes, and relaunches leave rolling cameras writing to their own cards.
2. Unknown state stays unknown. When StageCam loses contact with a camera, it marks recording state as unknown instead of guessing idle or recording.
3. Separate Start and Stop controls. Recording buttons never toggle, and `Stop All` always requires confirmation bound to the active take epochs.
4. Hardware-verified capability gate. Group recording excludes any camera until it completes a 3-second test recording (started by tapping its `Unverified` badge), and uncaptured wire commands (DJI stealth DUML, Zoom BTA-1) never transmit bytes.
5. No secrets or private data in git. Wi-Fi passwords stay in the iOS Keychain, GPS tagging defaults to off, and your Apple Team ID and bundle-ID prefix stay in the gitignored `Config/Local.xcconfig`.

## Requirements

- macOS with Xcode 26 or later (verified on Xcode 27.3 locally and CI `macos-26` Xcode 26.6).
- An iPad simulator runtime on iPadOS 26 or later (required by `scripts/test.sh`).
- An Apple Developer Team ID only if you deploy to a physical iPad or iPhone. Simulator builds and tests need no signing setup.
- `bash`, `python3`, and `sed` for helper scripts.
- Optional (Android Companion only): JDK 17, Android SDK 35, and Gradle 8.9+.

## Quick start

Clone the repository and run the full build and test suite on your Mac:

```sh
git clone https://github.com/littledog-inds/stagecam.git
cd stagecam
scripts/build.sh
scripts/test.sh
swift test --package-path StageCamSync
swift test --package-path StageCamAI
```

`scripts/build.sh` resolves Swift packages, verifies the pinned OpenCine commit (`eb302d290a2f49c6a878e988350ad5c50cf1c9a8`), builds Debug for the iOS Simulator, builds an unsigned Release binary for `arm64` iOS devices, and checks that `BuildMetadata.json` is embedded in both bundles. `scripts/test.sh` runs the `StageCamKit` Swift Testing suite (439 tests across 43 suites) on macOS and on the newest available iPad simulator running iOS 26 or later.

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

3. Open `StageCam.xcodeproj`, choose your iPad or iPhone target, and click Run. Xcode provisions `Config/StageCam.entitlements` (`HotspotConfiguration` and `Access WiFi Information`) automatically when signed with a paid Apple Developer Program team.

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
App/                     Thin SwiftUI shell (ControllerView, WoodstockMosaicView, VirtualLiveSwitcherView,
                         TypedCuePadView, InlineCameraPreviewView, CameraInspectorView, ShotRecallPresetView,
                         LiveDirectorSheet, MediaOffloadView, DirectSoftAPSheet, BringToCurrentWiFiSheet,
                         ActivityLogView, PhoneCameraView, PhoneCameraRecorder, PreShowChecklistView,
                         GearInventoryView, PreferencesView, AboutView, StageCamApp)
StageCamKit/             Local Swift 6 package holding all camera, video, switcher, cue, sync, offload, and store logic
  Sources/StageCamKit/   CameraSessionController seam, DJI station transport, LAN discovery, Direct SoftAP,
                         Current Wi-Fi vault, Voice Control safety, Pocket 4 Pro BLE wake, clock sync, R SDK highlights,
                         27-byte AudioDspBlob & 00/99 named-property codecs, inspector/stealth/shot-recall/PPM meters,
                         Insta360 CE80 & OpenCine Luna, iPhone/Android Camera Node LAN protocol & server, Zoom BTA-1 BLE,
                         LiveVideoStreamController, InlinePreviewPolicy, WoodstockInteractionState, VirtualLiveSwitcherService,
                         LiveDirectorService, TimecodeJamService, OpticalLensSelector, LTCGenerator, PreShowChecklist,
                         MediaOffloadService, GroupRecordCoordinator, ActivityNotificationController, SessionLogStore,
                         ShowTakeMetadata, GearInventoryStore, BuildMetadata
  Tests/StageCamKitTests/ Swift Testing suites (439 tests across 43 suites; macOS host + iPad Simulator)
StageCamSync/            macOS Swift 6 CLI & library for deterministic LTC/timecode/waveform sync + FCPXML v1.11 (28 tests, 5 suites)
StageCamAI/              macOS Swift 6 CLI & library for offline Apple Silicon Vision/SoundAnalysis rough cuts (16 tests, 2 suites)
AndroidCompanion/        Kotlin + Android Camera2 Camera Node companion app (16 unit tests across 5 JUnit 4 suites)
Config/                  Shared, Debug, Release, gitignored Local xcconfig, Info.plist, and StageCam.entitlements
StageCam.xcodeproj/      Universal iOS/iPadOS 26 Xcode project
scripts/                 Pin check, OpenCine bumper, build metadata, build, test, screenshot, and Mudi 7 scripts
docs/                    Design doc, development guide, chunk plans, protocol specs, screenshots, hardware notes
```

`App/` stays thin so transport state machines, video parsing, offload safety checks, switcher and cue logic, metadata export, and group-control rules run under `swift test` on macOS without UI dependencies.

## Scripts and CI

| Command | Purpose |
|---|---|
| `scripts/check-pin.sh --strict` | Verifies that `StageCamKit/Package.swift`, `OpenCinePin.swift`, and both `Package.resolved` files match the exact OpenCine SHA, and checks that no Team ID leaked into `project.pbxproj`. |
| `scripts/bump-opencine.sh` | Updates the OpenCine commit SHA across `Package.swift` and `OpenCinePin.swift`, re-resolves packages, and runs build and test checks. |
| `scripts/generate-build-metadata.sh` | Emits non-secret Git and GitHub Actions provenance into `BuildMetadata.json` during Xcode builds. |
| `scripts/build.sh` | Runs package resolution, strict pin check, Simulator Debug build, unsigned Device Release build, and embedded `BuildMetadata.json` verification. |
| `scripts/test.sh` | Runs `check-pin.sh`, macOS host `swift test`, and iPad Simulator `xcodebuild test` (439 tests across 43 suites). |
| `scripts/configure-mudi7.sh` | Audits or applies a 5 GHz show Wi-Fi profile on a GL.iNet Mudi 7 over SSH. |
| `scripts/screenshots.sh` | Builds StageCam (Debug), stages AI-disclosed demo stills into the Simulator sandbox, and captures updated iPad Simulator PNGs into `docs/screenshots/`. |

GitHub Actions (`.github/workflows/ci.yml`) runs `scripts/check-pin.sh --strict`, `scripts/build.sh`, and `scripts/test.sh` on `macos-26` for every code pull request and push to `main`.

## Documentation

- [Roadmap](ROADMAP.md): release milestones from `v0.1.0` through `v0.5.0` and open hardware gates.
- [Changelog](CHANGELOG.md): versioned release notes and `[Unreleased]` changes.
- [Contributing](CONTRIBUTING.md): local setup, safety rules, and pull request checklist.
- [Security policy](SECURITY.md): private vulnerability reporting and credential boundaries.
- [Privacy](PRIVACY.md): local-only storage, Keychain policy, opt-in GPS rules, and data removal.
- [Code of Conduct](CODE_OF_CONDUCT.md): community participation standards.
- [Design document](docs/design.md): architecture, camera matrix, timecode and audio plan, proof-test checklist, and phased roadmap.
- [Development guide](docs/development.md): chunk workflow, OpenCine pin policy, Swift 6.2 CI rules, and GitHub conventions.
- [Build plan status](docs/plans/README.md): phase gates and links to individual chunk plans.
- [Project notes](docs/project-notes.md): hardware notes, router tips, and live test logs.
- [Future work](docs/future-work.md): remaining physical hardware soak and capture items.
- [Protocol specs](docs/protocols/stagecam-camera-node.md): open LAN Camera Node protocol, [Zoom BTA-1 capture guide](docs/protocols/zoom-bta1.md), and [DJI stealth DUML research](docs/protocols/dji-stealth-duml.md).
- [Reference repositories](docs/reference-repos.md): verified protocol docs for DJI, Insta360, Zoom, iPhone/Android, and Blackmagic Camera.
- [Third-party notices](THIRD_PARTY_NOTICES.md): upstream license, attribution, AI demo still disclosure, and trademark notes.

## License and third-party code

StageCam is released under the [MIT License](LICENSE). It links [OpenCine](https://github.com/erik-sutton95/OpenCine) (Apache License 2.0) at pinned commit `eb302d290a2f49c6a878e988350ad5c50cf1c9a8`; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for binary distribution notice requirements.

StageCam is an independent open-source project and is not affiliated with, endorsed by, or sponsored by DJI, Insta360, Zoom, GL.iNet, Samsung, Google, Blackmagic Design, or Apple. All product names and trademarks belong to their respective owners.

Last reviewed: 2026-12-23
