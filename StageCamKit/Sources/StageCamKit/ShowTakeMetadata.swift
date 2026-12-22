import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

/// Validated WGS-84 location fix captured ONLY when the operator explicitly opts into location tagging.
public struct LocationSample: Codable, Equatable, Hashable, Sendable {
    public var timestampUTC: Date
    public var latitude: Double
    public var longitude: Double
    public var altitudeMeters: Double?
    public var horizontalAccuracyMeters: Double?
    public var speedMetersPerSecond: Double?
    public var courseDegrees: Double?

    public init?(
        timestampUTC: Date,
        latitude: Double,
        longitude: Double,
        altitudeMeters: Double? = nil,
        horizontalAccuracyMeters: Double? = nil,
        speedMetersPerSecond: Double? = nil,
        courseDegrees: Double? = nil
    ) {
        guard latitude.isFinite, longitude.isFinite,
              (-90.0...90.0).contains(latitude),
              (-180.0...180.0).contains(longitude)
        else { return nil }
        self.timestampUTC = timestampUTC
        self.latitude = latitude
        self.longitude = longitude
        self.altitudeMeters = altitudeMeters.flatMap { $0.isFinite ? $0 : nil }
        self.horizontalAccuracyMeters = horizontalAccuracyMeters.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.speedMetersPerSecond = speedMetersPerSecond.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.courseDegrees = courseDegrees.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
    }

    /// Formats coordinates as an ISO-6709 string for QuickTime / MP4 `commonIdentifierLocation`
    /// (e.g., `+37.331820-122.031180+015.0/`).
    public var iso6709String: String {
        let latSign = latitude >= 0 ? "+" : "-"
        let lonSign = longitude >= 0 ? "+" : "-"
        let latMag = String(format: "%09.6f", abs(latitude))
        let lonMag = String(format: "%010.6f", abs(longitude))
        if let alt = altitudeMeters {
            let altSign = alt >= 0 ? "+" : "-"
            let altMag = String(format: "%.1f", abs(alt))
            return "\(latSign)\(latMag)\(lonSign)\(lonMag)\(altSign)\(altMag)/"
        }
        return "\(latSign)\(latMag)\(lonSign)\(lonMag)/"
    }
}

/// Operator cue category tapped live during a take on the EVS-style Typed Cue Pad.
public enum ShowCueType: String, Codable, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case mark
    case highlight
    case sloMo
    case segment
    case badTake

    public var id: String { rawValue }

    /// Full operator-facing title.
    public var displayName: String {
        switch self {
        case .mark: "Mark"
        case .highlight: "Highlight"
        case .sloMo: "Slo-Mo"
        case .segment: "Song / Segment"
        case .badTake: "Mistake / Bad Take"
        }
    }

    /// Compact button label for dark-auditorium cue pads.
    public var shortLabel: String {
        switch self {
        case .mark: "Mark"
        case .highlight: "Highlight"
        case .sloMo: "Slo-Mo"
        case .segment: "Segment"
        case .badTake: "Bad Take"
        }
    }

    /// Default numbered label prefix when the operator taps one-touch cues without custom text.
    public var defaultLabelPrefix: String {
        switch self {
        case .mark: "Cue"
        case .highlight: "Highlight"
        case .sloMo: "Slo-Mo"
        case .segment: "Segment"
        case .badTake: "Bad Take"
        }
    }

    /// SF Symbol icon name for cue pad buttons.
    public var systemImage: String {
        switch self {
        case .mark: "bookmark.fill"
        case .highlight: "star.fill"
        case .sloMo: "slowmo"
        case .segment: "music.note.list"
        case .badTake: "exclamationmark.triangle.fill"
        }
    }

    /// Automatic pre-/post-roll clip window for ranged cue types (`nil` for point cues).
    public var defaultWindow: ShowCueRangeWindow? {
        switch self {
        case .highlight:
            ShowCueRangeWindow(preRollSeconds: 10, postRollSeconds: 5)
        case .sloMo:
            ShowCueRangeWindow(preRollSeconds: 5, postRollSeconds: 5)
        case .mark, .segment, .badTake:
            nil
        }
    }

    /// Final Cut Pro FCPXML `<keyword value="..."/>` tag name for ranged cues.
    public var fcpxmlKeywordValue: String {
        switch self {
        case .mark: "Cue"
        case .highlight: "Highlight"
        case .sloMo: "Slo-Mo"
        case .segment: "Segment"
        case .badTake: "Bad Take"
        }
    }
}

/// Pre-/post-roll window around a live cue tap, clamped cleanly to take start (`>= 0`).
public struct ShowCueRangeWindow: Codable, Equatable, Hashable, Sendable {
    public let preRollSeconds: Double
    public let postRollSeconds: Double

    public init(preRollSeconds: Double, postRollSeconds: Double) {
        self.preRollSeconds = max(0, preRollSeconds.isFinite ? preRollSeconds : 0)
        self.postRollSeconds = max(0, postRollSeconds.isFinite ? postRollSeconds : 0)
    }

    /// Computes `[start, end]` offsets in seconds from take start, clamping `start >= 0`.
    public func clampedRange(around elapsedSeconds: Double) -> (start: Double, end: Double) {
        let safeElapsed = max(0, elapsedSeconds.isFinite ? elapsedSeconds : 0)
        let start = max(0, safeElapsed - preRollSeconds)
        let end = max(start, safeElapsed + postRollSeconds)
        return (start, end)
    }

    /// Compact range label such as `-10/+5s`.
    public var compactBadge: String {
        "-\(Self.formatSeconds(preRollSeconds))/+\(Self.formatSeconds(postRollSeconds))s"
    }

