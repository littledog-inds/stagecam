# StageCam development guide

One iPad controls cameras from multiple vendors during live shoots: coordinated `Start All` and `Stop All`, live multi-angle video, per-camera telemetry, Virtual Live Switcher, typed cue markers, per-take metadata sidecars, a sync chirp, and local Mac post-production sync and AI editing (`StageCamSync` and `StageCamAI`). StageCam is a universal iOS app: the iPad runs the controller, and an iPhone runs the same app in Camera Node mode (with an open-source Kotlin Android Camera2 companion app in `AndroidCompanion/`).

This file is tracked in git. Local agent instruction files (`AGENTS.md`, `CLAUDE.md`) stay gitignored, so durable project conventions live here.

Read these files first: [design.md](design.md) (architecture source of truth), [project-notes.md](project-notes.md) (hardware notes, router profile, test log), [plans/README.md](plans/README.md) (chunk status), [reference-repos.md](reference-repos.md) (verified protocol references), and the plan file for the active chunk.

## Engineering workflow

1. Plan the chunk in `docs/plans/phase<N>-chunk<M>-<slug>.md` or `docs/plans/v<ver>-<slug>.md` with goal, decisions, layout, acceptance criteria, and out-of-scope items. Check [reference-repos.md](reference-repos.md) before writing protocol code so you reuse proven work from OpenCine or permissive MIT/Apache references.
2. Build in small steps. Run `scripts/build.sh`, `scripts/test.sh`, and the macOS package tests as you go; verify every claim with fresh command output.
3. Run an adversarial code review with an independent reviewer (Codex CLI `gpt-6.3-astra` at `high` reasoning effort or the `adversarial-reviewer` agent tracked in `docs/claude-code/`). Supply the plan and the diff rather than your own reasoning.
4. Fix every in-scope finding, rebuild, retest, and run a second review pass when fixes are substantial.
5. Track out-of-scope work in GitHub Issues (and update `docs/future-work.md` when applicable).
6. Record the review outcome in the plan file and update `docs/plans/README.md` before merging.

## Repository and GitHub conventions

- Remote: `github.com/littledog-inds/stagecam`. Shared org workflows in `.github/workflows/` come from `littledog-inds/.github` (pinned by SHA): PR lifecycle gate, acceptance-criteria checkoff, milestone sync, issue triage, secret scan, dependency review, link check, OpenSSF Scorecard, actionlint, and zizmor. Edit reusable workflows in the org repo rather than here.
- Every code or docs change lands on a branch via pull request linked to a same-repo GitHub issue (`Closes #N` in the PR body).
- Linked issues must carry `type:*`, `priority:*`, `effort:*`, and `area:*` labels, have an owner assigned, omit `triage: needed`, belong to an open milestone, and list `- [ ]` items under `## Acceptance Criteria`. Verify each criterion individually before checking `- [x]`.
- Keep local agent configs (`CLAUDE.md`, `AGENTS.md`, `.claude/`) gitignored.

## Build, test, and run

StageCam requires macOS with Xcode 26 or later (verified on Xcode 27.3 locally and Xcode 26.6 in `macos-26` CI) and an iPad simulator on iPadOS 26 or later. Record `xcodebuild -version` in each chunk's Review section.

```sh
scripts/check-pin.sh --strict            # Exact OpenCine pin and zero Team ID leaks
scripts/build.sh                         # iOS Simulator Debug + unsigned arm64 Device Release + BuildMetadata.json check
scripts/test.sh                          # macOS host swift test + iPad Simulator xcodebuild test (643 StageCamKit + 7 StageCamAppTests)
scripts/ui-qa.sh                         # Automated XCUITest layout, clipping, accessibility & functional QA (16 tests, iPad mini + iPhone)
swift test --package-path StageCamSync   # macOS post-production sync & FCPXML v1.11 tests (35 tests, 8 suites)
swift test --package-path StageCamAI     # macOS offline AI editor tests (20 tests, 4 suites)
```

