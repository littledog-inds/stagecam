import Foundation
#if canImport(AVFoundation)
@preconcurrency import AVFoundation
#endif
#if canImport(CoreMedia)
import CoreMedia
#endif
#if canImport(CoreVideo)
import CoreVideo
#endif
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Exact Fractional Frame Rates & SMPTE Timecode

/// Provenance of a clip's timecode reading, used to enforce timecode honesty before authoring
/// an embedded QuickTime `tmcd` track.
public enum QuickTimeTimecodeSource: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    /// Hardware timecode verified via camera jam / readback (e.g. OpenCine confirmed jam).
    case hardwareVerified = "hardware_verified"
    /// Decoded SMPTE 12M LTC audio chirp or Broadcast Wave `bext` reference.
    case ltcVerified = "ltc_verified"
    /// Synchronized wall-clock / PTP / NTP controller clock within verified uncertainty.
    case clockSynced = "clock_synced"
    /// Camera-reported wall clock or unverified estimate.
    case cameraEstimated = "camera_estimated"
    /// Operator or sidecar-only fallback estimate (NEVER embedded into a `tmcd` track).
    case sidecarFallback = "sidecar_fallback"

    /// Whether this provenance is permitted to author a frame-exact QuickTime `tmcd` track when
    /// `uncertaintyMs` is within the verified threshold.
    public var allowsEmbeddedTimecode: Bool {
        switch self {
        case .hardwareVerified, .ltcVerified, .clockSynced:
            true
        case .cameraEstimated, .sidecarFallback:
            false
        }
    }
}

/// Exact SMPTE / QuickTime / FCPXML frame rates preserving fractional NTSC denominators
/// (`1001/24000s`, `1001/30000s`, `1001/60000s`) and drop-frame vs non-drop-frame semantics.
public enum QuickTimeTimecodeRate: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case fps23976 = "23.976"
    case fps24 = "24"
    case fps25 = "25"
    case fps2997DropFrame = "29.97 DF"
    case fps2997NonDropFrame = "29.97 NDF"
    case fps30 = "30"
    case fps50 = "50"
    case fps5994DropFrame = "59.94 DF"
    case fps5994NonDropFrame = "59.94 NDF"
    case fps60 = "60"

    /// Exact rational frame duration numerator (e.g. `1001` for NTSC fractional rates, `1` for integer rates).
    public var frameDurationValue: Int64 {
        switch self {
        case .fps23976, .fps2997DropFrame, .fps2997NonDropFrame, .fps5994DropFrame, .fps5994NonDropFrame:
            1_001
        case .fps24, .fps25, .fps30, .fps50, .fps60:
            1
        }
    }

    /// Exact rational frame duration timescale (denominator).
    public var frameDurationTimescale: Int32 {
        switch self {
        case .fps23976, .fps24:
            self == .fps23976 ? 24_000 : 24
        case .fps25:
            25
        case .fps2997DropFrame, .fps2997NonDropFrame:
            30_000
        case .fps30:
            30
        case .fps50:
            50
        case .fps5994DropFrame, .fps5994NonDropFrame:
            60_000
        case .fps60:
            60
        }
    }

    /// Nominal integer frames per second (`24`, `25`, `30`, `50`, or `60`).
    public var nominalFramesPerSecond: Int {
        switch self {
        case .fps23976, .fps24: 24
        case .fps25: 25
        case .fps2997DropFrame, .fps2997NonDropFrame, .fps30: 30
        case .fps50: 50
        case .fps5994DropFrame, .fps5994NonDropFrame, .fps60: 60
        }
    }

    /// Exact floating-point frames per second (`timescale / value`).
    public var exactFramesPerSecond: Double {
        Double(frameDurationTimescale) / Double(frameDurationValue)
    }

    /// Whether SMPTE drop-frame counting applies (`29.97 DF` drops 2 frames/min; `59.94 DF` drops 4 frames/min).
    public var isDropFrame: Bool {
        self == .fps2997DropFrame || self == .fps5994DropFrame
    }

    /// Number of frame labels dropped at the start of every non-10th minute (`0`, `2`, or `4`).
    public var dropFramesPerMinute: Int {
        switch self {
        case .fps2997DropFrame: 2
        case .fps5994DropFrame: 4
        default: 0
        }
    }

    /// Exact count of unique frames in a 24-hour SMPTE timecode cycle (used for midnight rollover).
    public var framesPer24Hours: Int64 {
        switch self {
        case .fps2997DropFrame:
            // 17,982 frames per 10 minutes * 6 * 24 = 2,589,408
            2_589_408
        case .fps5994DropFrame:
            // 35,964 frames per 10 minutes * 6 * 24 = 5,178,816
            5_178_816
        default:
            Int64(86_400) * Int64(nominalFramesPerSecond)
        }
    }

    /// Exact FCPXML `frameDuration` rational attribute (e.g. `"1001/30000s"`, `"1001/24000s"`, `"1/25s"`).
    public var fcpxmlFrameDuration: String {
        "\(frameDurationValue)/\(frameDurationTimescale)s"
    }

    /// Exact FCPXML `tcFormat` attribute (`"DF"` or `"NDF"`).
    public var fcpxmlTCFormat: String {
        isDropFrame ? "DF" : "NDF"
    }

    /// Final Cut Pro format rate suffix (e.g. `"2398"`, `"25"`, `"2997"`, `"30"`, `"5994"`, `"60"`).
    public var fcpxmlFormatRateSuffix: String {
        switch self {
        case .fps23976: "2398"
        case .fps24: "24"
        case .fps25: "25"
        case .fps2997DropFrame, .fps2997NonDropFrame: "2997"
        case .fps30: "30"
        case .fps50: "50"
        case .fps5994DropFrame, .fps5994NonDropFrame: "5994"
        case .fps60: "60"
        }
    }

    /// Formats `frameCount` frames as an exact FCPXML rational time string (e.g. `1001/30000s`, `0s`).
    public func fcpxmlTime(frames: Int64, zeroAsZeroS: Bool = false) -> String {
        if zeroAsZeroS && frames == 0 {
            return "0s"
        }
        let num = frames * frameDurationValue
        return "\(num)/\(frameDurationTimescale)s"
    }

    #if canImport(CoreMedia)
    public var cmFrameDuration: CMTime {
        CMTime(value: frameDurationValue, timescale: frameDurationTimescale)
    }
    #endif

    /// Resolves an observed floating-point camera frame rate into an exact `QuickTimeTimecodeRate`.
    /// Preserves fractional NTSC rates (`23.976`, `29.97`, `59.94`) instead of rounding to integers.
    public static func resolve(fps: Double, preferDropFrame: Bool = true) -> QuickTimeTimecodeRate {
        guard fps.isFinite, fps > 0 else { return .fps30 }
        let r23976 = 24_000.0 / 1_001.0
        let r2997 = 30_000.0 / 1_001.0
        let r5994 = 60_000.0 / 1_001.0

        if abs(fps - r23976) <= 0.015 { return .fps23976 }
        if abs(fps - 24.0) <= 0.05 { return .fps24 }
        if abs(fps - 25.0) <= 0.05 { return .fps25 }
        if abs(fps - r2997) <= 0.015 { return preferDropFrame ? .fps2997DropFrame : .fps2997NonDropFrame }
        if abs(fps - 30.0) <= 0.05 { return .fps30 }
        if abs(fps - 50.0) <= 0.1 { return .fps50 }
        if abs(fps - r5994) <= 0.02 { return preferDropFrame ? .fps5994DropFrame : .fps5994NonDropFrame }
        if abs(fps - 60.0) <= 0.1 { return .fps60 }

        // Nearest fallback for non-standard rates.
        let candidates: [(QuickTimeTimecodeRate, Double)] = [
            (.fps23976, r23976),
            (.fps24, 24.0),
            (.fps25, 25.0),
            (preferDropFrame ? .fps2997DropFrame : .fps2997NonDropFrame, r2997),
            (.fps30, 30.0),
            (.fps50, 50.0),
            (preferDropFrame ? .fps5994DropFrame : .fps5994NonDropFrame, r5994),
            (.fps60, 60.0),
        ]
        return candidates.min { abs($0.1 - fps) < abs($1.1 - fps) }?.0 ?? .fps30
    }
}

/// Validated SMPTE timecode value supporting 23.976, 24, 25, 29.97 DF/NDF, 30, 50, 59.94 DF/NDF,
/// and 60 fps with exact drop-frame arithmetic and 24-hour midnight rollover.
public struct QuickTimeSMPTETimecode: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let hours: Int
    public let minutes: Int
    public let seconds: Int
    public let frames: Int
    public let dropFrame: Bool

    public init(
        hours: Int,
        minutes: Int,
        seconds: Int,
        frames: Int,
        rate: QuickTimeTimecodeRate
    ) throws {
        guard (0...23).contains(hours) else {
            throw QuickTimeStampingError.invalidTimecode("hours \(hours) out of range 0...23")
        }
        guard (0...59).contains(minutes) else {
            throw QuickTimeStampingError.invalidTimecode("minutes \(minutes) out of range 0...59")
        }
        guard (0...59).contains(seconds) else {
            throw QuickTimeStampingError.invalidTimecode("seconds \(seconds) out of range 0...59")
        }
        guard (0..<rate.nominalFramesPerSecond).contains(frames) else {
            throw QuickTimeStampingError.invalidTimecode(
                "frames \(frames) out of range 0..<\(rate.nominalFramesPerSecond) for \(rate.rawValue)"
            )
        }
        let dropCount = rate.dropFramesPerMinute
        if dropCount > 0 && seconds == 0 && (minutes % 10 != 0) && frames < dropCount {
            throw QuickTimeStampingError.invalidTimecode(
                String(
                    format: "%02d:%02d:%02d;%02d is a skipped drop-frame label at %@",
                    hours, minutes, seconds, frames, rate.rawValue
                )
            )
        }
        self.hours = hours
        self.minutes = minutes
        self.seconds = seconds
        self.frames = frames
        self.dropFrame = rate.isDropFrame
    }

    private init(uncheckedHours: Int, minutes: Int, seconds: Int, frames: Int, dropFrame: Bool) {
        self.hours = uncheckedHours
        self.minutes = minutes
        self.seconds = seconds
        self.frames = frames
        self.dropFrame = dropFrame
    }

    public var formatted: String {
        let sep = dropFrame ? ";" : ":"
        return String(format: "%02d:%02d:%02d%@%02d", hours, minutes, seconds, sep, frames)
    }

    public var description: String { formatted }

    /// Parses `"HH:MM:SS:FF"` or `"HH:MM:SS;FF"` and validates against `rate`.
    public static func parse(_ raw: String, rate: QuickTimeTimecodeRate) throws -> QuickTimeSMPTETimecode {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(whereSeparator: { $0 == ":" || $0 == ";" })
        guard parts.count == 4,
              let h = Int(parts[0]),
              let m = Int(parts[1]),
              let s = Int(parts[2]),
              let f = Int(parts[3])
        else {
            throw QuickTimeStampingError.invalidTimecode("Cannot parse '\(raw)' as HH:MM:SS:FF or HH:MM:SS;FF")
        }
        return try QuickTimeSMPTETimecode(hours: h, minutes: m, seconds: s, frames: f, rate: rate)
    }

    /// Exact 0-based SMPTE frame number since `00:00:00:00` for QuickTime `tmcd` 32-bit sample encoding.
    public func frameNumber(for rate: QuickTimeTimecodeRate) -> Int32 {
        let nominal = Int64(rate.nominalFramesPerSecond)
        let raw = (Int64(hours) * 3600 + Int64(minutes) * 60 + Int64(seconds)) * nominal + Int64(frames)
        let dropPerMin = Int64(rate.dropFramesPerMinute)
        guard dropPerMin > 0 else {
            return Int32(raw)
        }
        let totalMinutes = Int64(hours) * 60 + Int64(minutes)
        let dropped = dropPerMin * (totalMinutes - (totalMinutes / 10))
        return Int32(raw - dropped)
    }

    /// Converts a signed frame counter back into a validated `QuickTimeSMPTETimecode`, wrapping
    /// cleanly across the 24-hour midnight rollover boundary (`23:59:59:xx` -> `00:00:00:00`).
    public static func fromFrameNumber(_ frameNumber: Int64, rate: QuickTimeTimecodeRate) -> QuickTimeSMPTETimecode {
        let dayFrames = rate.framesPer24Hours
        let wrapped = ((frameNumber % dayFrames) + dayFrames) % dayFrames
        let nominal = Int64(rate.nominalFramesPerSecond)
        let dropPerMin = Int64(rate.dropFramesPerMinute)

        let adjustedTotal: Int64
        if dropPerMin > 0 {
            let framesPer10Min = nominal * 600 - dropPerMin * 9
            let framesPerMin = nominal * 60 - dropPerMin
            let tenMinBlocks = wrapped / framesPer10Min
            let rem = wrapped % framesPer10Min
            let extraDrops: Int64 = rem < dropPerMin ? 0 : dropPerMin * ((rem - dropPerMin) / framesPerMin)
            adjustedTotal = wrapped + (dropPerMin * 9) * tenMinBlocks + extraDrops
        } else {
            adjustedTotal = wrapped
        }

        let frames = Int(adjustedTotal % nominal)
        let totalSeconds = adjustedTotal / nominal
        let seconds = Int(totalSeconds % 60)
        let totalMinutes = totalSeconds / 60
        let minutes = Int(totalMinutes % 60)
        let hours = Int((totalMinutes / 60) % 24)
        return QuickTimeSMPTETimecode(
            uncheckedHours: hours,
            minutes: minutes,
            seconds: seconds,
            frames: frames,
            dropFrame: rate.isDropFrame
        )
    }

    /// Advances this timecode by `deltaFrames` (positive or negative), wrapping cleanly across midnight.
    public func advancing(byFrames deltaFrames: Int64, rate: QuickTimeTimecodeRate) -> QuickTimeSMPTETimecode {
        let base = Int64(frameNumber(for: rate))
        return Self.fromFrameNumber(base + deltaFrames, rate: rate)
    }
}

/// Request describing a candidate SMPTE `tmcd` track stamp with explicit provenance and uncertainty.
public struct QuickTimeTimecodeStampRequest: Codable, Equatable, Hashable, Sendable {
    /// Default upper bound on timecode clock uncertainty (50 ms) before refusing embedded `tmcd`
    /// and falling back to sidecar-only storage.
    public static let defaultMaxUncertaintyMs: Double = 50.0

    public var startTimecode: QuickTimeSMPTETimecode
    public var rate: QuickTimeTimecodeRate
    public var source: QuickTimeTimecodeSource
    public var uncertaintyMs: Double
    public var maxAllowedUncertaintyMs: Double

    public init(
        startTimecode: QuickTimeSMPTETimecode,
        rate: QuickTimeTimecodeRate,
        source: QuickTimeTimecodeSource,
        uncertaintyMs: Double,
        maxAllowedUncertaintyMs: Double = QuickTimeTimecodeStampRequest.defaultMaxUncertaintyMs
    ) {
        self.startTimecode = startTimecode
        self.rate = rate
        self.source = source
        self.uncertaintyMs = uncertaintyMs
        self.maxAllowedUncertaintyMs = max(0, maxAllowedUncertaintyMs.isFinite ? maxAllowedUncertaintyMs : Self.defaultMaxUncertaintyMs)
    }

