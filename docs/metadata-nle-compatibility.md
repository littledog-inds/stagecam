# QuickTime `.mov` Stamping Engine & NLE Metadata Compatibility

This document records the empirical container spike, stamping engine architecture, safety invariants, and versioned NLE compatibility matrix for StageCam's shared QuickTime `.mov` stamping engine (`QuickTimeMovieStampingEngine.swift`, `FCPXMLTakeExporter`, and `StageCamSyncCore`).

## 1. Empirical Spike Findings (`AVMutableMovie` APFS Clone vs. `AVAssetReader` / `AVAssetWriter` Passthrough)

`AVAssetExportSession` (`AVAssetExportPresetPassthrough`) cannot author brand-new `tmcd` (SMPTE timecode) or `chap` (QuickTime playback chapter) tracks onto an existing recording. We benchmarked two zero-reencode strategies on macOS Apple Silicon (Xcode 27.3 / Swift 6.4.4, APFS volume) across all five StageCam container/codec profiles:

| Profile | Source Format | Preferred Path (`clonefile` + `AVMutableMovie`) | Fallback Path (`AVAssetReader` → `AVAssetWriter` `outputSettings: nil`) | Sample Byte Identity | Vendor Track Preservation |
| --- | --- | --- | --- | --- | --- |
| DJI H.264 `.mp4` | `avc1` + AAC | **Pass** (~2.7 ms header rewrite, `ftyp` → `qt  `, `+1.6 KB` delta) | **Pass** (compressed passthrough) | 100% identical | Preserved (`mdta` / timed metadata) |
| DJI HEVC `.mp4` | `hvc1` + AAC | **Pass** (zero re-encode, `ftyp` → `qt  `) | **Pass** (compressed passthrough) | 100% identical | Preserved |
| DJI `.LRF` Proxy | MP4 proxy stream | **Pass** (zero re-encode, outputs `.mov`) | **Pass** (compressed passthrough) | 100% identical | Preserved |
| Fragmented iPhone `.mov` | `movieFragmentInterval` `.mov` (`moof`/`mdat`) | **Pass** (~15.5 ms, preserves preferred transform & color tags) | **Pass** (compressed passthrough) | 100% identical | Preserved |
| Insta360 Flat File | Flat `.mp4` (`PRO_VID_*.mp4`) | **Pass** (zero re-encode) | **Pass** (compressed passthrough) | 100% identical | Preserved |
| Insta360 `.insv` / 360° Trailer | `.insv`, `.insp`, or EOF magic `8db42d694ccc418790edff439fe026bf` | **Explicitly Rejected** (untouched archive master) | **Explicitly Rejected** (untouched archive master) | Untouched byte-for-byte | Untouched byte-for-byte |

### Key Empirical Discoveries

1. **APFS Copy-on-Write Scaling (`clonefile` + `AVMutableMovie`):**
   - On a 54.9 MB QuickTime clip, `clonefile()` + `AVMutableMovie` + `writeHeader(to:fileType:.mov, options:.addMovieHeaderToDestination)` appended `+1,590 bytes` (`writeHeader` took `1.30 ms` warm), sharing 100% of existing `mdat` APFS blocks via copy-on-write instead of duplicating multi-gigabyte media payloads.
2. **Critical Privacy Discovery — Raw GPS Bytes in QuickTime `free` Atoms:**
   - When stripping existing GPS coordinates (`allowGPSInVideo == false` on a clip that already contained a source location atom), `AVMutableMovie.writeHeader(..., options: .addMovieHeaderToDestination)` marks the prior `moov` atom as `free` while leaving its raw ASCII bytes (e.g. `+37.331820-122.031180/`) intact on disk even though `AVURLAsset.load(.metadata)` reports 0 location items.
   - **Mitigation enforced in `QuickTimeMovieStampingEngine`:** Whenever `!allowGPSInVideo` and the source asset already contains any location metadata item, the engine automatically routes through the **`AVAssetReader` → `AVAssetWriter` (`outputSettings: nil`)** fallback path so a brand-new `moov` + `mdat` container is written with **zero raw GPS coordinate bytes** remaining anywhere on disk.
3. **QuickTime `chap` Chapter Track Format:**
   - QuickTime `tx3g` timed-text tracks (`CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData`), disabled for visual burn-in (`isEnabled = false` / `marksOutputTrackAsEnabled = false`), tagged with `extendedLanguageTag = "en"`, and linked from the primary video track via `AVAssetTrack.AssociationType.chapterList`, reliably round-trip through `AVURLAsset.loadChapterMetadataGroups(bestMatchingPreferredLanguages:)` across both `AVMutableMovie` and `AVAssetWriter` paths (including non-zero chapter start offsets for split clips).
