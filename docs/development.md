# StageCam — development guide (humans and coding agents)

One iPad controls multiple cameras from different vendors during live shoots: coordinated Start All
and Stop All, per-camera telemetry, a timecode chirp for sync, and later a local Mac post-production
pipeline. Universal iOS app: the iPad is the controller, and an iPhone runs the same app in camera
mode.

This file is tracked. Local agent instruction files (`AGENTS.md`, `CLAUDE.md`) are ignored by
`.gitignore`, so durable project conventions live here.

**Read first:** `docs/design.md` (the design; source of truth), `docs/project-notes.md`
(hardware test notes, router tips, session log), then `docs/plans/README.md`
(chunk status and what's next), then the plan file of the chunk you're working on.

## How we work (engineering standard — not optional)

Do it properly, not fast. Cheap, unreviewed AI code is slop; token spend should reflect the
process below.

1. **Plan** the chunk in `docs/plans/phase<N>-chunk<M>-<slug>.md`: goal, decisions with reasons,
   layout, acceptance criteria, out of scope. Check existing open-source code first (see
   `docs/design.md` › "Existing tools and what to reuse"); don't reinvent what OpenCine or
   Multicam already do.
2. **Build** the chunk in bite-size steps. Build and test as you go (`scripts/build.sh`,
   `scripts/test.sh`); never claim something builds or passes without running it.
3. **Adversarial review** by a separate agent that did not write the code: use the
   `adversarial-reviewer` agent (definition tracked in `docs/claude-code/`, installed locally in
   `.claude/agents/`). Give it the plan
   file and the diff, not your reasoning.
4. **Fix** every in-scope finding, rebuild, retest. Re-review if fixes were substantial.
5. **File** out-of-scope findings in `docs/future-work.md` (with the chunk that should own them).
6. Record the outcome in the plan file's "Review" section and update `docs/plans/README.md`.
   Commit per chunk (or per reviewed step), with a message saying what was verified.

Don't start the next chunk until the current one passes its acceptance criteria. `/chunk`
(tracked in `docs/claude-code/chunk.md`, installed locally in `.claude/commands/`) runs this loop.

### Repository and GitHub (littledog-inds org)

- Remote: `github.com/littledog-inds/stagecam`. Org workflows in `.github/workflows/` come from
  `littledog-inds/.github` (pinned by SHA): PR lifecycle gate, acceptance-criteria checkoff on
  merge, milestone sync, issue triage, secret scan, dependency review, link check, OpenSSF
  Scorecard, actionlint, and zizmor. Don't edit the reusable workflows here; change them in the
  org repo.
- From chunk 2 on, work each chunk on a branch and land it by PR, so the org gates run.
  Verified `pr-ac-gate-reusable.yml` / `scripts/pr-lifecycle-ac.mjs` requirements
  (`enforce_lifecycle: true`, `enforce_ac: false` shadow): PR body must contain a same-repo closing
  reference (`Closes #N`, `Fixes #N`, or `Resolves #N` outside code blocks); linked issue must
  carry `type:*`, `priority:*`, and `effort:*` labels, must not carry `triage: needed`, and must
  belong to an open milestone (when open milestones exist); write `- [ ]` items under
  `## Acceptance Criteria` for automated merge checkoff. Waiver label if needed: `ac: waived`.
- The `.gitignore` ignores local agent files (`CLAUDE.md`, `AGENTS.md`, `.claude/`, …): keep it
  that way. Anything contributors or agents must know goes in this file or `docs/`.

## Build, test, run

Requires Xcode 26 or later (Xcode 27 is current and still targets iOS 26.0) and an iPad
simulator on iOS 26 or later. Record `xcodebuild -version` in each chunk's Review section.

```sh
scripts/check-pin.sh          # OpenCine pin consistency (fast; run before committing)
scripts/build.sh              # simulator build + unsigned device build
scripts/test.sh               # swift test (macOS host) + xcodebuild test on an iPad simulator
```

Running on hardware needs `Config/Local.xcconfig` (copy `Config/Local.xcconfig.example`; Team ID
and bundle-ID prefix; gitignored). **Set the team only there, never in Xcode's Signing &
Capabilities pane**: that writes `DEVELOPMENT_TEAM` into the tracked `project.pbxproj`
(`check-pin.sh` fails if it finds one; revert the project file). The `.gitignore` must keep
tracking `StageCam.xcodeproj/project.xcworkspace/` (`contents.xcworkspacedata` and
`xcshareddata/swiftpm/Package.resolved`, the OpenCine pin record): ignore only `xcuserdata/`. A
paid Apple Developer Program account is recommended for physical device builds so provisioning
profiles last a year without 7-day expiry.
Reference hardware: **iPad mini 5th gen (A12, iPadOS 26 — its last release; the controller)** and
an iPhone on iOS 26+ (camera node). Keep UI performance fast enough for the A12.

## Project layout

- `StageCam.xcodeproj` — thin app target. `App/` is a synchronized folder: new files there are
  picked up automatically, no `.pbxproj` edit needed.
- `StageCamKit/` — local Swift package holding **all app logic**, testable with `swift test`.
  Put new code here, not in `App/`, unless it is genuinely app-shell (scene, UIKit idiom).
- `Config/*.xcconfig` — all build settings. Change settings here, not in Xcode's Build Settings
  pane, so they stay reviewable. Deployment target iOS 26.0, devices 1,2 (iPhone + iPad),
  Swift 6 language mode.
- `docs/` — design, plans, future work, reference repos.

## OpenCine pin (important)

OpenCine (https://github.com/erik-sutton95/OpenCine, Apache 2.0) supplies the DJI driver and the
multicam engine. It is pinned to an exact commit in **one place**: `openCineRevision` in
`StageCamKit/Package.swift`. `OpenCinePin.revision` and both `Package.resolved` files must match;
`scripts/check-pin.sh` enforces it.

- Current pin `936570cc…` is the commit OpenPocketCine's shipping build pins
  (its `opencine-pins.txt`), i.e. one that has run on real Pockets.
- Upgrade only between shows, only to a commit a shipping OpenPocketCine build uses, and as its
  own reviewed change (bump Package.swift + OpenCinePin, re-resolve, build, test, commit both
  resolved files).
- Never use a branch or version range for OpenCine.
- Respect OpenCine's import rules (see its Package.swift header): don't reach into internals.
  Its DJI Apple transport is marked "untested on hardware" in places; the design doc's
  confidence column says what is proven.

## Hard rules from the design

- The app **never sends stop when a link is lost**; cameras keep recording if the iPad drops.
- **Separate Start All and Stop All:** do not use OpenCine's `RecordAll` toggle helper directly (it stops if any camera is recording and can block on unknown state). Use `RecordPlan.make`, require confirmation/hold for Stop All, skip cameras already in the target state, and isolate unknown/failed cameras.
- **Unknown state stays unknown.** Especially the GO 3S start/stop toggle: never send a second
  toggle when unsure; show "unknown", not "stopped".
- **Keep show devices awake & recordings crash-safe:** disable screen auto-lock while armed/recording; write fragmented QuickTime movies (`movieFragmentInterval`) on iPhone camera mode.
- A camera capability is offered only once the add-a-camera test confirmed it on a real unit;
  models are "experimental" until then. The app reads capabilities, never model names.
- Live director (later) may never stop a recording; one camera stays locked wide.
- Keep each third-party project's license and notice (`THIRD_PARTY_NOTICES.md`). Ported MIT code
  (Multicam app) keeps its copyright header. The Insta360 SDK is private: never commit it.
- The LTC encoder on iOS is written for this app (no static libltc: LGPL). libltc is fine
  dynamically linked on the Mac side.
- Live performance footage may include minors: Phase 2b AI analysis runs 100% locally on Apple
  Silicon macOS; never upload footage or still frames to a cloud API.

Controller UI must be dark and readable at low brightness (used in a dark auditorium).

## Reference test bench

Apple Silicon Mac with Xcode 26+. Reference show network: 5 GHz WPA2 router on channels 149–165
(the Osmo Nano requires 5.725–5.850 GHz) with client isolation disabled (reference profile for
GL.iNet Mudi 7 in `scripts/configure-mudi7.sh`). Tested cameras: DJI Osmo Pocket 3, Pocket 4 Pro,
Action 6, Nano; planned targets include Insta360 GO 3S, X6, Zoom BTA-1 recorders, and iOS 26+
iPhones. Hardware tests require physical cameras: when a step needs real hardware, prepare the
build and test steps clearly for the operator.
