# Build plan status

Phases and gates: `../design.md` › "Build plan". Each chunk: plan → build → adversarial review →
fix → file out-of-scope work. A chunk is **Done** only when its acceptance criteria are verified
(built and tested on the Mac, and on hardware where the criteria say so).

## Phase 0 — Show kit, no code (pre-app baseline)

Existing free apps for the first show; home rehearsal checklist in `../design.md` ›
"Proof-test checklist". Not tracked here.

## Phase 1a — Core 4-camera app (hardware feasibility first)

| # | Chunk | Plan | Status |
|---|---|---|---|
| 1 | Project skeleton on a pinned OpenCine commit (+ macOS CI job running `check-pin.sh --strict`, `build.sh`, `test.sh` on PRs once `Package.resolved` is committed) | [phase1-chunk1-skeleton.md](phase1-chunk1-skeleton.md) | **Done** (`2026-12-21` — `Xcode 27.3`, iPad mini 5 + iPhone verified, Round 2 reviewed, `.github/workflows/ci.yml` added) |
| 2 | DJI cameras on show Wi-Fi (OpenCine DJI session behind driver interface; Pocket 4P, Pocket 3, Osmo Nano, Osmo Action 6; router/SSID-agnostic BLE station join + automatic BLE re-join; Keychain credentials; Woodstock mosaic + link health + rolling `session.log`) | [phase1-chunk2-dji-pockets.md](phase1-chunk2-dji-pockets.md) | **Done** (`2026-12-21` — `30/30` tests macOS + iPad Sim, Round 1–2 + Codex `gpt-6.3-astra` High reviewed, 4-camera live hardware verified on iPad mini 5, PR #3) |
| 3 | GO 3S Bluetooth driver (port Multicam GPS Remote peripheral code; test BLE peripheral/central concurrency alongside both Pockets; strict unknown-state rule) | — | Not started |
| 4 | Start All / Stop All, Preferences, battery alerts/ETA, firmware check, keep-awake, audio meters & Woodstock mosaic (`RecordPlan.make(.eligibleSubset)` with separate Start All & confirmed Stop All, partial-failure isolation) | [phase1-chunk4-group-control.md](phase1-chunk4-group-control.md) | **Done** (`2026-12-21` — `37/37` tests macOS + iPad Sim, Codex `gpt-6.3-astra` High Round 1 & 2 reviewed, 4-camera live Start All / Stop All + BLE AP-reset verified on iPad mini 5, PR #5) |
| 4b | Pure full-screen Woodstock live HEVC/AVC video mosaic (`AVSampleBufferDisplayLayer`, A12 thermal guardrails, tap-to-reveal HUD) + saved DJI pre-roll presets (`0x02/0x18`, `0x02/0x42`) & model-gated live zoom (`0x02/0xB8`) | [v0.2-woodstock-video-mosaic.md](v0.2-woodstock-video-mosaic.md) | **In review** (`2026-12-21` — `41/41` tests macOS + iPad Sim, Codex `gpt-6.3-astra` High reviewed, Issue `#10`) |
| 5 | iPhone camera mode (fragmented continuous recording → remote control/reconnect + manual IP fallback → iOS 26 timecode & drift check) | — | Not started |
| 6 | Chirp and pre-show check (custom iOS LTC generator informed by Phase 0 `libltc` decode + FCP audio sync; no clap slate at venue; kit checklist) | — | Not started |
| 7 | Home rehearsals: **two** consecutive full-length 4-camera runs with deliberate controller disconnects and restarts (Phase 1a gate) | — | Not started |

Gate: one app runs the 4 recital cameras (Pocket 4P, Pocket 3, GO 3S, iPhone 18 Pro Max) through two consecutive full-length rehearsals with deliberate disconnects.

## Phase 1b — Extra cameras and full inventory (after Phase 1a gate)

| # | Chunk | Plan | Status |
|---|---|---|---|
| 8 | Extra BLE cameras (Action 6, Nano, X6 ported and hardware-qualified independently) | — | Not started |
| 9 | Full catalog and gear inventory (data-driven catalog, owned units, accessory links, firmware watch) | — | Not started |

## Later phases

Phase 2a (deterministic Mac sync & FCPXML multicam export — start experimenting on Phase 0 footage), Phase 2b (100% local AI editor on M4 Max Mac Studio), and Phase 3 (live previews with A12 degradation, DJI timecode jam, Zoom research, live director): see `../design.md`.