    /// True ONLY when provenance permits embedding AND `uncertaintyMs` is finite, non-negative,
    /// and within `maxAllowedUncertaintyMs`.
    public var isEligibleForEmbeddedTrack: Bool {
        guard source.allowsEmbeddedTimecode else { return false }
        guard uncertaintyMs.isFinite, uncertaintyMs >= 0 else { return false }
        return uncertaintyMs <= maxAllowedUncertaintyMs
    }

    /// Human-readable reason explaining why embedded `tmcd` was refused (`nil` when eligible).
    public var sidecarOnlyReason: String? {
        if !source.allowsEmbeddedTimecode {
            return "Timecode source '\(source.rawValue)' is unverified; stored in sidecar only."
        }
        if !uncertaintyMs.isFinite || uncertaintyMs < 0 {
            return "Timecode uncertainty is unknown/invalid; stored in sidecar only."
        }
        if uncertaintyMs > maxAllowedUncertaintyMs {
            return String(
                format: "Timecode uncertainty %.1f ms exceeds %.1f ms threshold; stored in sidecar only.",
                locale: Locale(identifier: "en_US_POSIX"),
                uncertaintyMs,
                maxAllowedUncertaintyMs
            )
        }
        return nil
    }
}

/// Outcome of the timecode decision during a stamping run.
public enum QuickTimeTimecodeStampOutcome: Equatable, Hashable, Sendable {
    case noneRequested
    case authoredNewTrack(startTimecode: QuickTimeSMPTETimecode, rate: QuickTimeTimecodeRate, crossesMidnight: Bool)
    case preservedExistingNative(existingStartFrame: Int64?)
    case deferredToSidecarOnly(source: QuickTimeTimecodeSource, uncertaintyMs: Double, reason: String)
}

// MARK: - QuickTime Chapter Track Model

/// One clip-relative QuickTime playback chapter entry authored into a `chap` (`tx3g`) text track.
public struct QuickTimeChapterMarker: Codable, Equatable, Hashable, Sendable {
    public var startSeconds: Double
    public var title: String

    public init(startSeconds: Double, title: String) {
        self.startSeconds = max(0, startSeconds.isFinite ? startSeconds : 0)
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Projects live take song/segment/highlight cues into a single clip's relative timeline,
    /// strictly dropping cues outside `[clipStartUTC, clipStartUTC + clipDurationSeconds)` so
    /// split clips only receive their own in-range chapters.
    public static func clipRelativeChapters(
        from take: ShowTakeSidecar,
        clipContext: ClipMetadataContext,
        clipDurationSeconds: Double,
        cuePreferences: VideoMetadataCuePreferences? = nil
    ) -> [QuickTimeChapterMarker] {
        guard clipDurationSeconds.isFinite, clipDurationSeconds > 0 else { return [] }
        let startUTC = clipContext.clipStartUTC ?? take.startedAtUTC
        let effectiveDuration = clipContext.clipDurationSeconds ?? clipDurationSeconds
        let boundedDuration = min(clipDurationSeconds, effectiveDuration)
        let endUTC = startUTC.addingTimeInterval(boundedDuration)

        #if canImport(AVFoundation)
        let relative = LosslessVideoMetadataInjector.clipRelativeCues(
            for: take,
            clipStartUTC: startUTC,
            clipEndUTC: endUTC,
            cuePreferences: cuePreferences
        )
        let filtered = relative.filter { cue in
            // Chapters carry songs/segments, highlights, slo-mo, and explicit marks (skip badTake).
            cue.marker.effectiveCueType != .badTake && cue.offsetSeconds < boundedDuration - 0.01
        }
        var rawChapters: [QuickTimeChapterMarker] = filtered.compactMap { cue in
            let trimmed = cue.marker.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let prefix = cue.marker.effectiveCueType == .highlight ? "Highlight: "
                : (cue.marker.effectiveCueType == .sloMo ? "Slo-Mo: " : "")
            let title: String
            if !prefix.isEmpty && !trimmed.lowercased().hasPrefix(prefix.lowercased()) {
                title = "\(prefix)\(trimmed)"
            } else {
                title = trimmed
            }
            return QuickTimeChapterMarker(startSeconds: cue.offsetSeconds, title: title)
        }
        #else
        var rawChapters: [QuickTimeChapterMarker] = []
        #endif

        rawChapters.sort { $0.startSeconds < $1.startSeconds }
        var deduped: [QuickTimeChapterMarker] = []
        for ch in rawChapters where !ch.title.isEmpty {
            if let last = deduped.last, abs(ch.startSeconds - last.startSeconds) < 0.05 {
                // Keep the latest label if two markers landed on the exact same frame.
                deduped[deduped.count - 1] = ch
            } else {
                deduped.append(ch)
            }
        }
        return deduped
    }
}

// MARK: - ProApps Studio Metadata & Portable Filename Templates

/// NLE studio metadata keys stamped into QuickTime `.mov` (`com.apple.proapps.*`,
/// `com.apple.quicktime.camera.identifier`) and FCPXML v1.11 `<metadata><md .../>`.
/// Hard privacy invariant: `cameraIdentifier` is ALWAYS human-readable and NEVER a raw UUID.
public struct QuickTimeStudioMetadata: Codable, Equatable, Hashable, Sendable {
    public var reel: String?
    public var scene: String?
    public var shot: String?
    public var angle: String?
    public var cameraName: String?
    public var cameraIdentifier: String?
    public var originalFileName: String?

    public init(
        reel: String? = nil,
        scene: String? = nil,
        shot: String? = nil,
        angle: String? = nil,
        cameraName: String? = nil,
        cameraIdentifier: String? = nil,
        originalFileName: String? = nil
    ) {
        self.reel = Self.clean(reel)
        self.scene = Self.clean(scene)
        self.shot = Self.clean(shot)
        self.angle = Self.clean(angle)
        self.cameraName = Self.clean(cameraName)
        self.cameraIdentifier = Self.sanitizeHumanReadableIdentifier(cameraIdentifier)
        self.originalFileName = Self.clean(originalFileName)
    }

    /// Builds privacy-safe ProApps Studio metadata from a take and camera record.
    public static func build(
        take: ShowTakeSidecar,
        camera: TakeCameraRecord?,
        originalFileName: String? = nil
    ) -> QuickTimeStudioMetadata {
        let aliasOrName = sanitizeHumanReadableIdentifier(camera?.cameraAlias)
            ?? sanitizeHumanReadableIdentifier(camera?.nickname)
            ?? "CAM"
        let reelBase = compactToken(take.displayTitle, maxLength: 24)
        let reel = reelBase.isEmpty ? aliasOrName : "\(reelBase)_\(aliasOrName)"
        let shot = take.takeNumber.map { String(format: "T%03d", $0) }
        return QuickTimeStudioMetadata(
            reel: reel,
            scene: take.scene,
            shot: shot,
            angle: camera?.angleDisplayName,
            cameraName: camera?.nickname,
            cameraIdentifier: aliasOrName,
            originalFileName: originalFileName ?? camera?.originalFileName
        )
    }

    /// Ordered `(key, value)` pairs for FCPXML v1.11 `<metadata><md key="..." value="..."/></metadata>`.
    public var fcpxmlMetadataEntries: [(key: String, value: String)] {
        var entries: [(String, String)] = []
        if let reel { entries.append(("com.apple.proapps.studio.reel", reel)) }
        if let scene { entries.append(("com.apple.proapps.studio.scene", scene)) }
        if let shot { entries.append(("com.apple.proapps.studio.shot", shot)) }
        if let angle { entries.append(("com.apple.proapps.studio.angle", angle)) }
        if let cameraName { entries.append(("com.apple.proapps.mio.cameraName", cameraName)) }
        return entries
    }

    /// Rejects raw RFC-4122 UUID strings so hardware/camera UUIDs are never emitted as `cameraIdentifier`.
    public static func sanitizeHumanReadableIdentifier(_ raw: String?) -> String? {
        guard let trimmed = clean(raw) else { return nil }
        if UUID(uuidString: trimmed) != nil {
            return nil
        }
        return trimmed
    }

    private static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func compactToken(_ raw: String, maxLength: Int) -> String {
        let allowed = raw.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) {
                return Character(scalar)
            }
            return "_"
        }
        let collapsed = String(allowed)
            .split(separator: "_", omittingEmptySubsequences: true)
            .joined(separator: "_")
        return String(collapsed.prefix(maxLength))
    }
}

/// Sidecar relink mapping recorded whenever a clip is renamed via a portable filename template.
public struct ClipRelinkRecord: Codable, Equatable, Hashable, Sendable {
    public var originalFileName: String
    public var stampedFileName: String
    public var cameraAlias: String?
    public var takeID: UUID?
    public var takeNumber: Int?

    public init(
        originalFileName: String,
        stampedFileName: String,
        cameraAlias: String? = nil,
        takeID: UUID? = nil,
        takeNumber: Int? = nil
    ) {
        self.originalFileName = originalFileName
        self.stampedFileName = stampedFileName
        self.cameraAlias = cameraAlias
        self.takeID = takeID
        self.takeNumber = takeNumber
    }
}

/// Optional portable cross-platform filename template for stamped `.mov` deliverables, always
/// returning a `ClipRelinkRecord` capturing `originalFileName` for deterministic NLE relinking.
public struct ClipFilenameTemplate: Codable, Equatable, Hashable, Sendable {
    public static let preserveOriginal = ClipFilenameTemplate(pattern: "{orig}")
    public static let defaultPortable = ClipFilenameTemplate(pattern: "{show}_T{take}_{angle}_{orig}")

    public var pattern: String

    public init(pattern: String = ClipFilenameTemplate.defaultPortable.pattern) {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pattern = trimmed.isEmpty ? "{orig}" : trimmed
    }

    /// Renders a cross-platform-safe `.mov` filename and accompanying `ClipRelinkRecord`.
    public func render(
        originalFileName: String,
        take: ShowTakeSidecar,
        camera: TakeCameraRecord?,
        fileExtension: String = "mov"
    ) -> (fileName: String, relink: ClipRelinkRecord) {
        let origStem = (originalFileName as NSString).deletingPathExtension
        let safeOrig = Self.sanitizeSegment(origStem.isEmpty ? "Clip" : origStem)
        let safeShow = Self.sanitizeSegment(take.displayTitle)
        let safeScene = Self.sanitizeSegment(take.scene ?? "")
        let safeTake = take.takeNumber.map { String(format: "%02d", $0) } ?? "00"
        let safeAlias = Self.sanitizeSegment(camera?.cameraAlias ?? camera?.nickname ?? "CAM")
        let safeAngle = Self.sanitizeSegment(camera?.role.isEmpty == false ? camera!.role : (camera?.nickname ?? "Angle"))
        let safeCam = Self.sanitizeSegment(camera?.nickname ?? "Camera")
        let dateStamp = Self.utcDateStamp(take.startedAtUTC)

        var rendered = pattern
            .replacingOccurrences(of: "{show}", with: safeShow)
            .replacingOccurrences(of: "{scene}", with: safeScene)
            .replacingOccurrences(of: "{take}", with: safeTake)
            .replacingOccurrences(of: "{alias}", with: safeAlias)
            .replacingOccurrences(of: "{angle}", with: safeAngle)
            .replacingOccurrences(of: "{camera}", with: safeCam)
            .replacingOccurrences(of: "{orig}", with: safeOrig)
            .replacingOccurrences(of: "{date}", with: dateStamp)

        rendered = Self.sanitizeSegment(rendered)
        if rendered.isEmpty { rendered = safeOrig }
        if rendered.count > 160 {
            rendered = String(rendered.prefix(160))
        }
        let cleanExt = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let finalName = cleanExt.isEmpty ? rendered : "\(rendered).\(cleanExt)"
        let relink = ClipRelinkRecord(
            originalFileName: originalFileName,
            stampedFileName: finalName,
            cameraAlias: QuickTimeStudioMetadata.sanitizeHumanReadableIdentifier(camera?.cameraAlias ?? camera?.nickname),
            takeID: take.id,
            takeNumber: take.takeNumber
        )
        return (finalName, relink)
    }

    private static func sanitizeSegment(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\0\r\n\t")
        let scalars = raw.unicodeScalars.map { scalar -> Character in
            if forbidden.contains(scalar) || CharacterSet.whitespaces.contains(scalar) {
                return "_"
            }
            return Character(scalar)
        }
        return String(scalars)
            .split(separator: "_", omittingEmptySubsequences: true)
            .joined(separator: "_")
    }

    private static func utcDateStamp(_ date: Date) -> String {
        let comps = ShowTakeISO8601Codec.utcCalendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d%02d%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }
}

// MARK: - Stamping Errors, Configuration & Verification Results

public enum QuickTimeStampingError: Error, LocalizedError, Equatable, Sendable {
    case sameSourceAndDestination
    case sourceNotFound(String)
    case unsupportedContainer360Protected(String)
    case invalidTimecode(String)
    case unpreservableVendorTracks([String])
    case mutableMovieFailed(String)
    case readerWriterFailed(String)
    case verificationFailed(String)
    case pausedForRecording
    case pausedForThermalState(String)

    public var errorDescription: String? {
        switch self {
        case .sameSourceAndDestination:
            "Destination path must be distinct from the raw source clip."
        case .sourceNotFound(let path):
            "Source clip not found: \(path)"
        case .unsupportedContainer360Protected(let reason):
            "Refusing to modify protected 360° archive container: \(reason)"
        case .invalidTimecode(let detail):
            "Invalid SMPTE timecode: \(detail)"
        case .unpreservableVendorTracks(let tracks):
            "Refusing to stamp clip because vendor data track(s) cannot be preserved cleanly (\(tracks.joined(separator: ", "))); raw original left untouched."
        case .mutableMovieFailed(let detail):
            "AVMutableMovie header/track append failed: \(detail)"
        case .readerWriterFailed(let detail):
            "AVAssetReader/AVAssetWriter passthrough failed: \(detail)"
        case .verificationFailed(let detail):
            "Mandatory post-stamp readback verification failed: \(detail)"
        case .pausedForRecording:
            "QuickTime stamping is paused while camera recording is active."
        case .pausedForThermalState(let state):
            "QuickTime stamping is paused because device thermal state is \(state)."
        }
    }
}

/// Strategy used to produce the stamped QuickTime `.mov` file.
public enum QuickTimeStampingStrategy: String, Codable, Equatable, Hashable, Sendable {
    /// Preferred path: APFS copy-on-write clone (`clonefile`) + `AVMutableMovie` header/track append.
    case mutableMovieClone = "mutable_movie_clone"
    /// Fallback path: `AVAssetReader` -> `AVAssetWriter` (`outputSettings: nil`) compressed sample passthrough.
    case readerWriterPassthrough = "reader_writer_passthrough"
}

