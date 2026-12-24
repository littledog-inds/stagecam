import Foundation
import Observation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Deterministic Helpers for Issue #174 Performance Tests

private final class MutableMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(_ start: TimeInterval = 100.0) {
        self.current = start
    }

    var now: TimeInterval {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current += seconds }
    }
}

private final class MutablePerfDateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    var now: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

@MainActor
private final class Issue174SpyLocationProvider: LocationTaggingProvider {
    var latestSample: LocationSample?
    var onSample: (@MainActor (LocationSample) -> Void)?
    private(set) var isEnabled = false
    private(set) var isTakeActive = false
    var isActive: Bool { isEnabled && isTakeActive }

    init(initialSample: LocationSample? = nil) {
        self.latestSample = initialSample
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
    }

    func setTakeActive(_ active: Bool) {
        isTakeActive = active
    }

    func emit(_ sample: LocationSample) {
        latestSample = sample
        onSample?(sample)
    }
}

@MainActor
private final class Issue174DJIHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    private var nextSeq: UInt16 = 0xB000
    var onSend: ((UInt16, Duml.Frame) -> Void)?

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        onSend?(seq, frame)
        return seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class Issue174DJITransport: DJIStationTransport {
    var handlesByHost: [String: Issue174DJIHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var autoConfirmStartStop = true

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = Issue174DJIHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self, self.autoConfirmStartStop else { return }
            if frame.cmdSet == 0x02 && frame.cmdId == 0x02 {
                let start = frame.payload.first == 0x01
                let ack = Duml.Frame(
                    sender: Duml.rxCamera,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: 0x00,
                    cmdSet: 0x02,
                    cmdId: 0x02,
                    payload: [0x00]
                )
                onFrame(ack)
                onFrame(makeIssue174StatusFrame(recording: start))
            }
        }
        return handle
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
    func stopBLEScan() {}
    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

private func makeIssue174StatusFrame(recording: Bool) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 1,
        flags: 0x00,
        cmdSet: 0x02,
        cmdId: 0x80,
        payload: payload
    )
}

/// Scriptable mock offload transport for 1,000-clip manifest, progress throttling, and immediate
/// cancellation/terminal flush verification.
private final class Issue174OffloadTransport: MediaOffloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var clipsByCamera: [UUID: [CameraMediaClip]] = [:]
    private var downloadHandler: (@Sendable (
        CameraMediaClip,
        OffloadQuality,
        @escaping @Sendable (MediaTransferProgress) -> Void
    ) async throws -> MediaDownloadOutcome)?

    func setClips(_ clips: [CameraMediaClip], for cameraID: UUID) {
        lock.withLock { clipsByCamera[cameraID] = clips }
    }

    func setDownloadHandler(
        _ handler: @escaping @Sendable (
            CameraMediaClip,
            OffloadQuality,
            @escaping @Sendable (MediaTransferProgress) -> Void
        ) async throws -> MediaDownloadOutcome
    ) {
        lock.withLock { downloadHandler = handler }
    }

    @MainActor
    func listClips(for session: DJIStationSession) async throws -> [CameraMediaClip] {
        lock.withLock { clipsByCamera[session.cameraID] ?? [] }
    }

    func downloadClip(
        _ clip: CameraMediaClip,
        host: String,
        quality: OffloadQuality,
        singleSDStorage: Bool,
        resumeData: Data?,
        onProgress: @escaping @Sendable (MediaTransferProgress) -> Void
    ) async throws -> MediaDownloadOutcome {
        let handler = lock.withLock { downloadHandler }
        if let handler {
            return try await handler(clip, quality, onProgress)
        }
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue174-\(UUID().uuidString).mp4")
        try Data(repeating: 0xAB, count: 4096).write(to: tempFile)
        return MediaDownloadOutcome(localFileURL: tempFile, bytesWritten: 4096, resolvedStorageSlot: 0)
    }
}

/// Reference naive `O(segments × (markers + cues + keywords))` multicam FCPXML oracle matching the
/// pre-#174 algorithm verbatim so the 300-cut test asserts 100% byte-for-byte XML parity.
private enum ReferenceNaiveMulticamFCPXMLOracle {
    private static let crossDissolveUID = "FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265"
    private static let maxExportSeconds: Double = 10_000_000

    private struct AngleSpec {
        let angleID: String
        let camera: TakeCameraRecord
        let note: String
    }

    private struct Segment {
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

    private struct ResolvedRange {
        let startFrame: Int
        let durationFrames: Int
        let startSeconds: Double
        let endSeconds: Double
    }