    private static func formatSeconds(_ value: Double) -> String {
        let rounded = value.rounded()
        if abs(value - rounded) < 0.05 {
            return String(Int(rounded))
        }
        return String(format: "%.1f", value)
    }
}

/// Result of dropping a live cue marker, distinguishing durable sidecar saves from in-memory-only
/// cues when disk persistence fails so Controls and Woodstock HUD can warn the operator immediately.
public struct ShowCueAddResult: Equatable, Sendable {
    public let marker: ShowCueMarker
    public let persisted: Bool
    public let errorMessage: String?

    public init(marker: ShowCueMarker, persisted: Bool, errorMessage: String? = nil) {
        self.marker = marker
        self.persisted = persisted
        self.errorMessage = errorMessage
    }
}

/// Live cue/chapter marker tapped by the operator during a take.
public struct ShowCueMarker: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var timestampUTC: Date
    public var elapsedSeconds: Double
    public var label: String
    public var note: String?
    /// Optional cue category (`nil` in legacy `show-take.json` files, treated as `.mark`).
    public var cueType: ShowCueType?
    /// Optional ranged clip start offset in seconds from take start (clamped `>= 0`).
    public var rangeStartOffsetSeconds: Double?
    /// Optional ranged clip end offset in seconds from take start (`>= rangeStartOffsetSeconds`).
    public var rangeEndOffsetSeconds: Double?

    public init(
        id: UUID = UUID(),
        timestampUTC: Date,
        elapsedSeconds: Double,
        label: String,
        note: String? = nil,
        cueType: ShowCueType? = nil,
        rangeStartOffsetSeconds: Double? = nil,
        rangeEndOffsetSeconds: Double? = nil
    ) {
        self.id = id
        self.timestampUTC = timestampUTC
        self.elapsedSeconds = max(0, elapsedSeconds.isFinite ? elapsedSeconds : 0)
        self.label = label
        self.note = note
        self.cueType = cueType
        let sanitizedStart = rangeStartOffsetSeconds.flatMap { $0.isFinite ? max(0, $0) : nil }
        let sanitizedEnd = rangeEndOffsetSeconds.flatMap { $0.isFinite ? max(0, $0) : nil }
        if let start = sanitizedStart, let end = sanitizedEnd {
            self.rangeStartOffsetSeconds = start
            self.rangeEndOffsetSeconds = max(start, end)
        } else {
            self.rangeStartOffsetSeconds = sanitizedStart
            self.rangeEndOffsetSeconds = sanitizedEnd
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestampUTC, elapsedSeconds, label, note
        case cueType, rangeStartOffsetSeconds, rangeEndOffsetSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(UUID.self, forKey: .id)
        let timestampUTC = try c.decode(Date.self, forKey: .timestampUTC)
        let elapsedSeconds = try c.decode(Double.self, forKey: .elapsedSeconds)
        let label = try c.decode(String.self, forKey: .label)
        let note = try c.decodeIfPresent(String.self, forKey: .note)
        // Forward-compatible decoding: unknown future cueType raw strings fall back cleanly to nil.
        let rawCueType = try c.decodeIfPresent(String.self, forKey: .cueType)
        let cueType = rawCueType.flatMap(ShowCueType.init(rawValue:))
        let rangeStart = try c.decodeIfPresent(Double.self, forKey: .rangeStartOffsetSeconds)
        let rangeEnd = try c.decodeIfPresent(Double.self, forKey: .rangeEndOffsetSeconds)
        self.init(
            id: id,
            timestampUTC: timestampUTC,
            elapsedSeconds: elapsedSeconds,
            label: label,
            note: note,
            cueType: cueType,
            rangeStartOffsetSeconds: rangeStart,
            rangeEndOffsetSeconds: rangeEnd
        )
    }

    /// Creates a typed cue marker, automatically applying and clamping its range window when applicable.
    public static func makeTyped(
        id: UUID = UUID(),
        type: ShowCueType,
        timestampUTC: Date,
        elapsedSeconds: Double,
        label: String,
        note: String? = nil,
        window: ShowCueRangeWindow? = nil
    ) -> ShowCueMarker {
        let effectiveWindow = window ?? type.defaultWindow
        let range = effectiveWindow?.clampedRange(around: elapsedSeconds)
        return ShowCueMarker(
            id: id,
            timestampUTC: timestampUTC,
            elapsedSeconds: elapsedSeconds,
            label: label,
            note: note,
            cueType: type,
            rangeStartOffsetSeconds: range?.start,
            rangeEndOffsetSeconds: range?.end
        )
    }

    /// Resolved cue type, defaulting legacy markers without `cueType` to `.mark`.
    public var effectiveCueType: ShowCueType {
        cueType ?? .mark
    }

    /// True when both start and end range offsets are present.
    public var hasRange: Bool {
        rangeStartOffsetSeconds != nil && rangeEndOffsetSeconds != nil
    }

    /// Formatted `MM:SS–MM:SS` clip range if ranged, or `MM:SS` tap timecode otherwise.
    public var formattedTimeSummary: String {
        if let start = rangeStartOffsetSeconds, let end = rangeEndOffsetSeconds {
            return "\(Self.formatClock(start))–\(Self.formatClock(end))"
        }
        return Self.formatClock(elapsedSeconds)
    }

    private static func formatClock(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let mins = clamped / 60
        let secs = clamped % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

/// Per-camera metadata captured across a take for lossless video tagging and FCPXML angle sync.
public struct TakeCameraRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID { cameraID }
    public var cameraID: UUID
    public var nickname: String
    public var role: String
    public var modelName: String
    public var firmwareVersion: String?
    public var frameRate: Double?
    public var mixedFrameRateOverride: Bool
    public var timecodeAtStart: String?
    public var timecodeAtStop: String?
    /// Exact UTC instant when `timecodeAtStart` was sampled (avoids Start All latency skew in drift math).
    public var timecodeAtStartCapturedAtUTC: Date?
    /// Exact UTC instant when `timecodeAtStop` was sampled (avoids staggered-stop skew in drift math).
    public var timecodeAtStopCapturedAtUTC: Date?
    public var startedAtUTC: Date?
    public var stoppedAtUTC: Date?
    public var confirmedStart: Bool
    public var confirmedStop: Bool

    public init(
        cameraID: UUID,
        nickname: String,
        role: String,
        modelName: String,
        firmwareVersion: String? = nil,
        frameRate: Double? = nil,
        mixedFrameRateOverride: Bool = false,
        timecodeAtStart: String? = nil,
        timecodeAtStop: String? = nil,
        timecodeAtStartCapturedAtUTC: Date? = nil,
        timecodeAtStopCapturedAtUTC: Date? = nil,
        startedAtUTC: Date? = nil,
        stoppedAtUTC: Date? = nil,
        confirmedStart: Bool = false,
        confirmedStop: Bool = false
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.role = role
        self.modelName = modelName
        self.firmwareVersion = firmwareVersion
        self.frameRate = frameRate
        self.mixedFrameRateOverride = mixedFrameRateOverride
        self.timecodeAtStart = timecodeAtStart
        self.timecodeAtStop = timecodeAtStop
        self.timecodeAtStartCapturedAtUTC = timecodeAtStartCapturedAtUTC
        self.timecodeAtStopCapturedAtUTC = timecodeAtStopCapturedAtUTC
        self.startedAtUTC = startedAtUTC
        self.stoppedAtUTC = stoppedAtUTC
        self.confirmedStart = confirmedStart
        self.confirmedStop = confirmedStop
    }

    private enum CodingKeys: String, CodingKey {
        case cameraID, nickname, role, modelName, firmwareVersion
        case frameRate, mixedFrameRateOverride
        case timecodeAtStart, timecodeAtStop
        case timecodeAtStartCapturedAtUTC, timecodeAtStopCapturedAtUTC
        case startedAtUTC, stoppedAtUTC
        case confirmedStart, confirmedStop
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.cameraID = try c.decode(UUID.self, forKey: .cameraID)
        self.nickname = try c.decode(String.self, forKey: .nickname)
        self.role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
        self.modelName = try c.decode(String.self, forKey: .modelName)
        self.firmwareVersion = try c.decodeIfPresent(String.self, forKey: .firmwareVersion)
        self.frameRate = try c.decodeIfPresent(Double.self, forKey: .frameRate)
        self.mixedFrameRateOverride = try c.decodeIfPresent(Bool.self, forKey: .mixedFrameRateOverride) ?? false
        self.timecodeAtStart = try c.decodeIfPresent(String.self, forKey: .timecodeAtStart)
        self.timecodeAtStop = try c.decodeIfPresent(String.self, forKey: .timecodeAtStop)
        self.timecodeAtStartCapturedAtUTC = try c.decodeIfPresent(Date.self, forKey: .timecodeAtStartCapturedAtUTC)
        self.timecodeAtStopCapturedAtUTC = try c.decodeIfPresent(Date.self, forKey: .timecodeAtStopCapturedAtUTC)
        self.startedAtUTC = try c.decodeIfPresent(Date.self, forKey: .startedAtUTC)
        self.stoppedAtUTC = try c.decodeIfPresent(Date.self, forKey: .stoppedAtUTC)
        self.confirmedStart = try c.decodeIfPresent(Bool.self, forKey: .confirmedStart) ?? false
        self.confirmedStop = try c.decodeIfPresent(Bool.self, forKey: .confirmedStop) ?? false
    }

    public var angleDisplayName: String {
        let trimmedRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedRole.isEmpty ? nickname : "\(trimmedRole) — \(nickname)"
    }
}

/// Complete per-take sidecar manifest (`show-take.json`).
/// Hard privacy rule: when `locationTaggingEnabled` is `false`, `startLocation` is ALWAYS `nil`
/// and `locationTrack` is ALWAYS empty.
public struct ShowTakeSidecar: Codable, Equatable, Identifiable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var id: UUID
    public var showTitle: String
    public var startedAtUTC: Date
    public var stoppedAtUTC: Date?
    public var locationTaggingEnabled: Bool
    public var startLocation: LocationSample?
    public var locationTrack: [LocationSample]
    public var cameras: [TakeCameraRecord]
    public var markers: [ShowCueMarker]
    /// Pre-roll frame rate audit tag (`aligned`, `harmonicMultiple`, `mismatch`, `overridden`, `insufficientData`).
    public var frameRateAuditStatus: String?
    /// True when the operator explicitly enabled a global or per-camera mixed frame-rate override for this take.
    public var mixedFrameRateOverrideActive: Bool
    /// Optional pre-roll OpenCine `TimecodeJam` snapshot and verified per-camera offsets.
    public var timecodeJam: TimecodeJamSidecarRecord?
    /// Optional timecode drift measurements captured across the take.
    public var timecodeDrift: TimecodeDriftSummary?
    /// Optional live angle-switching cues logged by `LiveDirectorService`.
    public var directorCues: [LiveDirectorCue]?

    public init(
        schemaVersion: Int = ShowTakeSidecar.currentSchemaVersion,
        id: UUID = UUID(),
        showTitle: String,
        startedAtUTC: Date,
        stoppedAtUTC: Date? = nil,
        locationTaggingEnabled: Bool,
        startLocation: LocationSample? = nil,
        locationTrack: [LocationSample] = [],
        cameras: [TakeCameraRecord] = [],
        markers: [ShowCueMarker] = [],
        frameRateAuditStatus: String? = nil,
        mixedFrameRateOverrideActive: Bool = false,
        timecodeJam: TimecodeJamSidecarRecord? = nil,
        timecodeDrift: TimecodeDriftSummary? = nil,
        directorCues: [LiveDirectorCue]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.showTitle = showTitle
        self.startedAtUTC = startedAtUTC
        self.stoppedAtUTC = stoppedAtUTC
        self.locationTaggingEnabled = locationTaggingEnabled
        // Hard privacy invariant: strip any GPS samples if opt-in is disabled.
        if locationTaggingEnabled {
            self.startLocation = startLocation
            self.locationTrack = locationTrack
        } else {
            self.startLocation = nil
            self.locationTrack = []
        }
        self.cameras = cameras
        self.markers = markers
        self.frameRateAuditStatus = frameRateAuditStatus
        self.mixedFrameRateOverrideActive = mixedFrameRateOverrideActive
        self.timecodeJam = timecodeJam
        self.timecodeDrift = timecodeDrift
        self.directorCues = directorCues
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, showTitle, startedAtUTC, stoppedAtUTC
        case locationTaggingEnabled, startLocation, locationTrack
        case cameras, markers, frameRateAuditStatus, mixedFrameRateOverrideActive
        case timecodeJam, timecodeDrift, directorCues
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        let id = try c.decode(UUID.self, forKey: .id)
        let showTitle = try c.decodeIfPresent(String.self, forKey: .showTitle) ?? ""
        let startedAtUTC = try c.decode(Date.self, forKey: .startedAtUTC)
        let stoppedAtUTC = try c.decodeIfPresent(Date.self, forKey: .stoppedAtUTC)
        let locationTaggingEnabled = try c.decodeIfPresent(Bool.self, forKey: .locationTaggingEnabled) ?? false
        let startLocation = try c.decodeIfPresent(LocationSample.self, forKey: .startLocation)
        let locationTrack = try c.decodeIfPresent([LocationSample].self, forKey: .locationTrack) ?? []
        let cameras = try c.decodeIfPresent([TakeCameraRecord].self, forKey: .cameras) ?? []
        let markers = try c.decodeIfPresent([ShowCueMarker].self, forKey: .markers) ?? []
        let frameRateAuditStatus = try c.decodeIfPresent(String.self, forKey: .frameRateAuditStatus)
        let mixedFrameRateOverrideActive = try c.decodeIfPresent(Bool.self, forKey: .mixedFrameRateOverrideActive) ?? false
        let timecodeJam = try c.decodeIfPresent(TimecodeJamSidecarRecord.self, forKey: .timecodeJam)
        let timecodeDrift = try c.decodeIfPresent(TimecodeDriftSummary.self, forKey: .timecodeDrift)
        let directorCues = try c.decodeIfPresent([LiveDirectorCue].self, forKey: .directorCues)
        self.init(
            schemaVersion: schemaVersion,
            id: id,
            showTitle: showTitle,
            startedAtUTC: startedAtUTC,
            stoppedAtUTC: stoppedAtUTC,
            locationTaggingEnabled: locationTaggingEnabled,
            startLocation: startLocation,
            locationTrack: locationTrack,
            cameras: cameras,
            markers: markers,
            frameRateAuditStatus: frameRateAuditStatus,
            mixedFrameRateOverrideActive: mixedFrameRateOverrideActive,
            timecodeJam: timecodeJam,
            timecodeDrift: timecodeDrift,
            directorCues: directorCues
        )
    }

    /// Returns a copy with the opt-in GPS privacy invariant re-enforced while preserving all
    /// non-location metadata fields (timecode jam, drift, director cues, markers, cameras).
    public func sanitizedForPrivacy(locationTaggingEnabled overrideEnabled: Bool? = nil) -> ShowTakeSidecar {
        let enabled = overrideEnabled ?? locationTaggingEnabled
        return ShowTakeSidecar(
            schemaVersion: schemaVersion,
            id: id,
            showTitle: showTitle,
            startedAtUTC: startedAtUTC,
            stoppedAtUTC: stoppedAtUTC,
            locationTaggingEnabled: enabled,
            startLocation: enabled ? startLocation : nil,
            locationTrack: enabled ? locationTrack : [],
            cameras: cameras,
            markers: markers,
            frameRateAuditStatus: frameRateAuditStatus,
            mixedFrameRateOverrideActive: mixedFrameRateOverrideActive,
            timecodeJam: timecodeJam,
            timecodeDrift: timecodeDrift,
            directorCues: directorCues
        )
    }

    /// Appends a location sample ONLY when `locationTaggingEnabled` is `true`.
    public mutating func appendLocation(_ sample: LocationSample) {
        guard locationTaggingEnabled else { return }
        if startLocation == nil {
            startLocation = sample
        }
        locationTrack.append(sample)
    }

    public var displayTitle: String {
        let trimmed = showTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled Show" : trimmed
    }

    public var durationSeconds: Double? {
        guard let stoppedAtUTC else { return nil }
        return max(0, stoppedAtUTC.timeIntervalSince(startedAtUTC))
    }

    public var folderName: String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = fmt.string(from: startedAtUTC)
        let shortID = id.uuidString.prefix(8).lowercased()
        return "\(stamp)_\(shortID)"
    }

    /// Minimum frame rate considered high-speed / slow-motion retime capable (covers 48/50/59.94/60/100/120/240 fps).
    public static let sloMoMinimumFrameRate: Double = 47.9

    /// Identifies cameras in a take recording at a harmonic / high slow-motion frame rate (e.g. 60 or 120 fps)
    /// so `Slo-Mo` cues flag the intended retime angle(s) for post-production.
    public static func sloMoCandidateCameras(in cameras: [TakeCameraRecord]) -> [TakeCameraRecord] {
        let validRates = cameras.compactMap { cam -> (TakeCameraRecord, Double)? in
            guard let fps = cam.frameRate, fps.isFinite, fps > 0, fps < 1000 else { return nil }
            return (cam, fps)
        }
        guard !validRates.isEmpty else { return [] }
        let minFPS = validRates.map(\.1).min() ?? 0
        let highSpeed = validRates.filter { $0.1 >= sloMoMinimumFrameRate }
        guard !highSpeed.isEmpty else { return [] }
        // If cameras run at mixed rates (e.g., 30p base + 60p/120p slo-mo, or 60p + 120p),
        // prefer the elevated high-speed angle(s) above the base frame rate.
        let elevated = highSpeed.filter { $0.1 > minFPS + 0.5 }
        return (elevated.isEmpty ? highSpeed : elevated).map(\.0)
    }

    /// Human-readable summary of slow-motion candidate cameras (e.g. `Close-up — Action 6 (120 fps)`).
    public static func sloMoCandidateSummary(in cameras: [TakeCameraRecord]) -> String? {
        let candidates = sloMoCandidateCameras(in: cameras)
        guard !candidates.isEmpty else { return nil }
        return candidates.map { cam in
            if let fps = cam.frameRate {
                return "\(cam.angleDisplayName) (\(FrameRateAudit.formatFPS(fps)))"
            }
            return cam.angleDisplayName
        }.joined(separator: ", ")
    }
}

