# Phase 1 · Chunk 1 — Project skeleton on a pinned OpenCine commit

Design doc: https://claude.ai/artifact/J8FzR16UdDA3rphDRP82em ("Build plan" → Phase 1, chunk 1).

## Goal

An Xcode app that depends on a pinned OpenCine commit and builds for iPhone and iPad, targeting
iPadOS/iOS 26 so it runs on Jim's iPad mini (5th gen, A12; iPadOS 26 is its last release).

Nothing in this chunk talks to a camera. It proves the foundation every later chunk stands on:
the toolchain, the deployment target, the signing setup and the OpenCine pin.

## Decisions

| Decision | Choice | Why |
|---|---|---|
| OpenCine revision | `936570cc38416701be5669f7d33c838b574d478f` (main, 2026-12-13) | The exact commit OpenPocketCine's current build pins (`opencine-pins.txt`), i.e. the one that has run on real Pockets. The design doc's risk table says "pin a tested commit". OpenCine `main` (61b04db) has no changes since then in Core, Multicam, DJI or DJIApple. |
| How it is pinned | SwiftPM `.package(url:revision:)` in a local package, plus the committed `Package.resolved` | A revision pin cannot float. One source of truth: `MulticamKit/Package.swift`. `scripts/check-pin.sh` fails if the Swift constant or a resolved file disagrees. |
| Project shape | Thin app target in `Multicam.xcodeproj` + local Swift package `MulticamKit` holding all app logic | Logic in the package is testable headless with `swift test` on the Mac, and keeps the `.pbxproj` small (synchronized folder, one product dependency) so it rarely conflicts. |
| OpenCine products linked now | OpenCineCore, OpenCineMulticam, OpenCineDJI, OpenCineDJIApple (iOS only) | The four the design doc builds on (DJI driver + multicam engine). Linking them now surfaces any build or deployment-target problem in chunk 1, not chunk 3. UI, streaming, Frame.io, Nikon and Insta360 Luna products are not linked. |
| Deployment target | iOS/iPadOS 26.0 | Jim's request; iPad mini 5 maximum. OpenCine's own minimum is iOS 17, so no conflict. |
| Devices | Universal: `TARGETED_DEVICE_FAMILY = 1,2` | Design doc: one app, controller on iPad, camera mode on iPhone. Mac Catalyst / Designed-for-iPad / visionOS off. |
| Language | Swift 6 language mode for our code | Strict concurrency from day one; OpenCine's targets set their own modes. |
| Signing | Automatic; Team ID and bundle-ID prefix in a gitignored `Config/Local.xcconfig` | Jim now has the paid developer account. Keeps his Team ID out of the repo. |
| Tests | Swift Testing in `MulticamKitTests` | Runs from Xcode's scheme and from `swift test`. |

## What the app shows

A single placeholder screen: the device role (Controller on iPad, Camera on iPhone), the pinned
OpenCine revision, and one line per linked OpenCine module proving its code is reachable at run
time. It is replaced in later chunks.

## Layout

```
Multicam.xcodeproj/          thin app target, shared scheme "Multicam"
App/                         @main app + placeholder view + assets (synchronized folder)
MulticamKit/                 local package: Package.swift (the pin), Sources, Tests
Config/                      Shared/Debug/Release xcconfigs, Local.xcconfig.example
scripts/check-pin.sh         pin consistency + Team-ID leak check (bash, sed -E, python3)
scripts/build.sh, test.sh    resolve + strict pin check + builds; package and simulator tests
docs/development.md          process and rules (tracked; AGENTS.md is local-only by org policy)
docs/plans/, docs/future-work.md, docs/claude-code/ (agent + /chunk definitions)
THIRD_PARTY_NOTICES.md       OpenCine Apache 2.0 attribution
```

## Acceptance criteria

1. `scripts/check-pin.sh` passes.
2. Xcode 26 or later opens `Multicam.xcodeproj`, resolves OpenCine at exactly the pinned revision, and
   builds scheme **Multicam** for an iPad simulator and for "Any iOS Device" with no errors
   (`scripts/build.sh`, which also runs `check-pin.sh --strict` against the resolved file).
3. `MulticamKitTests` pass (Xcode Test, or `swift test` in `MulticamKit/`).
4. The app launches on an iPad (mini 5 when connected) and an iPhone and shows the
   placeholder with every linked module marked OK.
5. No Team ID, Apple ID, email address or other secret in tracked files. (The docs name Jim and
   his gear; fine while the repo is private. Replace with role words before any public remote.)

Criteria 2–4 need Xcode on the Mac Studio; the cloud session that wrote this chunk had no Xcode
or Swift toolchain.

## Out of scope (later chunks)

Camera catalog and gear list (chunk 2); any Bluetooth, Wi-Fi, Bonjour or hotspot work and their
entitlements (chunk 3+); camera mode recording (chunk 5); app icon artwork.

## Review (round 1, 2026-12-20)

Independent adversarial review (a separate agent, by reading; no compiler available). It checked
every OpenCine symbol used against the pinned source (all public and correctly used), Swift 6
isolation (clean), the `.pbxproj`, scheme, xcconfigs, scripts on bash 3.2, licensing and secrets.
Confirmed iPad mini 5 runs iPadOS 26 and was dropped by iPadOS 27.

