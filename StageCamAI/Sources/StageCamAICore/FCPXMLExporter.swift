import Foundation

/// Pure Final Cut Pro FCPXML v1.11 non-destructive multicam edit exporter.
/// Preserves each source clip's real dimensions, frame rate, duration, and audio track attributes,
/// exports supplied external master audio as the continuous program audio angle, never embeds GPS,
/// and validates every emitted document with Foundation `XMLDocument`.
public enum FCPXMLEditExporter {
    private struct SourceFrameRate: Hashable {
        var numerator: Int
        var timescale: Int
        var standardPreset: RationalFrameRate?

        init(standard: RationalFrameRate) {
            self.numerator = standard.frameDurationNumerator
            self.timescale = standard.timescale
            self.standardPreset = standard
        }

        init(fps: Double) {
            if let exact = RationalFrameRate.exact(for: fps) {
                self.numerator = exact.frameDurationNumerator
                self.timescale = exact.timescale
                self.standardPreset = exact
                return
            }
            let safeFPS = (fps.isFinite && fps > 0) ? fps : 30.0
            let roundedInt = safeFPS.rounded()
            if abs(safeFPS - roundedInt) < 1e-3, roundedInt >= 1 {
                self.numerator = 1
                self.timescale = Int(roundedInt)
            } else {
                let scaled = max(1, Int((safeFPS * 1000.0).rounded()))
                let g = Self.gcd(1000, scaled)
                self.numerator = 1000 / g
                self.timescale = scaled / g
            }
            self.standardPreset = nil
        }

        var frameDurationString: String {
            "\(numerator)/\(timescale)s"
        }

        var framesPerSecond: Double {
            Double(timescale) / Double(numerator)
        }

        func ceilingFrames(forSeconds seconds: Double) -> Int {
            guard seconds.isFinite, seconds > 0 else { return 0 }
            let raw = seconds * framesPerSecond
            let nearest = raw.rounded()
            if abs(raw - nearest) < 1e-9 {
                return Int(nearest)
            }
            return Int(ceil(raw))
        }

        func formatRationalTime(frames: Int) -> String {
            let clamped = max(0, frames)
            if clamped == 0 { return "0s" }
            return "\(clamped * numerator)/\(timescale)s"
        }

        func fcpxmlFormatName(width: Int, height: Int) -> String {
            if let standardPreset {
                return standardPreset.fcpxmlFormatName(width: width, height: height)
            }
            return "FFVideoFormatRateUndefined"
        }

        private static func gcd(_ a: Int, _ b: Int) -> Int {
            var x = abs(a)
            var y = abs(b)
            while y != 0 {
                let r = x % y
                x = y
                y = r
            }
            return max(1, x)
        }
    }

    private struct FormatKey: Hashable {
        var width: Int
        var height: Int
        var rate: SourceFrameRate
    }

    /// Renders an `EditTimeline` to a valid FCPXML v1.11 document string.
    public static func render(_ timeline: EditTimeline) throws -> String {
        guard !timeline.angles.isEmpty else {
            throw EditorError.noAngles
        }
        for angle in timeline.angles {
            try angle.validateLocalURL()
        }
        if let masterAudio = timeline.masterAudio {
            try masterAudio.validateLocalURL()
        }

        let fps = timeline.frameRate
        let primaryWidth = timeline.angles.map(\.width).max() ?? 1920
        let primaryHeight = timeline.angles.map(\.height).max() ?? 1080
        let projectFormatKey = FormatKey(width: primaryWidth, height: primaryHeight, rate: SourceFrameRate(standard: fps))

        // Build deduplicated <format> resources: r1 is always the project sequence format; additional source formats get rF2, rF3...
        var formatRefByKey: [FormatKey: String] = [projectFormatKey: "r1"]
        var orderedFormats: [(id: String, key: FormatKey)] = [("r1", projectFormatKey)]
        var nextFormatIndex = 2
        for angle in timeline.angles {
            let angleRate = SourceFrameRate(fps: angle.frameRate)
            let key = FormatKey(width: angle.width, height: angle.height, rate: angleRate)
            if formatRefByKey[key] == nil {
                let ref = "rF\(nextFormatIndex)"
                nextFormatIndex += 1
                formatRefByKey[key] = ref
                orderedFormats.append((ref, key))
            }
        }

        let totalDurationStr = fps.formatRationalTime(frames: timeline.totalFrames)
        let frameDurationStr = fps.fcpxmlFrameDuration

        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<!DOCTYPE fcpxml>"#,
            #"<fcpxml version="1.11">"#,
            "  <resources>",
        ]