/// Pure GPX 1.1 exporter for DJI Mimo Data Import, Telemetry Overlay, and archival GPS logs.
/// Strictly returns `nil` when location tagging is disabled or no samples were recorded.
public enum GPXTrackExporter {
    public static func render(_ take: ShowTakeSidecar) -> String? {
        guard take.locationTaggingEnabled else { return nil }
        var samples = take.locationTrack
        if samples.isEmpty, let start = take.startLocation {
            samples = [start]
        }
        guard !samples.isEmpty else { return nil }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<gpx version="1.1" creator="StageCam" xmlns="http://www.topografix.com/GPX/1/1" xmlns:stagecam="https://stagecam.littledog-inds.org/gpx/1">"#,
            "  <metadata>",
            "    <name>\(xmlEscape(take.displayTitle))</name>",
            "    <time>\(iso.string(from: take.startedAtUTC))</time>",
            "  </metadata>",
        ]

        // Emit cue markers as GPX waypoints snapped to the nearest track point in time.
        for marker in take.markers {
            if let nearest = nearestSample(to: marker.timestampUTC, in: samples) {
                lines.append(
                    String(
                        format: #"  <wpt lat="%.7f" lon="%.7f">"#,
                        nearest.latitude, nearest.longitude
                    )
                )
                if let alt = nearest.altitudeMeters {
                    lines.append(String(format: "    <ele>%.2f</ele>", alt))
                }
                lines.append("    <time>\(iso.string(from: marker.timestampUTC))</time>")
                lines.append("    <name>\(xmlEscape(marker.label))</name>")
                if let note = marker.note, !note.isEmpty {
                    lines.append("    <desc>\(xmlEscape(note))</desc>")
                }
                lines.append("  </wpt>")
            }
        }

