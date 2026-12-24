import Foundation

/// Known local media file reference for an angle in `FCPXMLTakeExporter`, replacing `<gap>`-only
/// angle placeholders with real `<asset>` + `<media-rep>` + `<asset-clip>` references.
public struct FCPXMLTakeClipReference: Equatable, Hashable, Sendable {
    public var fileURL: URL
    public var originalFileName: String?
    public var durationSeconds: Double?
    public var width: Int?
    public var height: Int?
    public var hasAudio: Bool
    public var audioSampleRate: Int?
    public var audioChannels: Int?

    public init(
        fileURL: URL,
        originalFileName: String? = nil,
        durationSeconds: Double? = nil,
        width: Int? = nil,
        height: Int? = nil,
        hasAudio: Bool = true,
        audioSampleRate: Int? = 48_000,
        audioChannels: Int? = 2
    ) {
        self.fileURL = fileURL
        self.originalFileName = originalFileName
        self.durationSeconds = durationSeconds
        self.width = width
        self.height = height
        self.hasAudio = hasAudio
        self.audioSampleRate = audioSampleRate
        self.audioChannels = audioChannels
    }
}

/// Pure Final Cut Pro FCPXML v1.11 exporter carrying camera angles, firmware/model notes,
/// UTC start timestamps, color-coded typed cue markers, ranged Highlight / Slo-Mo keywords,
/// exact fractional NTSC frame rates (`1001/30000s` DF, `1001/24000s` NDF, `1001/60000s` DF),
/// ProApps Studio metadata keys, and real `<asset>` media references where clip paths are known.
public enum FCPXMLTakeExporter {
    /// Upper bound on seconds converted to integer frames (~115 days), preventing `Int` traps
    /// if malformed JSON carries absurd finite values like `1e20`.
    private static let maxExportSeconds: Double = 10_000_000

    /// Resolves the nominal integer base frame rate for a take from its recorded camera frame rates
    /// or pre-roll timecode jam record, falling back to `30` fps when unknown.
    public static func resolvedFPS(for take: ShowTakeSidecar) -> Int {
        if let camRate = take.cameras.compactMap(\.frameRate).filter({ $0.isFinite && $0 >= 1 && $0 <= 1000 }).min() {
            return max(1, Int(camRate.rounded()))
        }
        if let jamRate = take.timecodeJam?.cameras.compactMap(\.framesPerSecond).filter({ $0 >= 1 && $0 <= 1000 }).min() {
            return jamRate
        }
        return 30
    }

    /// Resolves the exact rational `QuickTimeTimecodeRate` for a take, preserving fractional NTSC
    /// rates (`23.976` -> `1001/24000s` NDF, `29.97` -> `1001/30000s` DF, `59.94` -> `1001/60000s` DF)
    /// instead of rounding `29.97` to integer `30` NDF.
    public static func resolvedFrameRate(for take: ShowTakeSidecar) -> QuickTimeTimecodeRate {
        let hasDropFrameTC = take.cameras.contains { cam in
            (cam.timecodeAtStart?.contains(";") == true) || (cam.timecodeAtStop?.contains(";") == true)
        } || (take.timecodeJam?.requestedStart.contains(";") == true)
        if let camRate = take.cameras.compactMap(\.frameRate).filter({ $0.isFinite && $0 >= 1 && $0 <= 1000 }).min() {
            return QuickTimeTimecodeRate.resolve(fps: camRate, preferDropFrame: true)
        }
        if let jamRate = take.timecodeJam?.cameras.compactMap(\.framesPerSecond).filter({ $0 >= 1 && $0 <= 1000 }).min() {
            if hasDropFrameTC && jamRate == 30 { return .fps2997DropFrame }
            if hasDropFrameTC && jamRate == 60 { return .fps5994DropFrame }
            return QuickTimeTimecodeRate.resolve(fps: Double(jamRate), preferDropFrame: hasDropFrameTC)
        }
        return hasDropFrameTC ? .fps2997DropFrame : .fps30
    }