| # | Severity | Finding | Done |
|---|---|---|---|
| 1 | Blocker | `test.sh` regex never matched iPad simulator names (they contain parentheses) and ignored runtime version | Parse `simctl -j`; newest iPad on iOS ≥ 26 |
| 2 | Major | Scripts not executable | `chmod +x`; scripts also call each other via `bash` |
| 3 | Minor | `.pbxproj` mixed the old folder-reference and new local-package forms; product dependency lacked `package =` | Folder reference removed; `package =` added |
| 4 | Minor | Pin check could pass with no resolved file | `build.sh` resolves, then `check-pin.sh --strict` |
| 5 | Minor | `canImport(OpenCineDJIApple)` vs `os(iOS)` could disagree on macOS | `#if os(iOS)` throughout |
| 6 | Minor | Xcode's Signing pane would write the Team ID into `project.pbxproj` | Docs warn; `check-pin.sh` fails on a leaked Team ID |
| 7 | Minor | Docs said "Xcode 26"; Xcode 27 is current | "Xcode 26 or later"; record the actual version |
| 8 | Minor | Docs referenced Review/Handoff sections that didn't exist | Added (this section and below) |
| 9 | Minor | Criterion 5 vs personal details in docs | Criterion clarified |
| 10 | Nit | `check-pin.sh` deps misdocumented; traceback on bad JSON | Doc fixed; prints UNPARSEABLE |
| 11 | Nit | Synthesized init with `@State` initial value | Explicit `init(role:)` |
| 12 | Nit | Unused import/constant; `.gitignore` `build/` unanchored; `tail` could hide first error | Removed; `/build/`; `-quiet` |
| 13 | Nit | Probes test linking, not behavior | Accepted for a skeleton; criterion 4 is the real proof |

Out-of-scope items went to `docs/future-work.md` (#1–#7).

## Review (round 2, 2026-12-21 — Mac build & test)

First real Xcode build and test on Jim's Mac Studio (`Xcode 27.3`, `Build version 27C47`, `iOS 27.3`
Simulator runtime `24C64`). Initial `scripts/build.sh` hit one Clang headermap warning
(`ALWAYS_SEARCH_USER_PATHS`); initial `scripts/test.sh` failed on `xcodebuild test` with
`There are no test bundles available to test` because removing the `MulticamKit` folder reference
in Round 1 #3 prevented `Multicam.xcscheme` from resolving `container:MulticamKit`. Fixed both,
then ran an independent `adversarial-reviewer` subagent (0 blockers, 0 majors, 5 minor, 3 nit);
all 8 findings were addressed and re-verified (`plutil -lint`, `check-pin.sh --strict`,
`build.sh`, `test.sh`, `actionlint`, `zizmor`):

| # | Severity | Finding | Done |
|---|---|---|---|
| 1 | Minor | Hybrid `.pbxproj` had both `PBXFileReference (wrapper)` and `XCLocalSwiftPackageReference` | Kept single canonical `PBXFileReference (wrapper)` form; removed redundant `XCLocalSwiftPackageReference` + `package =`; verified `build.sh` + `test.sh` |
| 2 | Minor | `check-pin.sh --strict` ignored missing `MulticamKit/Package.resolved`; Team ID check only scanned `.pbxproj` | `--strict` now requires both `Package.resolved` files; Team ID grep also checks `Config/{Shared,Debug,Release}.xcconfig` |
| 3 | Minor | `test.sh` `-quiet` hid iOS Swift Testing execution summary | Captures log, prints Swift Testing lines, asserts `>= 1` passing test on iPad simulator |
| 4 | Minor | Plan results, Round 2 notes, and macOS PR CI workflow out of sync with `README.md` | Added `.github/workflows/ci.yml` (`macos-26`, `actionlint` + `zizmor` clean) and updated plan/status docs |
| 5 | Minor | `build.sh` built only `Debug` (never exercised `Release` / WMO / `VALIDATE_PRODUCT`) | Unsigned arm64 iOS device build now uses `-configuration Release` |
| 6 | Nit | `ALWAYS_SEARCH_USER_PATHS = NO` under `// Swift` comment in `Shared.xcconfig` | Moved under `// Compiler` |
| 7 | Nit | Stale macOS comment in `LinkedModules.swift`; implicit `UIKit` import in `MulticamApp.swift` | Updated comment; added `import UIKit` |
| 8 | Nit | `test.sh` simulator regex ignored patch version and already-booted iPads | Parses all version segments and prefers an already-booted iPad on the newest runtime |

## Handoff — finish chunk 1 in Claude Code on the Mac

The cloud session could not compile. Chunk 1 is **Done** only after these pass:

1. ~~`cd ~/src/multicam && git pull` + `AGENTS.md` first-session setup~~ *(done 2026-12-21)*
2. ~~`xcodebuild -version`~~ *(done: `Xcode 27.3`, `27C47`)*
3. ~~`scripts/build.sh`~~ *(done: 0 warnings, Debug Simulator + Release unsigned arm64 Device)*
4. ~~`scripts/test.sh`~~ *(done: `3/3` macOS `swift test` + `3/3` iPad simulator `xcodebuild test`)*
5. ~~Fix failures + independent `adversarial-reviewer` pass~~ *(done: Round 2 above)*
6. ~~Create `Config/Local.xcconfig` (Jim's Team ID, bundle-ID prefix), run on the **iPad mini 5** and on the iPhone: every module row shows a green check (criterion 4).~~ *(done 2026-12-21)*
7. Commit the fixes, `.github/workflows/ci.yml`, and both `Package.resolved` files
   (`Multicam.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/` and `MulticamKit/`). Mark chunk 1
   Done in `docs/plans/README.md`. Push only with Jim's go-ahead.

Results: Xcode version: `Xcode 27.3 (27C47)` · build: `OK` (Debug Simulator + Release unsigned arm64 Device, 0 warnings) · tests: `OK` (`3/3` macOS + `3/3` iPad simulator iOS 27.3) · CI: `.github/workflows/ci.yml` (`actionlint` + `zizmor` clean) · iPad mini 5 (`iPadOS 26.7.4`): `OK` (Controller, 4/4 green) · iPhone 15 Pro Max (`iOS 27.3`): `OK` (Camera, 4/4 green)