        lines.append("  <trk>")
        lines.append("    <name>\(xmlEscape(take.displayTitle))</name>")
        lines.append("    <trkseg>")
        for sample in samples {
            lines.append(
                String(
                    format: #"      <trkpt lat="%.7f" lon="%.7f">"#,
                    sample.latitude, sample.longitude
                )
            )
            if let alt = sample.altitudeMeters {
                lines.append(String(format: "        <ele>%.2f</ele>", alt))
            }
            lines.append("        <time>\(iso.string(from: sample.timestampUTC))</time>")
            if sample.speedMetersPerSecond != nil || sample.courseDegrees != nil {
                lines.append("        <extensions>")
                if let speed = sample.speedMetersPerSecond {
                    lines.append(String(format: "          <stagecam:speed>%.3f</stagecam:speed>", speed))
                }
                if let course = sample.courseDegrees {
                    lines.append(String(format: "          <stagecam:course>%.2f</stagecam:course>", course))
                }
                lines.append("        </extensions>")
            }
            lines.append("      </trkpt>")
        }
        lines.append("    </trkseg>")
        lines.append("  </trk>")
        lines.append("</gpx>")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func nearestSample(to date: Date, in samples: [LocationSample]) -> LocationSample? {
        samples.min { abs($0.timestampUTC.timeIntervalSince(date)) < abs($1.timestampUTC.timeIntervalSince(date)) }
    }
}

