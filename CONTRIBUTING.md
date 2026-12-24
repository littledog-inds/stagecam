# Contributing to StageCam

Thank you for helping make multi-camera, multi-vendor live capture simpler and safer.

## Before you open a pull request

1. Read [docs/development.md](docs/development.md) and [docs/design.md](docs/design.md) to learn StageCam's architecture and recording safety rules.
2. Open or claim a tracked GitHub issue first. Pull requests must link a same-repo issue (`Closes #N`) so repository lifecycle checks pass.
3. Keep business logic, camera drivers, video parsing, metadata export, and state machines inside `StageCamKit/` so they run under `swift test` on macOS. Keep `App/` thin.

## Hard safety rules

Every pull request must preserve these guarantees:

- Never stop a rolling camera on disconnect, Wi-Fi loss, thermal throttling, backgrounding, or app crash.
- Unknown recording state stays unknown; never coerce unknown state to stopped or recording.
- Keep Start and Stop controls separate (never use a toggle for group recording), and bind `Stop All` confirmation to exact active takes.
- Gate camera capabilities on real hardware test evidence instead of assuming support from model names.
- Never commit Apple Team IDs, Wi-Fi passwords, private vendor SDKs, or personal machine configs.

## Local setup and verification

Copy the local signing template if you plan to run on a physical iPad or iPhone:

```sh
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

Set `DEVELOPMENT_TEAM` and `BUNDLE_ID_PREFIX` only in `Config/Local.xcconfig` (gitignored). Do not select a team in Xcode's Signing & Capabilities pane, which writes your Team ID into `StageCam.xcodeproj/project.pbxproj`.

Enable the optional pre-commit hook to run `scripts/check-pin.sh --strict`, gitleaks (if installed), and local-agent file guards before every commit:

```sh
git config core.hooksPath .githooks
```

Run the full verification suite before opening or updating a PR:

```sh
scripts/check-pin.sh --strict
scripts/build.sh
scripts/test.sh
scripts/ui-qa.sh
swift test --package-path StageCamSync
swift test --package-path StageCamAI
```

If you touch `AndroidCompanion/`, also run `gradle testDebugUnitTest` and `gradle assembleDebug` inside `AndroidCompanion/` (JDK 17 + Android SDK 35).

If your change updates visible UI screens, refresh the documentation screenshots and inspect them:

```sh
scripts/screenshots.sh
```

## OpenCine dependency pin

`OpenCine` is pinned to an exact 40-character commit SHA in `StageCamKit/Package.swift` and verified across `OpenCinePin.swift` and both `Package.resolved` files by `scripts/check-pin.sh --strict`. Keep OpenCine pinned to a commit rather than a floating branch or version range; pin bumps belong in their own PR verified on physical hardware.

## Community standards

Participation in this project is governed by the [Code of Conduct](CODE_OF_CONDUCT.md). Report security vulnerabilities privately per [SECURITY.md](SECURITY.md).