        for entry in orderedFormats {
            let formatName = entry.key.rate.fcpxmlFormatName(width: entry.key.width, height: entry.key.height)
            lines.append(
                #"    <format id="\#(entry.id)" name="\#(xmlEscape(formatName))" frameDuration="\#(entry.key.rate.frameDurationString)" width="\#(entry.key.width)" height="\#(entry.key.height)"/>"#
            )
        }

        // Emit one original-media asset resource per camera angle, preserving each clip's actual duration, FPS, and audio presence.
        var nextResourceNumber = 2
        var assetRefByAngleID: [String: String] = [:]
        var formatRefByAngleID: [String: String] = [:]
        var actualDurationFramesByAngleID: [String: Int] = [:]

        for angle in timeline.angles {
            let ref = "r\(nextResourceNumber)"
            nextResourceNumber += 1
            assetRefByAngleID[angle.id] = ref

            let angleRate = SourceFrameRate(fps: angle.frameRate)
            let formatRef = formatRefByKey[FormatKey(width: angle.width, height: angle.height, rate: angleRate)] ?? "r1"
            formatRefByAngleID[angle.id] = formatRef

            let actualSeconds = angle.durationSeconds ?? timeline.totalDurationSeconds
            let angleDurationFrames = max(1, angleRate.ceilingFrames(forSeconds: actualSeconds))
            actualDurationFramesByAngleID[angle.id] = max(1, fps.ceilingFrames(forSeconds: actualSeconds))
            let angleDurationStr = angleRate.formatRationalTime(frames: angleDurationFrames)
            let srcURL = angle.mediaURL.standardizedFileURL.absoluteString

            let audioAttrs: String
            if angle.hasAudio {
                audioAttrs = #" hasAudio="1" audioSources="1" audioChannels="\#(angle.audioChannels)" audioRate="\#(angle.audioSampleRate)""#
            } else {
                audioAttrs = ""
            }

            lines.append(
                #"    <asset id="\#(ref)" name="\#(xmlEscape(angle.displayName))" start="0s" duration="\#(angleDurationStr)" hasVideo="1" format="\#(formatRef)"\#(audioAttrs)>"#
            )
            lines.append(
                #"      <media-rep kind="original-media" src="\#(xmlEscape(srcURL))"/>"#
            )
            lines.append("    </asset>")
        }

        // Emit dedicated external master audio asset resource if supplied.
        var masterAudioAssetRef: String?
        if let masterAudio = timeline.masterAudio {
            let ref = "r\(nextResourceNumber)"
            nextResourceNumber += 1
            masterAudioAssetRef = ref
            let audioDurationSeconds = masterAudio.durationSeconds ?? timeline.totalDurationSeconds
            let audioDurationFrames = max(1, fps.ceilingFrames(forSeconds: audioDurationSeconds))
            let audioDurationStr = fps.formatRationalTime(frames: audioDurationFrames)
            let srcURL = masterAudio.mediaURL.standardizedFileURL.absoluteString
            lines.append(
                #"    <asset id="\#(ref)" name="\#(xmlEscape(masterAudio.displayName))" start="0s" duration="\#(audioDurationStr)" hasAudio="1" audioSources="1" audioChannels="\#(masterAudio.audioChannels)" audioRate="\#(masterAudio.audioSampleRate)">"#
            )
            lines.append(
                #"      <media-rep kind="original-media" src="\#(xmlEscape(srcURL))"/>"#
            )
            lines.append("    </asset>")
        }

