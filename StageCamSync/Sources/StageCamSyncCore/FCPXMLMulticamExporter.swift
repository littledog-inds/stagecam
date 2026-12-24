import Foundation

/// Validation issues found when verifying an exported FCPXML v1.11 document.
public struct FCPXMLValidationIssue: Equatable, Sendable, CustomStringConvertible {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "[\(code)] \(message)" }
}

public enum FCPXMLValidationError: Error, LocalizedError, Equatable, Sendable {
    case invalidXML(String)
    case dtdValidationFailed(String)
    case schemaViolations([FCPXMLValidationIssue])

    public var errorDescription: String? {
        switch self {
        case .invalidXML(let detail):
            "FCPXML is not well-formed XML: \(detail)"
        case .dtdValidationFailed(let detail):
            "FCPXML DTD validation failed: \(detail)"
        case .schemaViolations(let issues):
            "FCPXML v1.11 validation failed (\(issues.count) issue(s)): "
                + issues.map(\.description).joined(separator: "; ")
        }
    }
}

/// Deterministic Final Cut Pro FCPXML v1.11 multicam clip and synchronized timeline exporter.
///
/// Hard privacy rule: GPS coordinates are NEVER written into FCPXML output.
public enum FCPXMLMulticamExporter {
    public struct RenderOptions: Equatable, Sendable {
        public var eventName: String?
        public var projectName: String?
        public var defaultWidth: Int
        public var defaultHeight: Int
        public var includeSyncMetadataNotes: Bool

        public init(
            eventName: String? = nil,
            projectName: String? = nil,
            defaultWidth: Int = 1920,
            defaultHeight: Int = 1080,
            includeSyncMetadataNotes: Bool = true
        ) {
            self.eventName = eventName
            self.projectName = projectName
            self.defaultWidth = defaultWidth
            self.defaultHeight = defaultHeight
            self.includeSyncMetadataNotes = includeSyncMetadataNotes
        }
    }

    private static let crossDissolveUID = "FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265"

    private struct SpineCutSegment {
        let startFrames: Int64
        let endFrames: Int64
        let videoAngleID: String?
        let angleName: String
        let incomingTransitionStyle: LiveDirectorTransitionStyle
        let incomingDissolveFrames: Int64?

        var durationFrames: Int64 { max(1, endFrames - startFrames) }
    }

    private struct EmittedSpineDissolve {
        let offsetFrames: Int64
        let durationFrames: Int64
    }

    private struct FormatKey: Hashable {
        let width: Int
        let height: Int
        let frameDuration: RationalTime
    }