/// Request parameters for `QuickTimeMovieStampingEngine.stamp(...)`.
public struct QuickTimeStampRequest: Equatable, Sendable {
    public var take: ShowTakeSidecar?
    public var camera: TakeCameraRecord?
    public var clipContext: ClipMetadataContext?
    public var preferences: VideoMetadataPreferences?
    public var allowGPSInVideo: Bool
    public var timecode: QuickTimeTimecodeStampRequest?
    public var chapters: [QuickTimeChapterMarker]
    public var studioMetadata: QuickTimeStudioMetadata?
    public var opticsSummary: String?
    public var preferredStrategy: QuickTimeStampingStrategy?
    /// When `true`, mandatory readback compares every compressed video/audio sample byte-for-byte
    /// (ideal for unit tests and short clips; default `false` verifies first/last samples + counts).
    public var verifyAllCompressedSamples: Bool

    public init(
        take: ShowTakeSidecar? = nil,
        camera: TakeCameraRecord? = nil,
        clipContext: ClipMetadataContext? = nil,
        preferences: VideoMetadataPreferences? = nil,
        allowGPSInVideo: Bool = false,
        timecode: QuickTimeTimecodeStampRequest? = nil,
        chapters: [QuickTimeChapterMarker] = [],
        studioMetadata: QuickTimeStudioMetadata? = nil,
        opticsSummary: String? = nil,
        preferredStrategy: QuickTimeStampingStrategy? = nil,
        verifyAllCompressedSamples: Bool = false
    ) {
        self.take = take
        self.camera = camera
        self.clipContext = clipContext
        self.preferences = preferences
        self.allowGPSInVideo = allowGPSInVideo
        self.timecode = timecode
        self.chapters = chapters
        self.studioMetadata = studioMetadata
        self.opticsSummary = opticsSummary
        self.preferredStrategy = preferredStrategy
        self.verifyAllCompressedSamples = verifyAllCompressedSamples
    }
}

/// Mandatory readback verification report returned after every successful stamp.
public struct QuickTimeReadbackVerification: Codable, Equatable, Hashable, Sendable {
    public var sourceTrackCount: Int
    public var destinationTrackCount: Int
    public var sourceDurationSeconds: Double
    public var destinationDurationSeconds: Double
    public var videoSampleCount: Int
    public var audioSampleCount: Int
    public var firstFrameReadable: Bool
    public var lastFrameReadable: Bool
    public var compressedSamplesVerifiedByteIdentical: Bool
    public var preservedVendorTrackCount: Int
    public var timecodeTrackCount: Int
    public var readbackStartTimecodeFrame: Int64?
    public var readbackTimecodeDropFrame: Bool?
    public var readbackChapterTitles: [String]
    public var locationMetadataPresent: Bool

    public init(
        sourceTrackCount: Int,
        destinationTrackCount: Int,
        sourceDurationSeconds: Double,
        destinationDurationSeconds: Double,
        videoSampleCount: Int,
        audioSampleCount: Int,
        firstFrameReadable: Bool,
        lastFrameReadable: Bool,
        compressedSamplesVerifiedByteIdentical: Bool,
        preservedVendorTrackCount: Int,
        timecodeTrackCount: Int,
        readbackStartTimecodeFrame: Int64?,
        readbackTimecodeDropFrame: Bool?,
        readbackChapterTitles: [String],
        locationMetadataPresent: Bool
    ) {
        self.sourceTrackCount = sourceTrackCount
        self.destinationTrackCount = destinationTrackCount
        self.sourceDurationSeconds = sourceDurationSeconds
        self.destinationDurationSeconds = destinationDurationSeconds
        self.videoSampleCount = videoSampleCount
        self.audioSampleCount = audioSampleCount
        self.firstFrameReadable = firstFrameReadable
        self.lastFrameReadable = lastFrameReadable
        self.compressedSamplesVerifiedByteIdentical = compressedSamplesVerifiedByteIdentical
        self.preservedVendorTrackCount = preservedVendorTrackCount
        self.timecodeTrackCount = timecodeTrackCount
        self.readbackStartTimecodeFrame = readbackStartTimecodeFrame
        self.readbackTimecodeDropFrame = readbackTimecodeDropFrame
        self.readbackChapterTitles = readbackChapterTitles
        self.locationMetadataPresent = locationMetadataPresent
    }
}

/// Complete verified outcome returned by `QuickTimeMovieStampingEngine.stamp(...)`.
public struct QuickTimeStampResult: Equatable, Sendable {
    public var destinationURL: URL
    public var strategyUsed: QuickTimeStampingStrategy
    public var usedAPFSClone: Bool
    public var timecodeOutcome: QuickTimeTimecodeStampOutcome
    public var authoredChapterCount: Int
    public var preservedNativeTimecode: Bool
    public var preservedVendorTrackCount: Int
    public var verification: QuickTimeReadbackVerification
    public var elapsedMilliseconds: Double
    public var bytesDeltaFromSource: Int64

    public init(
        destinationURL: URL,
        strategyUsed: QuickTimeStampingStrategy,
        usedAPFSClone: Bool,
        timecodeOutcome: QuickTimeTimecodeStampOutcome,
        authoredChapterCount: Int,
        preservedNativeTimecode: Bool,
        preservedVendorTrackCount: Int,
        verification: QuickTimeReadbackVerification,
        elapsedMilliseconds: Double,
        bytesDeltaFromSource: Int64
    ) {
        self.destinationURL = destinationURL
        self.strategyUsed = strategyUsed
        self.usedAPFSClone = usedAPFSClone
        self.timecodeOutcome = timecodeOutcome
        self.authoredChapterCount = authoredChapterCount
        self.preservedNativeTimecode = preservedNativeTimecode
        self.preservedVendorTrackCount = preservedVendorTrackCount
        self.verification = verification
        self.elapsedMilliseconds = elapsedMilliseconds
        self.bytesDeltaFromSource = bytesDeltaFromSource
    }
}

// MARK: - Container & 360° Archive Safety Guard

/// Inspects container extensions and EOF trailers to guarantee `.insv` and 360° camera archive
/// masters are NEVER modified.
public enum QuickTimeContainerSafety {
    /// Protected 360° camera container extensions that StageCam must never rewrite.
    public static let protected360Extensions: Set<String> = ["insv", "insp"]

    /// Insta360 32-byte ASCII trailer UUID magic appended at EOF of 360° `.insv`/`.mp4` files.
    public static let insta360TrailerASCIIMagic = Data("8db42d694ccc418790edff439fe026bf".utf8)
    /// Binary 16-byte form of the Insta360 360° trailer UUID.
    public static let insta360TrailerBinaryMagic = Data([
        0x8D, 0xB4, 0x2D, 0x69, 0x4C, 0xCC, 0x41, 0x87,
        0x90, 0xED, 0xFF, 0x43, 0x9F, 0xE0, 0x26, 0xBF,
    ])

    /// Returns a clear rejection reason if `url` is an `.insv` or carries an Insta360 360° EOF trailer.
    public static func protected360RejectionReason(for url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        if protected360Extensions.contains(ext) {
            return "File extension '.\(ext)' is a protected Insta360 360° archive master."
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize >= 32 else {
            return nil
        }
        let tailLen = Int(min(fileSize, 128))
        let tailOffset = fileSize - UInt64(tailLen)
        guard (try? handle.seek(toOffset: tailOffset)) != nil,
              let tail = try? handle.read(upToCount: tailLen)
        else {
            return nil
        }
        if tail.range(of: insta360TrailerASCIIMagic) != nil
            || tail.range(of: insta360TrailerBinaryMagic) != nil
        {
            return "File carries an Insta360 360° EOF trailer and must stay untouched byte-for-byte."
        }
        return nil
    }
}

// MARK: - Core Stamping Engine

#if canImport(AVFoundation) && canImport(CoreMedia)
/// Shared verified QuickTime `.mov` stamping engine supporting:
/// - Preferred path: APFS `clonefile` copy-on-write clone + `AVMutableMovie` header/track append
///   (rewriting kilobytes/megabytes of movie header instead of copying tens of gigabytes).
/// - Fallback path: `AVAssetReader` -> `AVAssetWriter` (`outputSettings: nil`) zero-reencode
///   sample-buffer passthrough preserving audio priming, transforms, color tags, and vendor tracks.
/// - Mandatory readback verification (track count, duration, sample count, first/last frame readback,
///   `tmcd` verification, `chap` verification, and GPS privacy verification).
public enum QuickTimeMovieStampingEngine {
    /// Stamps a `.mov` deliverable from `sourceURL` into `destinationURL` without re-encoding video
    /// or audio and without ever mutating `sourceURL`.
    public static func stamp(
        sourceURL: URL,
        destinationURL: URL,
        request: QuickTimeStampRequest,
        backgroundTaskDriver: any BackgroundTaskDriver = SystemBackgroundTaskDriver.shared
    ) async throws -> QuickTimeStampResult {
        let startInstant = ContinuousClock.now
        let canonicalSource = sourceURL.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalDest = destinationURL.standardizedFileURL.resolvingSymlinksInPath()
        guard canonicalSource != canonicalDest else {
            throw QuickTimeStampingError.sameSourceAndDestination
        }
        guard FileManager.default.fileExists(atPath: canonicalSource.path) else {
            throw QuickTimeStampingError.sourceNotFound(canonicalSource.path)
        }
        if let reason = QuickTimeContainerSafety.protected360RejectionReason(for: canonicalSource) {
            throw QuickTimeStampingError.unsupportedContainer360Protected(reason)
        }

        try Task.checkCancellation()

        // Serialize heavy AVFoundation/CoreMedia stamping pipelines across callers without blocking
        // Swift's cooperative thread pool so parallel test suites on 3-vCPU headless macOS CI VMs
        // (and concurrent production queues on A12 iPads) never stampede CoreMedia XPC.
        return try await QuickTimeStampingSerialGate.withLock {
            try await stampSerialized(
                sourceURL: sourceURL,
                destinationURL: destinationURL,
                request: request,
                backgroundTaskDriver: backgroundTaskDriver,
                startInstant: startInstant
            )
        }
    }

    private static func stampSerialized(
        sourceURL: URL,
        destinationURL: URL,
        request: QuickTimeStampRequest,
        backgroundTaskDriver: any BackgroundTaskDriver,
        startInstant: ContinuousClock.Instant
    ) async throws -> QuickTimeStampResult {
        try Task.checkCancellation()

        // Re-verify canonical paths, existence, and 360° archive safety AFTER acquiring the gate
        // so queued jobs cannot act on stale pre-wait path or trailer checks.
        let canonicalSource = sourceURL.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalDest = destinationURL.standardizedFileURL.resolvingSymlinksInPath()
        guard canonicalSource != canonicalDest else {
            throw QuickTimeStampingError.sameSourceAndDestination
        }
        guard FileManager.default.fileExists(atPath: canonicalSource.path) else {
            throw QuickTimeStampingError.sourceNotFound(canonicalSource.path)
        }
        if let reason = QuickTimeContainerSafety.protected360RejectionReason(for: canonicalSource) {
            throw QuickTimeStampingError.unsupportedContainer360Protected(reason)
        }

        let destParent = destinationURL.deletingLastPathComponent()
        try StorageProtection.ensureDirectory(at: destParent, excludeFromBackup: false, protect: true)

        // Vendor MP4 proxy extensions (.LRF / .XRF / .LRV) are standard ISO-BMFF/MP4 streams whose
        // extensions AVURLAsset rejects with -11828 unless aliased to `.mp4`. Create an instant
        // APFS CoW clone (or copy fallback) with a `.mp4` extension for AVFoundation inspection/reading.
        let vendorMP4ProxyExtensions: Set<String> = ["lrf", "xrf", "lrv"]
        var tempProxyAliasURL: URL?
        let readableSourceURL: URL
        if vendorMP4ProxyExtensions.contains(canonicalSource.pathExtension.lowercased()) {
            let aliasURL = destParent
                .appendingPathComponent(".stagecam-proxy-src-\(UUID().uuidString).mp4")
            _ = try await runBlockingIO { isCancelled in
                if isCancelled() { throw CancellationError() }
                return try cloneFileAPFSOrCopy(from: canonicalSource, to: aliasURL)
            }
            tempProxyAliasURL = aliasURL
            readableSourceURL = aliasURL
        } else {
            readableSourceURL = canonicalSource
        }
        defer {
            if let aliasURL = tempProxyAliasURL, FileManager.default.fileExists(atPath: aliasURL.path) {
                try? FileManager.default.removeItem(at: aliasURL)
            }
        }

        let sourceSnapshot = try await inspectSource(url: readableSourceURL, collectAllSampleDigests: request.verifyAllCompressedSamples)
        let effectiveAllowGPS = resolveEffectiveGPSPermission(request: request)
        let (tcDecision, tcOutcome) = resolveTimecodePlan(
            request: request.timecode,
            existingNativeTC: sourceSnapshot.existingNativeTimecode,
            clipDurationSeconds: sourceSnapshot.durationSeconds
        )

        // Resolve clip-relative chapters (explicit chapters take precedence; otherwise project from take).
        let resolvedChapters: [QuickTimeChapterMarker]
        if !request.chapters.isEmpty {
            resolvedChapters = normalizeChapters(request.chapters, clipDurationSeconds: sourceSnapshot.durationSeconds)
        } else if let take = request.take {
            let prefs = request.preferences ?? take.metadataPolicy?.asVideoMetadataPreferences ?? .nleMulticam
            if prefs.cues.quickTimeChapters {
                let ctx = request.clipContext ?? ClipMetadataContext(
                    clipStartUTC: request.camera?.startedAtUTC ?? take.startedAtUTC,
                    clipDurationSeconds: sourceSnapshot.durationSeconds
                )
                resolvedChapters = QuickTimeChapterMarker.clipRelativeChapters(
                    from: take,
                    clipContext: ctx,
                    clipDurationSeconds: sourceSnapshot.durationSeconds,
                    cuePreferences: prefs.cues
                )
            } else {
                resolvedChapters = []
            }
        } else {
            resolvedChapters = []
        }

        let mergedMetadata = buildMergedMetadata(
            existingSourceMetadata: sourceSnapshot.existingMetadata,
            request: request,
            allowGPSInVideo: effectiveAllowGPS
        )

        // Privacy safety invariant: when stripping existing source GPS metadata (`allowGPSInVideo == false`
        // AND source already contained location metadata), `AVMutableMovie`'s `.addMovieHeaderToDestination`
        // turns the old `moov` into a `free` atom that can retain raw ASCII coordinate bytes on disk.
        // Route directly to Reader/Writer passthrough in that case so zero raw GPS bytes survive!
        let mustStripSourceGPSCleanly = !effectiveAllowGPS && sourceSnapshot.hasSourceLocationMetadata

        let ext = destinationURL.pathExtension.isEmpty ? "mov" : destinationURL.pathExtension
        let stagingURL = destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".stagecam-stamp-\(UUID().uuidString).\(ext)")