/// Pure Final Cut Pro FCPXML v1.11 exporter carrying camera angles, firmware/model notes,
/// UTC start timestamps, color-coded typed cue markers, and ranged Highlight / Slo-Mo keywords
/// at exact rational frame positions.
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

    public static func render(_ take: ShowTakeSidecar, fps: Int = 30) -> String {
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
        let maxDirectorCueEnd = (take.directorCues ?? []).map {
            clampSeconds($0.elapsedSeconds) + oneFrameSec
        }.max() ?? 0
        let safeTakeDuration = take.durationSeconds.map(clampSeconds)
        let spanSec = clampSeconds(max(safeTakeDuration ?? 0, max(maxMarkerEnd, maxDirectorCueEnd)))
        let durationSec = max(1, Int(spanSec.rounded(.up)))
        let totalFrames = durationSec * safeFPS
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<!DOCTYPE fcpxml>"#,
            #"<fcpxml version="1.11">"#,
            "  <resources>",
            #"    <format id="r1" name="FFVideoFormat1080p\#(safeFPS)" frameDuration="\#(frameDuration)" width="1920" height="1080"/>"#,
            "  </resources>",
            "  <library>",
            #"    <event name="\#(xmlEscape(take.displayTitle))">"#,
            #"      <project name="\#(xmlEscape(take.displayTitle)) — \#(iso.string(from: take.startedAtUTC))">"#,
            #"        <sequence format="r1" duration="\#(totalFrames)/\#(safeFPS)s" tcStart="0s" tcFormat="NDF">"#,
            "          <spine>",
            #"            <gap name="Show Take Spine" offset="0s" duration="\#(totalFrames)/\#(safeFPS)s" start="0s">"#,
        ]

        // Emit live tapped cue markers as FCPXML markers / chapter-markers on the take spine.
        // Color-coding in Final Cut Pro:
        // - Standard blue `<marker>`: Mark / Highlight tap / Slo-Mo tap
        // - Orange `<chapter-marker>`: Song / Segment boundary
        // - Red `<marker completed="0">`: Mistake / Bad Take to-do fix marker
        // For stopped takes, floor to the last complete recorded frame (with a tiny epsilon for
        // exact binary-float frame boundaries like 60.2 * 30 == 1805.9999999999998 -> 1806).
        let recordedFrameLimit: Int
        if let actualDuration = safeTakeDuration {
            let flooredFrames = Int(((actualDuration * Double(safeFPS)) + 1e-9).rounded(.down))
            recordedFrameLimit = min(totalFrames, max(1, flooredFrames))
        } else {
            recordedFrameLimit = totalFrames
        }
        let resolvedRanges: [ResolvedFCPXMLRange?] = take.markers.map { marker in
            resolvedFCPXMLRange(for: marker, fps: safeFPS, maxEndFrame: recordedFrameLimit)
        }
        for (marker, resolvedRange) in zip(take.markers, resolvedRanges) {
            let safeElapsed = clampSeconds(marker.elapsedSeconds)
            let startFrame = min(
                max(0, Int((safeElapsed * Double(safeFPS)).rounded())),
                max(0, recordedFrameLimit - 1)
            )
            let markerValue = fcpxmlMarkerValue(for: marker)
            let noteText = fcpxmlMarkerNote(for: marker, resolvedRange: resolvedRange)
            let noteAttr = noteText.map { #" note="\#(xmlEscape($0))""# } ?? ""
            switch marker.effectiveCueType {
            case .segment:
                lines.append(
                    #"              <chapter-marker start="\#(startFrame)/\#(safeFPS)s" duration="\#(frameDuration)" value="\#(xmlEscape(markerValue))" posterOffset="0s"\#(noteAttr)/>"#
                )
            case .badTake:
                lines.append(
                    #"              <marker start="\#(startFrame)/\#(safeFPS)s" duration="\#(frameDuration)" value="\#(xmlEscape(markerValue))" completed="0"\#(noteAttr)/>"#
                )
            case .mark, .highlight, .sloMo:
                lines.append(
                    #"              <marker start="\#(startFrame)/\#(safeFPS)s" duration="\#(frameDuration)" value="\#(xmlEscape(markerValue))"\#(noteAttr)/>"#
                )
            }
        }

        // Emit ranged typed cues (Highlight, Slo-Mo, or any marker carrying range offsets) as
        // FCPXML `<keyword>` ranges clamped strictly to actual stopped take duration (or active
        // spine end) with `duration >= 1/fps`.
        for (marker, resolvedRange) in zip(take.markers, resolvedRanges) {
            guard let resolvedRange else { continue }
            let keywordValue = marker.effectiveCueType.fcpxmlKeywordValue
            let keywordNote = fcpxmlKeywordNote(for: marker, keywordValue: keywordValue)
            let noteAttr = keywordNote.map { #" note="\#(xmlEscape($0))""# } ?? ""
            lines.append(
                #"              <keyword start="\#(resolvedRange.startFrame)/\#(safeFPS)s" duration="\#(resolvedRange.durationFrames)/\#(safeFPS)s" value="\#(xmlEscape(keywordValue))"\#(noteAttr)/>"#
            )
        }

        // Emit live director switching cues as FCPXML markers on the take spine.
        for cue in take.directorCues ?? [] {
            let safeElapsed = clampSeconds(cue.elapsedSeconds)
            let startFrame = min(
                max(0, Int((safeElapsed * Double(safeFPS)).rounded())),
                max(0, totalFrames - 1)
            )
            let noteText = cue.fcpxmlMarkerNote
            let noteAttr = noteText.isEmpty ? "" : #" note="\#(xmlEscape(noteText))""#
            lines.append(
                #"              <marker start="\#(startFrame)/\#(safeFPS)s" duration="\#(frameDuration)" value="\#(xmlEscape(cue.fcpxmlMarkerValue))"\#(noteAttr)/>"#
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
                #"              <keyword start="0s" duration="\#(totalFrames)/\#(safeFPS)s" value="\#(xmlEscape("Angle \(idx + 1): \(cam.angleDisplayName)"))" note="\#(xmlEscape(parts.joined(separator: " | ")))"/>"#
            )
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

    private static func fcpxmlMarkerValue(for marker: ShowCueMarker) -> String {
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

    private struct ResolvedFCPXMLRange {
        let startFrame: Int
        let durationFrames: Int
        let startSeconds: Double
        let endSeconds: Double
    }

    private static func clampSeconds(_ seconds: Double) -> Double {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return min(seconds, maxExportSeconds)
    }

    /// Computes frame-accurate `<keyword>` bounds clamped strictly within `[0, maxEndFrame]`
    /// (avoiding overshoot caused by rounding `totalFrames` up to a whole second or overflowing `Int`).
    private static func resolvedFCPXMLRange(
        for marker: ShowCueMarker,
        fps: Int,
        maxEndFrame: Int
    ) -> ResolvedFCPXMLRange? {
        guard let rangeStart = marker.rangeStartOffsetSeconds,
              let rangeEnd = marker.rangeEndOffsetSeconds
        else { return nil }
        let safeMaxEnd = max(1, maxEndFrame)
        let maxEndSeconds = Double(safeMaxEnd) / Double(fps)
        let boundedStartSec = min(clampSeconds(rangeStart), maxEndSeconds)
        let boundedEndSec = min(clampSeconds(rangeEnd), maxEndSeconds)
        let rawStartFrame = max(0, Int((boundedStartSec * Double(fps)).rounded()))
        let rawEndFrame = max(rawStartFrame + 1, Int((boundedEndSec * Double(fps)).rounded()))
        let clampedStart = min(rawStartFrame, max(0, safeMaxEnd - 1))
        let clampedEnd = min(max(clampedStart + 1, rawEndFrame), safeMaxEnd)
        let durationFrames = max(1, clampedEnd - clampedStart)
        return ResolvedFCPXMLRange(
            startFrame: clampedStart,
            durationFrames: durationFrames,
            startSeconds: Double(clampedStart) / Double(fps),
            endSeconds: Double(clampedEnd) / Double(fps)
        )
    }

    private static func fcpxmlMarkerNote(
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
}

/// Persistence contract for per-take sidecars (`show-take.json`, optional `track.gpx`, `take.fcpxml`).
public protocol ShowTakeSidecarPersistence: Sendable {
    func save(_ take: ShowTakeSidecar) throws -> URL
    func loadAll() throws -> [ShowTakeSidecar]
    func exportURLs(for take: ShowTakeSidecar) -> [URL]
    func delete(_ take: ShowTakeSidecar) throws
}

/// File-backed atomic store under `Library/Application Support/StageCam/Takes/`.
public final class FileShowTakeSidecarStore: ShowTakeSidecarPersistence, @unchecked Sendable {
    public let baseDirectory: URL

    public init(baseDirectory: URL = FileShowTakeSidecarStore.defaultDirectory()) {
        self.baseDirectory = baseDirectory
    }

    public static func defaultDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("StageCam/Takes", isDirectory: true)
    }

    public func takeDirectory(for take: ShowTakeSidecar) -> URL {
        baseDirectory.appendingPathComponent(take.folderName, isDirectory: true)
    }

    @discardableResult
    public func save(_ take: ShowTakeSidecar) throws -> URL {
        // Re-enforce privacy invariant before writing to disk.
        let sanitized = take.sanitizedForPrivacy()
        let dir = takeDirectory(for: sanitized)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try container.encode(fmt.string(from: date))
        }
        let jsonURL = dir.appendingPathComponent("show-take.json")
        try encoder.encode(sanitized).write(to: jsonURL, options: [.atomic])

        let gpxURL = dir.appendingPathComponent("track.gpx")
        if let gpx = GPXTrackExporter.render(sanitized) {
            try Data(gpx.utf8).write(to: gpxURL, options: [.atomic])
        } else if FileManager.default.fileExists(atPath: gpxURL.path) {
            // Propagate cleanup failures so stale GPS tracks never silently survive opt-out.
            try FileManager.default.removeItem(at: gpxURL)
        }

        let fcpxmlURL = dir.appendingPathComponent("take.fcpxml")
        let fcpxml = FCPXMLTakeExporter.render(
            sanitized,
            fps: FCPXMLTakeExporter.resolvedFPS(for: sanitized)
        )
        try Data(fcpxml.utf8).write(to: fcpxmlURL, options: [.atomic])

        return jsonURL
    }

    public func loadAll() throws -> [ShowTakeSidecar] {
        guard FileManager.default.fileExists(atPath: baseDirectory.path) else { return [] }
        let dirs = try FileManager.default.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let str = try container.decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: str) {
                return date
            }
            let standard = ISO8601DateFormatter()
            standard.formatOptions = [.withInternetDateTime]
            if let date = standard.date(from: str) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(str)")
        }
        var takes: [ShowTakeSidecar] = []
        for dir in dirs {
            let jsonURL = dir.appendingPathComponent("show-take.json")
            guard FileManager.default.fileExists(atPath: jsonURL.path),
                  let data = try? Data(contentsOf: jsonURL),
                  let take = try? decoder.decode(ShowTakeSidecar.self, from: data)
            else { continue }
            takes.append(take)
        }
        return takes.sorted { $0.startedAtUTC > $1.startedAtUTC }
    }

    public func exportURLs(for take: ShowTakeSidecar) -> [URL] {
        let dir = takeDirectory(for: take)
        var candidates = [
            dir.appendingPathComponent("show-take.json"),
            dir.appendingPathComponent("take.fcpxml"),
        ]
        // Never export a stale track.gpx if location tagging is disabled on this take.
        if take.locationTaggingEnabled {
            candidates.insert(dir.appendingPathComponent("track.gpx"), at: 1)
        }
        return candidates.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    public func delete(_ take: ShowTakeSidecar) throws {
        let dir = takeDirectory(for: take)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }
}

/// In-memory sidecar store for deterministic unit testing.
public final class InMemoryShowTakeSidecarStore: ShowTakeSidecarPersistence, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UUID: ShowTakeSidecar] = [:]

    public init() {}

    @discardableResult
    public func save(_ take: ShowTakeSidecar) throws -> URL {
        let sanitized = take.sanitizedForPrivacy()
        lock.withLock { storage[sanitized.id] = sanitized }
        return URL(fileURLWithPath: "/memory/\(sanitized.folderName)/show-take.json")
    }

    public func loadAll() throws -> [ShowTakeSidecar] {
        lock.withLock { storage.values.sorted { $0.startedAtUTC > $1.startedAtUTC } }
    }

    public func exportURLs(for take: ShowTakeSidecar) -> [URL] { [] }

    public func delete(_ take: ShowTakeSidecar) throws {
        _ = lock.withLock { storage.removeValue(forKey: take.id) }
    }
}

