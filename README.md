# Multicam

Universal iPad/iPhone app for controlling and syncing multi-camera recital shoots from one iPad, built on [OpenCine](https://github.com/erik-sutton95/OpenCine) (DJI driver and multicam engine) and ported Bluetooth control from [Multicam: Action Cam Remote](https://github.com/dstrat28/action-multicam-remote) (Insta360 GO 3S/X6, DJI Action 6/Nano), plus a Mac post-production sync and AI editing workflow.

## Documentation

- [Design document](docs/design.md) — goals, camera matrix, architecture, timecode/audio plan, proof-test checklist, and phased build plan.
- [Project notes](docs/project-notes.md) — requirements in Jim's words, working agreements, hardware, show tips, session log.
- [Plan status](docs/plans/README.md) — Phase 1 chunks and where each stands.
- [Development guide](docs/development.md) — process, build commands, OpenCine pin rules, GitHub workflow.

## Status

Phase 1, chunk 1 (project skeleton on a pinned OpenCine commit) written and reviewed; awaiting its first build on the Mac. See [the chunk 1 plan](docs/plans/phase1-chunk1-skeleton.md) › Handoff.

## Quick start

Needs Xcode 26 or later with an iPad simulator on iOS 26 or later.

```sh
open Multicam.xcodeproj       # first open resolves OpenCine (pinned commit); takes a minute
scripts/build.sh              # resolve + pin check, simulator build, unsigned device build
scripts/test.sh               # package tests on the Mac and on an iPad simulator
```

To run on the iPad or iPhone: `cp Config/Local.xcconfig.example Config/Local.xcconfig`, set your
Team ID and a bundle-ID prefix, then pick the device in Xcode and Run. Don't pick a team in
Xcode's Signing pane: it writes your Team ID into the tracked project file.

Third-party code: see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