        let cleanupStaging: @Sendable () -> Void = {
            if FileManager.default.fileExists(atPath: stagingURL.path) {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }
        defer { cleanupStaging() }

        let stampTask = Task<(QuickTimeStampingStrategy, Bool, QuickTimeReadbackVerification), Error> {
            try Task.checkCancellation()

            let preferReaderWriter = (request.preferredStrategy == .readerWriterPassthrough) || mustStripSourceGPSCleanly

            if !preferReaderWriter {
                do {
                    let usedClone = try await executeMutableMovieClone(
                        sourceURL: readableSourceURL,
                        stagingURL: stagingURL,
                        sourceSnapshot: sourceSnapshot,
                        timecodePlan: tcDecision,
                        chapters: resolvedChapters,
                        metadata: mergedMetadata
                    )
                    try Task.checkCancellation()
                    let verification = try await verifyStampedMovie(
                        destinationURL: stagingURL,
                        sourceSnapshot: sourceSnapshot,
                        timecodePlan: tcDecision,
                        authoredChapters: resolvedChapters,
                        allowGPSInVideo: effectiveAllowGPS,
                        verifyAllCompressedSamples: request.verifyAllCompressedSamples
                    )
                    return (.mutableMovieClone, usedClone, verification)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Clean staging file before attempting Reader/Writer passthrough fallback.
                    if FileManager.default.fileExists(atPath: stagingURL.path) {
                        try? FileManager.default.removeItem(at: stagingURL)
                    }
                    if request.preferredStrategy == .mutableMovieClone {
                        throw error
                    }
                }
            }

            try Task.checkCancellation()
            try await executeReaderWriterPassthrough(
                sourceURL: readableSourceURL,
                stagingURL: stagingURL,
                sourceSnapshot: sourceSnapshot,
                timecodePlan: tcDecision,
                chapters: resolvedChapters,
                metadata: mergedMetadata
            )
            try Task.checkCancellation()
            let verification = try await verifyStampedMovie(
                destinationURL: stagingURL,
                sourceSnapshot: sourceSnapshot,
                timecodePlan: tcDecision,
                authoredChapters: resolvedChapters,
                allowGPSInVideo: effectiveAllowGPS,
                verifyAllCompressedSamples: request.verifyAllCompressedSamples
            )
            return (.readerWriterPassthrough, false, verification)
        }

        let bgTask = BackgroundTaskAssertion.begin(
            name: "StageCam.QuickTimeStamp.\(destinationURL.lastPathComponent)",
            driver: backgroundTaskDriver
        ) {
            stampTask.cancel()
        }
        defer { bgTask.end() }

        let (strategyUsed, usedClone, verification) = try await withTaskCancellationHandler {
            try await stampTask.value
        } onCancel: {
            stampTask.cancel()
        }

        try Task.checkCancellation()

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: stagingURL)
        } else {
            try FileManager.default.moveItem(at: stagingURL, to: destinationURL)
        }
        try? StorageProtection.applyFileProtection(at: destinationURL)