#if canImport(AVFoundation)
/// Losslessly remuxes an existing `.mov` or `.mp4` clip using `AVAssetExportPresetPassthrough`
/// (zero video/audio re-encoding) to embed QuickTime/MP4 show title, camera angle/model/firmware,
/// creation date, cue markers summary, and opt-in ISO-6709 GPS location.
public enum LosslessVideoMetadataInjector {
    public enum InjectionError: LocalizedError, Equatable {
        case sameSourceAndDestination
        case cannotCreateExportSession
        case unsupportedFileType
        case exportFailed(String)

        public var errorDescription: String? {
            switch self {
            case .sameSourceAndDestination:
                "Destination must be a separate file path from the source clip."
            case .cannotCreateExportSession:
                "Could not initialize lossless passthrough export session."
            case .unsupportedFileType:
                "Output container type is not supported for passthrough export."
            case .exportFailed(let reason):
                "Lossless metadata injection failed: \(reason)"
            }
        }
    }

    /// Builds the `AVMetadataItem` array from a `ShowTakeSidecar` and optional `TakeCameraRecord`.
    /// Never emits a location atom unless `take.locationTaggingEnabled == true` AND a valid
    /// location sample exists.
    public static func makeMetadataItems(
        take: ShowTakeSidecar,
        camera: TakeCameraRecord? = nil
    ) -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []

        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = (camera.map { "\(take.displayTitle) — \($0.angleDisplayName)" } ?? take.displayTitle) as NSString
        items.append(title)