        // Emit non-destructive multicam container holding every original camera angle (and external master audio angle).
        let multicamRef = "r\(nextResourceNumber)"
        lines.append(
            #"    <media id="\#(multicamRef)" name="\#(xmlEscape(timeline.showTitle)) — Multicam">"#
        )
        lines.append(
            #"      <multicam format="r1" tcStart="0s" tcFormat="\#(fps.fcpxmlTimecodeFormat)">"#
        )

        for angle in timeline.angles {
            let assetRef = assetRefByAngleID[angle.id] ?? "r2"
            let formatRef = formatRefByAngleID[angle.id] ?? "r1"
            let clipFrames = actualDurationFramesByAngleID[angle.id] ?? timeline.totalFrames
            let (clipOffsetStr, clipStartStr, clipDurationStr) = multicamClipTiming(
                timeOffsetSeconds: angle.timeOffsetSeconds,
                clipDurationFrames: clipFrames,
                fps: fps
            )
            lines.append(
                #"        <mc-angle name="\#(xmlEscape(angle.displayName))" angleID="\#(xmlEscape(angle.id))">"#
            )
            lines.append(
                #"          <asset-clip ref="\#(assetRef)" offset="\#(clipOffsetStr)" name="\#(xmlEscape(angle.displayName))" start="\#(clipStartStr)" duration="\#(clipDurationStr)" format="\#(formatRef)"/>"#
            )
            lines.append("        </mc-angle>")
        }

        if let masterAudio = timeline.masterAudio, let audioRef = masterAudioAssetRef {
            let audioSeconds = masterAudio.durationSeconds ?? timeline.totalDurationSeconds
            let audioFrames = max(1, fps.ceilingFrames(forSeconds: audioSeconds))
            let (audioOffsetStr, audioStartStr, audioDurationStr) = multicamClipTiming(
                timeOffsetSeconds: masterAudio.timeOffsetSeconds,
                clipDurationFrames: audioFrames,
                fps: fps
            )
            lines.append(
                #"        <mc-angle name="\#(xmlEscape(masterAudio.displayName))" angleID="\#(xmlEscape(masterAudio.id))">"#
            )
            lines.append(
                #"          <asset-clip ref="\#(audioRef)" offset="\#(audioOffsetStr)" name="\#(xmlEscape(masterAudio.displayName))" start="\#(audioStartStr)" duration="\#(audioDurationStr)"/>"#
            )
            lines.append("        </mc-angle>")
        }

        lines.append("      </multicam>")
        lines.append("    </media>")
        lines.append("  </resources>")

        // Group suppression notes safely by cue ID so duplicate IDs can never trap at runtime.
        let suppressedNotesByCueID = Dictionary(grouping: timeline.suppressedCues, by: \.cueID)

        let sequenceAudioRate: String
        let sequenceAudioLayout: String
        if let masterAudio = timeline.masterAudio {
            sequenceAudioRate = formatSequenceAudioRate(masterAudio.audioSampleRate)
            sequenceAudioLayout = masterAudio.audioChannels == 1 ? "mono" : "stereo"
        } else if let audioAngleID = timeline.programAudioAngleID,
                  let audioAngle = timeline.angles.first(where: { $0.id == audioAngleID })
        {
            sequenceAudioRate = formatSequenceAudioRate(audioAngle.audioSampleRate)
            sequenceAudioLayout = audioAngle.audioChannels == 1 ? "mono" : "stereo"
        } else {
            sequenceAudioRate = "48k"
            sequenceAudioLayout = "stereo"
        }

