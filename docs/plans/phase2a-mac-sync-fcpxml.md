# Phase 2a: Deterministic Mac Post-Production Sync & Final Cut Pro Multicam FCPXML Export

Issue: `#35` · Milestone: `Phase 2` · Branch: `feat/mac-post-sync-fcpxml`

## Goal

Provide a 100% local macOS Swift 6 package (`StageCamSync`) containing a reusable library (`StageCamSyncCore`) and CLI (`stagecam-sync`) that ingests multi-vendor camera and audio recorder footage (DJI, Insta360, iPhone, Zoom) alongside StageCam `show-take.json` sidecars, computes deterministic frame-accurate sync offsets across three fallback layers, and exports a schema-validated Final Cut Pro multicam `.fcpxml` v1.11 project with labeled angles and live tapped cue markers.

## Decisions

| Decision | Choice | Why |
|---|---|---|
| Package isolation | Standalone macOS Swift 6 package `StageCamSync/` (`StageCamSyncCore` + `stagecam-sync`), zero external package dependencies | Keeps macOS post-production decoupled from `StageCamKit` iOS UI and OpenCine pinning; builds and tests offline in seconds without affecting `./scripts/build.sh` or `./scripts/test.sh`. |
| Sync hierarchy | Layer 1: embedded QuickTime/MP4 `tmcd`/`tc64` or Broadcast Wave `bext` (or per-clip `.tc.json` sidecar) -> Layer 2: pure-Swift SMPTE 12M LTC audio chirp decode -> Layer 3: Accelerate `vDSP` overlap-normalized FFT audio cross-correlation -> Layer 4: `show-take.json` timecode/UTC fallback | Gives exact frame accuracy when timecode or LTC is present, bridges mixed timecode/chirp cameras onto one SMPTE clock, and falls back deterministically to waveform matching for cameras without timecode (e.g., GO 3S) or unjammed `00:00:00:00` outliers. |
| LTC decoder | Pure-Swift SMPTE 12M biphase-mark decoder mirroring `StageCamKit`'s `LTCGenerator.swift` with sub-sample bit-0 timestamp tracking, DC blocking, per-channel scan, consecutive monotonic run filtering, and optional start/end drift ppm estimation | Zero GPL/LGPL C dependencies, bit-exact compatibility with StageCam's in-house LTC chirp generator, and sub-millisecond frame-start accuracy. |
| Audio cross-correlation | Two-stage coarse-to-fine overlap-windowed Pearson NCC via Accelerate `vDSP` FFT + prefix-sum variance normalization + parabolic peak refinement (with energy-envelope fallback) | Deterministic, immune to edge-overlap bias and DC offset, handles polarity inversion, and scales cleanly from short fixtures to long multi-angle takes. |
| FCPXML v1.11 export & validation | Strict FCPXML v1.11 (`<media><multicam><mc-angle>` + `<project><sequence><spine><mc-clip>` with `<mc-source>` audio/video routing, `<media-rep kind="original-media">`, and `<marker>` cues) validated via macOS `XMLDocument` + `XMLDTD` + semantic IDREF/timing checks | Guarantees well-formed, DTD-valid, frame-quantized multicam XML ready for Final Cut Pro import while keeping opt-in GPS out of FCPXML. |

## Layout

- `StageCamSync/Package.swift` — Swift 6 macOS 14+ package (`StageCamSyncCore`, `stagecam-sync`, `StageCamSyncTests`)
- `StageCamSync/Sources/StageCamSyncCore/RationalTime.swift` — exact rational frame math (`Int64`, GCD reduction, FCPXML formatting, SMPTE drop-frame/non-drop-frame bijection)
- `StageCamSync/Sources/StageCamSyncCore/ShowTakeSidecar.swift` — `show-take.json` schema v1 reader matching `StageCamKit/ShowTakeMetadata.swift`
- `StageCamSync/Sources/StageCamSyncCore/SMPTELTC.swift` — pure-Swift SMPTE 12M encoder and sample-accurate multi-channel BMC decoder
- `StageCamSync/Sources/StageCamSyncCore/MediaInspector.swift` — AVFoundation QuickTime/MP4 `tmcd`/`tc64` + metadata reader, Broadcast Wave `bext` + PCM reader, multi-vendor detection (DJI, Insta360, iPhone, Zoom)
- `StageCamSync/Sources/StageCamSyncCore/AudioCrossCorrelator.swift` — Accelerate `vDSP` FFT overlap-normalized cross-correlation + envelope fallback
- `StageCamSync/Sources/StageCamSyncCore/SyncEngine.swift` — deterministic multi-layer alignment, angle matching, split-file segment grouping, cue projection, and `SyncReport`
- `StageCamSync/Sources/StageCamSyncCore/FCPXMLMulticamExporter.swift` — FCPXML v1.11 multicam renderer and `XMLDocument`/`XMLDTD` validator
- `StageCamSync/Sources/stagecam-sync/main.swift` — CLI executable (`--take`, `--clips`, `--out`, `--fps`, `--master-audio`, `--json`, `--plain`, `--help`, `--version`)
- `StageCamSync/Tests/StageCamSyncTests/` — fixture-based Swift Testing suites covering all sync layers, multi-vendor media, FCPXML DTD validation, and CLI end-to-end execution

## Acceptance criteria

1. Reads multi-vendor footage metadata/audio (DJI, Insta360, iPhone, Zoom) alongside StageCam `show-take.json` cue markers and produces deterministic frame-accurate sync offsets via embedded QuickTime/MP4/BWF/sidecar timecode, pure-Swift SMPTE 12M LTC audio chirp decode, and audio waveform cross-correlation.
2. Exports a valid Final Cut Pro multicam clip (`<mc-clip>` / `<mc-angle>`) and synchronized timeline `.fcpxml` v1.11 with labeled angles and live tapped cue markers (`<marker>`).
3. Runs 100% locally on macOS (zero network calls) with fixture-based Swift Testing unit tests verifying sync accuracy and FCPXML XML/schema validity (`XMLDocument` validation on macOS).

