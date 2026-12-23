# Build plan status

Phases and gates live in [design.md](../design.md) ("Build plan"). Each chunk follows plan, build, adversarial review, fix, and out-of-scope tracking. A chunk is Done only after its acceptance criteria pass on Mac and, where specified, on physical hardware.

## Phase 0: Show kit baseline (no code)

Pre-app show kit validation and rehearsal checklist in [design.md](../design.md) ("Proof-test checklist"). Complete.

## Phase 1a: Core 4-camera app (hardware feasibility first)

| # | Chunk | Plan | Status |
|---|---|---|---|
| 1 | Project skeleton on pinned OpenCine commit + `macos-26` CI (`check-pin.sh --strict`, `build.sh`, `test.sh`) | [phase1-chunk1-skeleton.md](phase1-chunk1-skeleton.md) | **Done** (`2026-12-21`, `Xcode 27.3`, iPad mini 5 + iPhone verified) |
| 2 | DJI station-mode driver (Pocket 4 Pro, Pocket 3, Osmo Nano, Osmo Action 6; router/SSID-agnostic BLE join + auto re-join; Keychain credentials; link health; `session.log`) | [phase1-chunk2-dji-pockets.md](phase1-chunk2-dji-pockets.md) | **Done** (`2026-12-21`, `30/30` tests, 4-camera hardware verified on iPad mini 5, PR `#3`) |
| 3 | Insta360 GO 3S Bluetooth driver (`CE80` GPS Remote peripheral, BLE central/peripheral concurrency alongside DJI, strict unknown-state rule) (`#26`) | [phase1-chunk3-insta360-go3s.md](phase1-chunk3-insta360-go3s.md) | **Done (software)** (`v0.5.0`, PR `#51`; unit tests passing, physical GO 3S bench check pending) |
| 4 | Group Start All / Stop All (`RecordPlan.make(.eligibleSubset)`), Preferences, battery alerts/ETA, firmware catalog, keep-awake, audio meters, and Woodstock layout | [phase1-chunk4-group-control.md](phase1-chunk4-group-control.md) | **Done** (`2026-12-21`, `37/37` tests, 4-camera live Start/Stop All + BLE AP-reset verified on iPad mini 5, PR `#5`) |
| 4b | Pure full-screen Woodstock live HEVC/AVC video mosaic (`AVSampleBufferDisplayLayer`, persistent `Role · Camera` labels, Pocket 3 warm hardware VT decode, A12 thermal policy), saved DJI pre-roll presets, capability-gated live zoom, and two-phase `Connect All` | [v0.2-woodstock-video-mosaic.md](v0.2-woodstock-video-mosaic.md) | **Done** (`2026-12-22`, 4-camera live HEVC/AVC verified on iPad mini 5, PRs `#13`, `#61`; sustained A12 soak + physical preset/zoom sign-off tracked in `#14`) |
| 4c | Show and take metadata sidecars (`show-take.json`, GPX 1.1 `track.gpx`, Final Cut Pro `take.fcpxml` v1.11), live `Mark` cue markers, strictly opt-in GPS tagging, lossless passthrough metadata injection, About StageCam, FPS mismatch guard, BLE serialization, subnet mismatch audit, storage alerts, and wireless clip offload | [v0.2-show-metadata-gps-sidecar.md](v0.2-show-metadata-gps-sidecar.md) | **Done** (`2026-12-22`, `75/75` tests across 9 suites, Codex `gpt-6.3-astra` High reviewed, PRs `#22`, `#45`, `#46`, `#48`, `#50`, `#61`, shipped in `v0.2.0`) |
| 5 | iPhone camera mode (fragmented continuous QuickTime recording, multi-lens selector, inline + Woodstock live preview, LAN control/reconnect, manual IP fallback) (`#27`) | [phase1-chunk5-iphone-camera-mode.md](phase1-chunk5-iphone-camera-mode.md) | **Done (software)** (`2026-12-22`, PR `#55`, shipped in `v0.5.0`; physical endurance soak tracked in `#29`) |
| 6 | Custom iOS SMPTE 12M LTC audio sync chirp and pre-show kit readiness checklist (`#28`) | [phase1-chunk6-ltc-checklist.md](phase1-chunk6-ltc-checklist.md) | **Done** (`2026-12-22`, PR `#49`, shipped in `v0.5.0`) |
| 7 | Home endurance rehearsals: two consecutive full-length 4-camera runs with deliberate controller disconnects and app restarts (Phase 1a hardware gate) (`#14`, `#29`) | — | **Open hardware gate** (Epic `#39`) |

Phase 1a hardware gate: one app drives four cameras through two consecutive full-length rehearsals with deliberate controller disconnects and restarts (`#14`, `#29`).

## Phase 1b and Broadcast Control Room (shipped in `v0.5.0`)

