# Phase 1a Chunk 6 — Custom iOS LTC Audio Sync Chirp & Pre-Show Readiness Checklist

Tracks GitHub Issue `#28` (Milestone `v0.3.0`, Epic `#39`).

## Goal

Provide an MIT-clean, pure-Swift SMPTE 12M Linear Timecode (LTC) audio sync chirp generator (avoiding statically linked LGPL `libltc` on iOS) and an advisory pre-show kit readiness checklist so operators can verify every camera and lay down an audible sync reference before Showtime without ever blocking manual or group recording.

## Key Decisions

- **Pure-Swift SMPTE 12M LTC encoder & companion decoder (`LTCGenerator.swift`):**
  - Supports `24`, `25`, `29.97 DF` (`30000/1001`), and `30` fps.
  - Strictly validates `SMPTETimecode` components and enforces 29.97 drop-frame rollover (skipping frames `00` and `01` at every minute except every 10th).
  - Implements exact 80-bit SMPTE 12M-1 layout: BCD frames/seconds/minutes/hours, drop-frame flag (bit 10), biphase-mark polarity correction bit ensuring even parity (**bit 59 for 25 fps / EBU `LTC_TV_625_50`; bit 27 for 24, 29.97 DF, and 30 fps**), and 16-bit forward sync word `0x3FFD` (`0011 1111 1111 1101`) at bits `64..79`.
  - Synthesizes 48 kHz biphase-mark (BMC) Float32 PCM and canonical 16-bit mono WAV at `-12 dBFS` headroom with 10 ms silence pads and symmetric 3-tap (~42 µs) rise-time shaping to prevent clipping or pops while keeping zero-crossings crisp for `libltc` decoding in Phase 2a.
  - Includes a pure-Swift `LTCDecoder` to round-trip decode synthesized WAV audio in unit tests across all 4 frame rates.
  - Uses `LTCAudioPlayer` (`AVAudioPlayer` with `.playback` + `.mixWithOthers` on iOS) synthesizing WAV bytes off `@MainActor` so camera datalinks and UI stay responsive.
- **Advisory Pre-Show Readiness Checklist (`PreShowChecklist.swift`):**
  - Pure `PreShowChecklistEvaluator` inspects live Show Wi-Fi SSID & local IP, camera connectivity, hardware verification, firmware drift, battery alert tiers, remaining recording storage, `FrameRateAudit`, and operator physical checkboxes (Auto Power Off / USB-C power, DJI Mimo force-closed, LTC chirp tested).
  - Strictly advisory (`blocksRecording == false`): surfaces per-camera issues with green/amber/red status badges and never gates emergency manual or group recording.
- **UI Placement (`PreShowChecklistView.swift` + `PreferencesView.swift`):**
  - Dark-auditorium SwiftUI screen pushed from `PreferencesView` under `Pre-Show & Sync`, keeping `ControllerView.swift` untouched for conflict-free integration.

## Acceptance Criteria (`#28`)

- Pure Swift LTC waveform encoder in `StageCamKit` generates valid SMPTE LTC frames at 24, 25, 29.97, and 30 fps matching take start time and verified by unit tests.
- Controller UI provides a pre-show chirp trigger and pre-show kit checklist (all cameras connected, verified, Auto Power Off disabled, battery above threshold, frame rates aligned, storage checked).
- Pre-show checklist blocks no emergency manual recording but clearly surfaces unready cameras before Showtime.

## Out of Scope

- Phase 2a macOS `libltc` acoustic decode from recorded camera clips (tracked in `#35`).
- Persisting per-show manual checkbox history across app launches or hardware timecode jam (`#37`).

## Verification & Review

- Toolchain: `Xcode 27.3` (`Build version 27C47`).
- Codex adversarial review (`gpt-6.3-astra`, `high` reasoning effort) Round 1 resolved:
  - Narrowed `LTCFrameRate.recommended(for:)` tolerances around `29.97` (`30000/1001`) and `59.94` (`60000/1001`) so `30.0` and `60.0` integer rates map to `.fps30`.
  - Scheduled `LTCAudioPlayer` playback against `AVAudioPlayer.play(atTime:)` compensating for `firstFrameOffsetSeconds` and pre-warmed audio session so the encoded LTC start timecode matches audible playback time.
  - Kept `.ltcChirpTested` strictly under explicit operator confirmation rather than auto-checking on button tap.
  - Converted wall-clock dates to 29.97 drop-frame via exact elapsed frame count (`fromFrameIndex`) for monotonic `30000/1001` cadence across minute boundaries.
  - Added shared session-scoped `PreShowChecklistSession` so `PreferencesView` badge and `PreShowChecklistView` stay synchronized across navigation.
  - Flagged connected cameras with missing frame-rate telemetry as `.warning` on both the kit check and individual camera row.
  - Added self-contained `/24` IPv4 subnet mismatch detection in `PreShowChecklistEvaluator` using saved camera `lastKnownHost` values.
  - Surfaced unsuccessful playback completion and decode errors via `LTCAudioPlayer.lastError`.
- Codex adversarial review (`gpt-6.3-astra`, `high` reasoning effort) Round 2 resolved:
  - Aligned live chirp playback to exact whole-frame boundaries (`SMPTETimecode.nextFrameBoundary`), checked deadline after `prepareToPlay()`, and rejected stale timestamps instead of playing late LTC.
  - Observed `AVAudioSession.interruptionNotification` on iOS to clear `isPlaying` and surface an error if interrupted.
  - Refreshed the default LTC frame-rate picker when `store.frameRateAudit` telemetry arrives until the operator makes an explicit selection, and preserved fractional NTSC rates (`29.97`/`59.94`) in mixed kits.
  - Scoped `PreShowChecklistSession` confirmations to kit camera IDs so adding a camera invalidates prior checks.
  - Flagged connected cameras reporting only free MB without a recording-duration estimate as `.warning` instead of claiming minimum minutes.
  - Normalized nonzero `Data.startIndex` slices in `LTCDecoder.decodeWAV` and enforced strict component/drop-frame validation in `SMPTETimecode.init(from:)`.
