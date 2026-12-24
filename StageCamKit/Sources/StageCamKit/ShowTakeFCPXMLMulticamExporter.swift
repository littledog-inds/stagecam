import Foundation

extension FCPXMLTakeExporter {
    private static let crossDissolveUID = "FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265"

    private struct MulticamAngleSpec {
        let angleID: String
        let camera: TakeCameraRecord
        let note: String
        let studioMetadata: QuickTimeStudioMetadata
        let clipRef: FCPXMLTakeClipReference?
    }

    private struct CutSegment {
        let startFrame: Int
        let endFrame: Int
        let angleID: String
        let angleName: String
        let incomingTransitionStyle: LiveDirectorTransitionStyle
        let incomingDissolveSeconds: Double?

        var durationFrames: Int { max(1, endFrame - startFrame) }
    }

    private struct EmittedDissolve {
        let offsetFrame: Int
        let durationFrames: Int
    }

    /// Renders a take using exact fractional rational frame rates (`resolvedFrameRate(for:)`),
    /// ProApps Studio `<metadata>` keys (`reel`/`scene`/`shot`/`angle`/`cameraName`), and real
    /// `<asset>` media references whenever clip paths are supplied or stored on `TakeCameraRecord.clipFileURL`.

    internal static func renderMulticamTimeline(
        take: ShowTakeSidecar,
        directorCues: [LiveDirectorCue],
        frameValue: Int64,
        frameTimescale: Int32,
        exactFPS: Double,
        frameDuration: String,
        tcFormat: String,
        formatSuffix: String,
        totalFrames: Int,
        recordedFrameLimit: Int,
        clipMediaByCameraID: [UUID: FCPXMLTakeClipReference],
        includeStudioMetadata: Bool
    ) -> String {
        let angles: [MulticamAngleSpec] = take.cameras.enumerated().map { idx, cam in
            let angleID = String(format: "angle-%02d", idx + 1)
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
            let clipRef = clipMediaByCameraID[cam.cameraID]
            let studio = QuickTimeStudioMetadata.build(
                take: take,
                camera: cam,
                originalFileName: clipRef?.originalFileName ?? cam.originalFileName
            )
            return MulticamAngleSpec(
                angleID: angleID,
                camera: cam,
                note: parts.joined(separator: " | "),
                studioMetadata: studio,
                clipRef: clipRef
            )
        }

        // Pre-index angles for O(1) lookup while preserving first-match precedence on duplicate IDs/names.
        var anglesByID: [UUID: MulticamAngleSpec] = [:]
        anglesByID.reserveCapacity(angles.count)
        var anglesByLowerName: [String: MulticamAngleSpec] = [:]
        anglesByLowerName.reserveCapacity(angles.count)
        for spec in angles {
            if anglesByID[spec.camera.cameraID] == nil {
                anglesByID[spec.camera.cameraID] = spec
            }
            let lowerName = spec.camera.angleDisplayName.lowercased()
            if anglesByLowerName[lowerName] == nil {
                anglesByLowerName[lowerName] = spec
            }
        }

        func resolveAngle(cameraID: UUID?, angleName: String? = nil) -> MulticamAngleSpec {
            if let cameraID, let exact = anglesByID[cameraID] {
                return exact
            }
            if let angleName, !angleName.isEmpty,
               let byName = anglesByLowerName[angleName.lowercased()]
            {
                return byName
            }
            return angles[0]
        }

        let masterAudioAngle: MulticamAngleSpec = {
            if let dedicated = angles.first(where: { spec in
                let hay = "\(spec.camera.role) \(spec.camera.nickname) \(spec.camera.modelName)".lowercased()
                return hay.contains("zoom") || hay.contains("audio") || hay.contains("master")
            }) {
                return dedicated
            }
            if let wide = angles.first(where: { $0.camera.role.localizedCaseInsensitiveContains("wide") }) {
                return wide
            }
            return angles[0]
        }()

        // Sort cues stably by quantized frame position so out-of-order timestamps (e.g., latency
        // adjustments mid-take) still yield a strictly monotonic, non-overlapping spine.
        let indexedCues: [(index: Int, frame: Int, cue: LiveDirectorCue, angle: MulticamAngleSpec)] =
            directorCues.enumerated().map { idx, cue in
                let safeElapsed = clampSeconds(cue.elapsedSeconds)
                let frame = min(
                    max(0, Int((safeElapsed * exactFPS).rounded())),
                    max(0, totalFrames - 1)
                )
                let resolved = resolveAngle(cameraID: cue.targetCameraID, angleName: cue.targetAngleName)
                return (idx, frame, cue, resolved)
            }.sorted { lhs, rhs in
                if lhs.frame != rhs.frame { return lhs.frame < rhs.frame }
                return lhs.index < rhs.index
            }

        // Collapse multiple cues on the same frame into one cut transition (using the last cue at
        // that frame for the resulting angle) while keeping every cue marker in its segment.
        var cutPoints: [(frame: Int, angle: MulticamAngleSpec, style: LiveDirectorTransitionStyle, dissolveSeconds: Double?, previousCameraID: UUID?)] = []
        for entry in indexedCues {
            if let lastIdx = cutPoints.indices.last, cutPoints[lastIdx].frame == entry.frame {
                cutPoints[lastIdx] = (
                    frame: entry.frame,
                    angle: entry.angle,
                    style: entry.cue.effectiveTransitionStyle,
                    dissolveSeconds: entry.cue.transitionDurationSeconds,
                    previousCameraID: cutPoints[lastIdx].previousCameraID ?? entry.cue.previousProgramCameraID
                )
            } else {
                cutPoints.append((
                    frame: entry.frame,
                    angle: entry.angle,
                    style: entry.cue.effectiveTransitionStyle,
                    dissolveSeconds: entry.cue.transitionDurationSeconds,
                    previousCameraID: entry.cue.previousProgramCameraID
                ))
            }
        }

        // Build contiguous segments covering [0, totalFrames).
        var segments: [CutSegment] = []
        if let firstCut = cutPoints.first {
            if firstCut.frame > 0 {
                let openingAngle: MulticamAngleSpec
                if let prevID = firstCut.previousCameraID {
                    openingAngle = resolveAngle(cameraID: prevID)
                } else if let wide = angles.first(where: { $0.camera.role.localizedCaseInsensitiveContains("wide") }) {
                    openingAngle = wide
                } else {
                    openingAngle = angles[0]
                }
                segments.append(
                    CutSegment(
                        startFrame: 0,
                        endFrame: firstCut.frame,
                        angleID: openingAngle.angleID,
                        angleName: openingAngle.camera.angleDisplayName,
                        incomingTransitionStyle: .cut,
                        incomingDissolveSeconds: nil
                    )
                )
            }
            for i in cutPoints.indices {
                let cut = cutPoints[i]
                let endFrame = (i + 1 < cutPoints.count) ? cutPoints[i + 1].frame : totalFrames
                guard endFrame > cut.frame else { continue }
                segments.append(
                    CutSegment(
                        startFrame: cut.frame,
                        endFrame: endFrame,
                        angleID: cut.angle.angleID,
                        angleName: cut.angle.camera.angleDisplayName,
                        incomingTransitionStyle: cut.style,
                        incomingDissolveSeconds: cut.dissolveSeconds
                    )
                )
            }
        }
        if segments.isEmpty {
            segments.append(
                CutSegment(
                    startFrame: 0,
                    endFrame: totalFrames,
                    angleID: angles[0].angleID,
                    angleName: angles[0].camera.angleDisplayName,
                    incomingTransitionStyle: .cut,
                    incomingDissolveSeconds: nil
                )
            )
        }

        // Compute bounded, strictly non-overlapping <transition> dissolves between adjacent <mc-clip> segments.
        // Whenever a segment has dissolves on BOTH its start and end boundaries, reserve non-overlapping
        // half-budgets so consecutive dissolves can never overlap each other.
        var dissolvesBySegmentIndex: [Int: EmittedDissolve] = [:]
        var hasIncomingDissolve = Array(repeating: false, count: segments.count)
        var hasOutgoingDissolve = Array(repeating: false, count: segments.count)
        for i in 1..<segments.count where segments[i].incomingTransitionStyle == .dissolve {
            hasIncomingDissolve[i] = true
            hasOutgoingDissolve[i - 1] = true
        }
        var incomingBudget = Array(repeating: 0, count: segments.count)
        var outgoingBudget = Array(repeating: 0, count: segments.count)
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
            let requestedSeconds = incoming.incomingDissolveSeconds ?? 0.5
            let rawFrames = Int((requestedSeconds * exactFPS).rounded())
            let dissolveFrames = min(max(2, rawFrames), maxHalf * 2)
            let halfBefore = dissolveFrames / 2
            let offsetFrame = incoming.startFrame - halfBefore
            guard offsetFrame >= outgoing.startFrame else { continue }
            dissolvesBySegmentIndex[i] = EmittedDissolve(offsetFrame: offsetFrame, durationFrames: dissolveFrames)
        }