        lines.append("  <library>")
        lines.append(#"    <event name="\#(xmlEscape(timeline.showTitle))">"#)
        lines.append(#"      <project name="\#(xmlEscape(timeline.showTitle)) — Local AI Cut">"#)
        lines.append(
            #"        <sequence format="r1" duration="\#(totalDurationStr)" tcStart="0s" tcFormat="\#(fps.fcpxmlTimecodeFormat)" audioLayout="\#(sequenceAudioLayout)" audioRate="\#(sequenceAudioRate)">"#
        )
        lines.append("          <spine>")

        for (index, decision) in timeline.decisions.enumerated() {
            let offsetStr = fps.formatRationalTime(frames: decision.startFrame)
            let durationStr = fps.formatRationalTime(frames: decision.durationFrames)
            lines.append(
                #"            <mc-clip ref="\#(multicamRef)" offset="\#(offsetStr)" name="\#(xmlEscape(decision.angleName))" start="\#(offsetStr)" duration="\#(durationStr)">"#
            )
            lines.append(
                #"              <note>\#(xmlEscape(decision.rationale))</note>"#
            )
            lines.append(
                #"              <mc-source angleID="\#(xmlEscape(decision.angleID))" srcEnable="video"/>"#
            )
            if let programAudioID = timeline.programAudioAngleID {
                lines.append(
                    #"              <mc-source angleID="\#(xmlEscape(programAudioID))" srcEnable="audio"/>"#
                )
            }

            let markerValue = "Cut \(index + 1): \(decision.reason.summaryText) -> \(decision.angleName)"
            let markerNote = "\(decision.rationale) [confidence: \(String(format: "%.2f", decision.confidence))]"
            lines.append(
                #"              <marker start="\#(offsetStr)" duration="\#(frameDurationStr)" value="\#(xmlEscape(markerValue))" note="\#(xmlEscape(markerNote))"/>"#
            )

            let isLastDecision = (index == timeline.decisions.count - 1)
            for cue in timeline.cueMarkers {
                let cueFrame = min(timeline.totalFrames - 1, max(0, fps.frameIndex(forSeconds: cue.elapsedSeconds)))
                let inSpan = isLastDecision
                    ? (cueFrame >= decision.startFrame && cueFrame <= decision.endFrame)
                    : (cueFrame >= decision.startFrame && cueFrame < decision.endFrame)
                guard inSpan else { continue }
                let cueStartStr = fps.formatRationalTime(frames: cueFrame)
                var noteParts: [String] = []
                if let note = cue.note, !note.isEmpty {
                    noteParts.append(note)
                }
                if let suppressedList = suppressedNotesByCueID[cue.id] {
                    for item in suppressedList {
                        noteParts.append(item.reason)
                    }
                }
                let cueNoteAttr = noteParts.isEmpty
                    ? ""
                    : #" note="\#(xmlEscape(noteParts.joined(separator: " | ")))""#
                if cue.isSegment {
                    lines.append(
                        #"              <chapter-marker start="\#(cueStartStr)" duration="\#(frameDurationStr)" value="\#(xmlEscape("Cue: \(cue.label)"))" posterOffset="0s"\#(cueNoteAttr)/>"#
                    )
                } else {
                    let completedAttr = cue.isBadTake ? #" completed="0""# : ""
                    lines.append(
                        #"              <marker start="\#(cueStartStr)" duration="\#(frameDurationStr)" value="\#(xmlEscape("Cue: \(cue.label)"))"\#(completedAttr)\#(cueNoteAttr)/>"#
                    )
                }
            }

            // Preserve ranged typed cues (Highlight, Slo-Mo) as FCPXML `<keyword>` ranges clipped
            // cleanly to each `<mc-clip>` span so ranges crossing camera cuts remain intact.
            for cue in timeline.cueMarkers {
                guard let rawStartSec = cue.rangeStartOffsetSeconds,
                      let rawEndSec = cue.rangeEndOffsetSeconds
                else { continue }
                let maxTimelineSec = fps.seconds(forFrames: timeline.totalFrames)
                let boundedStartSec = min(max(0, rawStartSec.isFinite ? rawStartSec : 0), maxTimelineSec)
                let boundedEndSec = min(max(boundedStartSec, rawEndSec.isFinite ? rawEndSec : boundedStartSec), maxTimelineSec)
                let rangeStartFrame = min(
                    max(0, fps.frameIndex(forSeconds: boundedStartSec)),
                    max(0, timeline.totalFrames - 1)
                )
                let rangeEndFrame = min(
                    max(rangeStartFrame + 1, fps.frameIndex(forSeconds: boundedEndSec)),
                    timeline.totalFrames
                )
                let clippedStart = max(rangeStartFrame, decision.startFrame)
                let clippedEnd = min(rangeEndFrame, decision.endFrame)
                guard clippedEnd > clippedStart else { continue }
                let kwStartStr = fps.formatRationalTime(frames: clippedStart)
                let kwDurationStr = fps.formatRationalTime(frames: clippedEnd - clippedStart)
                var kwNoteParts: [String] = []
                let trimmedLabel = cue.label.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedLabel.isEmpty && trimmedLabel.caseInsensitiveCompare(cue.fcpxmlKeywordValue) != .orderedSame {
                    kwNoteParts.append(trimmedLabel)
                }
                if let note = cue.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    kwNoteParts.append(note)
                }
                let kwNoteAttr = kwNoteParts.isEmpty
                    ? ""
                    : #" note="\#(xmlEscape(kwNoteParts.joined(separator: " | ")))""#
                lines.append(
                    #"              <keyword start="\#(kwStartStr)" duration="\#(kwDurationStr)" value="\#(xmlEscape(cue.fcpxmlKeywordValue))"\#(kwNoteAttr)/>"#
                )
            }

            lines.append("            </mc-clip>")
        }

        lines.append("          </spine>")
        lines.append("        </sequence>")
        lines.append("      </project>")
        lines.append("    </event>")
        lines.append("  </library>")
        lines.append("</fcpxml>")

        let xml = lines.joined(separator: "\n") + "\n"
        _ = try validateXML(xml)
        return xml
    }