        let destSize = (try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size] as? UInt64) ?? 0
        let delta = Int64(bitPattern: destSize) - Int64(bitPattern: sourceSnapshot.fileSizeBytes)
        let elapsed = ContinuousClock.now - startInstant
        let elapsedMs = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15

        return QuickTimeStampResult(
            destinationURL: destinationURL,
            strategyUsed: strategyUsed,
            usedAPFSClone: usedClone,
            timecodeOutcome: tcOutcome,
            authoredChapterCount: resolvedChapters.count,
            preservedNativeTimecode: sourceSnapshot.existingNativeTimecode != nil,
            preservedVendorTrackCount: verification.preservedVendorTrackCount,
            verification: verification,
            elapsedMilliseconds: elapsedMs,
            bytesDeltaFromSource: delta
        )
    }

    // MARK: - Source Inspection

    private struct SourceTrackSnapshot {
        let mediaType: AVMediaType
        let isVendorDataTrack: Bool
        let sampleCount: Int
        let preferredTransform: CGAffineTransform
        let colorPrimaries: String?
        let transferFunction: String?
        let ycbcrMatrix: String?
    }

    private struct NativeTimecodeSnapshot: Sendable {
        let startFrame: Int64
        let isDropFrame: Bool
    }

    private struct SourceMovieSnapshot {
        let fileSizeBytes: UInt64
        let duration: CMTime
        let durationSeconds: Double
        let trackCount: Int
        let tracks: [SourceTrackSnapshot]
        let videoSampleCount: Int
        let audioSampleCount: Int
        let vendorTrackCount: Int
        let existingNativeTimecode: NativeTimecodeSnapshot?
        let existingMetadata: [AVMetadataItem]
        let hasSourceLocationMetadata: Bool
        let nominalVideoFPS: Double
        let firstVideoSampleBytes: Data?
        let lastVideoSampleBytes: Data?
        let allVideoSamples: [Data]
        let allAudioSamples: [Data]
    }

    private enum TimecodeAuthoringPlan: Sendable {
        case none
        case preserveExisting(NativeTimecodeSnapshot)
        case authorNew(startTC: QuickTimeSMPTETimecode, rate: QuickTimeTimecodeRate, crossesMidnight: Bool)
    }

    /// Runs synchronous blocking AVFoundation/CoreMedia/filesystem I/O on a dedicated utility
    /// `DispatchQueue` so it NEVER occupies Swift's cooperative thread pool, while forwarding
    /// cooperative task cancellation to long loops via `isCancelled()`.
    private static func runBlockingIO<T: Sendable>(
        _ work: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let cancelFlag = LockedBoolBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                quickTimeBlockingIOQueue.async {
                    if cancelFlag.isSet {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let result = try work { cancelFlag.isSet }
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            _ = cancelFlag.markOnce()
        }
    }

    private static func inspectSource(
        url: URL,
        collectAllSampleDigests: Bool
    ) async throws -> SourceMovieSnapshot {
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let durationSeconds = (duration.isNumeric && duration.seconds.isFinite) ? max(0, duration.seconds) : 0
        let tracks = try await asset.load(.tracks)
        let existingMetadata = (try? await asset.load(.metadata)) ?? []
        let hasLocation = existingMetadata.contains(where: { LosslessVideoMetadataInjector.isLocationMetadataItem($0) })

        var trackSnapshots: [SourceTrackSnapshot] = []
        var totalVideoSamples = 0
        var totalAudioSamples = 0
        var vendorCount = 0
        var nominalFPS: Double = 30.0
        var firstVideoBytes: Data?
        var lastVideoBytes: Data?
        var allVideo: [Data] = []
        var allAudio: [Data] = []

        for track in tracks {
            let mediaType = track.mediaType
            let isVendor = isVendorTrackType(mediaType)
            if isVendor { vendorCount += 1 }
            let transform = (try? await track.load(.preferredTransform)) ?? .identity
            let descs = (try? await track.load(.formatDescriptions)) ?? []
            var primaries: String?
            var transfer: String?
            var matrix: String?
            if mediaType == .video {
                if let fps = try? await track.load(.nominalFrameRate), fps.isFinite, fps > 0 {
                    nominalFPS = Double(fps)
                }
                if let firstDesc = descs.first {
                    primaries = CMFormatDescriptionGetExtension(firstDesc, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String
                    transfer = CMFormatDescriptionGetExtension(firstDesc, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                    matrix = CMFormatDescriptionGetExtension(firstDesc, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String
                }
            }

            let sampleStats = try await readTrackCompressedSamples(
                asset: asset,
                track: track,
                collectAll: collectAllSampleDigests && (mediaType == .video || mediaType == .audio)
            )
            if mediaType == .video {
                totalVideoSamples += sampleStats.count
                if firstVideoBytes == nil { firstVideoBytes = sampleStats.firstBytes }
                lastVideoBytes = sampleStats.lastBytes ?? lastVideoBytes
                if collectAllSampleDigests { allVideo.append(contentsOf: sampleStats.allBytes) }
            } else if mediaType == .audio {
                totalAudioSamples += sampleStats.count
                if collectAllSampleDigests { allAudio.append(contentsOf: sampleStats.allBytes) }
            }

            trackSnapshots.append(
                SourceTrackSnapshot(
                    mediaType: mediaType,
                    isVendorDataTrack: isVendor,
                    sampleCount: sampleStats.count,
                    preferredTransform: transform,
                    colorPrimaries: primaries,
                    transferFunction: transfer,
                    ycbcrMatrix: matrix
                )
            )
        }

        let nativeTC = try await readFirstTimecodeSample(asset: asset)

        return SourceMovieSnapshot(
            fileSizeBytes: fileSize,
            duration: duration,
            durationSeconds: durationSeconds,
            trackCount: tracks.count,
            tracks: trackSnapshots,
            videoSampleCount: totalVideoSamples,
            audioSampleCount: totalAudioSamples,
            vendorTrackCount: vendorCount,
            existingNativeTimecode: nativeTC,
            existingMetadata: existingMetadata,
            hasSourceLocationMetadata: hasLocation,
            nominalVideoFPS: nominalFPS,
            firstVideoSampleBytes: firstVideoBytes,
            lastVideoSampleBytes: lastVideoBytes,
            allVideoSamples: allVideo,
            allAudioSamples: allAudio
        )
    }

    private static func isVendorTrackType(_ mediaType: AVMediaType) -> Bool {
        switch mediaType {
        case .video, .audio, .timecode, .text:
            return false
        default:
            return true
        }
    }

    private struct TrackSampleStats: Sendable {
        let count: Int
        let firstBytes: Data?
        let lastBytes: Data?
        let allBytes: [Data]
    }

    private static func readTrackCompressedSamples(
        asset: AVURLAsset,
        track: AVAssetTrack,
        collectAll: Bool
    ) async throws -> TrackSampleStats {
        let assetBox = UncheckedSendableBox(asset)
        let trackBox = UncheckedSendableBox(track)
        return try await runBlockingIO { isCancelled in
            if isCancelled() { throw CancellationError() }
            guard let reader = try? AVAssetReader(asset: assetBox.value) else {
                return TrackSampleStats(count: 0, firstBytes: nil, lastBytes: nil, allBytes: [])
            }
            let output = AVAssetReaderTrackOutput(track: trackBox.value, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else {
                return TrackSampleStats(count: 0, firstBytes: nil, lastBytes: nil, allBytes: [])
            }
            reader.add(output)
            guard reader.startReading() else {
                return TrackSampleStats(count: 0, firstBytes: nil, lastBytes: nil, allBytes: [])
            }
            defer { reader.cancelReading() }

            var count = 0
            var firstBytes: Data?
            var lastBytes: Data?
            var allBytes: [Data] = []

            while let sb = output.copyNextSampleBuffer() {
                if isCancelled() { throw CancellationError() }
                let numSamples = CMSampleBufferGetNumSamples(sb)
                guard numSamples > 0, let bb = CMSampleBufferGetDataBuffer(sb) else {
                    continue
                }
                let len = CMBlockBufferGetDataLength(bb)
                guard len > 0 else { continue }
                count += numSamples
                let shouldCopy = (firstBytes == nil) || collectAll
                if shouldCopy {
                    var data = Data(count: len)
                    let st = data.withUnsafeMutableBytes { ptr in
                        CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: ptr.baseAddress!)
                    }
                    if st == kCMBlockBufferNoErr {
                        if firstBytes == nil { firstBytes = data }
                        lastBytes = data
                        if collectAll { allBytes.append(data) }
                    }
                } else {
                    // Track last sample bytes by copying only the trailing buffer.
                    var data = Data(count: len)
                    let st = data.withUnsafeMutableBytes { ptr in
                        CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: ptr.baseAddress!)
                    }
                    if st == kCMBlockBufferNoErr {
                        lastBytes = data
                    }
                }
            }
            if isCancelled() { throw CancellationError() }
            return TrackSampleStats(count: count, firstBytes: firstBytes, lastBytes: lastBytes, allBytes: allBytes)
        }
    }

    private static func readFirstTimecodeSample(asset: AVURLAsset) async throws -> NativeTimecodeSnapshot? {
        let tcTracks = (try? await asset.loadTracks(withMediaType: .timecode)) ?? []
        guard let tcTrack = tcTracks.first,
              let formatDescs = try? await tcTrack.load(.formatDescriptions),
              let firstDesc = formatDescs.first
        else {
            return nil
        }
        let subType = CMFormatDescriptionGetMediaSubType(firstDesc)
        let flags = CMTimeCodeFormatDescriptionGetTimeCodeFlags(firstDesc)
        let isDropFrame = (flags & kCMTimeCodeFlag_DropFrame) != 0

        let assetBox = UncheckedSendableBox(asset)
        let trackBox = UncheckedSendableBox(tcTrack)
        return try await runBlockingIO { isCancelled in
            if isCancelled() { throw CancellationError() }
            guard let reader = try? AVAssetReader(asset: assetBox.value) else { return nil }
            let output = AVAssetReaderTrackOutput(track: trackBox.value, outputSettings: nil)
            guard reader.canAdd(output) else { return nil }
            reader.add(output)
            guard reader.startReading() else { return nil }
            defer { reader.cancelReading() }

            while let sb = output.copyNextSampleBuffer() {
                if isCancelled() { throw CancellationError() }
                guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
                let len = CMBlockBufferGetDataLength(bb)
                guard len >= 4 else { continue }
                var raw = [UInt8](repeating: 0, count: len)
                guard CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: &raw) == kCMBlockBufferNoErr else {
                    continue
                }
                let frameNumber: Int64
                if subType == kCMTimeCodeFormatType_TimeCode64 && len >= 8 {
                    var val: UInt64 = 0
                    for i in 0..<8 { val = (val << 8) | UInt64(raw[i]) }
                    frameNumber = Int64(bitPattern: val)
                } else {
                    let val: UInt32 = (UInt32(raw[0]) << 24)
                        | (UInt32(raw[1]) << 16)
                        | (UInt32(raw[2]) << 8)
                        | UInt32(raw[3])
                    frameNumber = Int64(Int32(bitPattern: val))
                }
                return NativeTimecodeSnapshot(startFrame: frameNumber, isDropFrame: isDropFrame)
            }
            return nil
        }
    }

    // MARK: - Policy & Metadata Builders

    private static func resolveEffectiveGPSPermission(request: QuickTimeStampRequest) -> Bool {
        guard request.allowGPSInVideo else { return false }
        if let take = request.take {
            guard take.locationTaggingEnabled else { return false }
            if let policy = take.metadataPolicy {
                guard policy.locationTaggingEnabled && policy.embedGPSInVideo else { return false }
            }
        }
        if let prefs = request.preferences, !prefs.sensitive.embedGPSInVideo {
            return false
        }
        return true
    }

    private static func resolveTimecodePlan(
        request: QuickTimeTimecodeStampRequest?,
        existingNativeTC: NativeTimecodeSnapshot?,
        clipDurationSeconds: Double
    ) -> (TimecodeAuthoringPlan, QuickTimeTimecodeStampOutcome) {
        // Hard invariant: NEVER overwrite or duplicate an existing valid native `tmcd` track.
        if let existingNativeTC {
            return (.preserveExisting(existingNativeTC), .preservedExistingNative(existingStartFrame: existingNativeTC.startFrame))
        }
        guard let request else {
            return (.none, .noneRequested)
        }
        guard request.isEligibleForEmbeddedTrack else {
            let reason = request.sidecarOnlyReason ?? "Timecode uncertainty exceeds threshold; sidecar only."
            return (
                .none,
                .deferredToSidecarOnly(
                    source: request.source,
                    uncertaintyMs: request.uncertaintyMs,
                    reason: reason
                )
            )
        }
        let startFrame = Int64(request.startTimecode.frameNumber(for: request.rate))
        let clipFrames = max(1, Int64((clipDurationSeconds * request.rate.exactFramesPerSecond).rounded()))
        let crossesMidnight = (startFrame + clipFrames) >= request.rate.framesPer24Hours
        return (
            .authorNew(startTC: request.startTimecode, rate: request.rate, crossesMidnight: crossesMidnight),
            .authoredNewTrack(startTimecode: request.startTimecode, rate: request.rate, crossesMidnight: crossesMidnight)
        )
    }

    private static func normalizeChapters(
        _ rawChapters: [QuickTimeChapterMarker],
        clipDurationSeconds: Double
    ) -> [QuickTimeChapterMarker] {
        guard clipDurationSeconds.isFinite, clipDurationSeconds > 0 else { return [] }
        let valid = rawChapters
            .filter { !$0.title.isEmpty && $0.startSeconds >= 0 && $0.startSeconds < clipDurationSeconds - 0.01 }
            .sorted { $0.startSeconds < $1.startSeconds }
        var deduped: [QuickTimeChapterMarker] = []
        for ch in valid {
            if let last = deduped.last, abs(ch.startSeconds - last.startSeconds) < 0.05 {
                deduped[deduped.count - 1] = ch
            } else {
                deduped.append(ch)
            }
        }
        return deduped
    }

    private static func buildMergedMetadata(
        existingSourceMetadata: [AVMetadataItem],
        request: QuickTimeStampRequest,
        allowGPSInVideo: Bool
    ) -> [AVMetadataItem] {
        var newItems: [AVMetadataItem] = []
        if let take = request.take {
            newItems.append(
                contentsOf: LosslessVideoMetadataInjector.makeMetadataItems(
                    take: take,
                    camera: request.camera,
                    clipContext: request.clipContext,
                    preferences: request.preferences,
                    allowGPSInVideo: allowGPSInVideo
                )
            )
        }

        let studio = request.studioMetadata ?? request.take.map {
            QuickTimeStudioMetadata.build(take: $0, camera: request.camera)
        }
        if let studio {
            newItems.append(contentsOf: makeStudioQuickTimeMetadataItems(studio))
        }

        if let optics = request.opticsSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !optics.isEmpty
        {
            let opticsTag = "Optics: \(optics)"
            if let descIdx = newItems.firstIndex(where: {
                $0.identifier == .commonIdentifierDescription || $0.identifier == .quickTimeMetadataDescription
            }),
               let mutableDesc = newItems[descIdx] as? AVMutableMetadataItem,
               let existingDesc = mutableDesc.value as? String,
               !existingDesc.contains("Optics:")
            {
                let updated = AVMutableMetadataItem()
                updated.identifier = .quickTimeMetadataDescription
                updated.dataType = kCMMetadataBaseDataType_UTF8 as String
                updated.value = "\(existingDesc) | \(opticsTag)" as NSString
                newItems[descIdx] = updated
            } else if !newItems.contains(where: {
                $0.identifier == .commonIdentifierDescription || $0.identifier == .quickTimeMetadataDescription
            }) {
                let desc = AVMutableMetadataItem()
                desc.identifier = .quickTimeMetadataDescription
                desc.dataType = kCMMetadataBaseDataType_UTF8 as String
                desc.value = opticsTag as NSString
                newItems.append(desc)
            }
        }

        // Preserve existing source camera software tag (e.g. "OsmoFW 01.07.02"); only write
        // StageCam as software when the source container had none.
        let hasExistingSoftware = existingSourceMetadata.contains { item in
            item.commonKey == .commonKeySoftware || item.identifier == .quickTimeMetadataSoftware
        }
        if !hasExistingSoftware {
            let software = AVMutableMetadataItem()
            software.identifier = .quickTimeMetadataSoftware
            software.value = "StageCam" as NSString
            newItems.append(software)
        }

        return LosslessVideoMetadataInjector.mergedMetadataItems(
            existing: existingSourceMetadata,
            adding: newItems,
            allowLocation: allowGPSInVideo
        )
    }

    /// Creates QuickTime metadata items (`com.apple.proapps.studio.*`, `com.apple.proapps.mio.cameraName`,
    /// and human-readable `com.apple.quicktime.camera.identifier`).
    public static func makeStudioQuickTimeMetadataItems(_ studio: QuickTimeStudioMetadata) -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []
        func appendQTKey(_ key: String, value: String?) {
            guard let value, !value.isEmpty else { return }
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = key as NSString
            item.value = value as NSString
            items.append(item)
        }
        appendQTKey("com.apple.proapps.studio.reel", value: studio.reel)
        appendQTKey("com.apple.proapps.studio.scene", value: studio.scene)
        appendQTKey("com.apple.proapps.studio.shot", value: studio.shot)
        appendQTKey("com.apple.proapps.studio.angle", value: studio.angle)
        appendQTKey("com.apple.proapps.mio.cameraName", value: studio.cameraName)
        if let humanID = QuickTimeStudioMetadata.sanitizeHumanReadableIdentifier(studio.cameraIdentifier) {
            appendQTKey("com.apple.quicktime.camera.identifier", value: humanID)
        }
        return items
    }

    // MARK: - Preferred Path: APFS CoW Clone + AVMutableMovie Header/Track Append

    private static func cloneFileAPFSOrCopy(from sourceURL: URL, to destinationURL: URL) throws -> Bool {
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        #if canImport(Darwin)
        let rc = clonefile(sourceURL.path, destinationURL.path, 0)
        if rc == 0 {
            return true
        }
        #endif
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        return false
    }

    private static func executeMutableMovieClone(
        sourceURL: URL,
        stagingURL: URL,
        sourceSnapshot: SourceMovieSnapshot,
        timecodePlan: TimecodeAuthoringPlan,
        chapters: [QuickTimeChapterMarker],
        metadata: [AVMetadataItem]
    ) async throws -> Bool {
        let duration = sourceSnapshot.duration
        let metadataBox = UncheckedSendableBox(metadata)
        return try await runBlockingIO { isCancelled in
            if isCancelled() { throw CancellationError() }
            let usedClone = try cloneFileAPFSOrCopy(from: sourceURL, to: stagingURL)
            if isCancelled() { throw CancellationError() }

            let movie = AVMutableMovie(url: stagingURL, options: nil)
            let storage = AVMediaDataStorage(url: stagingURL, options: nil)
            movie.defaultMediaDataStorage = storage
            let videoTracks = movie.tracks(withMediaType: .video)

            // 1. Author `tmcd` track if eligible (never duplicating native `tmcd`).
            if case .authorNew(let startTC, let rate, let crossesMidnight) = timecodePlan {
                let tcSamples = try makeTimecodeSampleBuffers(
                    startTC: startTC,
                    rate: rate,
                    clipDuration: duration,
                    crossesMidnight: crossesMidnight
                )
                guard let tcTrack = movie.addMutableTrack(withMediaType: .timecode, copySettingsFrom: nil, options: nil) else {
                    throw QuickTimeStampingError.mutableMovieFailed("Could not allocate mutable timecode track.")
                }
                tcTrack.mediaDataStorage = storage
                tcTrack.timescale = rate.frameDurationTimescale
                for sample in tcSamples {
                    try tcTrack.append(sample, decodeTime: nil, presentationTime: nil)
                }
                let inserted = tcTrack.insertMediaTimeRange(
                    CMTimeRange(start: .zero, duration: duration),
                    into: CMTimeRange(start: .zero, duration: duration)
                )
                guard inserted else {
                    throw QuickTimeStampingError.mutableMovieFailed("Failed to insert timecode media range.")
                }
                if let primaryVideo = videoTracks.first {
                    primaryVideo.addTrackAssociation(to: tcTrack, type: .timecode)
                }
            }

            // 2. Author QuickTime `chap` (`tx3g`) chapter track if clip-relative chapters exist.
            if !chapters.isEmpty {
                let chapSamples = try makeChapterSampleBuffers(chapters: chapters, clipDuration: duration)
                guard let chapTrack = movie.addMutableTrack(withMediaType: .text, copySettingsFrom: nil, options: nil) else {
                    throw QuickTimeStampingError.mutableMovieFailed("Could not allocate mutable chapter text track.")
                }
                chapTrack.mediaDataStorage = storage
                chapTrack.extendedLanguageTag = "en"
                chapTrack.isEnabled = false
                for sample in chapSamples {
                    try chapTrack.append(sample, decodeTime: nil, presentationTime: nil)
                }
                let totalMediaDuration = chapSamples.reduce(CMTime.zero) { acc, sb in
                    CMTimeAdd(acc, CMSampleBufferGetDuration(sb))
                }
                let firstStart = chapSamples.first.map { CMSampleBufferGetPresentationTimeStamp($0) } ?? .zero
                if CMTimeCompare(firstStart, .zero) > 0 {
                    chapTrack.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: firstStart))
                }
                let inserted = chapTrack.insertMediaTimeRange(
                    CMTimeRange(start: .zero, duration: totalMediaDuration),
                    into: CMTimeRange(start: firstStart, duration: totalMediaDuration)
                )
                guard inserted else {
                    throw QuickTimeStampingError.mutableMovieFailed("Failed to insert chapter media range.")
                }
                if let primaryVideo = videoTracks.first {
                    primaryVideo.addTrackAssociation(to: chapTrack, type: .chapterList)
                }
            }

            // 3. Apply merged QuickTime & ProApps studio metadata.
            movie.metadata = metadataBox.value

            if isCancelled() { throw CancellationError() }

            // 4. Rewrite only the QuickTime movie header atom into the CoW-cloned `.mov`.
            try movie.writeHeader(to: stagingURL, fileType: .mov, options: .addMovieHeaderToDestination)
            return usedClone
        }
    }

    // MARK: - Fallback Path: AVAssetReader -> AVAssetWriter (outputSettings: nil) Passthrough

    private static func executeReaderWriterPassthrough(
        sourceURL: URL,
        stagingURL: URL,
        sourceSnapshot: SourceMovieSnapshot,
        timecodePlan: TimecodeAuthoringPlan,
        chapters: [QuickTimeChapterMarker],
        metadata: [AVMetadataItem]
    ) async throws {
        if FileManager.default.fileExists(atPath: stagingURL.path) {
            try FileManager.default.removeItem(at: stagingURL)
        }
        let asset = AVURLAsset(url: sourceURL)
        let sourceTracks = try await asset.load(.tracks)

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: stagingURL, fileType: .mov)
        writer.metadata = metadata

        var trackPumps: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        var unpreservableVendorTracks: [String] = []
        var primaryVideoInput: AVAssetWriterInput?
        var existingTCInputs: [AVAssetWriterInput] = []

        for track in sourceTracks {
            let descs = (try? await track.load(.formatDescriptions)) ?? []
            let hint = descs.first
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false

            let input = AVAssetWriterInput(
                mediaType: track.mediaType,
                outputSettings: nil,
                sourceFormatHint: hint
            )
            input.expectsMediaDataInRealTime = false
            if track.mediaType == .video {
                input.transform = (try? await track.load(.preferredTransform)) ?? .identity
            }
            if let lang = try? await track.load(.extendedLanguageTag), !lang.isEmpty {
                input.extendedLanguageTag = lang
            }
            if let isEnabled = try? await track.load(.isEnabled) {
                input.marksOutputTrackAsEnabled = isEnabled
            }
            if track.mediaType != .audio, let naturalScale = try? await track.load(.naturalTimeScale), naturalScale > 0 {
                input.mediaTimeScale = naturalScale
            }

            if reader.canAdd(output) && writer.canAdd(input) {
                reader.add(output)
                writer.add(input)
                trackPumps.append((output, input))
                if track.mediaType == .video && primaryVideoInput == nil {
                    primaryVideoInput = input
                } else if track.mediaType == .timecode {
                    existingTCInputs.append(input)
                }
            } else if isVendorTrackType(track.mediaType) {
                unpreservableVendorTracks.append(track.mediaType.rawValue)
            } else {
                throw QuickTimeStampingError.readerWriterFailed(
                    "Could not attach passthrough track for media type '\(track.mediaType.rawValue)'."
                )
            }
        }

        // Fail closed when any vendor data track (e.g. DJI Gyroflow IMU) cannot be preserved cleanly!
        if !unpreservableVendorTracks.isEmpty {
            throw QuickTimeStampingError.unpreservableVendorTracks(unpreservableVendorTracks)
        }

        // Re-associate preserved native timecode tracks to primary video.
        if let primaryVideoInput {
            for existingTC in existingTCInputs {
                primaryVideoInput.addTrackAssociation(
                    withTrackOf: existingTC,
                    type: AVAssetTrack.AssociationType.timecode.rawValue
                )
            }
        }

        // Optional brand-new `tmcd` track.
        var authoredTCInput: AVAssetWriterInput?
        var authoredTCSamples: [CMSampleBuffer] = []
        if case .authorNew(let startTC, let rate, let crossesMidnight) = timecodePlan {
            authoredTCSamples = try makeTimecodeSampleBuffers(
                startTC: startTC,
                rate: rate,
                clipDuration: sourceSnapshot.duration,
                crossesMidnight: crossesMidnight
            )
            if let tcDesc = authoredTCSamples.first.flatMap({ CMSampleBufferGetFormatDescription($0) }) {
                let tcIn = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: tcDesc)
                tcIn.expectsMediaDataInRealTime = false
                tcIn.mediaTimeScale = rate.frameDurationTimescale
                guard writer.canAdd(tcIn) else {
                    throw QuickTimeStampingError.readerWriterFailed("Writer rejected timecode track input.")
                }
                writer.add(tcIn)
                primaryVideoInput?.addTrackAssociation(
                    withTrackOf: tcIn,
                    type: AVAssetTrack.AssociationType.timecode.rawValue
                )
                authoredTCInput = tcIn
            }
        }

        // Optional brand-new `chap` (`tx3g`) track.
        var authoredChapInput: AVAssetWriterInput?
        var authoredChapSamples: [CMSampleBuffer] = []
        if !chapters.isEmpty {
            authoredChapSamples = try makeChapterSampleBuffers(
                chapters: chapters,
                clipDuration: sourceSnapshot.duration
            )
            if let chapDesc = authoredChapSamples.first.flatMap({ CMSampleBufferGetFormatDescription($0) }) {
                let chapIn = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: chapDesc)
                chapIn.expectsMediaDataInRealTime = false
                chapIn.extendedLanguageTag = "en"
                chapIn.marksOutputTrackAsEnabled = false
                guard writer.canAdd(chapIn) else {
                    throw QuickTimeStampingError.readerWriterFailed("Writer rejected chapter text track input.")
                }
                writer.add(chapIn)
                primaryVideoInput?.addTrackAssociation(
                    withTrackOf: chapIn,
                    type: AVAssetTrack.AssociationType.chapterList.rawValue
                )
                authoredChapInput = chapIn
            }
        }

        guard reader.startReading() else {
            throw QuickTimeStampingError.readerWriterFailed(
                reader.error?.localizedDescription ?? "AVAssetReader failed to start."
            )
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw QuickTimeStampingError.readerWriterFailed(
                writer.error?.localizedDescription ?? "AVAssetWriter failed to start."
            )
        }
        writer.startSession(atSourceTime: .zero)

        // Pump every track concurrently via `requestMediaDataWhenReady(on:)` so multi-track
        // interleaving never deadlocks or drops frames. Each track registers a serial-queue
        // `forceFinish` hook so cancellation or sibling-track failure completes every group
        // entry exactly once even if an input stalls with `isReadyForMoreMediaData == false`.
        let pumpErrorBox = LockedErrorBox()
        let group = DispatchGroup()
        let writerBox = UncheckedSendableBox(writer)
        let forceFinishers = LockedClosureList()
        let progressClock = LockedProgressTimestamp()
        let triggerAbortAll: @Sendable (Error) -> Void = { err in
            pumpErrorBox.setIfUnset(err)
            forceFinishers.runAll()
        }

        // Progress-resetting stall watchdog: if every input stops accepting samples for 30 s
        // while reader/writer stay nominally active, abort all pumps so the global gate can
        // never wedge indefinitely.
        let stallWatchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        stallWatchdog.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
        stallWatchdog.setEventHandler {
            if progressClock.elapsedSecondsSinceLastProgress() >= 30.0 {
                triggerAbortAll(
                    QuickTimeStampingError.readerWriterFailed(
                        "AVAssetWriter passthrough stalled with zero sample progress for 30 s."
                    )
                )
            }
        }
        stallWatchdog.resume()

        // Observe writer/reader failure transitions independently of input readiness callbacks so
        // an AVFoundation failure while all inputs are waiting still releases `group.notify` and
        // the global serialization gate immediately.
        let writerStatusObserver = writer.observe(\.status, options: [.initial, .new]) { observedWriter, _ in
            let st = observedWriter.status
            if st == .failed || st == .cancelled {
                let msg = observedWriter.error?.localizedDescription
                    ?? "AVAssetWriter terminated unexpectedly (status=\(st.rawValue))."
                triggerAbortAll(QuickTimeStampingError.readerWriterFailed(msg))
            }
        }
        let readerStatusObserver = reader.observe(\.status, options: [.initial, .new]) { observedReader, _ in
            let st = observedReader.status
            if st == .failed || st == .cancelled {
                let msg = observedReader.error?.localizedDescription
                    ?? "AVAssetReader terminated unexpectedly (status=\(st.rawValue))."
                triggerAbortAll(QuickTimeStampingError.readerWriterFailed(msg))
            }
        }
        defer {
            stallWatchdog.cancel()
            writerStatusObserver.invalidate()
            readerStatusObserver.invalidate()
        }

        for (idx, pair) in trackPumps.enumerated() {
            let outputBox = UncheckedSendableBox(pair.0)
            let inputBox = UncheckedSendableBox(pair.1)
            let queue = DispatchQueue(label: "stagecam.qt.stamp.pump.\(idx)")
            group.enter()
            let finishedFlag = LockedBoolBox()
            let finishOnQueue: @Sendable () -> Void = {
                queue.async {
                    if finishedFlag.markOnce() {
                        inputBox.value.markAsFinished()
                        group.leave()
                    }
                }
            }
            forceFinishers.append(finishOnQueue)
            pair.1.requestMediaDataWhenReady(on: queue) {
                guard !finishedFlag.isSet else { return }
                let input = inputBox.value
                let output = outputBox.value
                while input.isReadyForMoreMediaData {
                    if pumpErrorBox.hasError || writerBox.value.status != .writing {
                        if writerBox.value.status != .writing {
                            let msg = writerBox.value.error?.localizedDescription ?? "AVAssetWriter stopped writing"
                            triggerAbortAll(QuickTimeStampingError.readerWriterFailed(msg))
                        }
                        if finishedFlag.markOnce() {
                            input.markAsFinished()
                            group.leave()
                        }
                        return
                    }
                    if let sampleBuffer = output.copyNextSampleBuffer() {
                        if !input.append(sampleBuffer) {
                            let msg = writerBox.value.error?.localizedDescription ?? "AVAssetWriterInput.append failed"
                            triggerAbortAll(QuickTimeStampingError.readerWriterFailed(msg))
                            if finishedFlag.markOnce() {
                                input.markAsFinished()
                                group.leave()
                            }
                            return
                        }
                        progressClock.touch()
                    } else {
                        if finishedFlag.markOnce() {
                            input.markAsFinished()
                            group.leave()
                        }
                        return
                    }
                }
                if writerBox.value.status != .writing {
                    let msg = writerBox.value.error?.localizedDescription ?? "AVAssetWriter stopped writing"
                    triggerAbortAll(QuickTimeStampingError.readerWriterFailed(msg))
                    if finishedFlag.markOnce() {
                        input.markAsFinished()
                        group.leave()
                    }
                }
            }
        }

        if let tcIn = authoredTCInput {
            let tcInBox = UncheckedSendableBox(tcIn)
            let samplesBox = UncheckedSendableBox(authoredTCSamples)
            let queue = DispatchQueue(label: "stagecam.qt.stamp.pump.tmcd")
            group.enter()
            let cursor = LockedIntBox()
            let finishedFlag = LockedBoolBox()
            let finishOnQueue: @Sendable () -> Void = {
                queue.async {
                    if finishedFlag.markOnce() {
                        tcInBox.value.markAsFinished()
                        group.leave()
                    }
                }
            }
            forceFinishers.append(finishOnQueue)
            tcIn.requestMediaDataWhenReady(on: queue) {
                guard !finishedFlag.isSet else { return }
                let input = tcInBox.value
                let samples = samplesBox.value
                while input.isReadyForMoreMediaData {
                    if pumpErrorBox.hasError || writerBox.value.status != .writing {
                        if writerBox.value.status != .writing {
                            let msg = writerBox.value.error?.localizedDescription ?? "AVAssetWriter stopped writing"
                            triggerAbortAll(QuickTimeStampingError.readerWriterFailed(msg))
                        }
                        if finishedFlag.markOnce() {
                            input.markAsFinished()
                            group.leave()
                        }
                        return
                    }
                    let idx = cursor.next()
                    if idx < samples.count {
                        if !input.append(samples[idx]) {
                            let msg = writerBox.value.error?.localizedDescription ?? "Failed appending tmcd sample"
                            triggerAbortAll(QuickTimeStampingError.readerWriterFailed(msg))
                            if finishedFlag.markOnce() {
                                input.markAsFinished()
                                group.leave()
                            }
                            return
                        }
                        progressClock.touch()
                    } else {
                        if finishedFlag.markOnce() {
                            input.markAsFinished()
                            group.leave()
                        }
                        return
                    }
                }
                if writerBox.value.status != .writing {
                    let msg = writerBox.value.error?.localizedDescription ?? "AVAssetWriter stopped writing"
                    triggerAbortAll(QuickTimeStampingError.readerWriterFailed(msg))
                    if finishedFlag.markOnce() {
                        input.markAsFinished()
                        group.leave()
                    }
                }
            }
        }

        if let chapIn = authoredChapInput {
            let chapInBox = UncheckedSendableBox(chapIn)
            let samplesBox = UncheckedSendableBox(authoredChapSamples)
            let queue = DispatchQueue(label: "stagecam.qt.stamp.pump.chap")
            group.enter()
            let cursor = LockedIntBox()
            let finishedFlag = LockedBoolBox()
            let finishOnQueue: @Sendable () -> Void = {
                queue.async {
                    if finishedFlag.markOnce() {
                        chapInBox.value.markAsFinished()
                        group.leave()
                    }
                }
            }
            forceFinishers.append(finishOnQueue)
            chapIn.requestMediaDataWhenReady(on: queue) {
                guard !finishedFlag.isSet else { return }
                let input = chapInBox.value
                let samples = samplesBox.value
                while input.isReadyForMoreMediaData {
                    if pumpErrorBox.hasError || writerBox.value.status != .writing {
                        if writerBox.value.status != .writing {
                            let msg = writerBox.value.error?.localizedDescription ?? "AVAssetWriter stopped writing"
                            triggerAbortAll(QuickTimeStampingError.readerWriterFailed(msg))
                        }
                        if finishedFlag.markOnce() {
                            input.markAsFinished()
                            group.leave()
                        }
                        return
                    }
                    let idx = cursor.next()
                    if idx < samples.count {
                        if !input.append(samples[idx]) {
                            let msg = writerBox.value.error?.localizedDescription ?? "Failed appending chap sample"
                            triggerAbortAll(QuickTimeStampingError.readerWriterFailed(msg))
                            if finishedFlag.markOnce() {
                                input.markAsFinished()
                                group.leave()
                            }
                            return
                        }
                        progressClock.touch()
                    } else {
                        if finishedFlag.markOnce() {
                            input.markAsFinished()
                            group.leave()
                        }
                        return
                    }
                }
                if writerBox.value.status != .writing {
                    let msg = writerBox.value.error?.localizedDescription ?? "AVAssetWriter stopped writing"
                    triggerAbortAll(QuickTimeStampingError.readerWriterFailed(msg))
                    if finishedFlag.markOnce() {
                        input.markAsFinished()
                        group.leave()
                    }
                }
            }
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                    continuation.resume()
                }
            }
        } onCancel: {
            triggerAbortAll(CancellationError())
        }

        if let err = pumpErrorBox.error {
            reader.cancelReading()
            writer.cancelWriting()
            throw err
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw QuickTimeStampingError.readerWriterFailed(
                reader.error?.localizedDescription ?? "AVAssetReader failed during passthrough."
            )
        }

        await writer.finishWriting()
        if writer.status != .completed {
            throw QuickTimeStampingError.readerWriterFailed(
                writer.error?.localizedDescription ?? "AVAssetWriter finished with status \(writer.status.rawValue)."
            )
        }
    }

    // MARK: - Mandatory Readback Verification

    private static func verifyStampedMovie(
        destinationURL: URL,
        sourceSnapshot: SourceMovieSnapshot,
        timecodePlan: TimecodeAuthoringPlan,
        authoredChapters: [QuickTimeChapterMarker],
        allowGPSInVideo: Bool,
        verifyAllCompressedSamples: Bool
    ) async throws -> QuickTimeReadbackVerification {
        let asset = AVURLAsset(url: destinationURL)
        let destDuration = try await asset.load(.duration)
        let destDurationSec = (destDuration.isNumeric && destDuration.seconds.isFinite) ? max(0, destDuration.seconds) : 0
        let destTracks = try await asset.load(.tracks)

        let addedTCTrack = {
            if case .authorNew = timecodePlan { return 1 }
            return 0
        }()
        let addedChapTrack = authoredChapters.isEmpty ? 0 : 1
        let expectedTrackCount = sourceSnapshot.trackCount + addedTCTrack + addedChapTrack

        guard destTracks.count == expectedTrackCount else {
            throw QuickTimeStampingError.verificationFailed(
                "Track count mismatch: expected \(expectedTrackCount), found \(destTracks.count)."
            )
        }

        let durationTolerance = max(0.05, 2.0 / max(1.0, sourceSnapshot.nominalVideoFPS))
        guard abs(destDurationSec - sourceSnapshot.durationSeconds) <= durationTolerance else {
            throw QuickTimeStampingError.verificationFailed(
                String(
                    format: "Duration mismatch: source %.3fs vs destination %.3fs.",
                    sourceSnapshot.durationSeconds,
                    destDurationSec
                )
            )
        }

        var destVideoSamples = 0
        var destAudioSamples = 0
        var destVendorTracks = 0
        var destFirstVideoBytes: Data?
        var destLastVideoBytes: Data?
        var destAllVideo: [Data] = []
        var destAllAudio: [Data] = []

        let sourceVideoTracks = sourceSnapshot.tracks.filter { $0.mediaType == .video }
        var videoTrackIndex = 0

        for track in destTracks {
            let mediaType = track.mediaType
            if isVendorTrackType(mediaType) {
                destVendorTracks += 1
            }
            if mediaType == .video {
                if videoTrackIndex < sourceVideoTracks.count {
                    let expected = sourceVideoTracks[videoTrackIndex]
                    let actualTransform = (try? await track.load(.preferredTransform)) ?? .identity
                    if !transformsMatch(expected.preferredTransform, actualTransform) {
                        throw QuickTimeStampingError.verificationFailed("Video preferredTransform was not preserved.")
                    }
                    if let firstDesc = (try? await track.load(.formatDescriptions))?.first {
                        let actualPrimaries = CMFormatDescriptionGetExtension(firstDesc, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String
                        let actualTransfer = CMFormatDescriptionGetExtension(firstDesc, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                        let actualMatrix = CMFormatDescriptionGetExtension(firstDesc, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String
                        if let expP = expected.colorPrimaries, actualPrimaries != expP {
                            throw QuickTimeStampingError.verificationFailed("Video color primaries changed (\(expP) -> \(actualPrimaries ?? "nil")).")
                        }
                        if let expT = expected.transferFunction, actualTransfer != expT {
                            throw QuickTimeStampingError.verificationFailed("Video transfer function changed (\(expT) -> \(actualTransfer ?? "nil")).")
                        }
                        if let expM = expected.ycbcrMatrix, actualMatrix != expM {
                            throw QuickTimeStampingError.verificationFailed("Video YCbCr matrix changed (\(expM) -> \(actualMatrix ?? "nil")).")
                        }
                    }
                }
                videoTrackIndex += 1
            }
            let stats = try await readTrackCompressedSamples(
                asset: asset,
                track: track,
                collectAll: verifyAllCompressedSamples && (mediaType == .video || mediaType == .audio)
            )
            if mediaType == .video {
                destVideoSamples += stats.count
                if destFirstVideoBytes == nil { destFirstVideoBytes = stats.firstBytes }
                destLastVideoBytes = stats.lastBytes ?? destLastVideoBytes
                if verifyAllCompressedSamples { destAllVideo.append(contentsOf: stats.allBytes) }
            } else if mediaType == .audio {
                destAudioSamples += stats.count
                if verifyAllCompressedSamples { destAllAudio.append(contentsOf: stats.allBytes) }
            }
        }

        guard destVendorTracks == sourceSnapshot.vendorTrackCount else {
            throw QuickTimeStampingError.verificationFailed(
                "Vendor track count mismatch: expected \(sourceSnapshot.vendorTrackCount), found \(destVendorTracks)."
            )
        }
        guard destVideoSamples == sourceSnapshot.videoSampleCount else {
            throw QuickTimeStampingError.verificationFailed(
                "Video sample count mismatch: expected \(sourceSnapshot.videoSampleCount), found \(destVideoSamples)."
            )
        }
        guard destAudioSamples == sourceSnapshot.audioSampleCount else {
            throw QuickTimeStampingError.verificationFailed(
                "Audio sample count mismatch: expected \(sourceSnapshot.audioSampleCount), found \(destAudioSamples)."
            )
        }

        let firstReadable = (sourceSnapshot.videoSampleCount == 0) || (destFirstVideoBytes != nil && destFirstVideoBytes == sourceSnapshot.firstVideoSampleBytes)
        let lastReadable = (sourceSnapshot.videoSampleCount == 0) || (destLastVideoBytes != nil && destLastVideoBytes == sourceSnapshot.lastVideoSampleBytes)
        guard firstReadable && lastReadable else {
            throw QuickTimeStampingError.verificationFailed("First or last video frame sample readback did not match source.")
        }

        var allByteIdentical = firstReadable && lastReadable
        if verifyAllCompressedSamples {
            let videoIdentical = (destAllVideo == sourceSnapshot.allVideoSamples)
            let audioIdentical = (destAllAudio == sourceSnapshot.allAudioSamples)
            allByteIdentical = videoIdentical && audioIdentical
            guard allByteIdentical else {
                throw QuickTimeStampingError.verificationFailed(
                    "Compressed sample byte-identity check failed (video=\(videoIdentical), audio=\(audioIdentical))."
                )
            }
        }

        // Verify timecode track readback.
        let destTCTracks = (try? await asset.loadTracks(withMediaType: .timecode)) ?? []
        let readbackTC = try await readFirstTimecodeSample(asset: asset)
        switch timecodePlan {
        case .none:
            guard destTCTracks.isEmpty else {
                throw QuickTimeStampingError.verificationFailed("Unexpected tmcd track present when none was authorized.")
            }
        case .preserveExisting(let expectedNative):
            guard destTCTracks.count == 1 else {
                throw QuickTimeStampingError.verificationFailed("Existing native tmcd track count changed to \(destTCTracks.count).")
            }
            guard readbackTC?.startFrame == expectedNative.startFrame else {
                throw QuickTimeStampingError.verificationFailed("Existing native tmcd start frame changed during stamping.")
            }
        case .authorNew(let startTC, let rate, _):
            guard destTCTracks.count == 1 else {
                throw QuickTimeStampingError.verificationFailed("Expected 1 authored tmcd track, found \(destTCTracks.count).")
            }
            let expectedFrame = Int64(startTC.frameNumber(for: rate))
            guard let readbackTC, readbackTC.startFrame == expectedFrame, readbackTC.isDropFrame == rate.isDropFrame else {
                throw QuickTimeStampingError.verificationFailed(
                    "Authored tmcd readback mismatch: expected frame \(expectedFrame) df=\(rate.isDropFrame), got \(String(describing: readbackTC))."
                )
            }
        }

        // Verify QuickTime `chap` chapter readback.
        var readbackChapterTitles: [String] = []
        if !authoredChapters.isEmpty {
            let groups = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: ["en"])
            for group in groups {
                if let item = group.items.first, let title = try? await item.load(.stringValue) {
                    readbackChapterTitles.append(title)
                }
            }
            let expectedTitles = authoredChapters.map(\.title)
            guard readbackChapterTitles == expectedTitles else {
                throw QuickTimeStampingError.verificationFailed(
                    "Chapter readback mismatch: expected \(expectedTitles), found \(readbackChapterTitles)."
                )
            }
        }

        // Verify GPS privacy invariant.
        let destMeta = (try? await asset.load(.metadata)) ?? []
        let destCommonMeta = (try? await asset.load(.commonMetadata)) ?? []
        let locationPresent = (destMeta + destCommonMeta).contains(where: { LosslessVideoMetadataInjector.isLocationMetadataItem($0) })
        if !allowGPSInVideo && locationPresent {
            throw QuickTimeStampingError.verificationFailed("Location metadata survived readback despite allowGPSInVideo=false.")
        }

        return QuickTimeReadbackVerification(
            sourceTrackCount: sourceSnapshot.trackCount,
            destinationTrackCount: destTracks.count,
            sourceDurationSeconds: sourceSnapshot.durationSeconds,
            destinationDurationSeconds: destDurationSec,
            videoSampleCount: destVideoSamples,
            audioSampleCount: destAudioSamples,
            firstFrameReadable: firstReadable,
            lastFrameReadable: lastReadable,
            compressedSamplesVerifiedByteIdentical: allByteIdentical,
            preservedVendorTrackCount: destVendorTracks,
            timecodeTrackCount: destTCTracks.count,
            readbackStartTimecodeFrame: readbackTC?.startFrame,
            readbackTimecodeDropFrame: readbackTC?.isDropFrame,
            readbackChapterTitles: readbackChapterTitles,
            locationMetadataPresent: locationPresent
        )
    }

    private static func transformsMatch(_ a: CGAffineTransform, _ b: CGAffineTransform) -> Bool {
        let eps: CGFloat = 1e-3
        return abs(a.a - b.a) < eps
            && abs(a.b - b.b) < eps
            && abs(a.c - b.c) < eps
            && abs(a.d - b.d) < eps
            && abs(a.tx - b.tx) < eps
            && abs(a.ty - b.ty) < eps
    }

    // MARK: - Low-Level CoreMedia `tmcd` & `chap` (`tx3g`) Sample Builders

    private static func makeTimecodeFormatDescription(rate: QuickTimeTimecodeRate) throws -> CMTimeCodeFormatDescription {
        var desc: CMTimeCodeFormatDescription?
        let flags: UInt32 = (rate.isDropFrame ? kCMTimeCodeFlag_DropFrame : 0) | kCMTimeCodeFlag_24HourMax
        let status = CMTimeCodeFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32,
            frameDuration: rate.cmFrameDuration,
            frameQuanta: UInt32(rate.nominalFramesPerSecond),
            flags: flags,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        guard status == noErr, let desc else {
            throw QuickTimeStampingError.invalidTimecode("CMTimeCodeFormatDescriptionCreate failed (\(status)).")
        }
        return desc
    }

    private static func makeSingleTimecodeSampleBuffer(
        formatDescription: CMTimeCodeFormatDescription,
        frameNumber: Int32,
        pts: CMTime,
        duration: CMTime
    ) throws -> CMSampleBuffer {
        var bigEndian = frameNumber.bigEndian
        var blockBuffer: CMBlockBuffer?
        let bStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: 4,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: 4,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard bStatus == kCMBlockBufferNoErr, let blockBuffer else {
            throw QuickTimeStampingError.invalidTimecode("CMBlockBuffer creation failed (\(bStatus)).")
        }
        let copyStatus = withUnsafeBytes(of: &bigEndian) { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: 4
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            throw QuickTimeStampingError.invalidTimecode("CMBlockBuffer copy failed (\(copyStatus)).")
        }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleSize = 4
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else {
            throw QuickTimeStampingError.invalidTimecode("CMSampleBufferCreate(tmcd) failed (\(sbStatus)).")
        }
        return sampleBuffer
    }

    /// Creates one `tmcd` sample at `t = 0` spanning the clip, OR two samples split at the exact
    /// midnight boundary (`frameNumber = 0`) when the clip rolls over `23:59:59:xx -> 00:00:00:00`.
    private static func makeTimecodeSampleBuffers(
        startTC: QuickTimeSMPTETimecode,
        rate: QuickTimeTimecodeRate,
        clipDuration: CMTime,
        crossesMidnight: Bool
    ) throws -> [CMSampleBuffer] {
        let desc = try makeTimecodeFormatDescription(rate: rate)
        let startFrame = startTC.frameNumber(for: rate)
        let totalDuration = CMTimeConvertScale(clipDuration, timescale: rate.frameDurationTimescale, method: .default)

        if crossesMidnight {
            let framesUntilMidnight = rate.framesPer24Hours - Int64(startFrame)
            if framesUntilMidnight > 0 {
                let firstPart = CMTime(
                    value: framesUntilMidnight * rate.frameDurationValue,
                    timescale: rate.frameDurationTimescale
                )
                let remainder = CMTimeSubtract(totalDuration, firstPart)
                if CMTimeCompare(firstPart, .zero) > 0 && CMTimeCompare(remainder, .zero) > 0 {
                    let s1 = try makeSingleTimecodeSampleBuffer(
                        formatDescription: desc,
                        frameNumber: startFrame,
                        pts: .zero,
                        duration: firstPart
                    )
                    let s2 = try makeSingleTimecodeSampleBuffer(
                        formatDescription: desc,
                        frameNumber: 0,
                        pts: firstPart,
                        duration: remainder
                    )
                    return [s1, s2]
                }
            }
        }

        let single = try makeSingleTimecodeSampleBuffer(
            formatDescription: desc,
            frameNumber: startFrame,
            pts: .zero,
            duration: totalDuration
        )
        return [single]
    }

    private static func makeChapterFormatDescription() throws -> CMFormatDescription {
        let fontName = Array("Helvetica".utf8)
        let ftabSize = UInt32(8 + 2 + 2 + 1 + fontName.count)
        let totalSize = UInt32(46 + Int(ftabSize))
        var tx3g: [UInt8] = [
            UInt8((totalSize >> 24) & 0xFF), UInt8((totalSize >> 16) & 0xFF), UInt8((totalSize >> 8) & 0xFF), UInt8(totalSize & 0xFF),
            0x74, 0x78, 0x33, 0x67, // 'tx3g'
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x01, 0xFF,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x01, 0x00, 0x0C,
            0xFF, 0xFF, 0xFF, 0xFF,
            UInt8((ftabSize >> 24) & 0xFF), UInt8((ftabSize >> 16) & 0xFF), UInt8((ftabSize >> 8) & 0xFF), UInt8(ftabSize & 0xFF),
            0x66, 0x74, 0x61, 0x62, // 'ftab'
            0x00, 0x01,
            0x00, 0x01,
            UInt8(fontName.count),
        ]
        tx3g.append(contentsOf: fontName)

        var desc: CMFormatDescription?
        let status = tx3g.withUnsafeBytes { raw in
            CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData(
                allocator: kCFAllocatorDefault,
                bigEndianTextDescriptionData: raw.baseAddress!,
                size: tx3g.count,
                flavor: nil,
                mediaType: kCMMediaType_Text,
                formatDescriptionOut: &desc
            )
        }
        guard status == noErr, let desc else {
            throw QuickTimeStampingError.mutableMovieFailed("CMTextFormatDescription creation failed (\(status)).")
        }
        return desc
    }

    private static func makeChapterSampleBuffers(
        chapters: [QuickTimeChapterMarker],
        clipDuration: CMTime
    ) throws -> [CMSampleBuffer] {
        guard !chapters.isEmpty else { return [] }
        let desc = try makeChapterFormatDescription()
        let timescale: CMTimeScale = 600
        let endTime = CMTimeConvertScale(clipDuration, timescale: timescale, method: .default)

        var samples: [CMSampleBuffer] = []
        samples.reserveCapacity(chapters.count)

        for idx in chapters.indices {
            let chapter = chapters[idx]
            let pts = CMTime(seconds: chapter.startSeconds, preferredTimescale: timescale)
            let nextPTS: CMTime
            if idx + 1 < chapters.count {
                nextPTS = CMTime(seconds: chapters[idx + 1].startSeconds, preferredTimescale: timescale)
            } else {
                nextPTS = endTime
            }
            let dur = CMTimeSubtract(nextPTS, pts)
            guard CMTimeCompare(dur, .zero) > 0 else { continue }

            let utf8 = Array(chapter.title.utf8)
            let len = UInt16(min(utf8.count, Int(UInt16.max)))
            var payload = Data(capacity: 2 + Int(len))
            payload.append(UInt8((len >> 8) & 0xFF))
            payload.append(UInt8(len & 0xFF))
            payload.append(contentsOf: utf8.prefix(Int(len)))

            var blockBuffer: CMBlockBuffer?
            let bStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: payload.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: payload.count,
                flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &blockBuffer
            )
            guard bStatus == kCMBlockBufferNoErr, let blockBuffer else {
                throw QuickTimeStampingError.mutableMovieFailed("Chapter CMBlockBuffer failed (\(bStatus)).")
            }
            let copyStatus = payload.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(
                    with: raw.baseAddress!,
                    blockBuffer: blockBuffer,
                    offsetIntoDestination: 0,
                    dataLength: payload.count
                )
            }
            guard copyStatus == kCMBlockBufferNoErr else {
                throw QuickTimeStampingError.mutableMovieFailed("Chapter CMBlockBuffer copy failed (\(copyStatus)).")
            }
            var timing = CMSampleTimingInfo(duration: dur, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
            var sampleSize = payload.count
            var sampleBuffer: CMSampleBuffer?
            let sbStatus = CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: desc,
                sampleCount: 1,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize,
                sampleBufferOut: &sampleBuffer
            )
            guard sbStatus == noErr, let sampleBuffer else {
                throw QuickTimeStampingError.mutableMovieFailed("Chapter CMSampleBufferCreate failed (\(sbStatus)).")
            }
            samples.append(sampleBuffer)
        }
        return samples
    }

    /// Reads back QuickTime ProApps studio keys and human-readable `cameraIdentifier` from a stamped `.mov`.
    public static func readStudioMetadata(from url: URL) async -> QuickTimeStudioMetadata {
        let asset = AVURLAsset(url: url)
        let items = (try? await asset.load(.metadata)) ?? []
        var byKey: [String: String] = [:]
        for item in items {
            guard item.keySpace == .quickTimeMetadata,
                  let key = item.key as? String,
                  let val = try? await item.load(.stringValue)
            else { continue }
            byKey[key] = val
        }
        return QuickTimeStudioMetadata(
            reel: byKey["com.apple.proapps.studio.reel"],
            scene: byKey["com.apple.proapps.studio.scene"],
            shot: byKey["com.apple.proapps.studio.shot"],
            angle: byKey["com.apple.proapps.studio.angle"],
            cameraName: byKey["com.apple.proapps.mio.cameraName"],
            cameraIdentifier: byKey["com.apple.quicktime.camera.identifier"]
        )
    }
}
#endif