On Linux, use the [fuzz-ltc job](../.github/workflows/ci.yml) to check the StageCamSync timecode codec. See [local replay instructions](plans/issue-216-ci-checks.md).

For `AndroidCompanion/` (`34` Kotlin unit tests across `8` test files), run `gradle testDebugUnitTest` and `gradle assembleDebug` with JDK 17 and Android SDK 35.

Physical device deployment requires `Config/Local.xcconfig` (copied from `Config/Local.xcconfig.example`, gitignored) containing your `DEVELOPMENT_TEAM` and `BUNDLE_ID_PREFIX`. Set the team only in `Config/Local.xcconfig`, never in Xcode's Signing & Capabilities pane, which writes `DEVELOPMENT_TEAM` into `project.pbxproj` and fails `scripts/check-pin.sh`.

Keep `StageCam.xcodeproj/project.xcworkspace/` (`contents.xcworkspacedata` and `xcshareddata/swiftpm/Package.resolved`) tracked in git and ignore only `xcuserdata/`. A paid Apple Developer Program account avoids 7-day provisioning expiry on show devices.

Reference hardware: iPad mini 5th gen (A12, iPadOS 26) as the performance baseline, iPad mini (A20 Pro, iPadOS 26) as the secondary controller test unit, and an iPhone on iOS 26+ for Camera Node mode. Keep decode and UI performance fast enough for the A12.

## Project layout

- `StageCam.xcodeproj`: thin app target. `App/` is a synchronized folder, so new files appear automatically without `.pbxproj` edits.
- `StageCamAppTests/`: app-target unit tests (`7` tests in `1` suite).
- `StageCamUITests/`: dual-Simulator XCUITest geometry, clipping, accessibility, and functional UI QA (`16` tests across `2` classes, driven by `scripts/ui-qa.sh`).
- `StageCamKit/`: local Swift 6 package holding all iOS app logic, transport adapters, video parsing, metadata stamping, switcher/cue/shot-recall state, Stage Plot/Auto-Aim, Venue Sound Check, presets, and tests (`643` tests across `69` suites). Keep new iOS logic here so `swift test` covers it on macOS.
- `Fuzzing/`: Swift libFuzzer checks for CI, outside the app and library targets.
- `StageCamSync/`: macOS Swift 6 CLI and library (`stagecam-sync`) for deterministic timecode, LTC, and waveform multicam sync + FCPXML v1.11 export.
- `StageCamAI/`: macOS Swift 6 CLI and library (`stagecam-edit`) for 100% offline Apple Silicon Vision and SoundAnalysis rough cuts.
- `AndroidCompanion/`: Kotlin + Android Camera2 Camera Node companion app.
- `Config/`: build settings (`Shared.xcconfig`, `Debug.xcconfig`, `Release.xcconfig`, gitignored `Local.xcconfig`), `Info.plist`, and `StageCam.entitlements` (`HotspotConfiguration` and `wifi-info`). Change build settings here so diffs stay reviewable.
- `docs/`: design document, chunk plans, protocol specs, hardware notes, screenshots, protocol references, and future work.

## Swift 6.2 and CI compatibility rules

- Never use closure-literal `async` default arguments in public initializers (for example, `sleep: ... = { try await Task.sleep(for: $0) }`). On `Xcode 26.6` (`macos-26` CI), Swift 6.2 triggers `swift_task_dealloc: freed pointer was not the last allocation` across module boundaries (`swiftlang/swift#92017`). Pass a named `Sendable` function such as OpenCineCore's `hostSleep(for:)` instead.
- Never place closure-bearing `.contains(where:)` calls directly inside Swift Testing `#expect(...)` macros; assign the `Bool` to a local variable first to avoid Swift 6.2 macro expansion failures.
- Decompose complex SwiftUI view bodies into `@ViewBuilder` subviews so type checking stays fast on Xcode 26.6 CI.
- Guard newer Apple SDK properties (such as `AVSampleBufferDisplayLayer.isReadyForDisplay`) with `#available(macOS 14.4, iOS 17.4, *)` so `swift test` on macOS stays green.

