# Changelog

All notable changes to StageCam are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and StageCam adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.6.1] - 2026-12-25

StageCam `v0.6.1` adds an opt-in, strictly read-only Protocol Inspector (`Live Wire`) inside `WireLogSheet` and Direct Camera Wi-Fi (SoftAP) for live on-device DJI DUML and Insta360 frame inspection with pre-buffer credential and GPS redaction.

### Highlights

- Opt-in Developer toggle in `Preferences > Diagnostics` reveals a read-only `Live Wire` tab inside `WireLogSheet` and Direct SoftAP `Wire Log`, backed by a bounded `400`-frame ring buffer (`250...500`), `<= 4 Hz` throttled UI updates, Pause/Resume, and zero capture overhead (`nil` tap) when disabled (#151, #210).
- Curated DJI DUML (`cmdSet`/`cmdId`, `0x00/0x99` `SubscribePush` topics, `0x02/0x8E` PIDs, `0x04/0x4C` gimbal actions) and Insta360 (`CE81`/`CE82`, Luna UCD2) decoders with direction/opcode/shorthand filters, a `Hide Heartbeats` toggle, and per-opcode amber byte-diff highlighting (#151, #210).
- Pre-buffer redaction (`<REDACTED len=N>`) for DJI pairing/Wi-Fi/GPS payloads, Insta360 `CE82 0x83` GPS NMEA, and Luna credential commands/options (fail-closed on empty `optionIDs`), plus strict JSONL and plain-text `ShareLink` exports sanitized through `SessionLogStore.redactSensitiveContent(_:)` (#151, #210).

### Added

- Strictly read-only `ProtocolInspectorStore`, `ProtocolLookupTable`, `ProtocolWireRedactor`, and `ProtocolInspectorView` (`Live Wire` tab in `WireLogSheet` and `Wire Log` sheet button in `DirectSoftAPSheet`) with opt-in `ControllerPreferences.protocolInspectorEnabled` (`false` by default) and `Erase All StageCam Data` cleanup (#151, #210).
- Read-only session wire taps across `DJIStationSession` (including `activeDirectDJISession` and transport-level preview frames via `setOutboundPreviewFrameTap`), `Insta360GPSRemoteSession` (gated strictly on pinned `bleIdentifier`, `expectedCameraIdentifier`, and bound central ID), and `Insta360LunaAdapter` (reporting `supportsRawWireCapture = false` on `OpenCineLunaTransport` without fabricating synthetic bytes) (#151, #210).

### Changed

- Bumped app marketing version to `0.6.1` (build `7`), aligned `stagecam-sync`, `stagecam-edit`, and `AndroidCompanion` version metadata to `0.6.1`, and updated documentation for `v0.6.1` (#211).

### Security

- Redacted DJI `0x07/{07,0E,45,46,47}`, sensitive `0x00/0x99` credential and GPS topics/values, Insta360 `CE82 0x83` GPS NMEA, Luna `cmd 112`/`215`/`notif 8232`, and Luna options `36`/`37`/`43` (plus fail-closed empty-ID `getOptions`/`setOptions`) before ring-buffer storage and sanitized exported JSONL/text fields individually before encoding (#151, #210).

### Internal

- Added `13` Swift Testing unit and integration tests in `ProtocolInspectorTests` covering disabled `nil` tap zero-overhead behavior, ring-buffer clamping, injected-clock throttling and Pause/Resume, per-opcode byte diffs, pre-buffer redaction, and strict JSONL export parsing, bringing total monorepo verification to `768` tests (`656` `StageCamKit` across `70` suites, `7` `StageCamAppTests`, `16` `StageCamUITests`, `35` `StageCamSync`, `20` `StageCamAI`, and `34` `AndroidCompanion`) (#151, #210).

## [0.6.0] - 2026-12-24

StageCam `v0.6.0` hardens DJI protocol safety, preview stability, and iPad screen-wake protection, and adds Stage Plot with multi-gimbal Auto-Aim, Venue Sound Check, selectable editorial video metadata with verified QuickTime `.mov` stamping, Android single-file fMP4 consolidation, iPadOS 26 accessibility and HIG polish, A12 performance isolation, and automated XCUITest UI QA.

### Highlights

- Stage Plot with live zoom- and yaw-responsive FOV cones, Tap-to-Aim, and on-device Apple Vision Auto-Aim with 1-tap `Undo Aim` (#192).
- Selectable `VideoMetadataPreferences` with immutable take-policy snapshots (#182), shared APFS CoW `QuickTimeMovieStampingEngine` (`tmcd`, `chap`, ProApps Studio keys, raw `free`-atom GPS byte scrubbing) (#188), iPhone native metadata/`startPTS`/optics/post-stop stamping (#191), and Android single-file fMP4 consolidation with editorial `.mov` handoff (#190).
- Named Venue Audio Presets, camera-meter Sound Check, and opt-in in-memory iPad Ambient Decibel Reader (#157).
- Preview-first camera cards with circular `RecordShutterButton`, slide-out smoked-glass Camera Info overlay, retro `WOODSTOCK` wordmark (#146), Display P3 `ConsolePalette` (#128, #129), unified `CameraFeatureProfile` optical vs. digital zoom stops (#180), Dynamic Type/VoiceOver/Reduce Motion (#158), iPadOS keyboard commands & String Catalog (#178), and an app-wide HIG layout sweep (#183).
- DJI protocol safety and live reliability: OpenCine `eb302d29` station reuse (#100), H.264 `frame_num` reference-loss detection with safe idle IDR refresh (#202), Pocket 3 mid-session stall recovery (#165), bounded 15 fps iPhone preview framing (#205), full-workflow iPad keep-awake and background preview decoder suspension (#207), A12 telemetry/REC/audio isolation (#187), fail-closed Camera Node auth and storage hardening (#140, #142, #143, #144), and automated dual-Simulator XCUITest UI QA (#185).

### Added

- Action 6 Voice Control pre-show kill-switch (`DJIVoiceControlSafety`, `0x02/0x8E` PID `0x000A = 00` with mandatory GET readback) wired into Pre-Show Checklist and DJI Camera Inspector (#98).
- Pocket 4 Pro (`0x0022`-only) sleeping BLE `0x00/0x2B` wake reply (`DJIPocket4ProWake`) with deterministic pre-handshake stream buffering (#99).
- Dual-protocol pre-roll wall-clock sync (`DJIClockSync`: `0x00/0x6A`, Pocket 3 `0x00/0x4A`, and `0x00/0x4B` readback) and recording-only R SDK `0xAA 00/11` highlight mirror (`DJIRSDKHighlight`, `0x02/0xFF` readback) (#106).
- Length-preserving 27-byte `DJIAudioDspBlobCodec`, logical-count `DJINamedPropertyCodec` (`0x00/0x99` `flags 0x40` ACK), and read-only `DJIExtendedTelemetry` decoders (`timecode_info`, Action 6 `0x02/0x8E` telemetry, `cam_auto_aperture_range`, R SDK `1D/02` thermal state) (#97).
- Direct Camera Wi-Fi (SoftAP) mode (`DJIDirectSoftAP`, `DirectSoftAPSheet`, `Config/StageCam.entitlements`) supporting BLE Auto-Join (`HotspotConfiguration`) and manual-join (`192.168.2.1` / `192.168.42.1`) media offload and live preview with active-recording refusal and clean hotspot teardown (#114).
- Bring All Cameras to Current Wi-Fi (`CurrentWiFiCommissioning`, `BringToCurrentWiFiSheet`) with `NEHotspotNetwork.fetchCurrent()` SSID detection, a per-SSID Keychain vault separate from saved `SHOW` credentials, warm-LAN skip, and serialized BLE commissioning (#116).
- Scrollable in-app Activity Log (`ActivityLogView`, `SessionLogStore` structured ring buffer with secret/GPS redaction) pushed as its own full page, critical-only top banners, configurable toast lifespan (`Off (Log Only)` default, `3s`, `5s`, `10s`, `Stay`), direct `+` Add Camera toolbar button, and compact record buttons (#109, #123).
- In-app What's New & Change History screen (`ChangeHistoryView`) in About StageCam bundling non-secret per-commit history since the last release tag and structured `CHANGELOG.md` release notes into `BuildMetadata.json` at build time (#131).
- Preview-first camera cards defaulting to live preview on connect (`autoShowInlinePreviewOnConnect`), circular camera record shutter (`RecordShutterButton`, circle-to-square morph with Stop confirmation) moved alongside `Connect` into card title bars and Camera Node, slide-out smoked-glass camera info overlay with per-item visibility preferences (`CameraCardTelemetryVisibility`), and a retro hand-lettered `WOODSTOCK` wordmark (`WoodstockWordmarkView`) (#146).
- Unified Display P3 `ConsolePalette`, `>= 44 pt` live ergonomics, smoked Woodstock HUD, landscape Phone Camera Node, Offload batch confirmation, Controls IA refresh, tile parity, live tap-focus preview, and SwiftUI micro-interaction polish (#128, #129).
- Named Venue Audio Presets, camera-meter Sound Check, and opt-in in-memory iPad Ambient Decibel Reader (`VenueSoundCheckView`, `AmbientDecibelMonitor`) (#157).
- Unified `CameraFeatureProfile` separating optical vs. digital zoom stops and firmware-gated features across camera families (#180).
- Dynamic Type scaling, VoiceOver Woodstock and blackout actions, `>= 44 pt` touch targets, and Reduce Motion / Reduce Transparency support (`AccessibilityPolicy`) (#158).
- iPadOS keyboard commands (`StageCamCommands`), pointer hover and haptics polish, `Localizable.xcstrings` String Catalog, and iOS 26 UI surfaces (#178).
- Selectable `VideoMetadataPreferences` (`Minimal`, `NLE Multicam`, `Broadcast`, `Custom`), immutable take-start `metadataPolicy` snapshots, per-camera capability matrix, and offload tagging bugfixes (#182).
- Shared verified QuickTime `.mov` stamping engine (`QuickTimeMovieStampingEngine`) using APFS copy-on-write `clonefile` + `AVMutableMovie` header rewrites, Reader/Writer passthrough GPS scrubbing, SMPTE `tmcd`, split-clip `chap` tracks, ProApps Studio keys, Gyroflow preservation, and `docs/metadata-nle-compatibility.md` (#188).
- Android Companion single-file crash-safe fragmented MP4 consolidation (`Mp4SegmentConsolidator`), LAN clock sync, Camera2 optics/audio/cues in `manifest.json`, and `StageCamSync` editorial `.mov` handoff (`AndroidTakeImporter`) (#190).
- iPhone Camera Node native QuickTime metadata (`PhoneNodeMetadata`), iOS 18.2+ `startPTS`, device optics/audio route reporting, and serial post-stop `.mov` stamping (`PhoneNodePostStopStamper`) (#191).
- Interactive Stage Plot (`StagePlotView`, `StagePlotLayout`) with live zoom- and yaw-responsive FOV cones plus multi-gimbal Tap-to-Aim and on-device Vision Auto-Aim (`GimbalAutoAim`) with 1-tap `Undo Aim` (#192).
- Structured LAN discovery diagnostics (`DJILANDiscovery`), coalesced shared subnet sweeps with lower-concurrency retry, non-`en0` iPad USB-C Ethernet route support, correlated `0x07/0x07` identity verification, and explicit Local Network denial propagation (#113).

### Changed

- Bumped pinned OpenCine revision to `eb302d290a2f49c6a878e988350ad5c50cf1c9a8` (adopting verified DJI station reuse), added pending-record reconnect deferral, and bounded `probeForIdentity` deadlines (#100).
- Offloaded main-actor decode and file I/O, added memory-pressure shedding without interrupting active recordings, hardened LTC and GPS sessions, and isolated multi-window scene state (#156).
- Isolated live telemetry, REC timers, audio meter fast-path, and preview observation (`CameraPresentationState`, `CameraRoster`, `IsolatedTelemetryViews`) for smooth 4-camera rendering on A12 iPads (#187).
- Optimized core hot paths with linear-time FCPXML indexing (~10x faster), `O(N)` offload manifest lookup, throttled transfer progress, and incremental `SessionLogStore` ring buffering (#186).
- Updated `docs/protocols/dji-stealth-duml.md` and `docs/reference-repos.md` with physical Action 6 `rvictl` capture findings, per-model onboard fallbacks, `0x53` UI service status, and audited Osmo protocol references (#93).
- Bumped app marketing version to `0.6.0` (build `6`), aligned `stagecam-sync`, `stagecam-edit`, and `AndroidCompanion` version metadata to `0.6.0`, and refreshed documentation and iPad Simulator screenshots (#203, #208).

### Fixed

- Prevented iPad auto-lock across every active StageCam workflow (connecting, BLE commissioning, Bring All to Current Wi-Fi, Media Offload, scanning, Direct SoftAP, Sound Check, and unresolved takes) via `ScreenWakeController` with SpringBoard refresh, 30-second foreground watchdog recovery, and `session.log` logging, and suspended local preview decoders in the background so locking the screen never triggers an iOS background-GPU kill while cameras keep recording (#207).
- Bounded iPhone Camera Node preview framing to fit card viewports cleanly and raised the nominal preview stream cadence from 5 fps to 15 fps (#205).
- Fixed Osmo Action 6 / AVC live preview P-frame drift via ITU-T H.264 SPS and slice `frame_num` continuity validation, `requiresFlushToResumeDecoding` flushing, rate-limited idle `0x09/0xA8` IDR refresh, recording-safe hold release + post-stop refresh, and manual `Refresh Preview` access while streaming (#202).
- Hardened recording-epoch safety across capability tests (requiring ACK + continuous fresh `0x02/0x80` evidence), modeled explicit 2-bit `0x02/0x80` transitions (`0x41` starting, `0xC1` stopping), bound record retries to take epochs, guarded cancelled LAN retries before BLE fallback, enforced AP-restore safety guards, and prevented redundant non-Pocket-3 `0x09/0xA8` GOP resets (#112).
- Hardened individual camera stop epochs, added ShowKit corrupt-load lock, and hardened take/GPS persistence (#143).
- Added iOS `beginBackgroundTask` offload/recording protection, durable offload staging, backup exclusion, and iOS file protection (`BackgroundTaskAssertion`, `StorageProtection`) (#144).
- Enforced exclusive camera playback ownership during wireless clip offload, strongly retained `SessionDjiAppleMediaPort`, required fresh post-exit `0x02/0x80` confirmation before recording, and added HTTP `Content-Range` and exact-size transfer validation (#108).
- Wired 27-byte `DJIAudioDspBlobCodec` and Pocket 4 Pro `-62` to `+218` degree pan bounds + cross-stop checks into active controls, separated requested controls from confirmed camera readback, validated `camcap_video_format` before preset `0x02/0x18` writes, hardened Pocket 3 format-poke recovery, and eliminated a wall-clock timing flake in `DJICameraControlsTests` (#115).
- Reset Pocket 3 `warmPrimeAttempts` after sustained healthy video output, guarded stale-generation VideoToolbox callbacks and AVC/HEVC codec switches, gated `0x0D/0x02 @27` dock detection strictly to verified Osmo Nano (`0x0019`), tracked storage and remaining-time freshness independently, added Nano `0xD6` USB and manual-exposure `0xE3` Pro-mode hints, gated Pocket 3 WB tint on readback, cleared stale capability evidence on manual-IP DHCP reuse, and retained zoom restrictions on unknown color profiles (#117).
- Recovered Osmo Pocket 3 mid-session preview stalls while confirmed stopped and clarified `PREVIEW STALLED` badge semantics (#165).
- Fixed DJI Osmo Pocket 3 / Pocket V2 `cam_audio_status_v2` audio meter `0...14` segment scaling (eliminating `-51.6 dBFS` squash), added stale-audio decay and playback clear, fixed signed-Int16 `.tenthsDB` loud-first scale latching, and added bounded raw audio hex diagnostics (#127).
- Fixed Osmo Pocket 3 `cam_audio_status_v2` audio meters pinning red at `0.0 dBFS` by decoding Pocket 3 on its hardware `0...100` percent scale (`.percent0To100`), keeping Action 6 / Osmo Nano / Pocket 4 Pro on `0...14` segments, and monotonically latching `.percent0To100` when an unmapped model exceeds `14` (#155).
- Named affected cameras in battery and storage alerts, added charging status framing, and prevented header pill wrapping (#181).
- Completed app-wide 25-file SwiftUI HIG and layout sweep fixing pill clipping, truncation, hit targets, confirmation dialogs, and RTL chevrons (`ConsoleHIGModifiers`) (#183).
- Fixed Phone and Android Camera Node Stop parity, zero-client idle efficiency, honest Android `preview_deferred`/thermal gating, atomic `AsyncManifestWriter`, and bounded outbound queues (#184).
- Resolved duplicate `DJIVoiceControlState` enum declaration after merging parallel PRs #97 and #98 (#111).

### Security

- Stored per-SSID Wi-Fi passphrases in the iOS Keychain keyed by SHA-256 of the exact SSID (`AfterFirstUnlockThisDeviceOnly`), separated from the default `SHOW` secret, and redacted passwords, raw station identities, and GPS coordinates across `session.log` and `ActivityLogView` (#109, #113, #116).
- Completed `PrivacyInfo.xcprivacy` Required Reason APIs, tightened ATS local-networking configuration, enforced explicit consent gates, added in-app `Erase All StageCam Data` (`StageCamDataEraser`), and added a dark launch screen (#140).
- Hardened Phone Camera Node with fail-closed Keychain passcode auth, pre-auth `probeIdentity`, TCP listener recovery, early-stop alerts, and AVFoundation session resilience (#142).
- Routed GPS-stripped clips in `QuickTimeMovieStampingEngine` through Reader/Writer passthrough so zero raw ISO-6709 GPS bytes remain inside QuickTime `free` atoms on disk (#188).

### Internal

- Added `StageCamAppTests` (`7` tests, `1` suite), full-monorepo CI (`macos-packages` + `android-companion` jobs), `os.Logger` + local `MetricKit` subscriber (`StageCamMetricKitSubscriber`), and Simulator flake fixes (#179).
- Added automated XCUITest geometry, clipping, accessibility, and functional UI QA (`StageCamUITests`, `16` tests across `2` classes, `scripts/ui-qa.sh`, dual-Simulator CI job) (#185).
- Extracted shared camera card, banner, and Stop-dialog primitives (`ConsoleUIPrimitives`) and split `ControllerView` and `WoodstockMosaicView` into focused files under 800 LOC (#189).
- Bounded `StageCamAI` streaming PCM (64 KiB) and `StageCamSync` audio cache (64 MiB LRU), added shared cross-package `show-take.json`/`take.fcpxml` schema fixtures, and modularized `ShowTakeMetadata`, `MediaOffloadService`, `DJIStationSession` (`DJITelemetryReducer`, `DJIMediaPlaybackGate`, `DJIFormatPokeRecovery`, `DJIStealthAndVoice`, `DJIReplyWaiter`), and `StageControllerStore` (`TakeCoordinator`, `PreviewCoordinator`, `CameraSessionFactory`) (#193, #194, #199).
- Expanded monorepo verification to `643` `StageCamKit` tests (`69` suites), `7` `StageCamAppTests` (`1` suite), `16` `StageCamUITests` (`2` classes), `35` `StageCamSync` tests (`8` suites), `20` `StageCamAI` tests (`4` suites), and `34` `AndroidCompanion` Kotlin tests (`8` test files) (#97–#207).

## [0.5.0] - 2026-12-22

StageCam v0.5.0 rolls up the v0.3.0 multi-vendor core, v0.4.0 dark-auditorium UX and camera drivers, Phase 2 local macOS post-production tools, and v0.5.0 Broadcast Control Room features into one release on top of v0.2.0.

### Highlights

- Broadcast Control Room workflows: Virtual Live Switcher (Director Mode) logging live `CUT` and `AUTO` switches to FCPXML v1.11 (#80), EVS-style Highlight & Typed Cue Pad (`Mark`, `Highlight`, `Slo-Mo`, `Segment`, `Bad Take`) (#74), robotic gimbal and lens Shot Recall Presets (#78), and inline per-camera live preview toggles on the Controls screen (#84).
- Multi-vendor camera and audio drivers: universal iPhone Camera Node mode with crash-safe fragmented QuickTime recording (#55), open-source Kotlin Android Camera2 companion app (`AndroidCompanion/`) (#73), plus `StageCamKit` library drivers for Insta360 GO 3S and X3/X4/X5/X6 `CE80` BLE, OpenCine Luna (#51, #70), and Zoom BTA-1 BLE transmit-guarded until physical GATT capture (#68).
- Dark-auditorium Controls and Woodstock polish: flattened tally cards, metadata and zoom pills, labeled `Controls | Woodstock` toolbar switcher (#58), Woodstock solo angle, inline zoom, drag-to-swap, and REC timer (#54), custom pre-roll preset manager and Auditorium Dim Mode (#56), capability-gated DJI Camera Inspector (#57), multi-lens optical selector (#59), and smooth PPM DJI audio meters (#85).
- Local Apple Silicon macOS post-production CLIs (100% offline, zero cloud uploads): `StageCamSync` (`stagecam-sync`) deterministic timecode, LTC, and audio waveform multicam sync to FCPXML v1.11 (#71), `StageCamAI` (`stagecam-edit`) on-device Vision/SoundAnalysis rough-cut planner (#69), plus SMPTE 12M LTC chirp generator, pre-show checklist (#49), and OpenCine `TimecodeJam` pre-roll sync (#67).

### Added

- Virtual Live Switcher (Director Mode) (`VirtualLiveSwitcherService`, `VirtualLiveSwitcherView`) with live `CUT`/`AUTO` program switching, sidecar logging, and editable FCPXML v1.11 multicam timeline export in `StageCamSync` (#80).
- EVS-style Highlight & Typed Cue Pad (`TypedCuePadView`) with `Mark`, `Highlight` (`-10/+5s`), `Slo-Mo` (`-5/+5s`), `Segment`, and `Bad Take` cue types persisted to `show-take.json` and exported as FCPXML v1.11 markers (#74).
- Robotic gimbal and lens Shot Recall Presets (`ShotRecallPresets`, `ShotRecallPresetView`) with capability-gated DJI gimbal attitude and lens preset recall (#78).
- Inline per-camera live preview toggle on Controls cards (`InlineCameraPreviewView`, `InlinePreviewPolicy`) with A12 thermal and concurrent-stream caps (#84).
- Clean-room Insta360 GO 3S `CE80` GPS Remote BLE peripheral driver (#51) and Insta360 X3/X4/X5/X6 `CE80` display parsing plus OpenCine Luna adapter (#70).
- Universal iPhone Camera Node mode (`PhoneCameraView`, `PhoneCameraRecorder`, `PhoneCameraServer`, `PhoneCameraSession`) writing crash-safe fragmented QuickTime movies with Bonjour (`_stagecam._tcp`) discovery, manual IP fallback, and reconnect safety (#55).
- Open-source Kotlin + Android Camera2 companion app (`AndroidCompanion/`) and open [StageCam Camera Node LAN Protocol](docs/protocols/stagecam-camera-node.md) with 4-timestamp LAN clock sync and Swift/Kotlin wire-protocol tests (#73).
- Clean-room Zoom BTA-1 BLE protocol capture guide (`docs/protocols/zoom-bta1.md`) and `ZoomBLEDriver` (`ZoomBTA1Protocol`, `ZoomBTA1Session`, `ZoomBTA1Transport`) gated by `ZoomBTA1CommandGuard` until physical hardware capture confirms opcodes (#68).
- Capability-gated DJI Camera Inspector sheet (`CameraInspectorView`, `DJICameraControls`) for `0x02/0x8E` settings, tap-to-focus, gimbal virtual stick nudges, and ActiveTrack (#57).
- DJI Auditorium Stealth DUML protocol research (`docs/protocols/dji-stealth-duml.md`), capability-gated `DJIStealthControls` refusing unverified wire writes (`Unverified DUML`), and onboard dark-auditorium checklist UI (#76).
- Brand-neutral multi-lens optical selector (`OpticalLensSelector`, `OpticalLensPillBar`) supporting `0.5x`/`0.6x`/`1x`/`3x`/`5x` optical lenses across DJI, iPhone, and Android nodes (#59).
- Woodstock full-screen direct gestures (`WoodstockInteractionState`): double-tap solo angle, inline pinch/slider zoom, drag-to-swap pane ordering, and live REC timer (#54).
- Custom pre-roll preset CRUD manager, renamed `Controls Layout` (`Asymmetric | List`), and toolbar-accessible Auditorium Dim Mode (#56).
- Pure-Swift SMPTE 12M LTC audio sync chirp generator (`LTCGenerator`) and pre-show readiness checklist (`PreShowChecklist`, `PreShowChecklistView`) (#49).
- OpenCine `TimecodeJam` pre-roll sync service and guardrailed `LiveDirectorSheet` (`TimecodeJamService`, `LiveDirectorService`) (#67).
- Deterministic macOS post-production package `StageCamSync` (`stagecam-sync`) aligning embedded `tmcd`, BWF `bext`, SMPTE 12M LTC chirps, and Accelerate FFT audio cross-correlation into validated FCPXML v1.11 multicam timelines (#71).
- Local on-device macOS AI editor package `StageCamAI` (`stagecam-edit`) using Apple Silicon Vision and SoundAnalysis with minimum-shot, audio-led cut, wide-safety fallback, and zero-network guardrails (#69).
- Data-driven camera catalog (`CameraCatalog`), owned-unit gear inventory (`GearInventoryStore`, `GearInventoryView`), AppIcon artwork, bundled upstream license texts, and `scripts/bump-opencine.sh` (#53).
- Embedded non-secret Git and GitHub Actions build provenance (`BuildMetadata`, `scripts/generate-build-metadata.sh`) displayed in About StageCam and verified by `scripts/build.sh` (#82).

### Changed

- Polished Controls tally cards with flattened surfaces, compact metadata/zoom pills, refined crimson dark-auditorium palette, and a labeled `Controls | Woodstock` segmented toolbar switcher (#58).
- Bumped app marketing version to `0.5.0` (build `5`), aligned `stagecam-sync` and `stagecam-edit` CLI version strings and `AndroidCompanion` version metadata to `0.5.0`, and refreshed all iPad Simulator screenshots and documentation.

### Fixed

- Replaced DJI's raw 14/15 audio meter level cliff with `DJIAudioMeterDecoder` and smooth PPM ballistics so audio bars read accurately instead of snapping between low and full scale (#85).
- Made `ZoomBTA1DriverTests` deterministically wait for the initial connect `statusPoll` before clearing recorded frames, eliminating an async test race (#77).

### Internal

- Expanded automated verification to 274 `StageCamKit` Swift tests across 29 suites (macOS host + iPad Simulator), 28 `StageCamSync` tests across 5 suites, 16 `StageCamAI` tests across 2 suites, and 16 `AndroidCompanion` Kotlin unit tests across 5 JUnit 4 suites (#49, #51, #53, #54, #55, #56, #57, #58, #59, #67, #68, #69, #70, #71, #73, #74, #76, #77, #78, #80, #82, #84, #85).
- Verified every feature PR with multi-round independent Codex `gpt-6.3-astra` High adversarial reviews before merge.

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

[Unreleased]: https://github.com/littledog-inds/stagecam/compare/v0.6.1...HEAD
[0.6.1]: https://github.com/littledog-inds/stagecam/compare/v0.6.0...v0.6.1
[0.6.0]: https://github.com/littledog-inds/stagecam/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/littledog-inds/stagecam/compare/v0.2.0...v0.5.0
[0.2.0]: https://github.com/littledog-inds/stagecam/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/littledog-inds/stagecam/releases/tag/v0.1.0