## Out of scope

- Phase 2b on-device AI angle-selection and cut-list generation (`#36`).
- Hardware timecode jam and live director (`#37`).
- Non-linear variable-rate audio time-stretching/resampling re-encodes of source clips (drift ppm is measured and reported in `SyncReport` for operator inspection).

## Review

Built and verified with `Xcode 27.3` (`Build 27C47`, macOS 27.2, Swift 6.4.4).

### Round 1 Review (`codex review` — `gpt-6.3-astra`, High)

All 16 findings (8 P1, 8 P2) verified and resolved with regression tests:
- **P1 (`StageCamSyncCLI`):** Refused to overwrite any discovered input clip or `--take` sidecar when `--out` resolves to the same canonical path.
- **P1 (`MediaInspector` audio extraction):** Preserved `CMSampleBuffer` presentation timestamps (zero-padding leading offsets and edit-list gaps relative to asset `t=0`).
- **P1 (`FCPXMLMulticamExporter`):** Preserved native source video frame durations (`23.976`, `24`, `25`, `29.97`, `30`, `50`, `59.94`, `60` fps) on `<asset>` `<format>` declarations instead of collapsing to LTC sync rates.
- **P1 (`MediaInspector` QuickTime `tmcd`):** Converted raw QuickTime `tmcd`/`tc64` frame counts using the track's native `CMTimeCodeFormatDescription` frame duration/quanta before mapping to sync rates.
- **P1 (`SyncEngine` unjammed zero TC):** Promoted consistent multi-frame LTC locks when all embedded timecodes sit near unjammed `00:00:00:00` (unless `--strict-timecode` is set).
- **P1 (`SyncEngine` UTC fallback & cue projection):** Anchored both UTC fallback offsets and cue markers to a shared take-origin derived from matched synchronized cameras' `startedAtUTC` / `timecodeAtStart` / confirmed starts.
- **P1 (`SyncEngine` memory):** Bounded default audio analysis window to 180s (`--analysis-window`), released multi-channel PCM immediately after LTC decode, and loaded mono audio lazily only when Layer 3 correlation is required.
- **P2 (`SyncEngine` BWF FPS voting):** Excluded sample-based Broadcast Wave `bext` timestamps from video frame-rate voting while preserving exact `TimeReference / sampleRate` seconds.
- **P2 (`SMPTELTC` cadence check):** Compared measured inter-frame cadence error across candidate rates instead of early-returning on preferred rate (preventing 24 fps chirps from locking at 25 fps), preferring isolated LTC channels over mono mixdowns on ties.
- **P2 (`SyncEngine` waveform bridging):** Implemented best-first maximum-spanning-tree iterative audio correlation so partially overlapping chains (`A <-> B <-> C`) bridge via highest-confidence matches first.
- **P2 (`FCPXMLMulticamExporter` UIDs):** Included sorted canonical source paths in `<media uid="...">` so unrelated exports without `--take` get distinct UIDs while identical re-exports stay deterministic.
- **P2 (`SyncEngine` camera matching):** Left strictly tied identical-model camera matches unresolved instead of assigning ambiguous clips to the first record.
- **P2 (`FCPXMLValidator`):** Added `<sequence>` format, `tcStart`, positive `duration`, and `<spine>` coverage validation.
- **P2 (`SMPTELTC` & `StageCamSyncCLI`):** Rejected unsupported explicit `--fps` values (e.g. `999`) and conflicting `--plain --out -` combinations with exit code 2.

### Round 2 Review (`codex review` — `gpt-6.3-astra`, High)

All 12 findings (5 P1, 7 P2) verified and resolved with regression tests:
- **P1 (`StageCamSyncCLI`):** Extended the `--out` overwrite guard to protect both supported per-clip `.tc.json` sidecar paths in addition to media files and `--take`.
- **P1 (`SyncEngine` unjammed zero TC without LTC):** Released non-reference zero-TC audio clips into Layer 3 waveform cross-correlation (restoring embedded TC only if correlation does not match) when LTC is unavailable and `--strict-timecode` is off.
- **P1 (`SyncEngine` clock consistency & camera rate):** Prevented mixing absolute `show-take.json` timecodes onto a relative `00:00:00:00` clock, and parsed `TakeCameraRecord.timecodeAtStart` using each camera's source frame rate across reference selection, fallback alignment, and cue projection.
- **P1 (`SyncEngine` split-file cue origin):** Derived take-origin UTC estimates once per `cameraID` using its earliest synchronized segment so split files never skew cue placement.
- **P2 (`SyncEngine` silent anchor audio bridging):** Seeded an audio-group reference when existing anchors are silent video clips so remaining audio-bearing clips still correlate accurately against each other.
- **P2 (`MediaInspector` streaming WAV reads):** Replaced full-file `Data(contentsOf:)` WAV reads with `FileHandle` chunk streaming so inspection and bounded-window audio extraction never load multi-GB PCM into memory.
- **P2 (`FCPXMLMulticamExporter` & `FCPXMLValidator`):** Preserved native asset durations separately from floored timeline edit durations; rejected malformed `<asset duration>` / `start`, cross-multicam `angleID` references, and markers extending past `clipStart + clipDur`.
- **P2 (`StageCamSyncCLI` & `MediaInspector`):** Bounded `--analysis-window` to `(0, 86400]` seconds (and clamped internally) to prevent sample-count integer overflow.
