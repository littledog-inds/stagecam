# Phase 2b: Local On-Device macOS AI Editor (Apple Silicon Vision/SoundAnalysis, Zero Cloud)

Issue: `#36` · Epic: `#42` · Milestone: `Phase 2` · Branch: `feat/mac-local-ai-editor`

## Goal

Build a 100% local, zero-network Apple Silicon macOS AI editing assistant (`StageCamAI/` Swift 6 package with `StageCamAICore` library and `stagecam-edit` CLI) that analyzes synchronized multicam angles with native macOS `Vision`, `SoundAnalysis`, and `AVFoundation`, enforces strict deterministic editorial guardrails, and exports non-destructive Final Cut Pro `.fcpxml` v1.11 edit decision timelines with review markers and cut rationales.

## Decisions

| Decision | Choice | Why |
|---|---|---|
| Package boundary | Independent macOS Swift 6 package `StageCamAI/` with zero third-party dependencies | Keeps `StageCamKit` / iOS app builds and the strict OpenCine commit pin untouched while compiling cleanly on Apple Silicon macOS with native Apple frameworks only. |
| Privacy & offline guarantee | Zero network imports (`URLSession`, `Network`, `CFNetwork` forbidden), `file://`-only URL validation at runtime, GPS stripped from `show-take.json` ingestion, enforced by static source audit and runtime unit tests | Live performance footage often includes minors; video frames, audio, and metadata must never leave the Mac. |
| Local analysis architecture | `AngleFrameAnalyzer` (`VisionAngleFrameAnalyzer`: `AVAssetImageGenerator` + `VNDetectFaceRectanglesRequest` + `VNDetectHumanRectanglesRequest` + Laplacian sharpness / luma occlusion / MAD motion) and `AudioActivityAnalyzer` (`SoundAnalysisAudioAnalyzer`: `AVAssetReader` PCM Float32 RMS/onset/phrase DSP + `SNAudioFileAnalyzer` `SNClassifySoundRequest.version1`) | Runs entirely on Apple Silicon CPU/GPU/Neural Engine while keeping protocols injectable with deterministic synthetic fixtures for fast unit testing. |
| Guardrail precedence & lookahead | Exact frame-grid rational quantization; strict `minShotDurationSeconds` floor (default 2.5 s) + tail guard; lookahead safety window before entering tight angles; live cue reservation before discretionary cuts; wide-angle safety fallback on lost framing, blur, occlusion, low confidence, or excessive motion | Prevents strobe cuts, guarantees live `Mark` cues execute at exact frame timestamps, and never cuts into a tight angle that immediately degrades. |
| Non-destructive NLE export | Final Cut Pro FCPXML v1.11 (`<asset>` + `<media-rep kind="original-media" src="file://...">`, `<multicam>` with `<mc-angle>`, `<mc-clip>` angle switches, continuous program audio `<mc-source>`, `<note>` rationales, and `<marker>` cut/cue annotations) validated with Foundation `XMLDocument` | Preserves every original camera clip and lets human editors adjust any AI-proposed angle switch in Final Cut Pro with one click. |

## Layout

- `StageCamAI/Package.swift` — Swift 6 macOS 14+ package (`StageCamAICore` + `stagecam-edit` + `StageCamAICoreTests`, zero external packages).
- `StageCamAI/Sources/StageCamAICore/Models.swift` — Core data models, rational frame-rate arithmetic (`23.976` to `60` fps), `TakeSidecarManifest` (`show-take.json` compatible decoder), and `EditorError`.
- `StageCamAI/Sources/StageCamAICore/EditorialPlanner.swift` — `EditorialGuardrailConfig` and deterministic `EditorialPlanner` enforcing all four editorial guardrails.
- `StageCamAI/Sources/StageCamAICore/Analyzers.swift` — `AngleFrameAnalyzer`, `AudioActivityAnalyzer`, `VisionAngleFrameAnalyzer`, and `SoundAnalysisAudioAnalyzer`.
- `StageCamAI/Sources/StageCamAICore/FCPXMLExporter.swift` — Non-destructive FCPXML v1.11 renderer and `XMLDocument` validator.
- `StageCamAI/Sources/StageCamAICore/LocalAIEditorPipeline.swift` — Structured-concurrency (`withThrowingTaskGroup`) orchestrator.
- `StageCamAI/Sources/StageCamAICore/CLI.swift` & `StageCamAI/Sources/stagecam-edit/main.swift` — `stagecam-edit` CLI (`--take`, `--angles`, `--out`, `--min-shot`, `--max-shot`, `--wide`, `--audio`, `--fps`, `--sample-interval`, `--json`, `--help`, `--version`).
- `StageCamAI/Tests/StageCamAICoreTests/` — Swift Testing unit and end-to-end Apple Silicon tests.

## Acceptance criteria

1. All video/audio analysis executes 100% locally on macOS (Apple Silicon `Vision` / `SoundAnalysis` / `AVFoundation` / deterministic local scoring) with zero outbound network calls (`URLSession` never used, zero cloud endpoints, enforced and verified by unit tests).
2. Applies strict editorial guardrails: minimum shot duration floor (default 2.5 s), audio-led cuts (beat/phrase/applause/speech transitions), wide-angle safety fallback (lost face/subject framing, blur, occlusion, low confidence, shake), and live `show-take.json` cue marker priority at exact timestamps.
3. Exports non-destructive Final Cut Pro `.fcpxml` v1.11 edit decision timelines referencing original clips/multicam angles with cut markers and rationale notes for human review.
4. Comprehensive Swift Testing unit tests verify every editorial guardrail constraint, wide-angle fallback, live cue priority, FCPXML XML validity (`XMLDocument`), and zero-network offline execution.