    /// Renders a valid Final Cut Pro FCPXML v1.11 document containing `<multicam>` / `<mc-angle>`
    /// resources and a synchronized `<sequence>` timeline with `<mc-clip>`, `<mc-source>`, and `<marker>`.
    public static func render(
        _ plan: SyncPlan,
        options: RenderOptions = RenderOptions()
    ) -> String {
        let projectWidth = firstVideoDimension(in: plan, keyPath: \.videoWidth) ?? options.defaultWidth
        let projectHeight = firstVideoDimension(in: plan, keyPath: \.videoHeight) ?? options.defaultHeight

        var nextResourceID = 1
        func allocateID() -> String {
            defer { nextResourceID += 1 }
            return "r\(nextResourceID)"
        }

        // Allocate deduplicated <format> resources (project format is always r1).
        var formatIDs: [FormatKey: String] = [:]
        var formatLines: [String] = []
        let projectFormatKey = FormatKey(width: projectWidth, height: projectHeight, frameDuration: plan.frameDuration)
        let projectFormatID = allocateID()
        formatIDs[projectFormatKey] = projectFormatID
        formatLines.append(renderFormatElement(id: projectFormatID, key: projectFormatKey, rateSuffix: rateSuffix(for: plan.frameRate)))

        func formatID(for clip: InspectedMediaClip) -> String {
            let w = clip.videoWidth ?? projectWidth
            let h = clip.videoHeight ?? projectHeight
            let (nativeDuration, suffix) = nativeVideoFrameDuration(
                nominalFPS: clip.nominalFrameRate,
                fallbackDuration: plan.frameDuration,
                fallbackRate: plan.frameRate
            )
            let key = FormatKey(width: w, height: h, frameDuration: nativeDuration)
            if let existing = formatIDs[key] { return existing }
            let id = allocateID()
            formatIDs[key] = id
            formatLines.append(renderFormatElement(id: id, key: key, rateSuffix: suffix))
            return id
        }

        // Allocate deduplicated <asset> resources (one per unique source file path).
        var assetIDByPath: [String: String] = [:]
        var assetLines: [String] = []

        for angle in plan.angles {
            for seg in angle.segments {
                let canonicalPath = seg.clip.url.standardizedFileURL.path
                if assetIDByPath[canonicalPath] != nil { continue }
                let id = allocateID()
                assetIDByPath[canonicalPath] = id

                let name = seg.clip.url.deletingPathExtension().lastPathComponent
                let uid = deterministicUID(seed: "asset|\(canonicalPath)")
                let assetDuration = nativeAssetDuration(for: seg.clip, fallbackDuration: seg.durationTime, fallbackRate: plan.frameRate)
                var attrs: [String] = [
                    #"id="\#(id)""#,
                    #"name="\#(xmlEscape(name))""#,
                    #"uid="\#(uid)""#,
                    #"start="\#(seg.assetMediaStart.fcpxmlString)""#,
                    #"duration="\#(assetDuration.fcpxmlString)""#,
                ]
                if seg.clip.hasVideo {
                    let fmtID = formatID(for: seg.clip)
                    attrs.append(#"hasVideo="1""#)
                    attrs.append(#"format="\#(fmtID)""#)
                }
                if seg.clip.hasAudio {
                    let sr = seg.clip.audioSampleRate ?? 48_000
                    let ch = seg.clip.audioChannelCount ?? 2
                    attrs.append(#"hasAudio="1""#)
                    attrs.append(#"audioSources="1""#)
                    attrs.append(#"audioChannels="\#(ch)""#)
                    attrs.append(#"audioRate="\#(sr)""#)
                }
                let srcURL = seg.clip.url.standardizedFileURL.absoluteString
                assetLines.append("    <asset \(attrs.joined(separator: " "))>")
                assetLines.append(#"      <media-rep kind="original-media" src="\#(xmlEscape(srcURL))"/>"#)
                let studioEntries = studioMetadataEntries(for: seg.clip, angle: angle, plan: plan)
                if !studioEntries.isEmpty {
                    assetLines.append("      <metadata>")
                    for entry in studioEntries {
                        assetLines.append(#"        <md key="\#(xmlEscape(entry.key))" value="\#(xmlEscape(entry.value))"/>"#)
                    }
                    assetLines.append("      </metadata>")
                }
                assetLines.append("    </asset>")
            }
        }

        // Pre-compute spine cut segments and any bounded dissolve transitions so we only allocate
        // the Cross Dissolve <effect> resource when at least one <transition> will be emitted.
        let spinePlan = buildSpinePlan(for: plan)
        let dissolveEffectID: String? = spinePlan.dissolvesBySegmentIndex.isEmpty ? nil : allocateID()

        // Allocate <media><multicam> resource with a UID incorporating sorted source identities
        // so unrelated exports never collide in Final Cut Pro while identical re-exports stay deterministic.
        let multicamMediaID = allocateID()
        let multicamName = "\(plan.showTitle) — Multicam"
        let sortedSourcePaths = assetIDByPath.keys.sorted().joined(separator: "|")
        let multicamUID = deterministicUID(
            seed: "multicam|\(plan.showTitle)|\(plan.takeID?.uuidString ?? "local")|\(sortedSourcePaths)"
        )

        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<!DOCTYPE fcpxml>"#,
            #"<fcpxml version="1.11">"#,
            "  <resources>",
        ]
        lines.append(contentsOf: formatLines)
        lines.append(contentsOf: assetLines)
        if let dissolveEffectID {
            lines.append(
                #"    <effect id="\#(dissolveEffectID)" name="Cross Dissolve" uid="\#(crossDissolveUID)"/>"#
            )
        }

        lines.append(#"    <media id="\#(multicamMediaID)" name="\#(xmlEscape(multicamName))" uid="\#(multicamUID)">"#)
        lines.append(
            #"      <multicam format="\#(projectFormatID)" tcStart="\#(plan.timelineStartTime.fcpxmlString)" tcFormat="\#(plan.frameRate.fcpxmlTCFormat)" renderColorSpace="Rec. 709">"#
        )

        for angle in plan.angles {
            lines.append(#"        <mc-angle name="\#(xmlEscape(angle.name))" angleID="\#(xmlEscape(angle.angleID))">"#)
            var cursorFrames: Int64 = 0
            for seg in angle.segments {
                if seg.offsetFrames > cursorFrames {
                    let gapFrames = seg.offsetFrames - cursorFrames
                    let gapOffset = RationalTime(frames: cursorFrames, frameDuration: plan.frameDuration)
                    let gapDur = RationalTime(frames: gapFrames, frameDuration: plan.frameDuration)
                    lines.append(
                        #"          <gap name="Gap" offset="\#(gapOffset.fcpxmlString)" duration="\#(gapDur.fcpxmlString)" start="0s"/>"#
                    )
                    cursorFrames = seg.offsetFrames
                }

                let canonicalPath = seg.clip.url.standardizedFileURL.path
                let refID = assetIDByPath[canonicalPath]!
                let clipName = seg.clip.url.deletingPathExtension().lastPathComponent
                let clipOffset = RationalTime(frames: cursorFrames, frameDuration: plan.frameDuration)
                var clipAttrs: [String] = [
                    #"ref="\#(refID)""#,
                    #"offset="\#(clipOffset.fcpxmlString)""#,
                    #"name="\#(xmlEscape(clipName))""#,
                    #"start="\#(seg.assetMediaStart.fcpxmlString)""#,
                    #"duration="\#(seg.durationTime.fcpxmlString)""#,
                    #"tcFormat="\#(plan.frameRate.fcpxmlTCFormat)""#,
                ]
                if seg.clip.hasVideo {
                    let fmtID = formatID(for: seg.clip)
                    clipAttrs.append(#"format="\#(fmtID)""#)
                }
                if seg.clip.hasAudio {
                    clipAttrs.append(#"audioRole="dialogue""#)
                }
                let studioEntries = studioMetadataEntries(for: seg.clip, angle: angle, plan: plan)
                if options.includeSyncMetadataNotes || !studioEntries.isEmpty {
                    lines.append("          <asset-clip \(clipAttrs.joined(separator: " "))>")
                    if options.includeSyncMetadataNotes {
                        let summary = "sync=\(seg.method.rawValue) offset=\(seg.offsetFrames)f tc=\(seg.syncedStartTimecode.formatted) vendor=\(seg.clip.vendor.rawValue)"
                        lines.append("            <note>\(xmlEscape(summary))</note>")
                    }
                    if !studioEntries.isEmpty {
                        lines.append("            <metadata>")
                        for entry in studioEntries {
                            lines.append(#"              <md key="\#(xmlEscape(entry.key))" value="\#(xmlEscape(entry.value))"/>"#)
                        }
                        lines.append("            </metadata>")
                    }
                    lines.append("          </asset-clip>")
                } else {
                    lines.append("          <asset-clip \(clipAttrs.joined(separator: " "))/>")
                }
                cursorFrames += seg.durationFrames
            }
            lines.append("        </mc-angle>")
        }

        lines.append("      </multicam>")
        lines.append("    </media>")
        lines.append("  </resources>")

        let eventName = options.eventName ?? plan.showTitle
        let projectName = options.projectName ?? "\(plan.showTitle) — Multicam Timeline"
        let seqAudioRate = primaryAudioRateTag(in: plan)

        lines.append("  <library>")
        lines.append(#"    <event name="\#(xmlEscape(eventName))">"#)
        lines.append(#"      <project name="\#(xmlEscape(projectName))">"#)
        lines.append(
            #"        <sequence format="\#(projectFormatID)" duration="\#(plan.totalDuration.fcpxmlString)" tcStart="\#(plan.timelineStartTime.fcpxmlString)" tcFormat="\#(plan.frameRate.fcpxmlTCFormat)" audioLayout="stereo" audioRate="\#(seqAudioRate)">"#
        )
        lines.append("          <spine>")

        for (segIdx, seg) in spinePlan.segments.enumerated() {
            if let dissolveEffectID, let dissolve = spinePlan.dissolvesBySegmentIndex[segIdx] {
                let transOffset = plan.timelineStartTime + RationalTime(frames: dissolve.offsetFrames, frameDuration: plan.frameDuration)
                let transDur = RationalTime(frames: dissolve.durationFrames, frameDuration: plan.frameDuration)
                lines.append(
                    #"            <transition name="Cross Dissolve" offset="\#(transOffset.fcpxmlString)" duration="\#(transDur.fcpxmlString)">"#
                )
                lines.append(
                    #"              <filter-video ref="\#(dissolveEffectID)" name="Cross Dissolve"/>"#
                )
                lines.append("            </transition>")
            }

            let clipOffset = plan.timelineStartTime + RationalTime(frames: seg.startFrames, frameDuration: plan.frameDuration)
            let clipDuration = RationalTime(frames: seg.durationFrames, frameDuration: plan.frameDuration)
            let clipName = plan.directorCuts.isEmpty ? multicamName : "\(plan.showTitle) — \(seg.angleName)"
            lines.append(
                #"            <mc-clip ref="\#(multicamMediaID)" offset="\#(clipOffset.fcpxmlString)" name="\#(xmlEscape(clipName))" start="\#(clipOffset.fcpxmlString)" duration="\#(clipDuration.fcpxmlString)">"#
            )

            // Emit <mc-source> BEFORE any marker/chapter-marker/keyword to satisfy FCPXML v1.11 DTD ordering.
            if let videoID = seg.videoAngleID, let audioID = plan.primaryAudioAngleID {
                if videoID == audioID {
                    lines.append(#"              <mc-source angleID="\#(xmlEscape(videoID))" srcEnable="all"/>"#)
                } else {
                    lines.append(#"              <mc-source angleID="\#(xmlEscape(videoID))" srcEnable="video"/>"#)
                    lines.append(#"              <mc-source angleID="\#(xmlEscape(audioID))" srcEnable="audio"/>"#)
                }
            } else if let videoID = seg.videoAngleID {
                lines.append(#"              <mc-source angleID="\#(xmlEscape(videoID))" srcEnable="video"/>"#)
            } else if let audioID = plan.primaryAudioAngleID {
                lines.append(#"              <mc-source angleID="\#(xmlEscape(audioID))" srcEnable="audio"/>"#)
            }

            // Emit live tapped cue markers falling inside this <mc-clip> segment.
            for marker in plan.markers {
                let clampedFrame = min(max(0, marker.offsetFrames), max(0, plan.totalDurationFrames - 1))
                guard clampedFrame >= seg.startFrames && clampedFrame < seg.endFrames else { continue }
                let markerStart = plan.timelineStartTime + RationalTime(frames: clampedFrame, frameDuration: plan.frameDuration)
                let noteAttr: String
                if let note = marker.note, !note.isEmpty {
                    noteAttr = #" note="\#(xmlEscape(note))""#
                } else {
                    noteAttr = ""
                }
                let markerValue = fcpxmlMarkerValue(for: marker)
                switch marker.cueType {
                case .segment:
                    lines.append(
                        #"              <chapter-marker start="\#(markerStart.fcpxmlString)" duration="\#(plan.frameDuration.fcpxmlString)" value="\#(xmlEscape(markerValue))" posterOffset="0s"\#(noteAttr)/>"#
                    )
                case .badTake:
                    lines.append(
                        #"              <marker start="\#(markerStart.fcpxmlString)" duration="\#(plan.frameDuration.fcpxmlString)" value="\#(xmlEscape(markerValue))" completed="0"\#(noteAttr)/>"#
                    )
                case .none, .mark, .highlight, .sloMo:
                    lines.append(
                        #"              <marker start="\#(markerStart.fcpxmlString)" duration="\#(plan.frameDuration.fcpxmlString)" value="\#(xmlEscape(markerValue))"\#(noteAttr)/>"#
                    )
                }
            }

            // Emit live director / switcher cut markers falling inside this <mc-clip> segment.
            for cut in plan.directorCuts {
                let clampedFrame = min(max(0, cut.offsetFrames), max(0, plan.totalDurationFrames - 1))
                guard clampedFrame >= seg.startFrames && clampedFrame < seg.endFrames else { continue }
                let cutStart = plan.timelineStartTime + RationalTime(frames: clampedFrame, frameDuration: plan.frameDuration)
                let noteText = cut.fcpxmlMarkerNote
                let noteAttr = noteText.isEmpty ? "" : #" note="\#(xmlEscape(noteText))""#
                lines.append(
                    #"              <marker start="\#(cutStart.fcpxmlString)" duration="\#(plan.frameDuration.fcpxmlString)" value="\#(xmlEscape(cut.fcpxmlMarkerValue))"\#(noteAttr)/>"#
                )
            }

            // Emit ranged typed cue <keyword> slices intersecting this <mc-clip> segment.
            for marker in plan.markers {
                guard let rStart = marker.rangeStartOffsetFrames,
                      let rEnd = marker.rangeEndOffsetFrames
                else { continue }
                let clippedStart = max(min(rStart, plan.totalDurationFrames - 1), seg.startFrames)
                let clippedEnd = min(min(rEnd, plan.totalDurationFrames), seg.endFrames)
                guard clippedEnd > clippedStart else { continue }
                let kwStart = plan.timelineStartTime + RationalTime(frames: clippedStart, frameDuration: plan.frameDuration)
                let kwDur = RationalTime(frames: clippedEnd - clippedStart, frameDuration: plan.frameDuration)
                let kwValue = (marker.cueType ?? .mark).fcpxmlKeywordValue
                let noteAttr = fcpxmlKeywordNote(for: marker, keywordValue: kwValue).map { #" note="\#(xmlEscape($0))""# } ?? ""
                lines.append(
                    #"              <keyword start="\#(kwStart.fcpxmlString)" duration="\#(kwDur.fcpxmlString)" value="\#(xmlEscape(kwValue))"\#(noteAttr)/>"#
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
        return lines.joined(separator: "\n") + "\n"
    }

    private static func buildSpinePlan(
        for plan: SyncPlan
    ) -> (segments: [SpineCutSegment], dissolvesBySegmentIndex: [Int: EmittedSpineDissolve]) {
        let angleNameByID = Dictionary(uniqueKeysWithValues: plan.angles.map { ($0.angleID, $0.name) })
        let defaultVideoID = plan.primaryVideoAngleID
        let defaultName = defaultVideoID.flatMap { angleNameByID[$0] } ?? plan.showTitle

        // Preserve the earliest known opening angle even if the very first cut targeted an
        // unresolved/missing camera angle (so opening footage isn't replaced by alphabetical default).
        let earliestKnownOpeningID = plan.directorCuts.first(where: { $0.previousAngleID != nil })?.previousAngleID
        let resolvedCuts = plan.directorCuts.filter { $0.targetAngleID != nil }
        guard !resolvedCuts.isEmpty else {
            let openID = earliestKnownOpeningID ?? defaultVideoID
            let openName = openID.flatMap { angleNameByID[$0] } ?? defaultName
            return (
                segments: [
                    SpineCutSegment(
                        startFrames: 0,
                        endFrames: plan.totalDurationFrames,
                        videoAngleID: openID,
                        angleName: openName,
                        incomingTransitionStyle: .cut,
                        incomingDissolveFrames: nil
                    ),
                ],
                dissolvesBySegmentIndex: [:]
            )
        }

        // Collapse multiple resolved cuts quantized to the same frame into one cut boundary.
        var cutPoints: [(frame: Int64, angleID: String, angleName: String, style: LiveDirectorTransitionStyle, dissolveFrames: Int64?, prevAngleID: String?)] = []
        for cut in resolvedCuts {
            guard let resolvedAngleID = cut.targetAngleID else { continue }
            let clampedFrame = min(max(0, cut.offsetFrames), max(0, plan.totalDurationFrames - 1))
            if let lastIdx = cutPoints.indices.last, cutPoints[lastIdx].frame == clampedFrame {
                cutPoints[lastIdx] = (
                    frame: clampedFrame,
                    angleID: resolvedAngleID,
                    angleName: cut.targetAngleName,
                    style: cut.transitionStyle,
                    dissolveFrames: cut.transitionDurationFrames,
                    prevAngleID: cutPoints[lastIdx].prevAngleID ?? cut.previousAngleID
                )
            } else {
                cutPoints.append((
                    frame: clampedFrame,
                    angleID: resolvedAngleID,
                    angleName: cut.targetAngleName,
                    style: cut.transitionStyle,
                    dissolveFrames: cut.transitionDurationFrames,
                    prevAngleID: cut.previousAngleID
                ))
            }
        }

        var segments: [SpineCutSegment] = []
        if let first = cutPoints.first {
            if first.frame > 0 {
                let openID = first.prevAngleID ?? earliestKnownOpeningID ?? defaultVideoID
                let openName = openID.flatMap { angleNameByID[$0] } ?? defaultName
                segments.append(
                    SpineCutSegment(
                        startFrames: 0,
                        endFrames: first.frame,
                        videoAngleID: openID,
                        angleName: openName,
                        incomingTransitionStyle: .cut,
                        incomingDissolveFrames: nil
                    )
                )
            }
            for i in cutPoints.indices {
                let cp = cutPoints[i]
                let endFrame = (i + 1 < cutPoints.count) ? cutPoints[i + 1].frame : plan.totalDurationFrames
                guard endFrame > cp.frame else { continue }
                segments.append(
                    SpineCutSegment(
                        startFrames: cp.frame,
                        endFrames: endFrame,
                        videoAngleID: cp.angleID,
                        angleName: cp.angleName,
                        incomingTransitionStyle: cp.style,
                        incomingDissolveFrames: cp.dissolveFrames
                    )
                )
            }
        }
        if segments.isEmpty {
            segments.append(
                SpineCutSegment(
                    startFrames: 0,
                    endFrames: plan.totalDurationFrames,
                    videoAngleID: defaultVideoID,
                    angleName: defaultName,
                    incomingTransitionStyle: .cut,
                    incomingDissolveFrames: nil
                )
            )
        }

        // Reserve non-overlapping half-budgets on segments with dissolves on both ends so
        // consecutive AUTO transitions can never overlap each other.
        var dissolves: [Int: EmittedSpineDissolve] = [:]
        var hasIncomingDissolve = Array(repeating: false, count: segments.count)
        var hasOutgoingDissolve = Array(repeating: false, count: segments.count)
        for i in 1..<segments.count where segments[i].incomingTransitionStyle == .dissolve {
            hasIncomingDissolve[i] = true
            hasOutgoingDissolve[i - 1] = true
        }
        var incomingBudget = Array(repeating: Int64(0), count: segments.count)
        var outgoingBudget = Array(repeating: Int64(0), count: segments.count)
        for i in segments.indices {
            let dur = segments[i].durationFrames
            if hasIncomingDissolve[i] && hasOutgoingDissolve[i] {
                incomingBudget[i] = dur / 2
                outgoingBudget[i] = dur - incomingBudget[i]
            } else if hasIncomingDissolve[i] {
                incomingBudget[i] = dur
            } else if hasOutgoingDissolve[i] {
                outgoingBudget[i] = dur
            }
        }
        for i in 1..<segments.count {
            let incoming = segments[i]
            guard incoming.incomingTransitionStyle == .dissolve else { continue }
            let outgoing = segments[i - 1]
            let maxHalf = min(outgoingBudget[i - 1], incomingBudget[i])
            guard maxHalf >= 1 else { continue }
            let requestedFrames = incoming.incomingDissolveFrames
                ?? max(2, RationalTime.quantizedFrames(seconds: 0.5, frameDuration: plan.frameDuration))
            let dissolveFrames = min(max(2, requestedFrames), maxHalf * 2)
            let halfBefore = dissolveFrames / 2
            let offsetFrames = incoming.startFrames - halfBefore
            guard offsetFrames >= outgoing.startFrames else { continue }
            dissolves[i] = EmittedSpineDissolve(offsetFrames: offsetFrames, durationFrames: dissolveFrames)
        }

        return (segments: segments, dissolvesBySegmentIndex: dissolves)
    }

    private static func fcpxmlMarkerValue(for marker: SyncedCueMarker) -> String {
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

    private static func fcpxmlKeywordNote(for marker: SyncedCueMarker, keywordValue: String) -> String? {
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

    private static func firstVideoDimension(
        in plan: SyncPlan,
        keyPath: KeyPath<InspectedMediaClip, Int?>
    ) -> Int? {
        for angle in plan.angles {
            for seg in angle.segments {
                if let val = seg.clip[keyPath: keyPath], val > 0 {
                    return val
                }
            }
        }
        return nil
    }

    private static func primaryAudioRateTag(in plan: SyncPlan) -> String {
        for angle in plan.angles where angle.angleID == plan.primaryAudioAngleID {
            if let sr = angle.segments.first?.clip.audioSampleRate {
                switch sr {
                case 44_100: return "44.1k"
                case 96_000: return "96k"
                case 192_000: return "192k"
                default: return "48k"
                }
            }
        }
        return "48k"
    }

    /// Computes native source asset duration quantized to the clip's own video frame duration
    /// (or audio sample rate for audio-only clips), never over-claiming beyond source media.
    private static func nativeAssetDuration(
        for clip: InspectedMediaClip,
        fallbackDuration: RationalTime,
        fallbackRate: LTCFrameRate
    ) -> RationalTime {
        if clip.hasVideo {
            let (nativeFrameDur, _) = nativeVideoFrameDuration(
                nominalFPS: clip.nominalFrameRate,
                fallbackDuration: fallbackRate.frameDuration,
                fallbackRate: fallbackRate
            )
            let nativeFrames = max(1, RationalTime.quantizedFrames(seconds: clip.durationSeconds, frameDuration: nativeFrameDur))
            return RationalTime(frames: nativeFrames, frameDuration: nativeFrameDur)
        }
        if clip.hasAudio, let sr = clip.audioSampleRate, sr > 0 {
            let sampleCount = max(1, Int64((clip.durationSeconds * Double(sr)).rounded()))
            return RationalTime(numerator: sampleCount, denominator: Int64(sr))
        }
        return fallbackDuration
    }

    private static func rateSuffix(for rate: LTCFrameRate) -> String {
        switch rate {
        case .fps24: "24"
        case .fps25: "25"
        case .fps2997DropFrame: "2997"
        case .fps30: "30"
        }
    }

    /// Preserves native camera video frame durations (23.976, 24, 25, 29.97, 30, 50, 59.94, 60 fps, etc.)
    /// on `<asset>` `<format>` definitions instead of collapsing 60 -> 30 or 50 -> 25.
    private static func nativeVideoFrameDuration(
        nominalFPS: Double?,
        fallbackDuration: RationalTime,
        fallbackRate: LTCFrameRate
    ) -> (RationalTime, String?) {
        guard let fps = nominalFPS, fps.isFinite, fps > 0 else {
            return (fallbackDuration, rateSuffix(for: fallbackRate))
        }
        if abs(fps - (24_000.0 / 1_001.0)) <= 0.015 {
            return (RationalTime(numerator: 1_001, denominator: 24_000), "2398")
        }
        if abs(fps - 24.0) <= 0.05 {
            return (RationalTime(numerator: 1, denominator: 24), "24")
        }
        if abs(fps - 25.0) <= 0.05 {
            return (RationalTime(numerator: 1, denominator: 25), "25")
        }
        if abs(fps - (30_000.0 / 1_001.0)) <= 0.015 {
            return (RationalTime(numerator: 1_001, denominator: 30_000), "2997")
        }
        if abs(fps - 30.0) <= 0.05 {
            return (RationalTime(numerator: 1, denominator: 30), "30")
        }
        if abs(fps - 50.0) <= 0.1 {
            return (RationalTime(numerator: 1, denominator: 50), "50")
        }
        if abs(fps - (60_000.0 / 1_001.0)) <= 0.02 {
            return (RationalTime(numerator: 1_001, denominator: 60_000), "5994")
        }
        if abs(fps - 60.0) <= 0.1 {
            return (RationalTime(numerator: 1, denominator: 60), "60")
        }
        let milliFPS = max(1, Int64((fps * 1_000.0).rounded()))
        return (RationalTime(numerator: 1_000, denominator: milliFPS), nil)
    }

    private static func renderFormatElement(id: String, key: FormatKey, rateSuffix: String?) -> String {
        let formatName: String
        if let suffix = rateSuffix {
            if key.width == 1920 && key.height == 1080 {
                formatName = "FFVideoFormat1080p\(suffix)"
            } else if key.width == 3840 && key.height == 2160 {
                formatName = "FFVideoFormat3840x2160p\(suffix)"
            } else if key.width == 1280 && key.height == 720 {
                formatName = "FFVideoFormat720p\(suffix)"
            } else {
                formatName = "FFVideoFormatRateUndefined"
            }
        } else {
            formatName = "FFVideoFormatRateUndefined"
        }
        return #"    <format id="\#(id)" name="\#(formatName)" frameDuration="\#(key.frameDuration.fcpxmlString)" width="\#(key.width)" height="\#(key.height)" colorSpace="1-1-1 (Rec. 709)"/>"#
    }

    /// Deterministic RFC-4122-shaped hex UID (FNV-1a 128-bit split) for reproducible exports.
    private static func deterministicUID(seed: String) -> String {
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

    private static func studioMetadataEntries(
        for clip: InspectedMediaClip,
        angle: SyncedAngle,
        plan: SyncPlan
    ) -> [(key: String, value: String)] {
        var entries: [(String, String)] = []
        let rawCameraName = clip.studioCameraName ?? clip.model ?? angle.name
        let humanCamName = (UUID(uuidString: rawCameraName) == nil) ? rawCameraName : angle.name
        let reel: String
        if let stampedReel = clip.studioReel, !stampedReel.isEmpty {
            reel = stampedReel
        } else {
            let showSlug = plan.showTitle
                .unicodeScalars
                .map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" }
            let cleanShow = String(showSlug)
                .split(separator: "_", omittingEmptySubsequences: true)
                .joined(separator: "_")
                .prefix(24)
            let camSlug = (clip.cameraIdentifier ?? angle.angleID)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            reel = cleanShow.isEmpty ? camSlug : "\(cleanShow)_\(camSlug)"
        }
        entries.append(("com.apple.proapps.studio.reel", reel))
        if let scene = clip.studioScene, !scene.isEmpty {
            entries.append(("com.apple.proapps.studio.scene", scene))
        }
        if let shot = clip.studioShot, !shot.isEmpty {
            entries.append(("com.apple.proapps.studio.shot", shot))
        }
        entries.append(("com.apple.proapps.studio.angle", clip.studioAngle ?? angle.name))
        entries.append(("com.apple.proapps.mio.cameraName", humanCamName))
        return entries
    }

    private static func xmlEscape(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

/// Validates FCPXML v1.11 documents on macOS using `Foundation.XMLDocument` + `XMLDTD` + semantic
/// schema verification (ID/IDREF integrity, rational time syntax, DTD ordering, spine contiguity).
public enum FCPXMLValidator {
    /// Strict FCPXML v1.11 multicam DTD grammar enforced via `XMLDocument.validate()`.
    public static let fcpxml111MulticamDTD: String = #"""
    <!ELEMENT fcpxml (resources, library)>
    <!ATTLIST fcpxml version CDATA #REQUIRED>

    <!ELEMENT resources ((format | asset | effect | media)+)>

    <!ELEMENT format EMPTY>
    <!ATTLIST format
        id ID #REQUIRED
        name CDATA #IMPLIED
        frameDuration CDATA #REQUIRED
        width CDATA #IMPLIED
        height CDATA #IMPLIED
        colorSpace CDATA #IMPLIED>

    <!ELEMENT effect EMPTY>
    <!ATTLIST effect
        id ID #REQUIRED
        name CDATA #IMPLIED
        uid CDATA #REQUIRED>

    <!ELEMENT asset (media-rep, metadata?)>
    <!ATTLIST asset
        id ID #REQUIRED
        name CDATA #IMPLIED
        uid CDATA #IMPLIED
        start CDATA #IMPLIED
        duration CDATA #IMPLIED
        hasVideo (0|1) #IMPLIED
        format IDREF #IMPLIED
        hasAudio (0|1) #IMPLIED
        audioSources CDATA #IMPLIED
        audioChannels CDATA #IMPLIED
        audioRate CDATA #IMPLIED>

    <!ELEMENT media-rep EMPTY>
    <!ATTLIST media-rep
        kind (original-media|proxy-media) #REQUIRED
        src CDATA #REQUIRED>

    <!ELEMENT metadata (md*)>
    <!ELEMENT md EMPTY>
    <!ATTLIST md
        key CDATA #REQUIRED
        value CDATA #REQUIRED>

    <!ELEMENT media (multicam)>
    <!ATTLIST media
        id ID #REQUIRED
        name CDATA #IMPLIED
        uid CDATA #IMPLIED>

    <!ELEMENT multicam (mc-angle+)>
    <!ATTLIST multicam
        format IDREF #REQUIRED
        tcStart CDATA #IMPLIED
        tcFormat (DF|NDF) #IMPLIED
        renderColorSpace CDATA #IMPLIED>

    <!ELEMENT mc-angle ((gap | asset-clip)+)>
    <!ATTLIST mc-angle
        name CDATA #REQUIRED
        angleID CDATA #REQUIRED>

    <!ELEMENT gap EMPTY>
    <!ATTLIST gap
        name CDATA #IMPLIED
        offset CDATA #REQUIRED
        duration CDATA #REQUIRED
        start CDATA #IMPLIED>

    <!ELEMENT asset-clip (note?, metadata?)>
    <!ATTLIST asset-clip
        ref IDREF #REQUIRED
        offset CDATA #REQUIRED
        name CDATA #IMPLIED
        start CDATA #IMPLIED
        duration CDATA #REQUIRED
        format IDREF #IMPLIED
        tcFormat (DF|NDF) #IMPLIED
        audioRole CDATA #IMPLIED>

    <!ELEMENT note (#PCDATA)>

    <!ELEMENT library (event+)>
    <!ELEMENT event (project+)>
    <!ATTLIST event name CDATA #REQUIRED>

    <!ELEMENT project (sequence)>
    <!ATTLIST project name CDATA #REQUIRED>

    <!ELEMENT sequence (spine)>
    <!ATTLIST sequence
        format IDREF #REQUIRED
        duration CDATA #REQUIRED
        tcStart CDATA #IMPLIED
        tcFormat (DF|NDF) #IMPLIED
        audioLayout (mono|stereo|surround) #IMPLIED
        audioRate CDATA #IMPLIED>

    <!ELEMENT spine ((mc-clip | transition)+)>

    <!ELEMENT transition (filter-video?, filter-audio?)>
    <!ATTLIST transition
        name CDATA #IMPLIED
        offset CDATA #REQUIRED
        duration CDATA #REQUIRED>

    <!ELEMENT filter-video EMPTY>
    <!ATTLIST filter-video
        ref IDREF #REQUIRED
        name CDATA #IMPLIED
        enabled (0|1) "1">

    <!ELEMENT filter-audio EMPTY>
    <!ATTLIST filter-audio
        ref IDREF #REQUIRED
        name CDATA #IMPLIED
        enabled (0|1) "1">

    <!ELEMENT mc-clip (mc-source*, (marker | chapter-marker | keyword)*)>
    <!ATTLIST mc-clip
        ref IDREF #REQUIRED
        offset CDATA #REQUIRED
        name CDATA #IMPLIED
        start CDATA #IMPLIED
        duration CDATA #REQUIRED>

    <!ELEMENT mc-source EMPTY>
    <!ATTLIST mc-source
        angleID CDATA #REQUIRED
        srcEnable (all|video|audio|none) #REQUIRED>

    <!ELEMENT marker EMPTY>
    <!ATTLIST marker
        start CDATA #REQUIRED
        duration CDATA #REQUIRED
        value CDATA #REQUIRED
        completed (0|1) #IMPLIED
        note CDATA #IMPLIED>

    <!ELEMENT chapter-marker EMPTY>
    <!ATTLIST chapter-marker
        start CDATA #REQUIRED
        duration CDATA #REQUIRED
        value CDATA #REQUIRED
        posterOffset CDATA #IMPLIED
        note CDATA #IMPLIED>

    <!ELEMENT keyword EMPTY>
    <!ATTLIST keyword
        start CDATA #REQUIRED
        duration CDATA #REQUIRED
        value CDATA #REQUIRED
        note CDATA #IMPLIED>
    """#

    /// Validates raw FCPXML text with `XMLDocument` parsing, `XMLDTD` validation, and semantic checks.
    public static func validate(_ xmlString: String) throws {
        let data = Data(xmlString.utf8)
        let doc: XMLDocument
        do {
            doc = try XMLDocument(data: data, options: [])
        } catch {
            throw FCPXMLValidationError.invalidXML(error.localizedDescription)
        }

        // Attach strict FCPXML v1.11 multicam DTD and invoke libxml2 validation through XMLDocument.
        do {
            let dtd = try XMLDTD(data: Data(fcpxml111MulticamDTD.utf8))
            dtd.name = "fcpxml"
            doc.dtd = dtd
            try doc.validate()
        } catch {
            throw FCPXMLValidationError.dtdValidationFailed(error.localizedDescription)
        }

        var issues: [FCPXMLValidationIssue] = []

        guard let root = doc.rootElement(), root.name == "fcpxml" else {
            throw FCPXMLValidationError.schemaViolations([
                FCPXMLValidationIssue(code: "root", message: "Root element must be <fcpxml>"),
            ])
        }

        if root.attribute(forName: "version")?.stringValue != "1.11" {
            issues.append(FCPXMLValidationIssue(code: "version", message: "Expected fcpxml version=\"1.11\""))
        }

        guard let resources = root.elements(forName: "resources").first else {
            issues.append(FCPXMLValidationIssue(code: "resources", message: "Missing <resources>"))
            throw FCPXMLValidationError.schemaViolations(issues)
        }

        var formatIDs: Set<String> = []
        var assetIDs: Set<String> = []
        var effectIDs: Set<String> = []
        var mediaIDs: Set<String> = []
        var angleIDsByMediaID: [String: Set<String>] = [:]

        for fmt in resources.elements(forName: "format") {
            if let id = fmt.attribute(forName: "id")?.stringValue, !id.isEmpty {
                if !formatIDs.insert(id).inserted {
                    issues.append(FCPXMLValidationIssue(code: "dup-id", message: "Duplicate format id '\(id)'"))
                }
            }
            if let fd = fmt.attribute(forName: "frameDuration")?.stringValue {
                if let parsed = RationalTime.parseFCPXML(fd), parsed.seconds > 0 {
                    // ok
                } else {
                    issues.append(FCPXMLValidationIssue(code: "frame-duration", message: "Invalid frameDuration '\(fd)'"))
                }
            }
        }

        for asset in resources.elements(forName: "asset") {
            let id = asset.attribute(forName: "id")?.stringValue ?? ""
            if !assetIDs.insert(id).inserted {
                issues.append(FCPXMLValidationIssue(code: "dup-id", message: "Duplicate asset id '\(id)'"))
            }
            if asset.attribute(forName: "src") != nil {
                issues.append(FCPXMLValidationIssue(code: "deprecated-src", message: "Asset '\(id)' must use <media-rep src=...> instead of deprecated asset@src"))
            }
            if let fmtRef = asset.attribute(forName: "format")?.stringValue, !formatIDs.contains(fmtRef) {
                issues.append(FCPXMLValidationIssue(code: "bad-ref", message: "Asset '\(id)' references unknown format '\(fmtRef)'"))
            }
            guard let rep = asset.elements(forName: "media-rep").first,
                  let src = rep.attribute(forName: "src")?.stringValue,
                  src.hasPrefix("file://")
            else {
                issues.append(FCPXMLValidationIssue(code: "media-rep", message: "Asset '\(id)' missing valid file:// <media-rep>"))
                continue
            }
            if let startStr = asset.attribute(forName: "start")?.stringValue,
               RationalTime.parseFCPXML(startStr) == nil
            {
                issues.append(FCPXMLValidationIssue(code: "asset-start", message: "Asset '\(id)' start '\(startStr)' is not a valid rational time"))
            }
            if let durStr = asset.attribute(forName: "duration")?.stringValue {
                guard let dur = RationalTime.parseFCPXML(durStr), dur.seconds > 0 else {
                    issues.append(FCPXMLValidationIssue(code: "asset-dur", message: "Asset '\(id)' duration '\(durStr)' must be a valid positive rational time"))
                    continue
                }
            }
        }

        for effect in resources.elements(forName: "effect") {
            let id = effect.attribute(forName: "id")?.stringValue ?? ""
            if id.isEmpty || !effectIDs.insert(id).inserted {
                issues.append(FCPXMLValidationIssue(code: "dup-id", message: "Invalid or duplicate effect id '\(id)'"))
            }
            if (effect.attribute(forName: "uid")?.stringValue ?? "").isEmpty {
                issues.append(FCPXMLValidationIssue(code: "effect-uid", message: "Effect '\(id)' missing uid"))
            }
        }

        for media in resources.elements(forName: "media") {
            let id = media.attribute(forName: "id")?.stringValue ?? ""
            mediaIDs.insert(id)
            guard let mc = media.elements(forName: "multicam").first else {
                issues.append(FCPXMLValidationIssue(code: "multicam", message: "Media '\(id)' missing <multicam>"))
                continue
            }
            if let fmtRef = mc.attribute(forName: "format")?.stringValue, !formatIDs.contains(fmtRef) {
                issues.append(FCPXMLValidationIssue(code: "bad-ref", message: "Multicam '\(id)' references unknown format '\(fmtRef)'"))
            }
            var mediaAngleIDs: Set<String> = []
            for angle in mc.elements(forName: "mc-angle") {
                let angleID = angle.attribute(forName: "angleID")?.stringValue ?? ""
                if angleID.isEmpty || !mediaAngleIDs.insert(angleID).inserted {
                    issues.append(FCPXMLValidationIssue(code: "angle-id", message: "Invalid or duplicate angleID '\(angleID)' in media '\(id)'"))
                }
                // Verify contiguous non-overlapping offsets across child <gap>/<asset-clip> items.
                var expectedOffset = RationalTime.zero
                for child in (angle.children ?? []).compactMap({ $0 as? XMLElement }) {
                    guard let offStr = child.attribute(forName: "offset")?.stringValue,
                          let durStr = child.attribute(forName: "duration")?.stringValue,
                          let off = RationalTime.parseFCPXML(offStr),
                          let dur = RationalTime.parseFCPXML(durStr)
                    else {
                        issues.append(FCPXMLValidationIssue(code: "angle-timing", message: "Invalid offset/duration in angle '\(angleID)'"))
                        continue
                    }
                    if off != expectedOffset {
                        issues.append(FCPXMLValidationIssue(code: "angle-gap", message: "Non-contiguous offset \(off) (expected \(expectedOffset)) in angle '\(angleID)'"))
                    }
                    if dur.seconds <= 0 {
                        issues.append(FCPXMLValidationIssue(code: "angle-dur", message: "Non-positive duration \(dur) in angle '\(angleID)'"))
                    }
                    if child.name == "asset-clip" {
                        let ref = child.attribute(forName: "ref")?.stringValue ?? ""
                        if !assetIDs.contains(ref) {
                            issues.append(FCPXMLValidationIssue(code: "bad-ref", message: "asset-clip ref '\(ref)' not found in <resources>"))
                        }
                    }
                    expectedOffset = off + dur
                }
            }
            angleIDsByMediaID[id] = mediaAngleIDs
        }

        // Validate <library><event><project><sequence> timing, format refs, spine coverage, <mc-clip>, <mc-source>, and <marker>.
        if let sequences = try? root.nodes(forXPath: "library/event/project/sequence") as? [XMLElement] {
            if sequences.isEmpty {
                issues.append(FCPXMLValidationIssue(code: "sequence", message: "Expected at least one <sequence>"))
            }
            for seq in sequences {
                let fmtRef = seq.attribute(forName: "format")?.stringValue ?? ""
                if !formatIDs.contains(fmtRef) {
                    issues.append(FCPXMLValidationIssue(code: "bad-ref", message: "sequence references unknown format '\(fmtRef)'"))
                }
                guard let durStr = seq.attribute(forName: "duration")?.stringValue,
                      let seqDur = RationalTime.parseFCPXML(durStr),
                      seqDur.seconds > 0
                else {
                    issues.append(FCPXMLValidationIssue(code: "seq-dur", message: "sequence duration must be a valid positive rational time"))
                    continue
                }
                let seqTCStart: RationalTime
                if let tcStr = seq.attribute(forName: "tcStart")?.stringValue {
                    guard let parsed = RationalTime.parseFCPXML(tcStr) else {
                        issues.append(FCPXMLValidationIssue(code: "seq-tcstart", message: "sequence tcStart '\(tcStr)' is not a valid rational time"))
                        continue
                    }
                    seqTCStart = parsed
                } else {
                    seqTCStart = .zero
                }

                guard let spine = seq.elements(forName: "spine").first else {
                    issues.append(FCPXMLValidationIssue(code: "spine", message: "sequence missing <spine>"))
                    continue
                }
                let spineChildren = (spine.children ?? []).compactMap { $0 as? XMLElement }
                let mcClips = spine.elements(forName: "mc-clip")
                if mcClips.isEmpty {
                    issues.append(FCPXMLValidationIssue(code: "mc-clip", message: "Expected at least one <mc-clip> in timeline spine"))
                }
                var expectedSpineOffset = seqTCStart
                var lastTransitionEnd: RationalTime?

                for (childIdx, child) in spineChildren.enumerated() {
                    if child.name == "transition" {
                        guard childIdx > 0,
                              childIdx + 1 < spineChildren.count,
                              spineChildren[childIdx - 1].name == "mc-clip",
                              spineChildren[childIdx + 1].name == "mc-clip"
                        else {
                            issues.append(FCPXMLValidationIssue(code: "transition-placement", message: "transition must sit directly between two adjacent mc-clip elements"))
                            continue
                        }
                        guard let offStr = child.attribute(forName: "offset")?.stringValue,
                              let transOff = RationalTime.parseFCPXML(offStr),
                              let durStr = child.attribute(forName: "duration")?.stringValue,
                              let transDur = RationalTime.parseFCPXML(durStr),
                              transDur.seconds > 0
                        else {
                            issues.append(FCPXMLValidationIssue(code: "transition-timing", message: "transition must have valid offset and positive duration"))
                            continue
                        }
                        let transEnd = transOff + transDur
                        if transOff < seqTCStart || transEnd > (seqTCStart + seqDur) {
                            issues.append(FCPXMLValidationIssue(code: "transition-bounds", message: "transition [\(transOff), \(transEnd)] extends outside sequence bounds"))
                        }
                        // Verify transition spans the shared edit point between its immediately adjacent clips
                        // and does not overlap any earlier transition.
                        let prevClip = spineChildren[childIdx - 1]
                        let nextClip = spineChildren[childIdx + 1]
                        if let prevOffStr = prevClip.attribute(forName: "offset")?.stringValue,
                           let prevDurStr = prevClip.attribute(forName: "duration")?.stringValue,
                           let nextOffStr = nextClip.attribute(forName: "offset")?.stringValue,
                           let nextDurStr = nextClip.attribute(forName: "duration")?.stringValue,
                           let prevOff = RationalTime.parseFCPXML(prevOffStr),
                           let prevDur = RationalTime.parseFCPXML(prevDurStr),
                           let nextOff = RationalTime.parseFCPXML(nextOffStr),
                           let nextDur = RationalTime.parseFCPXML(nextDurStr)
                        {
                            let sharedCut = prevOff + prevDur
                            let nextEnd = nextOff + nextDur
                            if sharedCut != nextOff || transOff < prevOff || transOff >= sharedCut || transEnd <= sharedCut || transEnd > nextEnd {
                                issues.append(FCPXMLValidationIssue(code: "transition-boundary", message: "transition [\(transOff), \(transEnd)] must span shared cut \(sharedCut) within adjacent clips [\(prevOff), \(nextEnd)]"))
                            }
                        }
                        if let prevTransEnd = lastTransitionEnd, transOff < prevTransEnd {
                            issues.append(FCPXMLValidationIssue(code: "transition-overlap", message: "transition starting at \(transOff) overlaps previous transition ending at \(prevTransEnd)"))
                        }
                        lastTransitionEnd = transEnd
                        if let filterVideo = child.elements(forName: "filter-video").first {
                            let ref = filterVideo.attribute(forName: "ref")?.stringValue ?? ""
                            if !effectIDs.contains(ref) {
                                issues.append(FCPXMLValidationIssue(code: "bad-ref", message: "filter-video ref '\(ref)' does not match any <effect> resource"))
                            }
                        }
                        continue
                    }

                    guard child.name == "mc-clip" else { continue }
                    let mcClip = child
                    let ref = mcClip.attribute(forName: "ref")?.stringValue ?? ""
                    if !mediaIDs.contains(ref) {
                        issues.append(FCPXMLValidationIssue(code: "bad-ref", message: "mc-clip ref '\(ref)' does not match any <media> resource"))
                    }
                    guard let offStr = mcClip.attribute(forName: "offset")?.stringValue,
                          let clipOff = RationalTime.parseFCPXML(offStr),
                          let clipDurStr = mcClip.attribute(forName: "duration")?.stringValue,
                          let clipDur = RationalTime.parseFCPXML(clipDurStr),
                          clipDur.seconds > 0
                    else {
                        issues.append(FCPXMLValidationIssue(code: "mc-clip-timing", message: "mc-clip must have valid offset and positive duration"))
                        continue
                    }
                    if clipOff != expectedSpineOffset {
                        issues.append(FCPXMLValidationIssue(code: "spine-offset", message: "mc-clip offset \(clipOff) does not match expected spine offset \(expectedSpineOffset)"))
                    }
                    expectedSpineOffset = clipOff + clipDur

                    let clipStart: RationalTime
                    if let startStr = mcClip.attribute(forName: "start")?.stringValue {
                        guard let parsed = RationalTime.parseFCPXML(startStr) else {
                            issues.append(FCPXMLValidationIssue(code: "mc-clip-start", message: "mc-clip start '\(startStr)' is not a valid rational time"))
                            continue
                        }
                        clipStart = parsed
                    } else {
                        clipStart = .zero
                    }
                    let validAnglesForClip = angleIDsByMediaID[ref] ?? []
                    for src in mcClip.elements(forName: "mc-source") {
                        let angleID = src.attribute(forName: "angleID")?.stringValue ?? ""
                        if !validAnglesForClip.contains(angleID) {
                            issues.append(FCPXMLValidationIssue(code: "bad-angle", message: "mc-source references unknown angleID '\(angleID)' for multicam '\(ref)'"))
                        }
                    }
                    for elemName in ["marker", "chapter-marker", "keyword"] {
                        for item in mcClip.elements(forName: elemName) {
                            guard let startStr = item.attribute(forName: "start")?.stringValue,
                                  let durStr = item.attribute(forName: "duration")?.stringValue,
                                  let mStart = RationalTime.parseFCPXML(startStr),
                                  let mDur = RationalTime.parseFCPXML(durStr),
                                  mDur.seconds > 0
                            else {
                                issues.append(FCPXMLValidationIssue(code: "marker-time", message: "Invalid \(elemName) start/duration"))
                                continue
                            }
                            if mStart < clipStart || (mStart + mDur) > (clipStart + clipDur) {
                                issues.append(FCPXMLValidationIssue(code: "marker-bounds", message: "\(elemName) [\(mStart), \(mStart + mDur)] extends outside mc-clip [\(clipStart), \(clipStart + clipDur)]"))
                            }
                        }
                    }
                }
                if expectedSpineOffset != (seqTCStart + seqDur) {
                    issues.append(FCPXMLValidationIssue(code: "spine-coverage", message: "spine end \(expectedSpineOffset) does not match sequence tcStart + duration \(seqTCStart + seqDur)"))
                }
            }
        }

        if !issues.isEmpty {
            throw FCPXMLValidationError.schemaViolations(issues)
        }
    }
}