// MARK: - Concurrency Helper Boxes (File-Private)

private let quickTimeBlockingIOQueue = DispatchQueue(
    label: "com.littledoginds.stagecam.quicktime-blocking-io",
    qos: .utility
)

/// Non-blocking, cancellation-aware FIFO async gate serializing `QuickTimeMovieStampingEngine.stamp`
/// across callers so concurrent test suites or queues never stampede CoreMedia XPC on 3-vCPU VMs.
private actor QuickTimeStampingSerialGate {
    static let shared = QuickTimeStampingSerialGate()

    private var isLocked = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    static func withLock<T: Sendable>(
        _ operation: () async throws -> T
    ) async throws -> T {
        try await shared.acquire()
        do {
            let value = try await operation()
            await shared.release()
            return value
        } catch {
            await shared.release()
            throw error
        }
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if !isLocked {
            isLocked = true
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !isLocked {
                    isLocked = true
                    continuation.resume()
                } else {
                    waiters.append((id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            isLocked = false
        }
    }
}

private final class UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private final class LockedErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?

    var hasError: Bool { lock.withLock { stored != nil } }
    var error: Error? { lock.withLock { stored } }

    func setIfUnset(_ err: Error) {
        lock.withLock {
            if stored == nil { stored = err }
        }
    }
}

private final class LockedBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.withLock { value }
    }

    func markOnce() -> Bool {
        lock.withLock {
            if value { return false }
            value = true
            return true
        }
    }
}

