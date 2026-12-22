# Build plan status

Phases and gates live in [design.md](../design.md) ("Build plan"). Each chunk follows plan, build, adversarial review, fix, and out-of-scope tracking. A chunk is Done only after its acceptance criteria pass on Mac and, where specified, on physical hardware.

## Phase 0: Show kit baseline (no code)

Pre-app show kit validation and rehearsal checklist in [design.md](../design.md) ("Proof-test checklist"). Complete.

## Phase 1a: Core 4-camera app (hardware feasibility first)

| # | Chunk | Plan | Status |
|---|---|---|---|
| 1 | Project skeleton on pinned OpenCine commit + `macos-26` CI (`check-pin.sh --strict`, `build.sh`, `test.sh`) | [phase1-chunk1-skeleton.md](phase1-chunk1-skeleton.md) | **Done** (`2026-12-21`, `Xcode 27.3`, iPad mini 5 + iPhone verified) |
| 2 | DJI station-mode driver (Pocket 4 Pro, Pocket 3, Osmo Nano, Osmo Action 6; router/SSID-agnostic BLE join + auto re-join; Keychain credentials; link health; `session.log`) | [phase1-chunk2-dji-pockets.md](phase1-chunk2-dji-pockets.md) | **Done** (`2026-12-21`, `30/30` tests, 4-camera hardware verified on iPad mini 5, PR `#3`) |
| 3 | Insta360 GO 3S Bluetooth driver (`CE80` GPS Remote peripheral, BLE central/peripheral concurrency alongside DJI, strict unknown-state rule) (`#26`) | — | Planned (`v0.3.0`, Epic `#39`) |
| 4 | Group Start All / Stop All (`RecordPlan.make(.eligibleSubset)`), Preferences, battery alerts/ETA, firmware catalog, keep-awake, audio meters, and Woodstock layout | [phase1-chunk4-group-control.md](phase1-chunk4-group-control.md) | **Done** (`2026-12-21`, `37/37` tests, 4-camera live Start/Stop All + BLE AP-reset verified on iPad mini 5, PR `#5`) |
| 4b | Pure full-screen Woodstock live HEVC/AVC video mosaic (`AVSampleBufferDisplayLayer`, A12 thermal policy, tap-to-reveal HUD), saved DJI pre-roll presets (`0x02/0x18`, `0x02/0x42`), capability-gated live zoom (`0x02/0xB8`), and two-phase `Connect All` | [v0.2-woodstock-video-mosaic.md](v0.2-woodstock-video-mosaic.md) | **Done** (`2026-12-21`, `41/41` tests, Codex `gpt-6.3-astra` High Round 1 & 2, PR `#13`; physical 4-camera HEVC soak tracked in `#14`) |
| 4c | Show and take metadata sidecars (`show-take.json`, GPX 1.1 `track.gpx`, Final Cut Pro `take.fcpxml` v1.11), live `Mark` cue markers, strictly opt-in GPS tagging, lossless passthrough metadata injection, and Pocket 3 live-view/stop stability fixes | [v0.2-show-metadata-gps-sidecar.md](v0.2-show-metadata-gps-sidecar.md) | **Done** (`2026-12-21`, `46/46` tests, Codex `gpt-6.3-astra` High reviewed, PR `#22`, deployed to iPad mini 5) |
| 5 | iPhone camera mode (fragmented continuous QuickTime recording, multi-lens selector, LAN control/reconnect, manual IP fallback, timecode drift check) (`#27`) | — | Planned (`v0.3.0`, Epic `#39`) |
| 6 | Custom iOS LTC audio sync chirp and pre-show kit readiness checklist (`#28`) | — | Planned (`v0.3.0`, Epic `#39`) |
| 7 | Home endurance rehearsals: two consecutive full-length 4-camera runs with deliberate controller disconnects and app restarts (Phase 1a gate) (`#29`) | — | Planned (`v0.3.0`, Epic `#39`) |

Phase 1a gate: one app drives four cameras through two consecutive full-length rehearsals with deliberate controller disconnects and restarts.

## Phase 1b: Extra cameras, UX polish, offload, and ecosystem

- Wireless clip and `.LRF` proxy offload (`#11`, Epic `#38`)
- Pre-roll frame rate mismatch warning and intentional override (`#21`, Epic `#38`)
- Controls polish, Woodstock direct gestures, preset CRUD, Auditorium Dim Mode, expanded OpenCine DJI controls, camera tally LED / beep mute, and multi-lens selector (`#15` to `#20`, `#30`, Epic `#40`)
- Android (Samsung/Pixel) Camera2 companion node (`#31`), Zoom H4 / Q8n-4K BTA-1 BLE research and driver (`#32`), extra Insta360 cameras (`#33`), and data-driven gear inventory + TestFlight release hygiene (`#34`, Epic `#41`)

## Phase 2 and Phase 3 (Epic `#42`)

Phase 2a (deterministic Mac sync and FCPXML multicam export, `#35`), Phase 2b (100% on-device macOS AI editor, `#36`), and Phase 3 (hardware timecode jam and guardrailed live director, `#37`): see [design.md](../design.md) and [ROADMAP.md](../../ROADMAP.md).