        let hasDissolveEffect = !dissolvesBySegmentIndex.isEmpty
        var nextResourceIndex = 2
        func allocateResourceID() -> String {
            defer { nextResourceIndex += 1 }
            return "r\(nextResourceIndex)"
        }

        // Allocate deduplicated <asset> resources whenever real clip paths are known for angles.
        var assetIDByAngleID: [String: String] = [:]
        var assetLines: [String] = []
        let totalDurationStr = formatRationalTime(frames: totalFrames, frameValue: frameValue, frameTimescale: frameTimescale)
        for spec in angles {
            guard let clipRef = spec.clipRef else { continue }
            let assetID = allocateResourceID()
            assetIDByAngleID[spec.angleID] = assetID
            let clipName = clipRef.fileURL.deletingPathExtension().lastPathComponent
            let canonicalPath = clipRef.fileURL.standardizedFileURL.path
            let assetUID = deterministicUID(seed: "stagecam-asset|\(take.id.uuidString)|\(spec.angleID)|\(canonicalPath)")
            let assetFrames: Int
            if let dur = clipRef.durationSeconds, dur.isFinite, dur > 0 {
                assetFrames = max(1, Int((dur * exactFPS).rounded()))
            } else {
                assetFrames = totalFrames
            }
            let assetDurStr = formatRationalTime(frames: assetFrames, frameValue: frameValue, frameTimescale: frameTimescale)
            var attrs: [String] = [
                #"id="\#(assetID)""#,
                #"name="\#(xmlEscape(clipName))""#,
                #"uid="\#(assetUID)""#,
                #"start="0s""#,
                #"duration="\#(assetDurStr)""#,
                #"hasVideo="1""#,
                #"format="r1""#,
            ]
            if clipRef.hasAudio {
                let sr = clipRef.audioSampleRate ?? 48_000
                let ch = clipRef.audioChannels ?? 2
                attrs.append(#"hasAudio="1""#)
                attrs.append(#"audioSources="1""#)
                attrs.append(#"audioChannels="\#(ch)""#)
                attrs.append(#"audioRate="\#(sr)""#)
            }
            let srcURL = clipRef.fileURL.standardizedFileURL.absoluteString
            assetLines.append("    <asset \(attrs.joined(separator: " "))>")
            assetLines.append(#"      <media-rep kind="original-media" src="\#(xmlEscape(srcURL))"/>"#)
            if includeStudioMetadata {
                appendStudioMetadataXML(spec.studioMetadata, indent: "      ", to: &assetLines)
            }
            assetLines.append("    </asset>")
        }

        let dissolveEffectID: String = hasDissolveEffect ? allocateResourceID() : ""
        let multicamMediaID = allocateResourceID()
        let multicamName = "\(take.displayTitle) — Multicam"
        let multicamUID = deterministicUID(seed: "stagecam-take-multicam|\(take.id.uuidString)|\(take.displayTitle)")

        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<!DOCTYPE fcpxml>"#,
            #"<fcpxml version="1.11">"#,
            "  <resources>",
            #"    <format id="r1" name="FFVideoFormat1080p\#(formatSuffix)" frameDuration="\#(frameDuration)" width="1920" height="1080"/>"#,
        ]
        lines.append(contentsOf: assetLines)
        if hasDissolveEffect {
            lines.append(
                #"    <effect id="\#(dissolveEffectID)" name="Cross Dissolve" uid="\#(crossDissolveUID)"/>"#
            )
        }
        lines.append(#"    <media id="\#(multicamMediaID)" name="\#(xmlEscape(multicamName))" uid="\#(multicamUID)">"#)
        lines.append(#"      <multicam format="r1" tcStart="0s" tcFormat="\#(tcFormat)" renderColorSpace="Rec. 709">"#)
        for spec in angles {
            lines.append(#"        <mc-angle name="\#(xmlEscape(spec.camera.angleDisplayName))" angleID="\#(spec.angleID)">"#)
            if let assetID = assetIDByAngleID[spec.angleID], let clipRef = spec.clipRef {
                let clipName = clipRef.fileURL.deletingPathExtension().lastPathComponent
                let clipFrames: Int
                if let dur = clipRef.durationSeconds, dur.isFinite, dur > 0 {
                    clipFrames = max(1, Int((dur * exactFPS).rounded()))
                } else {
                    clipFrames = totalFrames
                }
                let clipDurStr = formatRationalTime(frames: clipFrames, frameValue: frameValue, frameTimescale: frameTimescale)
                lines.append(#"          <asset-clip ref="\#(assetID)" offset="0s" name="\#(xmlEscape(clipName))" start="0s" duration="\#(clipDurStr)" format="r1" tcFormat="\#(tcFormat)">"#)
                lines.append("            <note>\(xmlEscape(spec.note))</note>")
                if includeStudioMetadata {
                    appendStudioMetadataXML(spec.studioMetadata, indent: "            ", to: &lines)
                }
                lines.append("          </asset-clip>")
            } else {
                lines.append(#"          <gap name="\#(xmlEscape(spec.camera.angleDisplayName))" offset="0s" duration="\#(totalDurationStr)" start="0s">"#)
                lines.append("            <note>\(xmlEscape(spec.note))</note>")
                if includeStudioMetadata {
                    appendStudioMetadataXML(spec.studioMetadata, indent: "            ", to: &lines)
                }
                lines.append("          </gap>")
            }
            lines.append("        </mc-angle>")
        }
        lines.append("      </multicam>")
        lines.append("    </media>")
        lines.append("  </resources>")

        let resolvedRanges: [ResolvedFCPXMLRange?] = take.markers.map { marker in
            resolvedFCPXMLRange(for: marker, exactFPS: exactFPS, maxEndFrame: recordedFrameLimit)
        }

        // Linear-time indexing for point markers, director cues, and overlapping keyword ranges:
        // 1. Bucket point markers into their unique containing segment via monotonic cursor + binary
        //    search, preserving exact original `take.markers` emission order within every segment.
        struct IndexedPointMarker {
            let startFrame: Int
            let marker: ShowCueMarker
            let resolvedRange: ResolvedFCPXMLRange?
        }
        var markersBySegment: [[IndexedPointMarker]] = Array(repeating: [], count: segments.count)
        let maxMarkerFrame = max(0, recordedFrameLimit - 1)
        var lastMarkerSegmentIdx = 0
        for (marker, resolvedRange) in zip(take.markers, resolvedRanges) {
            let safeElapsed = clampSeconds(marker.elapsedSeconds)
            let startFrame = min(
                max(0, Int((safeElapsed * exactFPS).rounded())),
                maxMarkerFrame
            )
            if let segIdx = segmentIndex(containing: startFrame, in: segments, hint: lastMarkerSegmentIdx) {
                lastMarkerSegmentIdx = segIdx
                markersBySegment[segIdx].append(
                    IndexedPointMarker(
                        startFrame: startFrame,
                        marker: marker,
                        resolvedRange: resolvedRange
                    )
                )
            }
        }

        // 2. Sort ranged keywords by `(startFrame, originalIndex)` for a single forward sweep across
        //    monotonic segments while keeping active overlapping slices in original marker order.
        struct IndexedKeywordRange {
            let originalIndex: Int
            let marker: ShowCueMarker
            let startFrame: Int
            let endFrame: Int
        }
        var sortedKeywords: [IndexedKeywordRange] = []
        for (idx, pair) in zip(take.markers, resolvedRanges).enumerated() {
            guard let resolvedRange = pair.1 else { continue }
            sortedKeywords.append(
                IndexedKeywordRange(
                    originalIndex: idx,
                    marker: pair.0,
                    startFrame: resolvedRange.startFrame,
                    endFrame: resolvedRange.startFrame + resolvedRange.durationFrames
                )
            )
        }
        sortedKeywords.sort { lhs, rhs in
            if lhs.startFrame != rhs.startFrame { return lhs.startFrame < rhs.startFrame }
            return lhs.originalIndex < rhs.originalIndex
        }

        lines.append("  <library>")
        lines.append(#"    <event name="\#(xmlEscape(take.displayTitle))">"#)
        lines.append(#"      <project name="\#(xmlEscape(take.displayTitle)) — \#(ShowTakeISO8601Codec.formatWholeSeconds(take.startedAtUTC))">"#)
        lines.append(
            #"        <sequence format="r1" duration="\#(totalDurationStr)" tcStart="0s" tcFormat="\#(tcFormat)" audioLayout="stereo" audioRate="48k">"#
        )
        lines.append("          <spine>")

        // 3. Single forward sweep cursors for `indexedCues` (already sorted by `(frame, index)`)
        //    and `sortedKeywords`.
        var cueCursor = 0
        var nextKeywordIdx = 0
        var activeKeywords: [IndexedKeywordRange] = []

        for (segIdx, seg) in segments.enumerated() {
            if let dissolve = dissolvesBySegmentIndex[segIdx] {
                let transOffset = formatRationalTime(frames: dissolve.offsetFrame, frameValue: frameValue, frameTimescale: frameTimescale, zeroAsZeroS: true)
                let transDur = formatRationalTime(frames: dissolve.durationFrames, frameValue: frameValue, frameTimescale: frameTimescale)
                lines.append(
                    #"            <transition name="Cross Dissolve" offset="\#(transOffset)" duration="\#(transDur)">"#
                )
                lines.append(
                    #"              <filter-video ref="\#(dissolveEffectID)" name="Cross Dissolve"/>"#
                )
                lines.append("            </transition>")
            }

            let clipTimeStr = formatRationalTime(frames: seg.startFrame, frameValue: frameValue, frameTimescale: frameTimescale, zeroAsZeroS: true)
            let clipDurStr = formatRationalTime(frames: seg.durationFrames, frameValue: frameValue, frameTimescale: frameTimescale)
            let clipName = "\(take.displayTitle) — \(seg.angleName)"
            lines.append(
                #"            <mc-clip ref="\#(multicamMediaID)" offset="\#(clipTimeStr)" name="\#(xmlEscape(clipName))" start="\#(clipTimeStr)" duration="\#(clipDurStr)">"#
            )

            // Emit <mc-source> FIRST (required by FCPXML v1.11 DTD) with continuous master audio.
            if seg.angleID == masterAudioAngle.angleID {
                lines.append(#"              <mc-source angleID="\#(seg.angleID)" srcEnable="all"/>"#)
            } else {
                lines.append(#"              <mc-source angleID="\#(seg.angleID)" srcEnable="video"/>"#)
                lines.append(#"              <mc-source angleID="\#(masterAudioAngle.angleID)" srcEnable="audio"/>"#)
            }

            // Emit typed cue markers whose start frame lies in [seg.startFrame, seg.endFrame).
            for item in markersBySegment[segIdx] {
                let marker = item.marker
                let startFrame = item.startFrame
                let startTimeStr = formatRationalTime(frames: startFrame, frameValue: frameValue, frameTimescale: frameTimescale)
                let markerValue = fcpxmlMarkerValue(for: marker)
                let noteText = fcpxmlMarkerNote(for: marker, resolvedRange: item.resolvedRange)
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

            // Emit live director / switcher cut markers falling inside this <mc-clip> segment (linear sweep).
            while cueCursor < indexedCues.count && indexedCues[cueCursor].frame < seg.startFrame {
                cueCursor += 1
            }
            while cueCursor < indexedCues.count && indexedCues[cueCursor].frame < seg.endFrame {
                let entry = indexedCues[cueCursor]
                let entryStartStr = formatRationalTime(frames: entry.frame, frameValue: frameValue, frameTimescale: frameTimescale)
                let noteText = entry.cue.fcpxmlMarkerNote
                let noteAttr = noteText.isEmpty ? "" : #" note="\#(xmlEscape(noteText))""#
                lines.append(
                    #"              <marker start="\#(entryStartStr)" duration="\#(frameDuration)" value="\#(xmlEscape(entry.cue.fcpxmlMarkerValue))"\#(noteAttr)/>"#
                )
                cueCursor += 1
            }

            // Emit ranged typed cue <keyword> slices intersecting this <mc-clip> segment (active-interval sweep).
            if !activeKeywords.isEmpty {
                activeKeywords.removeAll { $0.endFrame <= seg.startFrame }
            }
            while nextKeywordIdx < sortedKeywords.count && sortedKeywords[nextKeywordIdx].startFrame < seg.endFrame {
                let candidate = sortedKeywords[nextKeywordIdx]
                nextKeywordIdx += 1
                if candidate.endFrame > seg.startFrame {
                    // Maintain ascending `originalIndex` order so emission order is 100% identical
                    // to scanning `take.markers` sequentially.
                    if let last = activeKeywords.last, last.originalIndex > candidate.originalIndex {
                        let insertPos = activeKeywords.firstIndex { $0.originalIndex > candidate.originalIndex }
                            ?? activeKeywords.endIndex
                        activeKeywords.insert(candidate, at: insertPos)
                    } else {
                        activeKeywords.append(candidate)
                    }
                }
            }
            for kw in activeKeywords {
                let clippedStart = max(kw.startFrame, seg.startFrame)
                let clippedEnd = min(kw.endFrame, seg.endFrame)
                guard clippedEnd > clippedStart else { continue }
                let kwStartStr = formatRationalTime(frames: clippedStart, frameValue: frameValue, frameTimescale: frameTimescale)
                let kwDurStr = formatRationalTime(frames: clippedEnd - clippedStart, frameValue: frameValue, frameTimescale: frameTimescale)
                let keywordValue = kw.marker.effectiveCueType.fcpxmlKeywordValue
                let keywordNote = fcpxmlKeywordNote(for: kw.marker, keywordValue: keywordValue)
                let noteAttr = keywordNote.map { #" note="\#(xmlEscape($0))""# } ?? ""
                lines.append(
                    #"              <keyword start="\#(kwStartStr)" duration="\#(kwDurStr)" value="\#(xmlEscape(keywordValue))"\#(noteAttr)/>"#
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

    private static func segmentIndex(
        containing frame: Int,
        in segments: [CutSegment],
        hint: Int
    ) -> Int? {
        guard !segments.isEmpty else { return nil }
        if hint >= 0 && hint < segments.count {
            let h = segments[hint]
            if frame >= h.startFrame && frame < h.endFrame {
                return hint
            }
            let nextHint = hint + 1
            if nextHint < segments.count {
                let n = segments[nextHint]
                if frame >= n.startFrame && frame < n.endFrame {
                    return nextHint
                }
            }
        }
        var lo = 0
        var hi = segments.count - 1
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            let seg = segments[mid]
            if frame < seg.startFrame {
                hi = mid - 1
            } else if frame >= seg.endFrame {
                lo = mid + 1
            } else {
                return mid
            }
        }
        return nil
    }

}