private final class LockedClosureList: @unchecked Sendable {
    private let lock = NSLock()
    private var closures: [@Sendable () -> Void] = []
    private var hasTriggered = false

    func append(_ closure: @escaping @Sendable () -> Void) {
        let shouldRunImmediately = lock.withLock { () -> Bool in
            if hasTriggered { return true }
            closures.append(closure)
            return false
        }
        if shouldRunImmediately {
            closure()
        }
    }

    func runAll() {
        let snapshot = lock.withLock { () -> [@Sendable () -> Void] in
            hasTriggered = true
            let copy = closures
            closures.removeAll()
            return copy
        }
        for fn in snapshot {
            fn()
        }
    }
}

private final class LockedProgressTimestamp: @unchecked Sendable {
    private let lock = NSLock()
    private var lastProgress = ContinuousClock.now

    func touch() {
        lock.withLock {
            lastProgress = ContinuousClock.now
        }
    }

    func elapsedSecondsSinceLastProgress() -> Double {
        let elapsed = lock.withLock { ContinuousClock.now - lastProgress }
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }
}

private final class LockedIntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock {
            let current = value
            value += 1
            return current
        }
    }
}

// MARK: - Resumable Persisted "Needs Stamp" Index & Serial Thermal/Recording-Safe Queue