4. **Multi-Track `AVAssetWriter` Interleaving & Audio Timescale Constraint:**
   - The Reader/Writer fallback pumps every track (`video`, `audio`, `metadata`, `tmcd`, `chap`) concurrently via `requestMediaDataWhenReady(on:)` to prevent interleave buffer stalls or dropped samples, and intentionally leaves `AVAssetWriterInput.mediaTimeScale` at its default for `.audio` inputs (AVFoundation throws `NSInvalidArgumentException` if a non-default timescale is set on an audio input).
5. **Vendor Proxy Extensions (`.LRF`, `.XRF`, `.LRV`) & Zero-Sample Fragment Markers:**
   - `AVURLAsset` rejects raw `.LRF`/`.XRF`/`.LRV` extensions with `AVFoundationErrorDomain -11828` even though they are standard MP4 containers. `QuickTimeMovieStampingEngine` transparently creates a zero-copy APFS CoW `.mp4` alias for reading/inspection and removes it on exit.
   - Fragmented QuickTime `.mov` files (`moof`/`mdat`) emit 0-sample discontinuity buffers (`CMSampleBufferGetNumSamples == 0`) at fragment boundaries during `AVAssetReader` passthrough; mandatory sample-count verification filters out 0-sample marker buffers so true compressed media sample counts match identically.

## 2. Container, Timecode Honesty, & Operational Safety Guardrails

- **Archive Master Safety:**
  - `.insv`, `.insp`, and any file carrying Insta360's 32-byte ASCII or 16-byte binary 360° EOF trailer magic (`8db42d694ccc418790edff439fe026bf`) are unconditionally rejected before opening `AVMutableMovie` or `AVAssetWriter`.
  - Raw source clips are never modified in place (`sameSourceAndDestination` is rejected); all work runs in a hidden `.stagecam-stamp-<uuid>.mov` staging file and commits atomically only after mandatory readback verification passes.
  - Existing valid native `tmcd` tracks are never overwritten or duplicated (`QuickTimeTimecodeStampOutcome.preservedExistingNative`).
  - If a container holds vendor data tracks (such as DJI Gyroflow IMU tracks) that cannot be attached cleanly on the Reader/Writer fallback path, stamping fails closed (`QuickTimeStampingError.unpreservableVendorTracks`) and leaves the raw clip untouched.
- **Timecode Honesty:**
  - `QuickTimeTimecodeStampRequest` records explicit `source` (`hardwareVerified`, `ltcVerified`, `clockSynced`, `cameraEstimated`, `sidecarFallback`) and `uncertaintyMs`.
  - When `uncertaintyMs > 50.0 ms` (configurable via `maxAllowedUncertaintyMs`) or provenance is unverified (`cameraEstimated` / `sidecarFallback`), StageCam refuses to author an embedded `tmcd` track (`deferredToSidecarOnly`) and keeps the estimate in `show-take.json` only.
  - Exact SMPTE rates supported: `23.976` (`1001/24000s` NDF), `24`, `25`, `29.97 DF` (`1001/30000s`, 2 dropped frames/non-10th min), `29.97 NDF`, `30`, `50`, `59.94 DF` (`1001/60000s`, 4 dropped frames/non-10th min), `59.94 NDF`, and `60`, plus 24-hour midnight rollover (`23:59:59:xx` → `00:00:00:00`, authoring a rollover sample at the exact midnight boundary).
- **Mandatory Readback Verification:**
  - Every stamped `.mov` is verified before commit: track count, duration within tolerance, video & audio sample counts, first/last frame sample readability (plus optional full compressed byte-identity verification), preserved video `preferredTransform` and `CMFormatDescription` color tags (primaries/transfer/YCbCr matrix), preserved vendor track count, `tmcd` frame/drop-frame readback, `chap` chapter title readback, and zero location metadata when GPS is off.
- **Serial, Non-Recording, Thermal-Paced, Crash-Resumable Queue (`QuickTimeStampingQueue` + `PendingStampIndex`):**
  - Strictly serial (peak concurrency = 1).
  - Never runs during active recording (`pauseForRecording()` cancels in-flight work cleanly).
  - Automatically pauses at `.serious` and `.critical` thermal states (`pausedForThermal`).
  - Persists every pending job atomically in `pending-stamps.json`; on crash recovery, resets `.inProgress` → `.pending` and deletes orphaned `.stagecam-stamp-*` files while keeping every raw clip untouched.

## 3. Versioned NLE Compatibility Matrix