## OpenCine pin policy

[OpenCine](https://github.com/erik-sutton95/OpenCine) (Apache 2.0) provides the DJI driver, Insta360 Luna protocol, media HTTP helpers, and multicam engine. It is pinned to an exact 40-character commit SHA in `openCineRevision` inside `StageCamKit/Package.swift`. `OpenCinePin.revision` and both `Package.resolved` files must match; `scripts/check-pin.sh --strict` enforces this.

- Current pin `eb302d290a2f49c6a878e988350ad5c50cf1c9a8` adopts verified DJI station reuse (OpenCine #575, `58bbc1f1`, PR `#100`); warm-LAN station reuse (`<1s` reconnect across all four DJI cameras) was verified on physical `SHOW` hardware on 2026-12-24, while remaining post-`v0.5.0` physical bench checks stay tracked in `#107`.
- Upgrade OpenCine only between shows using `scripts/bump-opencine.sh`, in its own reviewed PR verified on physical hardware.
- Never point OpenCine at a branch or version range, and obey the module import rules in OpenCine's `Package.swift`.

## Hard safety rules

- Never stop recording when a link drops, Wi-Fi fails, thermal throttling triggers, or the app backgrounds or crashes.
- Never run live-view stall recovery or `reRegister()` while a camera is recording.
- Keep `Start All` and `Stop All` separate (never use OpenCine's `RecordAll` toggle helper directly). Bind `Stop All` confirmation to exact active takes (`connectionGeneration` and `recordingEpoch`), skip cameras already in the target state, and isolate unknown or failed cameras.
- Unknown recording state stays unknown. Never guess stopped or recording when telemetry is absent.
- Keep show devices awake while armed or recording (`StageCamApp` owns `isIdleTimerDisabled`), write fragmented QuickTime movies (`movieFragmentInterval`) in iPhone Camera Node mode, and write crash-safe IDR-aligned segments consolidated into a single playable fMP4 (`Mp4SegmentConsolidator`) in `AndroidCompanion/`.
- Gate capabilities on real hardware verification rather than model names, and never transmit unverified wire bytes (DJI stealth DUML and Zoom BTA-1 remain blocked until isolated hardware captures confirm opcodes).
- Keep GPS location tagging strictly opt-in (default off) and never log Wi-Fi passwords or coordinates.
- Respect third-party licenses (`THIRD_PARTY_NOTICES.md`) and never commit proprietary vendor SDKs (Insta360 iOS SDK, Atomos AirGlu BT SDK).
- Keep the iOS and macOS LTC encoders/decoders pure Swift (avoid GPL/LGPL dependencies).
- Keep `StageCamAI` 100% on-device on Apple Silicon macOS with runtime zero-network enforcement so footage never leaves the machine.

Controller screens use dark, low-glare surfaces (plus Auditorium Dim Mode) readable at low brightness in a dark auditorium.

## Reference test bench

Apple Silicon Mac with Xcode 26+. Reference show network: any 5 GHz WPA2 router on channels 149 to 165 (Osmo Nano requires 5.725 to 5.850 GHz) with client isolation and 802.11k/v fast roaming disabled (Mudi 7 profile in `scripts/configure-mudi7.sh`). Hardware-verified cameras: DJI Osmo Pocket 4 Pro, Pocket 3, Action 6, and Nano. Implemented drivers awaiting physical bench sign-off: Insta360 GO 3S, Insta360 X3/X4/X5/X6 & Luna, iOS 26+ iPhones, Android (Samsung/Pixel) companion nodes, and Zoom H4essential / Q8n-4K BTA-1 recorders.
