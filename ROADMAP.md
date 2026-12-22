# StageCam roadmap

StageCam ships in hardware-verified chunks so recording safety always precedes new controls. Milestones and epics live in [GitHub Milestones](https://github.com/littledog-inds/stagecam/milestones), [GitHub Issues](https://github.com/littledog-inds/stagecam/issues), and [docs/plans/README.md](docs/plans/README.md).

## `v0.1.0`: Core DJI 4-camera controller and open-source launch (Shipped)

- Universal iOS/iPadOS 26 Swift 6 app (`StageCam`) and brand-neutral `StageCamKit` package pinned to OpenCine (`936570cc3841`).
- Hardware-verified 4-camera DJI station-mode control (Osmo Pocket 4 Pro, Osmo Pocket 3, Osmo Nano, Osmo Action 6) over any 5 GHz WPA2 show Wi-Fi network.
- Bluetooth Wi-Fi onboarding, automatic BLE-to-Wi-Fi re-join after power cycles, and automatic `0x07/0x48 00` AP-reset recovery.
- Separate `Start All` and confirmed `Stop All` with take-epoch protection, 3-second hardware capability verification, and partial-failure isolation.
- Woodstock mosaic, 1 Hz Wi-Fi link health, stereo audio meters, battery voltage and discharge ETA, low-battery warnings, firmware catalog checks, Preferences, and `session.log` export.

## `v0.2.0`: Live Woodstock mosaic, presets, metadata sidecars, and reliability (Epic `#38`, in progress)

Merged on `main`:
- Pure full-screen Woodstock live HEVC/AVC multi-angle video mosaic (`AVSampleBufferDisplayLayer`, A12 thermal guardrails, tap-to-reveal HUD), saved DJI pre-roll presets (`0x02/0x18`, `0x02/0x42`), capability-gated live zoom (`0x02/0xB8`), and two-phase `Connect All` (`#10`, PR `#13`).
- Per-take metadata sidecars (`show-take.json`, GPX 1.1 `track.gpx`, Final Cut Pro `take.fcpxml` v1.11), live `Mark` cue markers, strictly opt-in CoreLocation GPS tagging, lossless QuickTime/MP4 passthrough metadata injection, and Pocket 3 live-view and stop stability fixes (`#12`, PR `#22`).
- Verified protocol reference catalog for DJI, Insta360, Zoom, iPhone/Android, and Blackmagic Camera (`#23`, PR `#24`).

Remaining for `v0.2.0`:
- Physical 4-camera live HEVC Woodstock soak test on iPad mini 5 (`#14`).
- Pre-roll frame rate mismatch warning with one-tap FPS alignment and explicit intentional slow-motion override (`#21`).
- Wireless clip and `.LRF` proxy offload to iPad Photos, Files, iCloud Drive, or USB-C SSD (`#11`).
- Full README and repository documentation refresh (`#25`).

## `v0.3.0`: Multi-vendor core, sync chirp, and endurance gate (Epic `#39`)

- Insta360 GO 3S Bluetooth driver (Phase 1a Chunk 3, `#26`): port `CE80` GPS Remote BLE peripheral control behind `CameraSessionController` with strict unknown-state rules alongside active DJI Wi-Fi sessions.
- iPhone camera mode (Phase 1a Chunk 5, `#27`): run StageCam on an iPhone as a remote-controlled camera node on the show network writing crash-safe fragmented QuickTime movies (`movieFragmentInterval`), with multi-lens selection, reconnect, and manual IP fallback.
- Custom iOS LTC audio sync chirp and pre-show readiness checklist (Phase 1a Chunk 6, `#28`).
- Endurance reliability gate (Phase 1a Chunk 7, `#29`): two consecutive full-length 4-camera rehearsals with deliberate controller disconnects and app restarts.

## `v0.4.0`: Dark-auditorium UX, expanded camera controls, and ecosystem (Epics `#40` and `#41`)

- Controls and Woodstock UX polish (Epic `#40`): flattened tally cards (`#15`), labeled view switcher (`#16`), Woodstock direct gestures (`#17`), custom preset CRUD and Auditorium Dim Mode (`#18`), expanded OpenCine DJI controls (`#19`), camera tally LED and beep mute (`#20`), and multi-lens selector (`#30`).
- Expanded camera and audio ecosystem (Epic `#41`): Android (Samsung / Pixel) Camera2 companion node (`#31`), Zoom H4 and Q8n-4K BTA-1 Bluetooth protocol capture and driver (`#32`), extra Insta360 models including X-series BLE and OpenCine Luna (`#33`), and data-driven camera catalog, owned-unit inventory, and TestFlight hygiene (`#34`).

## `Phase 2`: Local Mac post-production, AI editor, and timecode jam (Epic `#42`)

- Deterministic Mac post-production sync (Phase 2a, `#35`): LTC/audio alignment and Final Cut Pro multicam FCPXML export.
- Local on-device AI editor on macOS (Phase 2b, `#36`): 100% local Apple Silicon Vision and SoundAnalysis cut lists with strict guardrails and zero cloud uploads.
- Live director and hardware timecode (Phase 3, `#37`): OpenCine `TimecodeJam`, native camera timecode alignment, and guardrailed live-switching tools.

Have a camera model or workflow you want StageCam to support? Open a [Camera Compatibility Request](https://github.com/littledog-inds/stagecam/issues/new?template=camera_support.yml) or join [GitHub Discussions](https://github.com/littledog-inds/stagecam/discussions).