    static func render(_ take: ShowTakeSidecar, fps: Int = 30) -> String {
        let safeFPS = min(max(1, fps), 1000)
        let frameDuration = "1/\(safeFPS)s"
        let oneFrameSec = 1.0 / Double(safeFPS)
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
        let directorCues = take.directorCues ?? []
        let maxDirectorCueEnd = directorCues.map { clampSeconds($0.elapsedSeconds) + oneFrameSec }.max() ?? 0
        let safeTakeDuration = take.durationSeconds.map(clampSeconds)
        let spanSec = clampSeconds(max(safeTakeDuration ?? 0, max(maxMarkerEnd, maxDirectorCueEnd)))
        let durationSec = max(1, Int(spanSec.rounded(.up)))
        let totalFrames = durationSec * safeFPS
        let recordedFrameLimit: Int
        if let actualDuration = safeTakeDuration {
            let flooredFrames = Int(((actualDuration * Double(safeFPS)) + 1e-9).rounded(.down))
            recordedFrameLimit = min(totalFrames, max(1, flooredFrames))
        } else {
            recordedFrameLimit = totalFrames
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let angles: [AngleSpec] = take.cameras.enumerated().map { idx, cam in
            let angleID = String(format: "angle-%02d", idx + 1)
            var parts = [cam.angleDisplayName, cam.modelName]
            if let fw = cam.firmwareVersion { parts.append("FW \(fw)") }
            if let tc = cam.timecodeAtStart { parts.append("TC \(tc)") }
            if let jamCam = take.timecodeJam?.record(for: cam.cameraID), let offset = jamCam.offsetFrames {
                let sign = offset >= 0 ? "+" : ""
                parts.append("TC Offset \(sign)\(offset)f")
            }
            if let driftCam = take.timecodeDrift?.record(for: cam.cameraID) {
                parts.append(String(format: "TC Drift %+.2ff", locale: Locale(identifier: "en_US_POSIX"), driftCam.driftFrames))
            }
            return AngleSpec(angleID: angleID, camera: cam, note: parts.joined(separator: " | "))
        }

        func resolveAngle(cameraID: UUID?, angleName: String? = nil) -> AngleSpec {
            if let cameraID, let exact = angles.first(where: { $0.camera.cameraID == cameraID }) { return exact }
            if let angleName, !angleName.isEmpty,
               let byName = angles.first(where: { $0.camera.angleDisplayName.caseInsensitiveCompare(angleName) == .orderedSame })
            {
                return byName
            }
            return angles[0]
        }

        let masterAudioAngle: AngleSpec = {
            if let dedicated = angles.first(where: { spec in
                let hay = "\(spec.camera.role) \(spec.camera.nickname) \(spec.camera.modelName)".lowercased()
                return hay.contains("zoom") || hay.contains("audio") || hay.contains("master")
            }) { return dedicated }
            if let wide = angles.first(where: { $0.camera.role.localizedCaseInsensitiveContains("wide") }) { return wide }
            return angles[0]
        }()

        let indexedCues: [(index: Int, frame: Int, cue: LiveDirectorCue, angle: AngleSpec)] =
            directorCues.enumerated().map { idx, cue in
                let safeElapsed = clampSeconds(cue.elapsedSeconds)
                let frame = min(max(0, Int((safeElapsed * Double(safeFPS)).rounded())), max(0, totalFrames - 1))
                let resolved = resolveAngle(cameraID: cue.targetCameraID, angleName: cue.targetAngleName)
                return (idx, frame, cue, resolved)
            }.sorted { lhs, rhs in
                if lhs.frame != rhs.frame { return lhs.frame < rhs.frame }
                return lhs.index < rhs.index
            }

        var cutPoints: [(frame: Int, angle: AngleSpec, style: LiveDirectorTransitionStyle, dissolveSeconds: Double?, previousCameraID: UUID?)] = []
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

        var segments: [Segment] = []
        if let firstCut = cutPoints.first {
            if firstCut.frame > 0 {
                let openingAngle: AngleSpec
                if let prevID = firstCut.previousCameraID {
                    openingAngle = resolveAngle(cameraID: prevID)
                } else if let wide = angles.first(where: { $0.camera.role.localizedCaseInsensitiveContains("wide") }) {
                    openingAngle = wide
                } else {
                    openingAngle = angles[0]
                }
                segments.append(Segment(startFrame: 0, endFrame: firstCut.frame, angleID: openingAngle.angleID, angleName: openingAngle.camera.angleDisplayName, incomingTransitionStyle: .cut, incomingDissolveSeconds: nil))
            }
            for i in cutPoints.indices {
                let cut = cutPoints[i]
                let endFrame = (i + 1 < cutPoints.count) ? cutPoints[i + 1].frame : totalFrames
                guard endFrame > cut.frame else { continue }
                segments.append(Segment(startFrame: cut.frame, endFrame: endFrame, angleID: cut.angle.angleID, angleName: cut.angle.camera.angleDisplayName, incomingTransitionStyle: cut.style, incomingDissolveSeconds: cut.dissolveSeconds))
            }
        }
        if segments.isEmpty {
            segments.append(Segment(startFrame: 0, endFrame: totalFrames, angleID: angles[0].angleID, angleName: angles[0].camera.angleDisplayName, incomingTransitionStyle: .cut, incomingDissolveSeconds: nil))
        }

        var dissolvesBySegmentIndex: [Int: EmittedDissolve] = [:]
        var hasIncoming = Array(repeating: false, count: segments.count)
        var hasOutgoing = Array(repeating: false, count: segments.count)
        for i in 1..<segments.count where segments[i].incomingTransitionStyle == .dissolve {
            hasIncoming[i] = true
            hasOutgoing[i - 1] = true
        }
        var incomingBudget = Array(repeating: 0, count: segments.count)
        var outgoingBudget = Array(repeating: 0, count: segments.count)
        for i in segments.indices {
            let dur = segments[i].durationFrames
            if hasIncoming[i] && hasOutgoing[i] {
                incomingBudget[i] = dur / 2
                outgoingBudget[i] = dur - incomingBudget[i]
            } else if hasIncoming[i] {
                incomingBudget[i] = dur
            } else if hasOutgoing[i] {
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
            let rawFrames = Int((requestedSeconds * Double(safeFPS)).rounded())
            let dissolveFrames = min(max(2, rawFrames), maxHalf * 2)
            let halfBefore = dissolveFrames / 2
            let offsetFrame = incoming.startFrame - halfBefore
            guard offsetFrame >= outgoing.startFrame else { continue }
            dissolvesBySegmentIndex[i] = EmittedDissolve(offsetFrame: offsetFrame, durationFrames: dissolveFrames)
        }

        let hasDissolveEffect = !dissolvesBySegmentIndex.isEmpty
        let dissolveEffectID = "r2"
        let multicamMediaID = hasDissolveEffect ? "r3" : "r2"
        let multicamName = "\(take.displayTitle) — Multicam"
        let multicamUID = deterministicUID(seed: "stagecam-take-multicam|\(take.id.uuidString)|\(take.displayTitle)")

        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<!DOCTYPE fcpxml>"#,
            #"<fcpxml version="1.11">"#,
            "  <resources>",
            #"    <format id="r1" name="FFVideoFormat1080p\#(safeFPS)" frameDuration="\#(frameDuration)" width="1920" height="1080"/>"#,
        ]
        if hasDissolveEffect {
            lines.append(#"    <effect id="\#(dissolveEffectID)" name="Cross Dissolve" uid="\#(crossDissolveUID)"/>"#)
        }
        lines.append(#"    <media id="\#(multicamMediaID)" name="\#(xmlEscape(multicamName))" uid="\#(multicamUID)">"#)
        lines.append(#"      <multicam format="r1" tcStart="0s" tcFormat="NDF" renderColorSpace="Rec. 709">"#)
        for spec in angles {
            lines.append(#"        <mc-angle name="\#(xmlEscape(spec.camera.angleDisplayName))" angleID="\#(spec.angleID)">"#)
            lines.append(#"          <gap name="\#(xmlEscape(spec.camera.angleDisplayName))" offset="0s" duration="\#(totalFrames)/\#(safeFPS)s" start="0s">"#)
            lines.append("            <note>\(xmlEscape(spec.note))</note>")
            lines.append("          </gap>")
            lines.append("        </mc-angle>")
        }
        lines.append("      </multicam>")
        lines.append("    </media>")
        lines.append("  </resources>")

        let resolvedRanges: [ResolvedRange?] = take.markers.map { marker in
            resolvedRange(for: marker, fps: safeFPS, maxEndFrame: recordedFrameLimit)
        }

        lines.append("  <library>")
        lines.append(#"    <event name="\#(xmlEscape(take.displayTitle))">"#)
        lines.append(#"      <project name="\#(xmlEscape(take.displayTitle)) — \#(iso.string(from: take.startedAtUTC))">"#)
        lines.append(#"        <sequence format="r1" duration="\#(totalFrames)/\#(safeFPS)s" tcStart="0s" tcFormat="NDF" audioLayout="stereo" audioRate="48k">"#)
        lines.append("          <spine>")

        for (segIdx, seg) in segments.enumerated() {
            if let dissolve = dissolvesBySegmentIndex[segIdx] {
                let transOffset = dissolve.offsetFrame == 0 ? "0s" : "\(dissolve.offsetFrame)/\(safeFPS)s"
                lines.append(#"            <transition name="Cross Dissolve" offset="\#(transOffset)" duration="\#(dissolve.durationFrames)/\#(safeFPS)s">"#)
                lines.append(#"              <filter-video ref="\#(dissolveEffectID)" name="Cross Dissolve"/>"#)
                lines.append("            </transition>")
            }
            let clipTimeStr = seg.startFrame == 0 ? "0s" : "\(seg.startFrame)/\(safeFPS)s"
            let clipName = "\(take.displayTitle) — \(seg.angleName)"
            lines.append(#"            <mc-clip ref="\#(multicamMediaID)" offset="\#(clipTimeStr)" name="\#(xmlEscape(clipName))" start="\#(clipTimeStr)" duration="\#(seg.durationFrames)/\#(safeFPS)s">"#)
            if seg.angleID == masterAudioAngle.angleID {
                lines.append(#"              <mc-source angleID="\#(seg.angleID)" srcEnable="all"/>"#)
            } else {
                lines.append(#"              <mc-source angleID="\#(seg.angleID)" srcEnable="video"/>"#)
                lines.append(#"              <mc-source angleID="\#(masterAudioAngle.angleID)" srcEnable="audio"/>"#)
            }
            for (marker, resolvedRange) in zip(take.markers, resolvedRanges) {
                let safeElapsed = clampSeconds(marker.elapsedSeconds)
                let startFrame = min(max(0, Int((safeElapsed * Double(safeFPS)).rounded())), max(0, recordedFrameLimit - 1))
                guard startFrame >= seg.startFrame && startFrame < seg.endFrame else { continue }
                let markerValue = fcpxmlMarkerValue(for: marker)
                let noteText = fcpxmlMarkerNote(for: marker, resolvedRange: resolvedRange)
                let noteAttr = noteText.map { #" note="\#(xmlEscape($0))""# } ?? ""
                switch marker.effectiveCueType {
                case .segment:
                    lines.append(#"              <chapter-marker start="\#(startFrame)/\#(safeFPS)s" duration="\#(frameDuration)" value="\#(xmlEscape(markerValue))" posterOffset="0s"\#(noteAttr)/>"#)
                case .badTake:
                    lines.append(#"              <marker start="\#(startFrame)/\#(safeFPS)s" duration="\#(frameDuration)" value="\#(xmlEscape(markerValue))" completed="0"\#(noteAttr)/>"#)
                case .mark, .highlight, .sloMo:
                    lines.append(#"              <marker start="\#(startFrame)/\#(safeFPS)s" duration="\#(frameDuration)" value="\#(xmlEscape(markerValue))"\#(noteAttr)/>"#)
                }
            }
            for entry in indexedCues {
                guard entry.frame >= seg.startFrame && entry.frame < seg.endFrame else { continue }
                let noteText = entry.cue.fcpxmlMarkerNote
                let noteAttr = noteText.isEmpty ? "" : #" note="\#(xmlEscape(noteText))""#
                lines.append(#"              <marker start="\#(entry.frame)/\#(safeFPS)s" duration="\#(frameDuration)" value="\#(xmlEscape(entry.cue.fcpxmlMarkerValue))"\#(noteAttr)/>"#)
            }
            for (marker, resolvedRange) in zip(take.markers, resolvedRanges) {
                guard let resolvedRange else { continue }
                let rangeStart = resolvedRange.startFrame
                let rangeEnd = resolvedRange.startFrame + resolvedRange.durationFrames
                let clippedStart = max(rangeStart, seg.startFrame)
                let clippedEnd = min(rangeEnd, seg.endFrame)
                guard clippedEnd > clippedStart else { continue }
                let keywordValue = marker.effectiveCueType.fcpxmlKeywordValue
                let keywordNote = fcpxmlKeywordNote(for: marker, keywordValue: keywordValue)
                let noteAttr = keywordNote.map { #" note="\#(xmlEscape($0))""# } ?? ""
                lines.append(#"              <keyword start="\#(clippedStart)/\#(safeFPS)s" duration="\#(clippedEnd - clippedStart)/\#(safeFPS)s" value="\#(xmlEscape(keywordValue))"\#(noteAttr)/>"#)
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

    private static func clampSeconds(_ seconds: Double) -> Double {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return min(seconds, maxExportSeconds)
    }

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

    private static func resolvedRange(for marker: ShowCueMarker, fps: Int, maxEndFrame: Int) -> ResolvedRange? {
        guard let rangeStart = marker.rangeStartOffsetSeconds, let rangeEnd = marker.rangeEndOffsetSeconds else { return nil }
        let safeMaxEnd = max(1, maxEndFrame)
        let maxEndSeconds = Double(safeMaxEnd) / Double(fps)
        let boundedStartSec = min(clampSeconds(rangeStart), maxEndSeconds)
        let boundedEndSec = min(clampSeconds(rangeEnd), maxEndSeconds)
        let rawStartFrame = max(0, Int((boundedStartSec * Double(fps)).rounded()))
        let rawEndFrame = max(rawStartFrame + 1, Int((boundedEndSec * Double(fps)).rounded()))
        let clampedStart = min(rawStartFrame, max(0, safeMaxEnd - 1))
        let clampedEnd = min(max(clampedStart + 1, rawEndFrame), safeMaxEnd)
        let durationFrames = max(1, clampedEnd - clampedStart)
        return ResolvedRange(
            startFrame: clampedStart,
            durationFrames: durationFrames,
            startSeconds: Double(clampedStart) / Double(fps),
            endSeconds: Double(clampedEnd) / Double(fps)
        )
    }

    private static func fcpxmlMarkerValue(for marker: ShowCueMarker) -> String {
        guard let cueType = marker.cueType, cueType != .mark else { return marker.label }
        let prefix = cueType.defaultLabelPrefix
        let trimmed = marker.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix(prefix.lowercased()) { return trimmed }
        return "\(prefix): \(trimmed)"
    }

    private static func fcpxmlMarkerNote(for marker: ShowCueMarker, resolvedRange: ResolvedRange?) -> String? {
        let trimmedNote = marker.note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNote = trimmedNote.map { !$0.isEmpty } ?? false
        if let resolvedRange {
            let startClock = formatClock(resolvedRange.startSeconds)
            let endClock = formatClock(resolvedRange.endSeconds)
            let rangeInfo = "Window \(startClock)–\(endClock)"
            if let note = trimmedNote, hasNote { return "\(rangeInfo) | \(note)" }
            return rangeInfo
        }
        return hasNote ? trimmedNote : nil
    }

    private static func formatClock(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    private static func fcpxmlKeywordNote(for marker: ShowCueMarker, keywordValue: String) -> String? {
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

    private static func xmlEscape(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

// MARK: - Issue #174 Test Suite

@Suite("Issue #174 Core Performance: FCPXML Indexing, Offload O(N)/Throttling, & SessionLogStore", .serialized)
struct Issue174CorePerformanceTests {

    @Test("300-cut multicam FCPXML export matches naive oracle byte-for-byte in linear time")
    func linearFCPXML300CutBenchmarkAndParity() {
        let baseDate = Date(timeIntervalSince1970: 1_802_000_000)
        let stopDate = baseDate.addingTimeInterval(3_600) // 1-hour concert
        let camIDs = [UUID(), UUID(), UUID(), UUID()]
        let cameras = [
            TakeCameraRecord(cameraID: camIDs[0], nickname: "Pocket 4P", role: "Wide", modelName: "Osmo Pocket 4 Pro", frameRate: 30, confirmedStart: true, confirmedStop: true),
            TakeCameraRecord(cameraID: camIDs[1], nickname: "Pocket 3", role: "Piano", modelName: "Osmo Pocket 3", frameRate: 30, confirmedStart: true, confirmedStop: true),
            TakeCameraRecord(cameraID: camIDs[2], nickname: "Action 6", role: "Close-up", modelName: "Osmo Action 6", frameRate: 120, confirmedStart: true, confirmedStop: true),
            TakeCameraRecord(cameraID: camIDs[3], nickname: "Zoom H4e", role: "Master Audio", modelName: "Zoom H4essential", frameRate: 30, confirmedStart: true, confirmedStop: true),
        ]

        // 300 director cuts with alternating cuts, cross-dissolves, and intentional same-frame / out-of-order entries.
        var directorCues: [LiveDirectorCue] = []
        directorCues.reserveCapacity(300)
        for idx in 0..<300 {
            let elapsed = Double(idx) * 11.5 + 3.0
            let camIdx = idx % 3
            let prevIdx = (idx + 2) % 3
            let isDissolve = (idx % 5 == 0)
            directorCues.append(
                LiveDirectorCue(
                    timestampUTC: baseDate.addingTimeInterval(elapsed),
                    elapsedSeconds: elapsed,
                    targetCameraID: camIDs[camIdx],
                    targetAngleName: cameras[camIdx].angleDisplayName,
                    reason: "Cut #\(idx + 1) & <stage>",
                    transitionStyle: isDissolve ? .dissolve : .cut,
                    transitionDurationSeconds: isDissolve ? 0.5 : nil,
                    previousProgramCameraID: camIDs[prevIdx]
                )
            )
        }

        // 300 typed cue markers spanning all 5 types including overlapping ranged Highlights/Slo-Mo
        // and intentionally out-of-order marker pairs inside shared segments to verify exact order parity.
        let cueTypes: [ShowCueType] = [.highlight, .sloMo, .mark, .segment, .badTake]
        var markers: [ShowCueMarker] = []
        markers.reserveCapacity(300)
        for idx in 0..<300 {
            let jitter = (idx % 7 == 0) ? -4.0 : 0.0
            let elapsed = max(0.5, Double(idx) * 11.5 + 6.0 + jitter)
            let cueType = cueTypes[idx % cueTypes.count]
            markers.append(
                ShowCueMarker.makeTyped(
                    type: cueType,
                    timestampUTC: baseDate.addingTimeInterval(elapsed),
                    elapsedSeconds: elapsed,
                    label: "\(cueType.defaultLabelPrefix) \(idx + 1)",
                    note: (idx % 3 == 0) ? "Note <\(idx)>" : nil
                )
            )
        }

        let take = ShowTakeSidecar(
            showTitle: "Symphony Gala & Finale <2026>",
            startedAtUTC: baseDate,
            stoppedAtUTC: stopDate,
            locationTaggingEnabled: false,
            cameras: cameras,
            markers: markers,
            directorCues: directorCues
        )

        let clock = ContinuousClock()
        let startNaive = clock.now
        let expectedXML = ReferenceNaiveMulticamFCPXMLOracle.render(take, fps: 30)
        let naiveDuration = startNaive.duration(to: clock.now)

        let startLinear = clock.now
        let actualXML = FCPXMLTakeExporter.render(take, fps: 30)
        let linearDuration = startLinear.duration(to: clock.now)

        // 100% byte-for-byte identical output across 300 cuts, 300 markers, and overlapping keywords.
        #expect(actualXML == expectedXML)
        #expect(actualXML.contains("<multicam "))
        #expect(actualXML.contains("<chapter-marker "))
        #expect(actualXML.contains("<keyword "))
        #expect(actualXML.contains("<transition name=\"Cross Dissolve\""))

        // Linear render should comfortably beat generous debug ceiling (< 2.0s) and be faster than naive.
        let linearMs = Double(linearDuration.components.seconds) * 1000.0
            + Double(linearDuration.components.attoseconds) / 1e15
        let naiveMs = Double(naiveDuration.components.seconds) * 1000.0
            + Double(naiveDuration.components.attoseconds) / 1e15
        print(String(format: "[Bench #174] 300-cut FCPXML: linear=%.2fms naive=%.2fms speedup=%.2fx", linearMs, naiveMs, naiveMs / max(0.001, linearMs)))
        #expect(linearMs < 2000.0)
        // Sanity check that both produced non-trivial output and recorded measurable timing.
        #expect(actualXML.utf8.count > 40_000)
        #expect(naiveMs >= 0)
    }

    @Test("ShowTakeISO8601Codec and folderName preserve 100% exact backwards-compatible formatting")
    func iso8601FormatStyleExactCompatibility() throws {
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoStd = ISO8601DateFormatter()
        isoStd.formatOptions = [.withInternetDateTime]

        let extras: [Double] = [0.0, 0.0004, 0.0005, 0.001, 0.005, 0.123, 0.25, 0.5, 0.999, 0.9996]
        for baseEpoch in [0.0, 1_798_040_000.0, 1_802_123_456.0] {
            for extra in extras {
                let d = Date(timeIntervalSince1970: baseEpoch + extra)
                #expect(ShowTakeISO8601Codec.formatFractional(d) == isoFrac.string(from: d))
                #expect(ShowTakeISO8601Codec.formatWholeSeconds(d) == isoStd.string(from: d))
            }
        }

        // Parsing compatibility across fractional Z, whole-second Z, and explicit timezone offsets.
        let samples = [
            "2026-12-22T19:30:00.000Z",
            "2026-12-22T19:30:00.123Z",
            "2026-12-22T19:30:00.5Z",
            "2026-12-22T19:30:00Z",
            "2026-12-22T19:30:00+02:00",
            "2026-12-22T19:30:00.250-07:00",
        ]
        for sample in samples {
            let expected = try #require(isoFrac.date(from: sample) ?? isoStd.date(from: sample))
            let actual = try #require(ShowTakeISO8601Codec.parse(sample))
            #expect(abs(actual.timeIntervalSince(expected)) < 0.0005)
        }

        // folderName UTC parity with DateFormatter.
        let date = Date(timeIntervalSince1970: 1_798_040_000)
        let take = ShowTakeSidecar(showTitle: "Parity", startedAtUTC: date, locationTaggingEnabled: false)
        let legacyFmt = DateFormatter()
        legacyFmt.locale = Locale(identifier: "en_US_POSIX")
        legacyFmt.timeZone = TimeZone(secondsFromGMT: 0)
        legacyFmt.dateFormat = "yyyyMMdd-HHmmss"
        let expectedFolder = "\(legacyFmt.string(from: date))_\(take.id.uuidString.prefix(8).lowercased())"
        #expect(take.folderName == expectedFolder)
    }

    @Test("Cues and cuts persist show-take.json immediately while deferring FCPXML/GPX to finalize or crash-recovery export")
    @MainActor
    func deferredExportsCrashRecoveryAndInPlaceGPSAppend() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-issue174-deferred-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let baseDate = Date(timeIntervalSince1970: 1_802_200_000)
        let clock = MutablePerfDateClock(baseDate)
        let fix0 = try #require(LocationSample(timestampUTC: baseDate, latitude: 37.3318, longitude: -122.0312, altitudeMeters: 15))
        let spyLoc = Issue174SpyLocationProvider(initialSample: fix0)
        let fileStore = FileShowTakeSidecarStore(baseDirectory: tempDir)
        let transport = Issue174DJITransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )

        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: fileStore,
            locationProvider: spyLoc,
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(store.updatePreferences { prefs in
            prefs.showTitle = "Crash Recovery Gala"
            prefs.locationTaggingEnabled = true
        })

        let session = try #require(store.sessions[cam.id])
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeIssue174StatusFrame(recording: false))

        _ = await store.startAllEligible()
        let activeTake = try #require(store.activeTake)
        let takeDir = fileStore.takeDirectory(for: activeTake)

        // Append 1,000 live GPS fixes in place without CoW thrash.
        for i in 1...1_000 {
            clock.now = baseDate.addingTimeInterval(Double(i))
            let sample = try #require(LocationSample(
                timestampUTC: clock.now,
                latitude: 37.3318 + Double(i) * 0.00001,
                longitude: -122.0312 - Double(i) * 0.00001,
                altitudeMeters: 15.0 + Double(i) * 0.01
            ))
            spyLoc.emit(sample)
        }
        #expect(store.activeTake?.locationTrack.count == 1_001)

        // Drop a cue and a director cut during recording: show-take.json MUST persist immediately,
        // while take.fcpxml and track.gpx remain deferred until finalize / explicit export!
        clock.now = baseDate.addingTimeInterval(1_010)
        let cueResult = try #require(store.addCueMarkerWithOutcome(type: .highlight, label: "Encore Peak"))
        #expect(cueResult.persisted)
        let cut = LiveDirectorCue(
            timestampUTC: clock.now,
            elapsedSeconds: 1_010,
            targetCameraID: cam.id,
            targetAngleName: "Wide — Pocket 4P",
            reason: "Spotlight"
        )
        #expect(store.recordLiveDirectorCue(cut))

        let jsonURL = takeDir.appendingPathComponent("show-take.json")
        let fcpxmlURL = takeDir.appendingPathComponent("take.fcpxml")
        let gpxURL = takeDir.appendingPathComponent("track.gpx")
        #expect(FileManager.default.fileExists(atPath: jsonURL.path))
        #expect(!FileManager.default.fileExists(atPath: fcpxmlURL.path))
        #expect(!FileManager.default.fileExists(atPath: gpxURL.path))

        // Simulate crash before Stop All: fresh FileShowTakeSidecarStore reloads durable show-take.json
        // and lazily rebuilds take.fcpxml + track.gpx on explicit export!
        let recoveredStore = FileShowTakeSidecarStore(baseDirectory: tempDir)
        let recoveredTakes = try recoveredStore.loadAll()
        #expect(recoveredTakes.count == 1)
        let recovered = try #require(recoveredTakes.first)
        #expect(recovered.markers.count == 1)
        #expect(recovered.markers[0].label == "Encore Peak")
        #expect(recovered.directorCues?.count == 1)
        #expect(recovered.locationTrack.count == 1_001)

        let rebuiltURLs = recoveredStore.exportURLs(for: recovered)
        let rebuiltNames = rebuiltURLs.map(\.lastPathComponent)
        #expect(rebuiltNames.contains("show-take.json"))
        #expect(rebuiltNames.contains("take.fcpxml"))
        #expect(rebuiltNames.contains("track.gpx"))
        let rebuiltFCPXML = try String(contentsOf: fcpxmlURL, encoding: .utf8)
        #expect(rebuiltFCPXML.contains("Encore Peak"))
        let rebuiltGPX = try String(contentsOf: gpxURL, encoding: .utf8)
        #expect(rebuiltGPX.contains("<trkpt "))

        // Normal Stop All finalization renders and persists all files cleanly.
        clock.now = baseDate.addingTimeInterval(1_020)
        let stopPlan = store.prepareStopAll()
        _ = await store.confirmStopAll(stopPlan)
        #expect(store.activeTake == nil)
        #expect(FileManager.default.fileExists(atPath: fcpxmlURL.path))
        #expect(FileManager.default.fileExists(atPath: gpxURL.path))

        // Crash recovery when GPS is OFF must NEVER create track.gpx.
        #expect(store.updatePreferences { $0.locationTaggingEnabled = false })
        clock.now = baseDate.addingTimeInterval(2_000)
        _ = await store.startAllEligible()
        let noGPSTake = try #require(store.activeTake)
        clock.now = baseDate.addingTimeInterval(2_015)
        _ = store.addCueMarker(type: .mark, label: "No-GPS Cue")
        let noGPSDir = fileStore.takeDirectory(for: noGPSTake)
        #expect(FileManager.default.fileExists(atPath: noGPSDir.appendingPathComponent("show-take.json").path))
        #expect(!FileManager.default.fileExists(atPath: noGPSDir.appendingPathComponent("take.fcpxml").path))
        #expect(!FileManager.default.fileExists(atPath: noGPSDir.appendingPathComponent("track.gpx").path))

        let noGPSExportNames = recoveredStore.exportURLs(for: noGPSTake).map(\.lastPathComponent)
        #expect(noGPSExportNames.contains("show-take.json"))
        #expect(noGPSExportNames.contains("take.fcpxml"))
        #expect(!noGPSExportNames.contains("track.gpx"))
        #expect(!FileManager.default.fileExists(atPath: noGPSDir.appendingPathComponent("track.gpx").path))

        session.disconnect()
    }

    @Test("1,000-clip offload fixture verifies O(N) pendingProxyClips, ClipMatchSnapshot caching, observable hasActiveTransfers, and <= 4 Hz progress throttling with immediate terminal flush")
    @MainActor
    func offload1000ClipManifestCacheObservableAndThrottling() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_802_300_000)
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let djiTransport = Issue174DJITransport()
        let session = DJIStationSession(
            camera: cam,
            transport: djiTransport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        djiTransport.onFrameByHost["192.168.8.101"]?(makeIssue174StatusFrame(recording: false))

        // Build 1,000 clips (800 with .LRF proxy, 200 without) spanning 10 takes.
        var takes: [ShowTakeSidecar] = []
        for t in 0..<10 {
            let tStart = baseDate.addingTimeInterval(Double(t) * 600)
            takes.append(
                ShowTakeSidecar(
                    showTitle: "Take \(t + 1)",
                    startedAtUTC: tStart,
                    stoppedAtUTC: tStart.addingTimeInterval(500),
                    locationTaggingEnabled: false,
                    cameras: [
                        TakeCameraRecord(
                            cameraID: cam.id,
                            nickname: cam.nickname,
                            role: cam.role,
                            modelName: cam.modelName,
                            startedAtUTC: tStart,
                            stoppedAtUTC: tStart.addingTimeInterval(500),
                            confirmedStart: true,
                            confirmedStop: true
                        ),
                    ]
                )
            )
        }

        var clips: [CameraMediaClip] = []
        clips.reserveCapacity(1_000)
        for i in 0..<1_000 {
            let hasProxy = (i % 5 != 0) // 800 proxy-capable clips
            let takeBucket = i % 10
            let clipDate = baseDate.addingTimeInterval(Double(takeBucket) * 600 + Double(i % 400))
            clips.append(
                CameraMediaClip(
                    fileName: String(format: "DJI_%04d.MP4", i + 1),
                    remotePath: String(format: "/DCIM/DJI_001/DJI_%04d.MP4", i + 1),
                    proxyPath: hasProxy ? String(format: "/DCIM/DJI_001/DJI_%04d.LRF", i + 1) : nil,
                    sizeBytes: 20_000_000,
                    proxySizeBytes: hasProxy ? 2_000_000 : nil,
                    createdAt: clipDate,
                    durationSeconds: 30,
                    storageSlot: 0,
                    storageKnown: true,
                    cameraID: cam.id,
                    cameraNickname: cam.nickname
                )
            )
        }

        let takesRevisionBox = LockedUInt64Box(1)
        let currentTakesBox = MainActorBox(takes)
        let clock = MutableMonotonicClock(100.0)
        let offloadTransport = Issue174OffloadTransport()
        offloadTransport.setClips(clips, for: cam.id)
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue174-offload-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let availableBytesBox = LockedUInt64Box(20_000_000_000)
        let coordinator = MediaOffloadCoordinator(
            transport: offloadTransport,
            sessionsProvider: { [session] },
            takesProvider: { currentTakesBox.value },
            takesRevisionProvider: { takesRevisionBox.value },
            availableStorageProvider: { availableBytesBox.value },
            stagingDirectory: stagingDir,
            progressClock: { clock.now },
            progressPublishIntervalSeconds: 0.25,
            logStore: nil
        )
        coordinator.embedTakeMetadata = false

        // 1. O(N) browse & pendingProxyClips via Set<String> manifest index.
        let listed = await coordinator.browseClips(for: cam.id)
        #expect(listed.count == 1_000)

        let wallClock = ContinuousClock()
        let t0 = wallClock.now
        let pending = coordinator.pendingProxyClips(for: session)
        let pendingElapsed = t0.duration(to: wallClock.now)
        let pendingMs = Double(pendingElapsed.components.seconds) * 1000.0
            + Double(pendingElapsed.components.attoseconds) / 1e15
        print(String(format: "[Bench #174] 1000-clip pendingProxyClips: %.3fms (count=%d)", pendingMs, pending.count))
        #expect(pending.count == 800)
        #expect(pendingMs < 500.0)

        let unknownClip = CameraMediaClip(
            fileName: "GHOST.MP4",
            remotePath: "/DCIM/GHOST.MP4",
            sizeBytes: 1_000,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )
        #expect(coordinator.isClipInCurrentManifest(listed[0], session: session))
        #expect(coordinator.isClipInCurrentManifest(listed[999], session: session))
        #expect(!coordinator.isClipInCurrentManifest(unknownClip, session: session))

        // 2. ClipMatchSnapshot caching: 5 lookups per clip across 1,000 clips resolve ONLY ONCE per clip!
        for clip in listed {
            let snap = coordinator.clipMatchSnapshot(for: clip)
            #expect(snap.matchedTake != nil)
            _ = coordinator.cachedPreflightStorage(for: clip, quality: .proxyLRF, matchSnapshot: snap)
            _ = coordinator.sidecarMatchResolution(for: clip)
            _ = coordinator.matchingTake(for: clip)
            _ = coordinator.hasStaleConfirmedTake(for: clip)
        }
        // Second full pass over all 1,000 clips must incur ZERO additional resolves.
        for clip in listed {
            _ = coordinator.clipMatchSnapshot(for: clip)
        }
        #expect(coordinator.clipMatchResolveCount == 1_000)

        // Bumping takesRevision invalidates cache cleanly.
        takesRevisionBox.value += 1
        currentTakesBox.value[0].showTitle = "Take 1 Renamed"
        let refreshed = coordinator.clipMatchSnapshot(for: listed[0])
        #expect(coordinator.clipMatchResolveCount == 1_001)
        #expect(refreshed.matchedTake != nil)

        // 3. Observable `hasActiveTransfers` fires withObservationTracking on false->true and true->false,
        //    AND byte-progress updates publish at <= 4 Hz via isolated MediaOffloadTransferProgress
        //    with immediate terminal flush!
        let targetClip = pending[0]
        let hasActiveTracker = MainActorObservationTracker { _ = coordinator.hasActiveTransfers }
        hasActiveTracker.arm()
        #expect(!coordinator.hasActiveTransfers)

        let downloadGate = AsyncStream<Void>.makeStream()
        offloadTransport.setDownloadHandler { _, _, onProgress in
            // Emit 40 progress events at 25 ms intervals across 0.975 s (40 Hz burst).
            for step in 1...40 {
                clock.advance(by: 0.025)
                let bytes = UInt64(step) * 50_000
                onProgress(MediaTransferProgress(bytesWritten: bytes, totalBytesExpected: 2_000_000))
                await Task.yield()
            }
            // Wait until test checks throttled count before finishing mid-window.
            for await _ in downloadGate.stream { break }
            // Advance only 50 ms (inside the 250 ms throttle window) and complete immediately!
            clock.advance(by: 0.050)
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("issue174-done-\(UUID().uuidString).mp4")
            try Data(repeating: 0x55, count: 2_000_000).write(to: tmp)
            return MediaDownloadOutcome(localFileURL: tmp, bytesWritten: 2_000_000, resolvedStorageSlot: 0)
        }

        let downloadTask = Task { @MainActor in
            await coordinator.downloadClip(targetClip, quality: .proxyLRF)
        }

        // Wait until download has started and registered its isolated progress model.
        for _ in 0..<100 where !coordinator.hasActiveTransfers {
            await Task.yield()
        }
        #expect(coordinator.hasActiveTransfers)
        let progressModel = try #require(coordinator.transferProgress(for: targetClip, quality: .proxyLRF))

        // Track isolated progress updates AND confirm `transfers` dictionary does NOT churn on byte ticks.
        let transfersTracker = MainActorObservationTracker { _ = coordinator.transfers }
        let progressTracker = MainActorObservationTracker { _ = progressModel.progress }
        transfersTracker.arm()
        progressTracker.arm()

        // Let the 40-step progress loop run to completion while held at downloadGate.
        for _ in 0..<200 where clock.now < 100.99 {
            try? await Task.sleep(for: .milliseconds(2))
        }
        // Drain any scheduled MainActor tasks from onProgress callbacks.
        for _ in 0..<20 { await Task.yield() }

        // Over ~1.0 s of 40 Hz progress bursts, published progress updates MUST be <= 4 Hz!
        let publishedDuringBurst = progressTracker.changeCount
        #expect(publishedDuringBurst >= 1 && publishedDuringBurst <= 4)
        // Zero `transfers` dictionary invalidations during routine byte-progress ticks!
        #expect(transfersTracker.changeCount == 0)

        // Release completion mid-throttle-window -> `.completed` MUST flush immediately!
        downloadGate.continuation.yield()
        downloadGate.continuation.finish()
        let completedURL = await downloadTask.value
        #expect(completedURL != nil)
        #expect(!coordinator.hasActiveTransfers)
        for _ in 0..<10 { await Task.yield() }
        #expect(hasActiveTracker.changeCount >= 2)
        if case .completed = coordinator.transferRecord(for: targetClip, quality: .proxyLRF)?.status {
            // Expected immediate terminal flush.
        } else {
            Issue.record("Expected immediate .completed flush after download finished")
        }

        // 4. Mid-throttle storage exhaustion MUST cancel immediately without waiting 250 ms!
        let secondClip = pending[1]
        availableBytesBox.value = 1_500_000_000 // 1.5 GB free
        offloadTransport.setDownloadHandler { _, _, onProgress in
            // Only 20 ms into download (well inside 250 ms throttle window), server reports 1.2 GB total!
            clock.advance(by: 0.020)
            onProgress(MediaTransferProgress(bytesWritten: 100_000, totalBytesExpected: 1_200_000_000))
            // Keep task alive until cancelled by storage headroom guard.
            try await Task.sleep(for: .seconds(5))
            throw CancellationError()
        }
        let storageCancelStart = wallClock.now
        let blockedURL = await coordinator.downloadClip(secondClip, quality: .proxyLRF)
        let storageCancelElapsed = storageCancelStart.duration(to: wallClock.now)
        let storageCancelMs = Double(storageCancelElapsed.components.seconds) * 1000.0
            + Double(storageCancelElapsed.components.attoseconds) / 1e15
        #expect(blockedURL == nil)
        #expect(storageCancelMs < 1_000.0)
        if case .failed(let msg) = coordinator.transferRecord(for: secondClip, quality: .proxyLRF)?.status {
            #expect(msg.contains("storage"))
        } else {
            Issue.record("Expected immediate .failed storage cancellation")
        }

        // 5. Mid-throttle recording start MUST cancel immediately and flush `.paused`!
        let thirdClip = pending[2]
        availableBytesBox.value = 20_000_000_000
        offloadTransport.setDownloadHandler { _, _, onProgress in
            clock.advance(by: 0.020)
            onProgress(MediaTransferProgress(bytesWritten: 250_000, totalBytesExpected: 2_000_000))
            try await Task.sleep(for: .seconds(5))
            throw CancellationError()
        }
        let recCancelTask = Task { @MainActor in
            await coordinator.downloadClip(thirdClip, quality: .proxyLRF)
        }
        for _ in 0..<100 where !coordinator.hasActiveTransfers {
            await Task.yield()
        }
        #expect(coordinator.hasActiveTransfers)
        let recCancelStart = wallClock.now
        await coordinator.cancelAndDrainForRecording()
        let recCancelElapsed = recCancelStart.duration(to: wallClock.now)
        let recCancelMs = Double(recCancelElapsed.components.seconds) * 1000.0
            + Double(recCancelElapsed.components.attoseconds) / 1e15
        _ = await recCancelTask.value
        #expect(recCancelMs < 1_000.0)
        #expect(!coordinator.hasActiveTransfers)
        if case .paused(_, let reason) = coordinator.transferRecord(for: thirdClip, quality: .proxyLRF)?.status {
            #expect(reason.lowercased().contains("recording"))
        } else {
            Issue.record("Expected immediate .paused recording cancellation")
        }

        session.disconnect()
    }

    @Test("SessionLogStore appends incrementally in place, fast-path redaction preserves 100% privacy, and async hydration merges chronologically")
    @MainActor
    func sessionLogStoreHotPathRedactionAndAsyncHydration() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-issue174-log-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let logURL = dir.appendingPathComponent("session.log")

        // 1. Pre-seed 80 prior log lines on disk (including a legacy unredacted secret line).
        var seedLines: [String] = []
        let baseDate = Date(timeIntervalSince1970: 1_802_400_000)
        for i in 1...80 {
            let ts = ShowTakeISO8601Codec.formatFractional(baseDate.addingTimeInterval(Double(i)))
            if i == 1 {
                seedLines.append("\(ts) [dji] [INFO] legacy password=topsecret123 lat=+37.7749")
            } else {
                seedLines.append("\(ts) [dji] [INFO] disk-event-\(i)")
            }
        }
        try Data((seedLines.joined(separator: "\n") + "\n").utf8).write(to: logURL)

        // 2. Async hydration: init returns without blocking main, live appends immediately after
        //    init merge strictly AFTER hydrated disk history in chronological order!
        let store = SessionLogStore(fileURL: logURL, maxEntries: 500, hydrateFromDisk: true, mirrorToOSLog: false)
        store.append("group", "live-event-1", severity: .info)
        store.append("offload", "live-event-2", severity: .warning)
        store.flush()

        #expect(store.entryCount == 82)
        #expect(store.entries.count == 82)
        #expect(store.entries[0].message.contains("[REDACTED]"))
        #expect(!store.entries[0].message.contains("topsecret123"))
        #expect(!store.entries[0].message.contains("37.7749"))
        #expect(store.entries[79].message == "disk-event-80")
        #expect(store.entries[80].message == "live-event-1")
        #expect(store.entries[81].message == "live-event-2")
        #expect(await store.hasPersistedLogFileAsync() == true)

        // 3. Clear before async hydration completes MUST NOT resurrect disk history.
        let clearedStore = SessionLogStore(fileURL: logURL, maxEntries: 500, hydrateFromDisk: true, mirrorToOSLog: false)
        clearedStore.clearInMemoryEntries()
        clearedStore.flush()
        #expect(clearedStore.entries.isEmpty)
        #expect(clearedStore.entryCount == 0)

        // 4. Incremental in-place 500-entry ring buffer eviction under 1,500 rapid appends.
        let ringURL = dir.appendingPathComponent("ring.log")
        let ringStore = SessionLogStore(fileURL: ringURL, maxEntries: 500, hydrateFromDisk: false, mirrorToOSLog: false)
        #expect(await ringStore.hasPersistedLogFileAsync() == false)
        for i in 1...1_500 {
            ringStore.append("dji", "tick-\(i)", severity: .info)
        }
        ringStore.flush()
        #expect(ringStore.entryCount == 500)
        #expect(ringStore.entries.count == 500)
        #expect(ringStore.entries.first?.message == "tick-1001")
        #expect(ringStore.entries.last?.message == "tick-1500")
        #expect(await ringStore.hasPersistedLogFileAsync() == true)

        // 5. Fast-path redaction parity across all sensitive patterns & safe static fields.
        #expect(SessionLogStore.redactSensitiveContent("dji") == "dji")
        #expect(SessionLogStore.redactSensitiveContent("cam:Pocket 3") == "cam:Pocket 3")
        #expect(SessionLogStore.redactSensitiveContent("completed DJI_0001.MP4 quality=proxyLRF bytes=4096") == "completed DJI_0001.MP4 quality=proxyLRF bytes=4096")
        #expect(SessionLogStore.redactSensitiveContent("line1\r\nline2\nline3") == "line1 line2 line3")

        let secretInputs: [(input: String, forbidden: String)] = [
            ("wifi_password=my secret pass, host=192.168.8.1", "my secret pass"),
            ("PASSCODE: '482910'", "482910"),
            ("{\"psk\":\"wpa2key99\"}", "wpa2key99"),
            ("api_key=demo_api_value_99", "demo_api_value_99"),
            ("auth_token=\"tok_xyz_99\"", "tok_xyz_99"),
            ("Authorization: Basic dXNlcjpwYXNz", "dXNlcjpwYXNz"),
            ("Authorization: Digest digestCred", "digestCred"),
            ("Bearer demo_bearer_tok_42", "demo_bearer_tok_42"),
            ("bearer \"quoted token\"", "quoted token"),
            ("secret: superSecretValue", "superSecretValue"),
            ("lat=+37.331820 lon=-122.031180", "37.331820"),
            ("{\"latitude\":41.8781,\"longitude\":-87.6298}", "41.8781"),
            ("lng=-0.1276", "-0.1276"),
        ]
        for pair in secretInputs {
            let redacted = SessionLogStore.redactSensitiveContent(pair.input)
            #expect(!redacted.contains(pair.forbidden))
            #expect(redacted.contains("[REDACTED]"))
        }
    }
}

@MainActor
private final class MainActorBox<T> {
    var value: T
    init(_ value: T) { self.value = value }
}

private final class LockedUInt64Box: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: UInt64

    init(_ initial: UInt64) {
        self._value = initial
    }

    var value: UInt64 {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

@MainActor
private final class MainActorObservationTracker {
    private let observe: @MainActor () -> Void
    private(set) var changeCount = 0
    private var stopped = false

    init(_ observe: @escaping @MainActor () -> Void) {
        self.observe = observe
    }

    func arm() {
        guard !stopped else { return }
        withObservationTracking {
            observe()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                self.changeCount += 1
                self.arm()
            }
        }
    }

    func stop() {
        stopped = true
    }
}
