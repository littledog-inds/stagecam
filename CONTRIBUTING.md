# Contributing to StageCam

Thank you for helping make multi-camera, multi-vendor live capture simpler and safer.

## Before you open a pull request

1. Read [docs/development.md](docs/development.md) and [docs/design.md](docs/design.md) to understand StageCam's architecture and non-negotiable recording safety rules.
2. Open or claim a tracked GitHub issue first. Pull requests must reference a same-repo issue (`Closes #N`) so the repository lifecycle checks pass.
3. Keep business logic, camera drivers, and state machines inside `StageCamKit/` so they stay testable on macOS with `swift test`; keep `App/` thin.

## Hard safety rules

Every pull request must preserve these guarantees:

- Never stop a rolling camera on disconnect, Wi-Fi loss, backgrounding, or app crash.
- Unknown recording state stays unknown; never coerce unknown state to stopped or recording.
- Keep Start and Stop controls separate (never use a single toggle for group recording), and require confirmation bound to exact active takes for `Stop All`.
- Gate camera capabilities on real hardware test evidence rather than assuming support from model names.
- Never commit Apple Team IDs, Wi-Fi passwords, private vendor SDKs, or personal machine configs.

## Local setup and verification

Copy the local signing template if you plan to run on a physical iPad or iPhone:

```sh
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

Set `DEVELOPMENT_TEAM` and `BUNDLE_ID_PREFIX` only in `Config/Local.xcconfig` (gitignored). Do not select a team in Xcode's Signing & Capabilities pane, which writes your Team ID into `StageCam.xcodeproj/project.pbxproj`.

Optional pre-commit hook (runs `scripts/check-pin.sh --strict`, gitleaks if installed, and guards against committing private local agent files):

```sh
git config core.hooksPath .githooks
```

Run the full verification suite before opening or updating a PR:

```sh
scripts/check-pin.sh --strict
scripts/build.sh
scripts/test.sh
```

If your change updates visible UI screens, refresh the documentation screenshots and inspect them:

```sh
scripts/screenshots.sh
```

## OpenCine dependency pin

`OpenCine` is pinned to a single exact 40-character commit SHA in `StageCamKit/Package.swift` and verified across `OpenCinePin.swift` and both `Package.resolved` files by `scripts/check-pin.sh --strict`. Do not switch OpenCine to a floating branch or version range; pin bumps go in their own tested PR verified on physical hardware.

## Community standards

Participation in this project is governed by the [Code of Conduct](CODE_OF_CONDUCT.md). Security vulnerabilities must be reported privately per [SECURITY.md](SECURITY.md).
