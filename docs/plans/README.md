# Build plan status

Phases and gates: `../design.md` › "Build plan". Each chunk: plan → build → adversarial review →
fix → file out-of-scope work. A chunk is **Done** only when its acceptance criteria are verified
(built and tested on the Mac, and on hardware where the criteria say so).

## Phase 0 — Show kit, no code (Jim)

Existing free apps for the first show; home rehearsal checklist in `../design.md` ›
"Proof-test checklist". Not tracked here.

## Phase 1 — Core app

| # | Chunk | Plan | Status |
|---|---|---|---|
| 1 | Project skeleton on a pinned OpenCine commit | [phase1-chunk1-skeleton.md](phase1-chunk1-skeleton.md) | **Written and reviewed (round 1); awaiting first build on the Mac** — see the plan's "Handoff" |
| 2 | Catalog and gear list | — | Not started |
| 3 | DJI driver (OpenCine DJI session behind the driver interface; Mudi 7 show-network setup) | — | Not started |
| 4 | Bluetooth drivers (port Multicam's GO 3S GPS Remote, X6, Action 6 code; strict unknown-state rule) | — | Not started |
| 5 | iPhone camera mode (recording with time-of-day timecode; found by the iPad on the show network) | — | Not started |
| 6 | Record All and status (OpenCine multicam engine across all drivers; per-camera results; level meters) | — | Not started |
| 7 | Chirp and pre-show check (LTC generator; kit checklist) | — | Not started |
| 8 | Home rehearsal: full kit for a recital's length (phase gate) | — | Not started |

Gate: one app runs all four cameras.

## Later phases

Phase 2 AI editor (Mac) and Phase 3 later shows: see `../design.md`. Plan them when Phase 1's
gate passes.
