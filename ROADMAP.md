# StageCam roadmap

StageCam ships in tested chunks so recording safety precedes new controls. Milestones and epics live in [GitHub Milestones](https://github.com/littledog-inds/stagecam/milestones), [GitHub Issues](https://github.com/littledog-inds/stagecam/issues), and [docs/plans/README.md](docs/plans/README.md).

## `v0.1.0`: Core DJI 4-camera controller and open-source launch (Shipped)

- Universal iOS/iPadOS 26 Swift 6 app (`StageCam`) and brand-neutral `StageCamKit` package pinned to OpenCine (`936570cc3841`).
- Hardware-verified 4-camera DJI station-mode control (Osmo Pocket 4 Pro, Osmo Pocket 3, Osmo Nano, Osmo Action 6) over any 5 GHz WPA2 show Wi-Fi network.
- Bluetooth Wi-Fi onboarding, automatic BLE-to-Wi-Fi re-join after power cycles, and automatic `0x07/0x48 00` AP-reset recovery.
- Separate `Start All` and confirmed `Stop All` with take-epoch protection, 3-second hardware capability verification, and partial-failure isolation.
- Woodstock mosaic, 1 Hz Wi-Fi link health, stereo audio meters, battery voltage and discharge ETA, low-battery warnings, firmware catalog checks, Preferences, and `session.log` export.

## `v0.2.0`: Live Woodstock mosaic, wireless offload, metadata sidecars, and safety guardrails (Shipped)

- Full-screen Woodstock live HEVC/AVC multi-angle video mosaic (`AVSampleBufferDisplayLayer`, persistent `Role · Camera` pane labels, A12 thermal guardrails, tap-to-reveal HUD), Osmo Pocket 3 warm hardware `VTDecompressionSession` decoding (live preview both idle and mid-recording with zero camera commands while rolling), saved DJI pre-roll presets (`0x02/0x18`, `0x02/0x42`), capability-gated live zoom (`0x02/0xB8`), and two-phase `Connect All` (`#10`, `#60`, PRs `#13`, `#61`).
- Wireless clip and `.LRF` proxy offload to Apple Photos (iCloud Photos), Files / iCloud Drive, or USB-C SSD with recording-safety drain guards, aggregate storage headroom reservation, and sidecar matching (`#11`, PR `#50`).
- Pre-roll Frame Rate Mismatch warning with one-tap FPS alignment, harmonic 2x/4x/8x slow-motion awareness, intentional overrides, and camera form-factor silhouettes (`#21`, `#47`, PRs `#46`, `#48`).
- Prominent camera storage fill bars, `LOW`/`FULL` alerts in Controls and Woodstock, and DUML `0xD8` SD-card full error mapping (`#60`, PR `#61`).
- Globally serialized BLE commissioning (`BluetoothSerialGate`) and live Wi-Fi subnet mismatch guard (`ShowSubnetAudit` + `NWPathMonitor`) (`#47`, PR `#48`).
- Per-take metadata sidecars (`show-take.json`, GPX 1.1 `track.gpx`, Final Cut Pro `take.fcpxml` v1.11), live `Mark` cue markers, strictly opt-in CoreLocation GPS tagging, and lossless QuickTime/MP4 passthrough metadata injection (`#12`, PR `#22`).
- In-app dark-auditorium About StageCam screen with version, OpenCine pin, safety summary, and third-party licenses (`#44`, PR `#45`), plus verified protocol catalog (`#23`, PR `#24`) and full documentation refresh (`#25`, PR `#43`).

## `v0.5.0`: Multi-vendor control, Broadcast Control Room, and local Mac post-production (Shipped)

Software features from `v0.3.0`, `v0.4.0`, `Phase 2`, and `v0.5.0` shipped together into `v0.5.0`:

- Multi-vendor drivers and sync (`#26` to `#28`, `#31` to `#34`): clean-room Insta360 GO 3S and X3/X4/X5/X6 `CE80` BLE drivers plus OpenCine Luna adapter (PRs `#51`, `#70`), universal iPhone Camera Node mode with fragmented local QuickTime recording (PR `#55`), Kotlin + Camera2 `AndroidCompanion/` app and open LAN protocol spec (PR `#73`), clean-room Zoom BTA-1 BLE driver transmit-guarded pending physical GATT capture (PR `#68`), pure-Swift SMPTE 12M LTC audio sync chirp and pre-show readiness checklist (PR `#49`), and data-driven camera catalog, owned-unit gear inventory, AppIcon, bundled licenses, and `scripts/bump-opencine.sh` (PR `#53`).
- Dark-auditorium UX and camera controls (`#15` to `#20`, `#30`, `#52`, `#81`, `#83`, Epic `#40`): flattened tally cards, metadata/zoom pills, and labeled `Controls | Woodstock` toolbar switcher (PR `#58`), Woodstock solo angle, inline zoom, drag-to-swap, and REC timer (PR `#54`), renamed `Controls Layout`, custom preset CRUD, and Auditorium Dim Mode (PR `#56`), capability-gated DJI Camera Inspector (PR `#57`), capability-gated DJI Auditorium Stealth UI gated as `Unverified DUML` (PR `#76`), brand-neutral multi-lens optical selector (PR `#59`), inline per-camera live preview toggle on Controls (PR `#84`), smooth PPM DJI audio meters (PR `#85`), and embedded Git + GitHub Actions build metadata in About (PR `#82`).
- Broadcast Control Room (`#63` to `#66`, Epic `#66`): Virtual Live Switcher (Director Mode) logging `CUT` and `AUTO` switches to `show-take.json` and editable FCPXML v1.11 multicam timelines (PR `#80`), EVS-style Highlight & Typed Cue Pad (`Mark`, `Highlight`, `Slo-Mo`, `Segment`, `Bad Take`) (PR `#74`), and robotic gimbal and lens Shot Recall Presets (PR `#78`).
- Local macOS post-production and timecode jam (`#35` to `#37`, Epic `#42`): `StageCamSync` (`stagecam-sync`) deterministic timecode, LTC, and audio waveform sync to FCPXML v1.11 (PR `#71`), `StageCamAI` (`stagecam-edit`) 100% offline Apple Silicon Vision and SoundAnalysis rough-cut planner (PR `#69`), and OpenCine `TimecodeJam` pre-roll sync with guardrailed live director (PR `#67`).

## Post-`v0.5.0` protocol hardening and Wi-Fi workflows (On `main`, unreleased)

- DJI protocol additions and OpenCine `eb302d29` update (`#87` to `#92`, PRs `#93`, `#97` to `#100`, `#106`): OpenCine station reuse bump, Action 6 Voice Control pre-show kill-switch (`0x02/0x8E` PID `0x000A`), Pocket 4 Pro sleeping BLE `0x00/0x2B` wake, dual-protocol pre-roll wall-clock sync (`0x00/0x6A` and Pocket 3 `0x00/0x4A`) and recording-only R SDK `0xAA 00/11` highlight mirror, 27-byte `DJIAudioDspBlobCodec`, logical-count `0x00/0x99` codec, and read-only extended telemetry decoders.
- Off-kit Wi-Fi workflows and Activity Log (`#94` to `#96`, PRs `#109`, `#114`, `#116`): Direct Camera Wi-Fi (SoftAP) mode with BLE Auto-Join (`HotspotConfiguration`) and manual `192.168.2.1` / `192.168.42.1` fallback, Bring All Cameras to Current Wi-Fi (`NEHotspotNetwork.fetchCurrent()` + per-SSID Keychain vault), and scrollable `ActivityLogView` with configurable Preferences toast lifespan.
- Recording safety, LAN discovery, media offload, controls, and preview hardening (`#101` to `#105`, `#110`, PRs `#108`, `#111` to `#113`, `#115`, `#117`): capability-test epoch and telemetry-gap guards, 2-bit `0x02/0x80` transitions, structured LAN discovery diagnostics with shared sweeps and USB-C Ethernet routes, exclusive playback ownership and HTTP `Content-Range` checks in media offload, active 27-byte Audio DSP / Pocket 4 Pro `218` degree pan clamp / readback-before-confirm wiring, Pocket 3 warm-prime reset, VideoToolbox stale-generation and codec-switch guards, and strict Osmo Nano (`0x0019`) dock gating.

## Open physical hardware verification gates

These hardware bench tasks stay open until verified on physical gear:

- `#14` (Epic `#39`): Measure physical iPad mini 5 (A12, 3 GB RAM) memory, thermal state, and command latency across a sustained 4-camera live HEVC Woodstock soak, plus physical sign-off of DJI pre-roll presets and live zoom.
- `#29` (Epic `#39`): Two consecutive full-length 4-camera endurance rehearsals with deliberate controller disconnects and app restarts (Phase 1a reliability gate), plus physical iPhone Camera Node endurance soak.
- `#79` (`Backlog`): Isolated packet capture on physical DJI Osmo bodies to confirm DUML tally LED and system beep mute bytes before enabling wire transmission.
- `#107` (`Backlog`): Physical camera and iPad bench sign-off for Action 6 Voice Control kill-switch (`#88`), OpenCine `eb302d29` station reuse (`#89`), Pocket 4 Pro sleeping BLE wake (`#90`), dual-protocol clock sync and R SDK highlight mirror (`#91`), Direct Camera Wi-Fi SoftAP offload (`#94`), Bring All Cameras to Current Wi-Fi (`#95`), and Activity Log toast behavior (`#96`).
- Physical hardware bench verification for Insta360 GO 3S / X-series / Luna, Android Companion APK on Samsung Galaxy / Pixel, and Zoom H4essential / Q8n-4K BTA-1 ATT/GATT capture (`docs/protocols/zoom-bta1.md`).

Have a camera model or workflow you want StageCam to support? Open a [Camera Compatibility Request](https://github.com/littledog-inds/stagecam/issues/new?template=camera_support.yml) or join [GitHub Discussions](https://github.com/littledog-inds/stagecam/discussions).