> **Verification Honesty Note:** Automated CI/local verification covers `AVFoundation` / `CoreMedia` readback (`AVURLAsset`, `AVAssetReader`, `loadChapterMetadataGroups`) and strict `libxml2` `XMLDocument` + `XMLDTD` FCPXML v1.11 schema validation. Desktop NLE import behavior below documents the specification mapping for each NLE version; manual import sign-off on macOS desktop builds of Final Cut Pro, DaVinci Resolve, and Premiere Pro is tracked separately from automated CI.

| Metadata / Track Feature | QuickTime `.mov` Key / Track | FCPXML v1.11 Mapping | Final Cut Pro 10.8 / 11.x | DaVinci Resolve 19.x / 20.x | Adobe Premiere Pro 24.x / 25.x | Verification Status |
| --- | --- | --- | --- | --- | --- | --- |
| **SMPTE Timecode (`tmcd`)** | `AVMediaType.timecode` (`tmcd` 32-bit, `24HourMax`, `DropFrame` flag, `.timecode` association) | `<multicam tcStart tcFormat="DF\|NDF">`, `<sequence tcStart tcFormat>`, exact `frameDuration` (`1001/30000s`, `1001/24000s`, `1001/60000s`) | Native `tmcd` + FCPXML rational TC & DF/NDF | Native `tmcd` + FCPXML v1.11 import | Native `tmcd` (`23.976`, `25`, `29.97 DF`, `59.94 DF`) | Automated CoreMedia + `MediaInspector` readback verified |
| **QuickTime Playback Chapters (`chap`)** | `AVMediaType.text` (`tx3g`, `isEnabled = false`, `extendedLanguageTag = "en"`, `.chapterList` association) | `<chapter-marker>` (songs/segments) + `<marker>` (highlights) + `<keyword>` (ranged cues) | Chapters via FCPXML `<chapter-marker>` + QuickTime Player chapter menu | Timeline markers via FCPXML; `.mov` chapter list read by QuickTime / `MediaInspector` | Markers via FCPXML / QuickTime chapter import | Automated `loadChapterMetadataGroups` + `MediaInspector` verified |
| **Reel** | `com.apple.proapps.studio.reel` | `<metadata><md key="com.apple.proapps.studio.reel" value="..."/></metadata>` | Maps to Inspector → **Reel** | Maps to Clip Attributes → **Reel Name** (via FCPXML / QT metadata) | Imported via FCPXML / QT metadata sidecar | Automated QT + FCPXML XMLDTD readback verified |
| **Scene** | `com.apple.proapps.studio.scene` | `<metadata><md key="com.apple.proapps.studio.scene" value="..."/></metadata>` | Maps to Inspector → **Scene** | Maps to **Scene** metadata column | Maps to **Scene** (Dynamic Media / FCPXML) | Automated QT + FCPXML XMLDTD readback verified |
| **Shot / Take** | `com.apple.proapps.studio.shot` | `<metadata><md key="com.apple.proapps.studio.shot" value="..."/></metadata>` | Maps to Inspector → **Shot/Take** | Maps to **Shot / Take** metadata | Maps to **Shot/Take** | Automated QT + FCPXML XMLDTD readback verified |
| **Camera Angle** | `com.apple.proapps.studio.angle` | `<mc-angle name>` + `<md key="com.apple.proapps.studio.angle"/>` | Drives Multicam **Camera Angle** auto-grouping | Maps to **Camera # / Angle** in Multicam sync | Maps to angle label on XML import | Automated QT + FCPXML XMLDTD readback verified |
| **Camera Name & Human ID** | `com.apple.proapps.mio.cameraName`, `com.apple.quicktime.camera.identifier` (human-readable alias, never raw UUID) | `<md key="com.apple.proapps.mio.cameraName"/>` | Maps to Inspector → **Camera Name** | Maps to **Camera** metadata | Maps to camera label | Automated QT + FCPXML XMLDTD readback verified |
| **Real Media References & Relink** | Original filename preserved in `ClipRelinkRecord` / `TakeCameraRecord.originalFileName` | `<asset><media-rep kind="original-media" src="file://..."/></asset>` + `<asset-clip ref>` | Relinks directly to `.mov` media on disk | Relinks via `media-rep` path + Reel/TC | Relinks via path + original filename in sidecar | Automated XMLDTD + relink unit test verified |
| **GPS Privacy Gate** | `com.apple.quicktime.location.ISO6709` (strictly opt-in; stripped including raw `free` atoms when off) | **NEVER emitted in FCPXML** | Only present when triple-gated opt-in enabled | Only present when triple-gated opt-in enabled | Only present when triple-gated opt-in enabled | Automated raw-byte + AVURLAsset readback verified |