| Area | Scope | Status |
|---|---|---|
| Dark-auditorium UX & camera controls (Epic `#40`) | Flattened tally cards and labeled `Controls | Woodstock` toolbar (`#58`), Woodstock solo/zoom/drag/REC timer (`#54`), `Controls Layout` + custom presets + Auditorium Dim Mode (`#56`), DJI Camera Inspector (`#57`), Auditorium Stealth `Unverified DUML` UI (`#76`, physical capture tracked in `#79`), multi-lens selector (`#59`), inline Controls live preview (`#84`), PPM DJI audio meters (`#85`), embedded Git/CI build metadata (`#82`) | **Done (software)** (shipped in `v0.5.0`; DJI stealth packet capture open in `#79`) |
| Expanded camera & audio ecosystem (Epic `#41`) | Android Camera2 companion node (`AndroidCompanion/`, `#73`), clean-room Zoom BTA-1 BLE driver & capture guide ([phase1b-zoom-bta1-ble.md](phase1b-zoom-bta1-ble.md), `#68`, `#77`), Insta360 X3/X4/X5/X6 + OpenCine Luna adapter (`#70`), data-driven camera catalog, owned-unit gear inventory, AppIcon, bundled licenses, and `scripts/bump-opencine.sh` (`#53`) | **Done (software)** (shipped in `v0.5.0`; physical Android/Insta360/Zoom bench sign-off pending) |
| Broadcast Control Room (Epic `#66`) | Virtual Live Switcher (Director Mode) with live FCPXML v1.11 multicam cut logger (`#80`), EVS-style Highlight & Typed Cue Pad (`#74`), robotic gimbal and lens Shot Recall Presets (`#78`) | **Done (software)** (shipped in `v0.5.0`) |

## Phase 2 and Phase 3 (Epic `#42`, shipped in `v0.5.0`)

| Phase | Scope | Plan | Status |
|---|---|---|---|
| Phase 2a | Deterministic Mac post-production sync and FCPXML v1.11 multicam exporter (`StageCamSync/`, `stagecam-sync`) (`#35`) | [phase2a-mac-sync-fcpxml.md](phase2a-mac-sync-fcpxml.md) | **Done** (`2026-12-22`, 28/28 tests across 5 suites, PRs `#71`, `#80`, shipped in `v0.5.0`) |
| Phase 2b | Local on-device macOS AI editor (`StageCamAI/`, `stagecam-edit`, Apple Silicon Vision/SoundAnalysis, editorial guardrails, FCPXML v1.11, zero cloud) (`#36`) | [phase2b-local-ai-editor.md](phase2b-local-ai-editor.md) | **Done** (`2026-12-22`, 16/16 tests across 2 suites, PR `#69`, shipped in `v0.5.0`) |
| Phase 3 | OpenCine `TimecodeJam` pre-roll sync and guardrailed live director (`#37`) | — | **Done (software)** (`2026-12-22`, PR `#67`, shipped in `v0.5.0`) |

## Post-`v0.5.0` protocol hardening and Wi-Fi workflows (on `main`, unreleased)

| Area | Scope | Status |
|---|---|---|
| DJI protocol additions & OpenCine `eb302d29` | OpenCine station reuse bump (`#89` / PR `#100`), Action 6 Voice Control kill-switch (`#88` / PR `#98`), Pocket 4 Pro sleeping BLE `0x00/0x2B` wake (`#90` / PR `#99`), dual-protocol clock sync & R SDK highlight mirror (`#91` / PR `#106`), 27-byte Audio DSP / `0x00/0x99` logical-count / extended telemetry codecs (`#92` / PR `#97`), and DUML research docs (`#87` / PR `#93`) | **Done (software)** (physical bench checklist tracked in `#107`) |
| Off-kit Wi-Fi workflows & Activity Log | Direct Camera Wi-Fi SoftAP mode (`#94` / PR `#114`), Bring All Cameras to Current Wi-Fi + per-SSID Keychain vault (`#95` / PR `#116`), scrollable `ActivityLogView` & toast lifespan Preferences (`#96` / PR `#109`) | **Done (software)** (physical bench checklist tracked in `#107`) |
| Safety, discovery, offload, controls & preview hardening | P0 recording-epoch & 2-bit `0x02/0x80` transitions (`#101` / PR `#112`), structured LAN discovery + shared sweep + USB-C Ethernet routes (`#102` / PR `#113`), active 27-byte Audio DSP / `218` degree pan clamp / readback confirmation / format-poke hardening (`#103` / PR `#115`), media offload playback ownership & HTTP `Content-Range` integrity (`#104` / PR `#108`), Pocket 3 warm-prime reset / VideoToolbox / Nano dock / operator hints (`#105` / PR `#117`), duplicate enum hotfix (`#110` / PR `#111`) | **Done** (`2026-12-23`, 10/10 CI green across all PRs) |

Total automated verification on `main`: `439` `StageCamKit` tests across `43` suites (macOS host + iPad Simulator), `28` `StageCamSync` tests across `5` suites, `16` `StageCamAI` tests across `2` suites, and `16` `AndroidCompanion` Kotlin unit tests across `5` JUnit 4 suites.

See [design.md](../design.md) and [ROADMAP.md](../../ROADMAP.md).