/// Lifecycle state of a persisted QuickTime stamping job.
public enum PendingStampStatus: String, Codable, Equatable, Hashable, Sendable {
    case pending
    case inProgress
    case pausedRecording
    case pausedThermal
    case failed
}

/// Durable entry inside `PendingStampIndex` so crash or cancellation at any step leaves the raw
/// clip untouched on disk and allows clean resumption on next launch.
public struct PendingStampEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var sourceRelativePath: String
    public var destinationRelativePath: String
    public var originalFileName: String
    public var takeID: UUID?
    public var cameraID: UUID?
    public var allowGPSInVideo: Bool
    public var timecodeRequest: QuickTimeTimecodeStampRequest?
    public var chapters: [QuickTimeChapterMarker]
    public var studioMetadata: QuickTimeStudioMetadata?
    public var opticsSummary: String?
    public var status: PendingStampStatus
    public var attemptCount: Int
    public var enqueuedAtUTC: Date
    public var lastError: String?

    public init(
        id: String = UUID().uuidString,
        sourceRelativePath: String,
        destinationRelativePath: String,
        originalFileName: String,
        takeID: UUID? = nil,
        cameraID: UUID? = nil,
        allowGPSInVideo: Bool = false,
        timecodeRequest: QuickTimeTimecodeStampRequest? = nil,
        chapters: [QuickTimeChapterMarker] = [],
        studioMetadata: QuickTimeStudioMetadata? = nil,
        opticsSummary: String? = nil,
        status: PendingStampStatus = .pending,
        attemptCount: Int = 0,
        enqueuedAtUTC: Date = Date(),
        lastError: String? = nil
    ) {
        self.id = id
        self.sourceRelativePath = sourceRelativePath
        self.destinationRelativePath = destinationRelativePath
        self.originalFileName = originalFileName
        self.takeID = takeID
        self.cameraID = cameraID
        self.allowGPSInVideo = allowGPSInVideo
        self.timecodeRequest = timecodeRequest
        self.chapters = chapters
        self.studioMetadata = studioMetadata
        self.opticsSummary = opticsSummary
        self.status = status
        self.attemptCount = attemptCount
        self.enqueuedAtUTC = enqueuedAtUTC
        self.lastError = lastError
    }
}

/// Atomic on-disk `"needs stamp"` queue manifest (`pending-stamps.json`).
public struct PendingStampIndex: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var updatedAtUTC: Date
    public var entries: [PendingStampEntry]

    public init(
        schemaVersion: Int = PendingStampIndex.currentSchemaVersion,
        updatedAtUTC: Date = Date(),
        entries: [PendingStampEntry] = []
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAtUTC = updatedAtUTC
        self.entries = entries
    }
}

/// Atomic file-backed persistence store for `PendingStampIndex`, with crash recovery that resets
/// interrupted `.inProgress` entries back to `.pending` and purges orphaned `.stagecam-stamp-*` files.
public final class PendingStampIndexStore: @unchecked Sendable {
    public let baseDirectory: URL
    public let indexFileURL: URL
    private let lock = NSLock()

    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
        self.indexFileURL = baseDirectory.appendingPathComponent("pending-stamps.json")
    }

    public func loadAndRecoverAfterCrash() throws -> PendingStampIndex {
        try lock.withLock {
            try StorageProtection.ensureDirectory(at: baseDirectory, excludeFromBackup: true, protect: true)
            // Purge any orphaned staging or proxy-alias files left by a crash mid-stamp.
            if let enumerator = FileManager.default.enumerator(
                at: baseDirectory,
                includingPropertiesForKeys: nil,
                options: [.skipsPackageDescendants]
            ) {
                while let item = enumerator.nextObject() as? URL {
                    let name = item.lastPathComponent
                    if name.hasPrefix(".stagecam-stamp-") || name.hasPrefix(".stagecam-proxy-src-") {
                        try? FileManager.default.removeItem(at: item)
                    }
                }
            }
            guard FileManager.default.fileExists(atPath: indexFileURL.path) else {
                return PendingStampIndex()
            }
            let data = try Data(contentsOf: indexFileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var index = try decoder.decode(PendingStampIndex.self, from: data)
            var mutated = false
            for i in index.entries.indices {
                if index.entries[i].status == .inProgress {
                    index.entries[i].status = .pending
                    mutated = true
                }
            }
            // Drop entries whose raw source clip was explicitly deleted by the user.
            let originalCount = index.entries.count
            index.entries.removeAll { entry in
                let srcURL = baseDirectory.appendingPathComponent(entry.sourceRelativePath)
                return !FileManager.default.fileExists(atPath: srcURL.path)
            }
            if mutated || index.entries.count != originalCount {
                try saveUnlocked(index)
            }
            return index
        }
    }

    public func save(_ index: PendingStampIndex) throws {
        try lock.withLock {
            try saveUnlocked(index)
        }
    }

    private func saveUnlocked(_ index: PendingStampIndex) throws {
        try StorageProtection.ensureDirectory(at: baseDirectory, excludeFromBackup: true, protect: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(index)
        try StorageProtection.writeProtectedAtomically(data, to: indexFileURL)
    }
}

/// Closure type for injectable stamping workers in `QuickTimeStampingQueue` tests.
public typealias QuickTimeStampExecutor = @Sendable (
    _ sourceURL: URL,
    _ destinationURL: URL,
    _ request: QuickTimeStampRequest
) async throws -> QuickTimeStampResult

/// Named default stamp executor (avoids Swift 6.2 closure-literal async default args).
public func defaultQuickTimeStampExecute(
    sourceURL: URL,
    destinationURL: URL,
    request: QuickTimeStampRequest
) async throws -> QuickTimeStampResult {
    #if canImport(AVFoundation) && canImport(CoreMedia)
    try await QuickTimeMovieStampingEngine.stamp(
        sourceURL: sourceURL,
        destinationURL: destinationURL,
        request: request
    )
    #else
    throw QuickTimeStampingError.mutableMovieFailed("AVFoundation is unavailable on this platform.")
    #endif
}

/// Named default recording-active predicate (`false`).
public func defaultQuickTimeStampingNotRecording() async -> Bool {
    false
}

/// Named default thermal-state provider reading `ProcessInfo.processInfo.thermalState`.
public func defaultQuickTimeStampingThermalState() -> ProcessInfo.ThermalState {
    ProcessInfo.processInfo.thermalState
}

/// Serial, resumable QuickTime `.mov` stamping queue that:
/// - Runs strictly ONE stamp job at a time (never parallel disk/memory spikes).
/// - NEVER stamps while any camera is recording (cancels/pauses cleanly if recording starts).
/// - Pauses automatically when device thermal state is `.serious` or `.critical`.
/// - Persists every job in `PendingStampIndex` so crash or cancellation at any step preserves
///   the untouched raw clip on disk and resumes cleanly when safe.
public actor QuickTimeStampingQueue {
    public enum DrainOutcome: Equatable, Sendable {
        case idle
        case completed(stampedCount: Int, failedCount: Int)
        case pausedForRecording(remainingCount: Int)
        case pausedForThermal(thermalState: ProcessInfo.ThermalState, remainingCount: Int)
    }

    private let store: PendingStampIndexStore
    private let isRecordingActive: @Sendable () async -> Bool
    private let thermalStateProvider: @Sendable () -> ProcessInfo.ThermalState
    private let executor: QuickTimeStampExecutor
    private var index: PendingStampIndex
    private var activeJobTask: Task<QuickTimeStampResult, Error>?
    private var activeJobID: String?
    private var isDraining: Bool = false
    private var maxObservedConcurrency: Int = 0
    private var currentConcurrency: Int = 0

    public init(
        baseDirectory: URL,
        isRecordingActive: @escaping @Sendable () async -> Bool = defaultQuickTimeStampingNotRecording,
        thermalStateProvider: @escaping @Sendable () -> ProcessInfo.ThermalState = defaultQuickTimeStampingThermalState,
        executor: @escaping QuickTimeStampExecutor = defaultQuickTimeStampExecute
    ) throws {
        let store = PendingStampIndexStore(baseDirectory: baseDirectory)
        self.store = store
        self.isRecordingActive = isRecordingActive
        self.thermalStateProvider = thermalStateProvider
        self.executor = executor
        self.index = try store.loadAndRecoverAfterCrash()
    }

    public func pendingEntries() -> [PendingStampEntry] {
        index.entries
    }

    public func peakObservedConcurrency() -> Int {
        maxObservedConcurrency
    }

    /// Enqueues a clip for serial background stamping and persists the `"needs stamp"` index immediately.
    public func enqueue(_ entry: PendingStampEntry) throws {
        if let existingIdx = index.entries.firstIndex(where: { $0.id == entry.id }) {
            index.entries[existingIdx] = entry
        } else {
            index.entries.append(entry)
        }
        index.updatedAtUTC = Date()
        try store.save(index)
    }

    /// Cancels any active stamp immediately because camera recording started, keeping the entry
    /// durably queued as `.pausedRecording` and leaving the raw clip untouched.
    public func pauseForRecording() throws {
        activeJobTask?.cancel()
        if let activeJobID, let idx = index.entries.firstIndex(where: { $0.id == activeJobID }) {
            index.entries[idx].status = .pausedRecording
        }
        index.updatedAtUTC = Date()
        try store.save(index)
    }

    /// Cancels any active stamp immediately because device thermal state reached `.serious` or
    /// `.critical`, keeping the entry durably queued as `.pausedThermal` and leaving raw clips untouched.
    public func pauseForThermal() throws {
        activeJobTask?.cancel()
        if let activeJobID, let idx = index.entries.firstIndex(where: { $0.id == activeJobID }) {
            index.entries[idx].status = .pausedThermal
        }
        index.updatedAtUTC = Date()
        try store.save(index)
    }

    /// Cancels and removes any queued or active stamp entry for `sourceRelativePath` (e.g. when the
    /// operator explicitly deletes a clip in Camera Node Settings).
    public func cancelAndRemove(sourceRelativePath: String) throws {
        if let activeJobID,
           let active = index.entries.first(where: { $0.id == activeJobID }),
           active.sourceRelativePath == sourceRelativePath
        {
            activeJobTask?.cancel()
        }
        let originalCount = index.entries.count
        index.entries.removeAll { $0.sourceRelativePath == sourceRelativePath }
        if index.entries.count != originalCount {
            index.updatedAtUTC = Date()
            try store.save(index)
        }
    }

    /// Drains all queued entries serially while neither recording nor thermally throttled.
    /// Returns immediately with `.pausedForRecording` or `.pausedForThermal` if guardrails engage.
    public func processPending(
        takesByID: [UUID: ShowTakeSidecar] = [:],
        preferences: VideoMetadataPreferences? = nil
    ) async throws -> DrainOutcome {
        guard !isDraining else { return .idle }
        guard !index.entries.isEmpty else { return .idle }
        isDraining = true
        defer { isDraining = false }

        var stampedCount = 0
        var failedCount = 0

        while let nextIdx = index.entries.firstIndex(where: {
            $0.status == .pending || $0.status == .pausedRecording || $0.status == .pausedThermal
        }) {
            if await isRecordingActive() {
                index.entries[nextIdx].status = .pausedRecording
                index.updatedAtUTC = Date()
                try store.save(index)
                return .pausedForRecording(remainingCount: remainingPendingCount())
            }

            let thermal = thermalStateProvider()
            if thermal == .serious || thermal == .critical {
                index.entries[nextIdx].status = .pausedThermal
                index.updatedAtUTC = Date()
                try store.save(index)
                return .pausedForThermal(thermalState: thermal, remainingCount: remainingPendingCount())
            }

            var entry = index.entries[nextIdx]
            entry.status = .inProgress
            entry.attemptCount += 1
            entry.lastError = nil
            index.entries[nextIdx] = entry
            index.updatedAtUTC = Date()
            try store.save(index)

            let sourceURL = store.baseDirectory.appendingPathComponent(entry.sourceRelativePath)
            let destURL = store.baseDirectory.appendingPathComponent(entry.destinationRelativePath)
            let take = entry.takeID.flatMap { takesByID[$0] }
            let camera = entry.cameraID.flatMap { cid in take?.cameras.first(where: { $0.cameraID == cid }) }

            let request = QuickTimeStampRequest(
                take: take,
                camera: camera,
                clipContext: nil,
                preferences: preferences,
                allowGPSInVideo: entry.allowGPSInVideo,
                timecode: entry.timecodeRequest,
                chapters: entry.chapters,
                studioMetadata: entry.studioMetadata,
                opticsSummary: entry.opticsSummary
            )

            currentConcurrency += 1
            maxObservedConcurrency = max(maxObservedConcurrency, currentConcurrency)
            let exec = self.executor
            let jobTask = Task<QuickTimeStampResult, Error> {
                try await exec(sourceURL, destURL, request)
            }
            activeJobTask = jobTask
            activeJobID = entry.id

            do {
                _ = try await jobTask.value
                currentConcurrency -= 1
                activeJobTask = nil
                activeJobID = nil

                // Remove completed entry from pending index.
                index.entries.removeAll { $0.id == entry.id }
                index.updatedAtUTC = Date()
                try store.save(index)
                stampedCount += 1
            } catch is CancellationError {
                currentConcurrency -= 1
                activeJobTask = nil
                activeJobID = nil
                let recordingNow = await isRecordingActive()
                let thermalNow = thermalStateProvider()
                let thermalBlocked = (thermalNow == .serious || thermalNow == .critical)
                if let idx = index.entries.firstIndex(where: { $0.id == entry.id }) {
                    if recordingNow {
                        index.entries[idx].status = .pausedRecording
                    } else if thermalBlocked {
                        index.entries[idx].status = .pausedThermal
                    } else {
                        index.entries[idx].status = .pending
                    }
                    index.updatedAtUTC = Date()
                    try store.save(index)
                }
                if recordingNow {
                    return .pausedForRecording(remainingCount: remainingPendingCount())
                }
                if thermalBlocked {
                    return .pausedForThermal(thermalState: thermalNow, remainingCount: remainingPendingCount())
                }
                throw CancellationError()
            } catch {
                currentConcurrency -= 1
                activeJobTask = nil
                activeJobID = nil
                if let idx = index.entries.firstIndex(where: { $0.id == entry.id }) {
                    index.entries[idx].status = .failed
                    index.entries[idx].lastError = error.localizedDescription
                    index.updatedAtUTC = Date()
                    try store.save(index)
                }
                failedCount += 1
            }
        }

        return .completed(stampedCount: stampedCount, failedCount: failedCount)
    }

    private func remainingPendingCount() -> Int {
        index.entries.filter { $0.status != .failed }.count
    }
}