        var descParts: [String] = []
        if let camera {
            descParts.append("Angle: \(camera.angleDisplayName)")
            descParts.append("Camera: \(camera.modelName)")
            if let fw = camera.firmwareVersion { descParts.append("Firmware: \(fw)") }
            if let tc = camera.timecodeAtStart { descParts.append("Start TC: \(tc)") }
        }
        if !take.markers.isEmpty {
            let summary = take.markers.map { m in
                let sec = Int(m.elapsedSeconds.rounded())
                return String(format: "%02d:%02d %@", sec / 60, sec % 60, m.label)
            }.joined(separator: "; ")
            descParts.append("Cues: \(summary)")
        }
        if !descParts.isEmpty {
            let desc = AVMutableMetadataItem()
            desc.identifier = .commonIdentifierDescription
            desc.value = descParts.joined(separator: " | ") as NSString
            items.append(desc)
        }

        let created = AVMutableMetadataItem()
        created.identifier = .commonIdentifierCreationDate
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        created.value = iso.string(from: take.startedAtUTC) as NSString
        items.append(created)

        // Hard privacy gate: write ISO-6709 location ONLY when explicitly opted in.
        if take.locationTaggingEnabled, let location = take.startLocation ?? take.locationTrack.first {
            let locItem = AVMutableMetadataItem()
            locItem.identifier = .commonIdentifierLocation
            locItem.value = location.iso6709String as NSString
            items.append(locItem)
        }