    public static func render(
        _ take: ShowTakeSidecar,
        frameRate: QuickTimeTimecodeRate? = nil,
        clipMediaByCameraID: [UUID: FCPXMLTakeClipReference] = [:],
        includeStudioMetadata: Bool = true
    ) -> String {
        let resolvedRate = frameRate ?? resolvedFrameRate(for: take)
        return renderInternal(
            take,
            exactRate: resolvedRate,
            legacyIntegerFPS: nil,
            clipMediaByCameraID: clipMediaByCameraID,
            includeStudioMetadata: includeStudioMetadata
        )
    }

    /// Backwards-compatible integer-FPS renderer preserving exact legacy output for integer-FPS callers.
    public static func render(_ take: ShowTakeSidecar, fps: Int) -> String {
        let safeFPS = min(max(1, fps), 1000)
        return renderInternal(
            take,
            exactRate: nil,
            legacyIntegerFPS: safeFPS,
            clipMediaByCameraID: [:],
            includeStudioMetadata: false
        )
    }

    private static func renderInternal(
        _ take: ShowTakeSidecar,
        exactRate: QuickTimeTimecodeRate?,
        legacyIntegerFPS: Int?,
        clipMediaByCameraID: [UUID: FCPXMLTakeClipReference],
        includeStudioMetadata: Bool
    ) -> String {
        let frameValue: Int64 = exactRate?.frameDurationValue ?? 1
        let frameTimescale: Int32 = exactRate?.frameDurationTimescale ?? Int32(legacyIntegerFPS ?? 30)
        let exactFPS: Double = exactRate?.exactFramesPerSecond ?? Double(legacyIntegerFPS ?? 30)
        let nominalFPS: Int = exactRate?.nominalFramesPerSecond ?? (legacyIntegerFPS ?? 30)
        let frameDuration: String = exactRate?.fcpxmlFrameDuration ?? "1/\(legacyIntegerFPS ?? 30)s"
        let tcFormat: String = exactRate?.fcpxmlTCFormat ?? "NDF"
        let formatSuffix: String = exactRate?.fcpxmlFormatRateSuffix ?? "\(legacyIntegerFPS ?? 30)"

        let oneFrameSec = 1.0 / exactFPS
        let maxMarkerEnd = take.markers.map { marker -> Double in
            let safeElapsed = clampSeconds(marker.elapsedSeconds)
            let pointEnd = safeElapsed + oneFrameSec
            if take.stoppedAtUTC == nil, let rangeEnd = marker.rangeEndOffsetSeconds {
                return max(pointEnd, clampSeconds(rangeEnd))
            }
            if let rangeStart = marker.rangeStartOffsetSeconds {
                return max(pointEnd, clampSeconds(rangeStart) + oneFrameSec)
            }
            return pointEnd
        }.max() ?? 0
        let maxDirectorCueEnd = (take.directorCues ?? []).map {
            clampSeconds($0.elapsedSeconds) + oneFrameSec
        }.max() ?? 0
        let safeTakeDuration = take.durationSeconds.map(clampSeconds)
        let spanSec = clampSeconds(max(safeTakeDuration ?? 0, max(maxMarkerEnd, maxDirectorCueEnd)))
        let durationSec = max(1, Int(spanSec.rounded(.up)))
        let totalFrames: Int
        if let exactRate {
            totalFrames = max(1, Int((Double(durationSec) * exactRate.exactFramesPerSecond).rounded()))
        } else {
            totalFrames = durationSec * nominalFPS
        }
        let recordedFrameLimit: Int
        if let actualDuration = safeTakeDuration {
            let flooredFrames = Int(((actualDuration * exactFPS) + 1e-9).rounded(.down))
            recordedFrameLimit = min(totalFrames, max(1, flooredFrames))
        } else {
            recordedFrameLimit = totalFrames
        }

        // Resolve per-camera clip media references from explicit map or `TakeCameraRecord.clipFileURL`.
        var mergedClips = clipMediaByCameraID
        for cam in take.cameras where mergedClips[cam.cameraID] == nil {
            if let url = cam.clipFileURL {
                mergedClips[cam.cameraID] = FCPXMLTakeClipReference(
                    fileURL: url,
                    originalFileName: cam.originalFileName,
                    durationSeconds: safeTakeDuration
                )
            }
        }

        // When logged live-switcher / director cuts and camera angles exist — OR when known clip
        // media files are supplied for camera angles — export an editable Final Cut Pro v1.11
        // multicam timeline with real `<asset>` media references and ProApps Studio metadata.
        let hasDirectorCues = (take.directorCues?.isEmpty == false)
        if !take.cameras.isEmpty && (hasDirectorCues || !mergedClips.isEmpty) {
            return renderMulticamTimeline(
                take: take,
                directorCues: take.directorCues ?? [],
                frameValue: frameValue,
                frameTimescale: frameTimescale,
                exactFPS: exactFPS,
                frameDuration: frameDuration,
                tcFormat: tcFormat,
                formatSuffix: formatSuffix,
                totalFrames: totalFrames,
                recordedFrameLimit: recordedFrameLimit,
                clipMediaByCameraID: mergedClips,
                includeStudioMetadata: includeStudioMetadata
            )
        }

        return renderGapTimeline(
            take: take,
            frameValue: frameValue,
            frameTimescale: frameTimescale,
            exactFPS: exactFPS,
            frameDuration: frameDuration,
            tcFormat: tcFormat,
            formatSuffix: formatSuffix,
            totalFrames: totalFrames,
            recordedFrameLimit: recordedFrameLimit,
            includeStudioMetadata: includeStudioMetadata
        )
    }