    /// Parses and validates an FCPXML string with macOS Foundation's `XMLDocument`.
    @discardableResult
    public static func validateXML(_ xml: String) throws -> XMLDocument {
        let doc: XMLDocument
        do {
            doc = try XMLDocument(xmlString: xml, options: [.nodePreserveAll])
        } catch {
            throw EditorError.invalidFCPXML(error.localizedDescription)
        }
        guard let root = doc.rootElement(), root.name == "fcpxml" else {
            throw EditorError.invalidFCPXML("Root element must be <fcpxml>.")
        }
        guard root.attribute(forName: "version")?.stringValue == "1.11" else {
            throw EditorError.invalidFCPXML("Expected <fcpxml version=\"1.11\">.")
        }
        return doc
    }

    private static func multicamClipTiming(
        timeOffsetSeconds: Double,
        clipDurationFrames: Int,
        fps: RationalFrameRate
    ) -> (offset: String, start: String, duration: String) {
        if timeOffsetSeconds >= 0 {
            let offsetFrames = fps.frameIndex(forSeconds: timeOffsetSeconds)
            return (
                fps.formatRationalTime(frames: offsetFrames),
                "0s",
                fps.formatRationalTime(frames: max(1, clipDurationFrames))
            )
        } else {
            // Negative offset: source clip rolled earlier than timeline 0, so trim the leading frames at start.
            let trimFrames = min(max(0, clipDurationFrames - 1), fps.frameIndex(forSeconds: abs(timeOffsetSeconds)))
            let visibleFrames = max(1, clipDurationFrames - trimFrames)
            return (
                "0s",
                fps.formatRationalTime(frames: trimFrames),
                fps.formatRationalTime(frames: visibleFrames)
            )
        }
    }

    private static func formatSequenceAudioRate(_ sampleRateHz: Int) -> String {
        switch sampleRateHz {
        case 32_000: "32k"
        case 44_100: "44.1k"
        case 48_000: "48k"
        case 88_200: "88.2k"
        case 96_000: "96k"
        case 176_400: "176.4k"
        case 192_000: "192k"
        default: "48k"
        }
    }
}

private func xmlEscape(_ raw: String) -> String {
    raw
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&apos;")
}