        return items
    }

    /// Writes a lossless passthrough copy of `sourceURL` to `destinationURL` with metadata attached.
    /// Exports to a staging file first and atomically replaces `destinationURL` only on success so
    /// original footage and existing exports are never lost on error.
    public static func injectLosslessly(
        sourceURL: URL,
        destinationURL: URL,
        take: ShowTakeSidecar,
        camera: TakeCameraRecord? = nil,
        fileType: AVFileType = .mov
    ) async throws {
        let canonicalSource = sourceURL.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalDest = destinationURL.standardizedFileURL.resolvingSymlinksInPath()
        guard canonicalSource != canonicalDest else {
            throw InjectionError.sameSourceAndDestination
        }

        let asset = AVURLAsset(url: canonicalSource)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw InjectionError.cannotCreateExportSession
        }
        guard session.supportedFileTypes.contains(fileType) else {
            throw InjectionError.unsupportedFileType
        }

        let ext = destinationURL.pathExtension.isEmpty ? "mov" : destinationURL.pathExtension
        let stagingURL = destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".stagecam-remux-\(UUID().uuidString).\(ext)")
        defer {
            if FileManager.default.fileExists(atPath: stagingURL.path) {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }

        session.metadata = makeMetadataItems(take: take, camera: camera)
        try await session.export(to: stagingURL, as: fileType)

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: stagingURL)
        } else {
            try FileManager.default.moveItem(at: stagingURL, to: destinationURL)
        }
    }
}
#endif

private func xmlEscape(_ raw: String) -> String {
    raw
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&apos;")
}