    internal static func formatRationalTime(
        frames: Int,
        frameValue: Int64,
        frameTimescale: Int32,
        zeroAsZeroS: Bool = false
    ) -> String {
        if zeroAsZeroS && frames == 0 {
            return "0s"
        }
        let num = Int64(frames) * frameValue
        return "\(num)/\(frameTimescale)s"
    }

    internal static func appendStudioMetadataXML(
        _ studio: QuickTimeStudioMetadata,
        indent: String,
        to lines: inout [String]
    ) {
        let entries = studio.fcpxmlMetadataEntries
        guard !entries.isEmpty else { return }
        lines.append("\(indent)<metadata>")
        for entry in entries {
            lines.append(#"\#(indent)  <md key="\#(xmlEscape(entry.key))" value="\#(xmlEscape(entry.value))"/>"#)
        }
        lines.append("\(indent)</metadata>")
    }


    private static func renderGapTimeline(
        take: ShowTakeSidecar,
        frameValue: Int64,
        frameTimescale: Int32,
        exactFPS: Double,
        frameDuration: String,
        tcFormat: String,
        formatSuffix: String,
        totalFrames: Int,
        recordedFrameLimit: Int,
        includeStudioMetadata: Bool
    ) -> String {
        let totalDurationStr = formatRationalTime(frames: totalFrames, frameValue: frameValue, frameTimescale: frameTimescale)
        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<!DOCTYPE fcpxml>"#,
            #"<fcpxml version="1.11">"#,
            "  <resources>",
            #"    <format id="r1" name="FFVideoFormat1080p\#(formatSuffix)" frameDuration="\#(frameDuration)" width="1920" height="1080"/>"#,
            "  </resources>",
            "  <library>",
            #"    <event name="\#(xmlEscape(take.displayTitle))">"#,
            #"      <project name="\#(xmlEscape(take.displayTitle)) — \#(ShowTakeISO8601Codec.formatWholeSeconds(take.startedAtUTC))">"#,
            #"        <sequence format="r1" duration="\#(totalDurationStr)" tcStart="0s" tcFormat="\#(tcFormat)">"#,
            "          <spine>",
            #"            <gap name="Show Take Spine" offset="0s" duration="\#(totalDurationStr)" start="0s">"#,
        ]

        // Emit live tapped cue markers as FCPXML markers / chapter-markers on the take spine.
        let resolvedRanges: [ResolvedFCPXMLRange?] = take.markers.map { marker in
            resolvedFCPXMLRange(for: marker, exactFPS: exactFPS, maxEndFrame: recordedFrameLimit)
        }
        for (marker, resolvedRange) in zip(take.markers, resolvedRanges) {
            let safeElapsed = clampSeconds(marker.elapsedSeconds)
            let startFrame = min(
                max(0, Int((safeElapsed * exactFPS).rounded())),
                max(0, recordedFrameLimit - 1)
            )
            let startTimeStr = formatRationalTime(frames: startFrame, frameValue: frameValue, frameTimescale: frameTimescale)
            let markerValue = fcpxmlMarkerValue(for: marker)
            let noteText = fcpxmlMarkerNote(for: marker, resolvedRange: resolvedRange)
            let noteAttr = noteText.map { #" note="\#(xmlEscape($0))""# } ?? ""
            switch marker.effectiveCueType {
            case .segment:
                lines.append(
                    #"              <chapter-marker start="\#(startTimeStr)" duration="\#(frameDuration)" value="\#(xmlEscape(markerValue))" posterOffset="0s"\#(noteAttr)/>"#
                )
            case .badTake:
                lines.append(
                    #"              <marker start="\#(startTimeStr)" duration="\#(frameDuration)" value="\#(xmlEscape(markerValue))" completed="0"\#(noteAttr)/>"#
                )
            case .mark, .highlight, .sloMo:
                lines.append(
                    #"              <marker start="\#(startTimeStr)" duration="\#(frameDuration)" value="\#(xmlEscape(markerValue))"\#(noteAttr)/>"#
                )
            }
        }

        // Emit ranged typed cues (Highlight, Slo-Mo, or any marker carrying range offsets) as
        // FCPXML `<keyword>` ranges clamped strictly to actual stopped take duration (or active
        // spine end) with `duration >= 1/fps`.
        for (marker, resolvedRange) in zip(take.markers, resolvedRanges) {
            guard let resolvedRange else { continue }
            let kwStartStr = formatRationalTime(frames: resolvedRange.startFrame, frameValue: frameValue, frameTimescale: frameTimescale)
            let kwDurStr = formatRationalTime(frames: resolvedRange.durationFrames, frameValue: frameValue, frameTimescale: frameTimescale)
            let keywordValue = marker.effectiveCueType.fcpxmlKeywordValue
            let keywordNote = fcpxmlKeywordNote(for: marker, keywordValue: keywordValue)
            let noteAttr = keywordNote.map { #" note="\#(xmlEscape($0))""# } ?? ""
            lines.append(
                #"              <keyword start="\#(kwStartStr)" duration="\#(kwDurStr)" value="\#(xmlEscape(keywordValue))"\#(noteAttr)/>"#
            )
        }

        // Emit live director switching cues as FCPXML markers on the take spine.
        for cue in take.directorCues ?? [] {
            let safeElapsed = clampSeconds(cue.elapsedSeconds)
            let startFrame = min(
                max(0, Int((safeElapsed * exactFPS).rounded())),
                max(0, totalFrames - 1)
            )
            let cueStartStr = formatRationalTime(frames: startFrame, frameValue: frameValue, frameTimescale: frameTimescale)
            let noteText = cue.fcpxmlMarkerNote
            let noteAttr = noteText.isEmpty ? "" : #" note="\#(xmlEscape(noteText))""#
            lines.append(
                #"              <marker start="\#(cueStartStr)" duration="\#(frameDuration)" value="\#(xmlEscape(cue.fcpxmlMarkerValue))"\#(noteAttr)/>"#
            )
        }

        // Emit per-camera angle metadata as connected metadata markers / notes.
        // GPS coordinates stay strictly in show-take.json and track.gpx (never embedded in FCPXML).
        for (idx, cam) in take.cameras.enumerated() {
            var parts = [cam.angleDisplayName, cam.modelName]
            if let fw = cam.firmwareVersion { parts.append("FW \(fw)") }
            if let tc = cam.timecodeAtStart { parts.append("TC \(tc)") }
            if let jamCam = take.timecodeJam?.record(for: cam.cameraID), let offset = jamCam.offsetFrames {
                let sign = offset >= 0 ? "+" : ""
                parts.append("TC Offset \(sign)\(offset)f")
            }
            if let driftCam = take.timecodeDrift?.record(for: cam.cameraID) {
                parts.append(
                    String(
                        format: "TC Drift %+.2ff",
                        locale: Locale(identifier: "en_US_POSIX"),
                        driftCam.driftFrames
                    )
                )
            }
            lines.append(
                #"              <keyword start="0s" duration="\#(totalDurationStr)" value="\#(xmlEscape("Angle \(idx + 1): \(cam.angleDisplayName)"))" note="\#(xmlEscape(parts.joined(separator: " | ")))"/>"#
            )
        }

        if includeStudioMetadata {
            let studio = QuickTimeStudioMetadata.build(take: take, camera: take.cameras.first)
            appendStudioMetadataXML(studio, indent: "              ", to: &lines)
        }

        lines.append("            </gap>")
        lines.append("          </spine>")
        lines.append("        </sequence>")
        lines.append("      </project>")
        lines.append("    </event>")
        lines.append("  </library>")
        lines.append("</fcpxml>")
        return lines.joined(separator: "\n") + "\n"
    }

    internal static func deterministicUID(seed: String) -> String {
        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        for byte in seed.utf8 {
            h1 ^= UInt64(byte)
            h1 &*= 0x100000001b3
            h2 ^= UInt64(byte) &+ 0x9e3779b97f4a7c15
            h2 &*= 0x100000001b3
        }
        return String(format: "%016llX%016llX", h1, h2)
    }

    internal static func fcpxmlMarkerValue(for marker: ShowCueMarker) -> String {
        guard let cueType = marker.cueType, cueType != .mark else {
            return marker.label
        }
        let prefix = cueType.defaultLabelPrefix
        let trimmed = marker.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix(prefix.lowercased()) {
            return trimmed
        }
        return "\(prefix): \(trimmed)"
    }

    internal struct ResolvedFCPXMLRange {
        let startFrame: Int
        let durationFrames: Int
        let startSeconds: Double
        let endSeconds: Double
    }

    internal static func clampSeconds(_ seconds: Double) -> Double {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return min(seconds, maxExportSeconds)
    }

    /// Computes frame-accurate `<keyword>` bounds clamped strictly within `[0, maxEndFrame]`
    /// (avoiding overshoot caused by rounding `totalFrames` up to a whole second or overflowing `Int`).
    internal static func resolvedFCPXMLRange(
        for marker: ShowCueMarker,
        exactFPS: Double,
        maxEndFrame: Int
    ) -> ResolvedFCPXMLRange? {
        guard let rangeStart = marker.rangeStartOffsetSeconds,
              let rangeEnd = marker.rangeEndOffsetSeconds
        else { return nil }
        let safeMaxEnd = max(1, maxEndFrame)
        let maxEndSeconds = Double(safeMaxEnd) / exactFPS
        let boundedStartSec = min(clampSeconds(rangeStart), maxEndSeconds)
        let boundedEndSec = min(clampSeconds(rangeEnd), maxEndSeconds)
        let rawStartFrame = max(0, Int((boundedStartSec * exactFPS).rounded()))
        let rawEndFrame = max(rawStartFrame + 1, Int((boundedEndSec * exactFPS).rounded()))
        let clampedStart = min(rawStartFrame, max(0, safeMaxEnd - 1))
        let clampedEnd = min(max(clampedStart + 1, rawEndFrame), safeMaxEnd)
        let durationFrames = max(1, clampedEnd - clampedStart)
        return ResolvedFCPXMLRange(
            startFrame: clampedStart,
            durationFrames: durationFrames,
            startSeconds: Double(clampedStart) / exactFPS,
            endSeconds: Double(clampedEnd) / exactFPS
        )
    }

    internal static func fcpxmlMarkerNote(
        for marker: ShowCueMarker,
        resolvedRange: ResolvedFCPXMLRange?
    ) -> String? {
        let trimmedNote = marker.note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNote = trimmedNote.map { !$0.isEmpty } ?? false
        if let resolvedRange {
            let startClock = formatClock(resolvedRange.startSeconds)
            let endClock = formatClock(resolvedRange.endSeconds)
            let rangeInfo = "Window \(startClock)–\(endClock)"
            if let note = trimmedNote, hasNote {
                return "\(rangeInfo) | \(note)"
            }
            return rangeInfo
        }
        return hasNote ? trimmedNote : nil
    }

    private static func formatClock(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let mins = clamped / 60
        let secs = clamped % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    internal static func fcpxmlKeywordNote(for marker: ShowCueMarker, keywordValue: String) -> String? {
        var parts: [String] = []
        let trimmedLabel = marker.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLabel.isEmpty && trimmedLabel.caseInsensitiveCompare(keywordValue) != .orderedSame {
            parts.append(trimmedLabel)
        }
        if let note = marker.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            parts.append(note)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " | ")
    }
}

