# StageCam roadmap

StageCam is built in hardware-verified chunks so multi-camera recording safety always comes before new features. Each milestone tracks work in [GitHub Milestones](https://github.com/littledog-inds/stagecam/milestones) and [docs/plans/README.md](docs/plans/README.md).

## `v0.1.0` — Core DJI 4-camera controller & open-source launch (Shipped)

- Universal iOS/iPadOS 26 Swift 6 app (`StageCam`) and brand-neutral `StageCamKit` package pinned to OpenCine (`936570cc3841`).
- Hardware-verified 4-camera DJI station-mode control (Osmo Pocket 4 Pro, Osmo Pocket 3, Osmo Nano, Osmo Action 6) over any 5 GHz WPA2 show Wi-Fi network.
- Bluetooth Wi-Fi onboarding, automatic BLE-to-Wi-Fi re-join after power cycles, and automatic `0x07/0x48 00` AP-reset recovery.
- Separate `Start All` and confirmed `Stop All` with take-epoch protection, 3-second hardware capability verification, and partial-failure isolation.
- Asymmetric Woodstock mosaic, 1 Hz Wi-Fi link health, stereo audio meters, battery voltage and discharge ETA, low-battery warnings, firmware catalog checks, Preferences, and `session.log` export.

## `v0.2.0` — Live previews, camera presets, and Insta360 GO 3S (Next)

- **Simultaneous live HEVC video previews** inside the Woodstock mosaic, with thermal and memory guardrails for older iPads (such as the A12 iPad mini 5) so previews degrade cleanly before recording control ever stalls.
- **One-tap DJI pre-roll presets and live zoom:** push saved resolution, frame rate, and D-Log M presets before rolling, and switch zoom live while recording using OpenCine capability tables.
- **Insta360 GO 3S Bluetooth driver (Phase 1a Chunk 3):** port GPS Remote BLE peripheral control behind `CameraSessionController` with strict unknown-state safety rules alongside active DJI Wi-Fi sessions.

## `v0.3.0` — iPhone camera node, sync chirp, and reliability gate

- **iPhone camera mode (Phase 1a Chunk 5):** turn an iPhone into a remote-controlled camera node on the show network writing crash-safe fragmented QuickTime movies (`movieFragmentInterval`) with reconnect and manual IP fallback.
- **LTC audio sync chirp & pre-show check (Phase 1a Chunk 6):** custom iOS LTC generator and pre-show kit readiness checklist.
- **Endurance reliability gate (Phase 1a Chunk 7):** two consecutive full-length 4-camera rehearsals with deliberate controller disconnects and app restarts.

## Later phases (`Backlog`)

- **Phase 1b — Expanded camera & gear ecosystem:** additional Bluetooth cameras (such as Insta360 X6), Zoom BTA-1 Bluetooth audio/video recorder research (Zoom H4, Q8n-4K), data-driven camera catalog, and owned-unit inventory.
- **Phase 2a — Deterministic Mac post-production sync:** LTC/audio alignment and Final Cut Pro multicam FCPXML export.
- **Phase 2b — Local on-device AI editor (macOS):** 100% local Apple Silicon Vision/SoundAnalysis and local model cut lists with strict guardrails (zero cloud uploads).
- **Phase 3 — Live director & hardware timecode:** DJI timecode jam and guardrailed live-switching tools.

Have a camera model or workflow you want StageCam to support? Open a [Camera Compatibility Request](https://github.com/littledog-inds/stagecam/issues/new?template=camera_support.yml) or join [GitHub Discussions](https://github.com/littledog-inds/stagecam/discussions).