## Out of scope

- Phase 2a LTC chirp decoding and cross-camera audio-correlation sync (`#35`).
- Local VLM/LLM prose script integration (can plug into `EditorialPlanner` in a follow-up once Phase 2a sync output is finalized).
- 60-second highlight reel / vertical 9:16 reframing exports and live iPad director (`#37`).

## Review

Verified on `Xcode 27.3` (`Build version 27C47`, Swift `6.4.4`, `arm64-apple-macosx`).

### Round 1 (`codex review` — `gpt-6.3-astra`, High)

All 15 findings (5 P1, 10 P2) resolved and covered by regression tests:
- **P1:** Guarded `--out` against overwriting any input movie, master audio file, or `show-take.json` manifest (including symlink aliases) before pipeline execution (`StageCamEditCLI.validateOutputDoesNotOverwriteInputs`).
- **P1:** Carried supplied external `--audio` through `MasterAudioInput` -> `EditTimeline` -> `FCPXMLEditExporter`, exporting a dedicated master audio `<asset>` and `<mc-angle>` wired as continuous program audio `<mc-source srcEnable="audio"/>`.
- **P1:** Bounded edit decisions to each angle's actual clip coverage `[0, durationSeconds)` in source time and preserved real asset durations in FCPXML instead of stretching shorter clips.
- **P1:** Evaluated wide-angle signal availability, blur, occlusion, and confidence before selecting it as fallback, routing to the healthiest safe alternative and surfacing `GuardrailReport.warnings` when wide is unusable.
- **P1:** Probed real local media metadata (`LocalMediaInspector` with `AVAssetReferenceRestrictions.forbidAll`) and emitted deduplicated per-source `<format>` resources while omitting audio attributes on silent clips.
- **P2:** Applied unified `timeOffsetSeconds` timeline-to-source conversion across planning, lookahead, candidate frame generation, and FCPXML `<asset-clip>` offset/start trimming (including negative offsets).
- **P2:** Held the wide safety angle during sustained applause when `preferWideOnApplause` is enabled instead of bouncing back to tight shots.
- **P2:** Extended lookahead safety windows to `totalDuration` whenever no subsequent minimum-length shot can fit before the end of the take.
- **P2:** Matched explicit `--wide` selectors by exact ID/name/role first and rejected ambiguous partial or role matches.
- **P2:** Matched live cue hints by exact name or whole-word token boundaries before applying role inference.
- **P2:** Added exact `50 fps` (`1/50s`, `FFVideoFormat1080p50` / `FFVideoFormat3840x2160p50`) support and rejected unsupported `--fps` values strictly.
- **P2:** Checked `AVAssetReader.status == .completed` and `CMBlockBufferCopyDataBytes` status to propagate audio decode failures instead of silently treating truncated/corrupt tracks as silence.
- **P2:** Added `LocalStoragePolicy` (`URLResourceKey.volumeIsLocalKey`) and `AVAssetReferenceRestrictions.forbidAll` to reject network-mounted volumes (SMB/NFS) and external movie references under the offline policy.
- **P2:** Replaced linear audio sample lookup with O(log N) binary search in `AudioAnalysisTimeline.sample(near:toleranceSeconds:)`.
- **P2:** Rejected duplicate cue UUIDs during `TakeSidecarManifest.decode` / `EditorialPlanner.plan` and grouped suppressed cue notes safely in `FCPXMLEditExporter.render`.

### Round 2 (`codex review` — `gpt-6.3-astra`, High)

All 12 findings (4 P1, 7 P2, 1 P3) resolved and covered by regression tests:
- **P1:** Added `lastLegalCutFrame` (`totalFrames - minShotFrames`) and proactive tail-window safety checks so shorter clips exit cleanly before entering the unrecoverable trailing window.
- **P1:** Added full-edit program audio coverage selection and explicit `GuardrailReport.warnings` whenever external master audio or camera audio does not cover the complete timeline.
- **P1:** Required a valid video track (`EditorError.missingVideoTrack`) and at least one decoded frame (`EditorError.videoDecodeFailed`) in `VisionAngleFrameAnalyzer`.
- **P1:** Hardened `LocalStoragePolicy.validateLocalURL` to fail closed whenever volume locality is `false` or `nil`.
- **P2:** Applied program audio `timeOffsetSeconds` to both audio candidate frames and audio-led cut lookups.
- **P2:** Evaluated lookahead coverage at the exact last visible frame timestamp (`totalFrames - 1`) instead of subtracting an epsilon from the rounded timeline duration (fixing 29.97 fps tail cuts).
- **P2:** Prioritized exact nickname matches and skipped empty role comparisons in `StageCamEditCLI.matchSidecarCamera`.
- **P2:** Preserved close-up face/framing/motion guardrails when no genuine wide safety camera exists.
- **P2:** Preserved arbitrary source rational frame rates (e.g., `1/10s`, `1/120s`) in FCPXML `<format>` resources independently of project rate.
- **P2:** Aligned `SoundClassificationCollector` bucket width to match the PCM window duration.
- **P2:** Replaced full-timeline lookahead scan with O(log N + K) binary-search window iteration in `firstFailureInWindow`.
- **P3:** Recorded a `SuppressedCueNote` when an opening frame-0 live cue requests an unsafe angle.
