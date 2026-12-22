# Build plan status

Phases and gates live in [design.md](../design.md) ("Build plan"). Each chunk follows plan, build, adversarial review, fix, and out-of-scope tracking. A chunk is Done only after its acceptance criteria pass on Mac and, where specified, on physical hardware.

## Phase 0: Show kit baseline (no code)

Pre-app show kit validation and rehearsal checklist in [design.md](../design.md) ("Proof-test checklist"). Complete.

## Phase 1a: Core 4-camera app (hardware feasibility first)

| # | Chunk | Plan | Status |
|---|---|---|---|
| 1 | Project skeleton on pinned OpenCine commit + `macos-26` CI (`check-pin.sh --strict`, `build.sh`, `test.sh`) | [phase1-chunk1-skeleton.md](phase1-chunk1-skeleton.md) | **Done** (`2026-12-21`, `Xcode 27.3`, iPad mini 5 + iPhone verified) |
| 2 | DJI station-mode driver (Pocket 4 Pro, Pocket 3, Osmo Nano, Osmo Action 6; router/SSID-agnostic BLE join + auto re-join; Keychain credentials; link health; `session.log`) | [phase1-chunk2-dji-pockets.md](phase1-chunk2-dji-pockets.md) | **Done** (`2026-12-21`, `30/30` tests, 4-camera hardware verified on iPad mini 5, PR `#3`) |
| 3 | Insta360 GO 3S Bluetooth driver (`CE80` GPS Remote peripheral, BLE central/peripheral concurrency alongside DJI, strict unknown-state rule) (`#26`) | [phase1-chunk3-insta360-go3s.md](phase1-chunk3-insta360-go3s.md) | **Done** (`v0.3.0`, Epic `#39`, PR `#51`; unit tests passing, physical GO 3S hardware bench check pending) |
| 4 | Group Start All / Stop All (`RecordPlan.make(.eligibleSubset)`), Preferences, battery alerts/ETA, firmware catalog, keep-awake, audio meters, and Woodstock layout | [phase1-chunk4-group-control.md](phase1-chunk4-group-control.md) | **Done** (`2026-12-21`, `37/37` tests, 4-camera live Start/Stop All + BLE AP-reset verified on iPad mini 5, PR `#5`) |
| 4b | Pure full-screen Woodstock live HEVC/AVC video mosaic (`AVSampleBufferDisplayLayer`, persistent `Role · Camera` labels, Pocket 3 warm hardware VT decode, A12 thermal policy), saved DJI pre-roll presets, capability-gated live zoom, and two-phase `Connect All` | [v0.2-woodstock-video-mosaic.md](v0.2-woodstock-video-mosaic.md) | **Done** (`2026-12-22`, 4-camera live HEVC/AVC verified on iPad mini 5, PRs `#13`, `#61`; physical preset/zoom sign-off tracked in `#14`) |
| 4c | Show and take metadata sidecars (`show-take.json`, GPX 1.1 `track.gpx`, Final Cut Pro `take.fcpxml` v1.11), live `Mark` cue markers, strictly opt-in GPS tagging, lossless passthrough metadata injection, About StageCam, FPS mismatch guard, BLE serialization, subnet mismatch audit, storage alerts, and wireless clip offload | [v0.2-show-metadata-gps-sidecar.md](v0.2-show-metadata-gps-sidecar.md) | **Done** (`2026-12-22`, `75/75` tests across 9 suites, Codex `gpt-6.3-astra` High reviewed, PRs `#22`, `#45`, `#46`, `#48`, `#50`, `#61`, shipped in `v0.2.0`) |
| 5 | iPhone camera mode (fragmented continuous QuickTime recording, multi-lens selector, inline + Woodstock live preview, LAN control/reconnect, manual IP fallback) (`#27`) | [phase1-chunk5-iphone-camera-mode.md](phase1-chunk5-iphone-camera-mode.md) | **Ready for Review** (`v0.3.0`, Epic `#39`, PR `#55`, Codex `gpt-6.3-astra` High Round 1 & 2) |
| 6 | Custom iOS SMPTE 12M LTC audio sync chirp and pre-show kit readiness checklist (`#28`) | — | In review (`v0.3.0`, Epic `#39`, PR `#49`) |
| 7 | Home endurance rehearsals: two consecutive full-length 4-camera runs with deliberate controller disconnects and app restarts (Phase 1a gate) (`#14`, `#29`) | — | Planned (`v0.3.0`, Epic `#39`) |

Phase 1a gate: one app drives four cameras through two consecutive full-length rehearsals with deliberate controller disconnects and restarts.

## Phase 1b: Extra cameras, UX polish, and ecosystem (`v0.4.0`)

- Controls polish, Woodstock direct gestures, preset CRUD, Auditorium Dim Mode, expanded OpenCine DJI controls, camera tally LED / beep mute, multi-lens selector, and inline Controls live preview (`#15` to `#20`, `#30`, `#52`, Epic `#40`)
- Android (Samsung/Pixel) Camera2 companion node (`#31`), Zoom H4 / Q8n-4K BTA-1 BLE research and driver (`#32`), extra Insta360 cameras (`#33`), and data-driven gear inventory + TestFlight release hygiene (`#34`, Epic `#41`)

## Phase 2 and Phase 3 (Epic `#42`)

| Phase | Scope | Plan | Status |
|---|---|---|---|
| Phase 2a | Deterministic Mac post-production sync and FCPXML multicam export (`#35`) | — | Planned |
| Phase 2b | Local on-device macOS AI editor (`StageCamAI/`, Apple Silicon Vision/SoundAnalysis, editorial guardrails, FCPXML v1.11, zero cloud) (`#36`) | [phase2b-local-ai-editor.md](phase2b-local-ai-editor.md) | In review (`feat/mac-local-ai-editor`) |
| Phase 3 | Hardware timecode jam and guardrailed live director (`#37`) | — | Planned |

See [design.md](../design.md) and [ROADMAP.md](../../ROADMAP.md).
