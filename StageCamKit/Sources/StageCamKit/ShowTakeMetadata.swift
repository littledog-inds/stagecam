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
    /// Stable show-scoped camera alias (e.g. `"CAM-A"`) avoiding raw hardware identifiers.
    public var cameraAlias: String?
    /// Provenance of `timecodeAtStart` (used to enforce timecode honesty before authoring `tmcd`).
    public var timecodeSource: QuickTimeTimecodeSource?
    /// Estimated uncertainty of `timecodeAtStart` in milliseconds (sidecar-only when above threshold).
    public var timecodeUncertaintyMs: Double?
    /// Original camera filename recorded before any portable template rename for deterministic relinking.
    public var originalFileName: String?
    /// Exported / stamped filename on disk when renamed via a portable template.
    public var exportedFileName: String?
    /// Optional local clip file URL when offloaded/known, enabling real `<asset>` references in `take.fcpxml`.
    public var clipFileURL: URL?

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
        confirmedStop: Bool = false,
        cameraAlias: String? = nil,
        timecodeSource: QuickTimeTimecodeSource? = nil,
        timecodeUncertaintyMs: Double? = nil,
        originalFileName: String? = nil,
        exportedFileName: String? = nil,
        clipFileURL: URL? = nil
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
        let trimmedAlias = cameraAlias?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cameraAlias = (trimmedAlias?.isEmpty == false) ? trimmedAlias : nil
        self.timecodeSource = timecodeSource
        self.timecodeUncertaintyMs = timecodeUncertaintyMs.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        let trimmedOrig = originalFileName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.originalFileName = (trimmedOrig?.isEmpty == false) ? trimmedOrig : nil
        let trimmedExport = exportedFileName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.exportedFileName = (trimmedExport?.isEmpty == false) ? trimmedExport : nil
        self.clipFileURL = clipFileURL
    }

    private enum CodingKeys: String, CodingKey {
        case cameraID, nickname, role, modelName, firmwareVersion
        case frameRate, mixedFrameRateOverride
        case timecodeAtStart, timecodeAtStop
        case timecodeAtStartCapturedAtUTC, timecodeAtStopCapturedAtUTC
        case startedAtUTC, stoppedAtUTC
        case confirmedStart, confirmedStop
        case cameraAlias
        case timecodeSource, timecodeUncertaintyMs
        case originalFileName, exportedFileName, clipFileURL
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
        let decodedAlias = try c.decodeIfPresent(String.self, forKey: .cameraAlias)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cameraAlias = (decodedAlias?.isEmpty == false) ? decodedAlias : nil
        let rawSource = try c.decodeIfPresent(String.self, forKey: .timecodeSource)
        self.timecodeSource = rawSource.flatMap(QuickTimeTimecodeSource.init(rawValue:))
        let rawUnc = try c.decodeIfPresent(Double.self, forKey: .timecodeUncertaintyMs)
        self.timecodeUncertaintyMs = rawUnc.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        let decodedOrig = try c.decodeIfPresent(String.self, forKey: .originalFileName)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.originalFileName = (decodedOrig?.isEmpty == false) ? decodedOrig : nil
        let decodedExport = try c.decodeIfPresent(String.self, forKey: .exportedFileName)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.exportedFileName = (decodedExport?.isEmpty == false) ? decodedExport : nil
        self.clipFileURL = try c.decodeIfPresent(URL.self, forKey: .clipFileURL)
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
    /// Stable identifier grouping consecutive takes within one show session (optional for schema-v1 back-compat).
    public var showID: UUID?
    /// Persistent 1-based monotonic take number within `showID` (optional for schema-v1 back-compat).
    public var takeNumber: Int?
    /// Optional operator-entered scene/act label captured at take start.
    public var scene: String?
    /// Immutable metadata & privacy policy snapshot captured at take start.
    public var metadataPolicy: TakeMetadataPolicySnapshot?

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
        directorCues: [LiveDirectorCue]? = nil,
        showID: UUID? = nil,
        takeNumber: Int? = nil,
        scene: String? = nil,
        metadataPolicy: TakeMetadataPolicySnapshot? = nil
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
        self.showID = showID
        self.takeNumber = takeNumber.map { max(1, $0) }
        let trimmedScene = scene?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.scene = (trimmedScene?.isEmpty == false) ? trimmedScene : nil
        self.metadataPolicy = metadataPolicy?.sanitizedForPrivacy(locationTaggingEnabled: locationTaggingEnabled)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, showTitle, startedAtUTC, stoppedAtUTC
        case locationTaggingEnabled, startLocation, locationTrack
        case cameras, markers, frameRateAuditStatus, mixedFrameRateOverrideActive
        case timecodeJam, timecodeDrift, directorCues
        case showID, takeNumber, scene, metadataPolicy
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
        let showID = try c.decodeIfPresent(UUID.self, forKey: .showID)
        let takeNumber = try c.decodeIfPresent(Int.self, forKey: .takeNumber)
        let scene = try c.decodeIfPresent(String.self, forKey: .scene)
        let metadataPolicy = try c.decodeIfPresent(TakeMetadataPolicySnapshot.self, forKey: .metadataPolicy)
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
            directorCues: directorCues,
            showID: showID,
            takeNumber: takeNumber,
            scene: scene,
            metadataPolicy: metadataPolicy
        )
    }

    /// Returns a copy with the opt-in GPS privacy invariant re-enforced while preserving all
    /// non-location metadata fields (timecode jam, drift, director cues, markers, cameras,
    /// show ID, take number, scene, and sanitized policy snapshot).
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
            directorCues: directorCues,
            showID: showID,
            takeNumber: takeNumber,
            scene: scene,
            metadataPolicy: metadataPolicy?.sanitizedForPrivacy(locationTaggingEnabled: enabled)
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
        let comps = ShowTakeISO8601Codec.utcCalendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: startedAtUTC
        )
        let stamp = String(
            format: "%04d%02d%02d-%02d%02d%02d",
            comps.year ?? 1970,
            comps.month ?? 1,
            comps.day ?? 1,
            comps.hour ?? 0,
            comps.minute ?? 0,
            comps.second ?? 0
        )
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

/// Shared zero-allocation `Date.ISO8601FormatStyle` encoder/decoder preserving 100% exact
/// backwards-compatible UTC ISO-8601 strings (`.SSS` fractional milliseconds + `Z`, or whole
/// seconds + `Z`) across `StageCamKit`, `StageCamSync`, and `StageCamAI`.
public enum ShowTakeISO8601Codec {
    public static let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    public static let wholeSecondStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    static let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    /// Formats `date` as UTC ISO-8601 with 3-digit fractional milliseconds (`YYYY-MM-DDTHH:MM:SS.sssZ`),
    /// matching `ISO8601DateFormatter`'s nearest-millisecond rounding.
    public static func formatFractional(_ date: Date) -> String {
        let ref = date.timeIntervalSinceReferenceDate
        guard ref.isFinite else { return fractionalStyle.format(date) }
        // Match ISO8601DateFormatter's nearest-millisecond rounding and prevent IEEE-754
        // representation drift (e.g. .1229999...) from truncating down by 1 ms.
        let roundedMs = (ref * 1000.0).rounded()
        let adjusted = Date(timeIntervalSinceReferenceDate: (roundedMs + 0.1) / 1000.0)
        return fractionalStyle.format(adjusted)
    }

    /// Formats `date` as whole-second UTC ISO-8601 (`YYYY-MM-DDTHH:MM:SSZ`), matching
    /// `ISO8601DateFormatter`'s internal millisecond rounding at `.9995+` boundaries.
    public static func formatWholeSeconds(_ date: Date) -> String {
        let ref = date.timeIntervalSinceReferenceDate
        guard ref.isFinite else { return wholeSecondStyle.format(date) }
        let roundedMs = (ref * 1000.0).rounded()
        let adjusted = Date(timeIntervalSinceReferenceDate: (roundedMs + 0.1) / 1000.0)
        return wholeSecondStyle.format(adjusted)
    }

    /// Parses fractional or whole-second ISO-8601 timestamps (UTC `Z` or explicit timezone offset).
    public static func parse(_ string: String) -> Date? {
        if let date = try? fractionalStyle.parse(string) {
            return date
        }
        return try? wholeSecondStyle.parse(string)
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

        let samplesAreMonotonic = isMonotonicByTimestamp(samples)

        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<gpx version="1.1" creator="StageCam" xmlns="http://www.topografix.com/GPX/1/1" xmlns:stagecam="https://stagecam.littledog-inds.org/gpx/1">"#,
            "  <metadata>",
            "    <name>\(xmlEscape(take.displayTitle))</name>",
            "    <time>\(ShowTakeISO8601Codec.formatFractional(take.startedAtUTC))</time>",
            "  </metadata>",
        ]

        // Emit cue markers as GPX waypoints snapped to the nearest track point in time.
        for marker in take.markers {
            if let nearest = nearestSample(to: marker.timestampUTC, in: samples, monotonic: samplesAreMonotonic) {
                lines.append(
                    String(
                        format: #"  <wpt lat="%.7f" lon="%.7f">"#,
                        nearest.latitude, nearest.longitude
                    )
                )
                if let alt = nearest.altitudeMeters {
                    lines.append(String(format: "    <ele>%.2f</ele>", alt))
                }
                lines.append("    <time>\(ShowTakeISO8601Codec.formatFractional(marker.timestampUTC))</time>")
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
            lines.append("        <time>\(ShowTakeISO8601Codec.formatFractional(sample.timestampUTC))</time>")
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

    private static func isMonotonicByTimestamp(_ samples: [LocationSample]) -> Bool {
        guard samples.count > 1 else { return true }
        for i in 1..<samples.count {
            if samples[i].timestampUTC < samples[i - 1].timestampUTC {
                return false
            }
        }
        return true
    }

    private static func nearestSample(
        to date: Date,
        in samples: [LocationSample],
        monotonic: Bool
    ) -> LocationSample? {
        guard !samples.isEmpty else { return nil }
        guard monotonic, samples.count > 4 else {
            return samples.min { abs($0.timestampUTC.timeIntervalSince(date)) < abs($1.timestampUTC.timeIntervalSince(date)) }
        }
        // Binary search for the first index with timestampUTC >= date; preserve exact `<` tie-breaking
        // (preferring the earliest sample on equal distance).
        var lo = 0
        var hi = samples.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if samples[mid].timestampUTC < date {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if lo == 0 { return samples[0] }
        if lo >= samples.count {
            // Walk back across any identical trailing timestamps to match `.min`'s earliest tie-break.
            var bestIdx = samples.count - 1
            let bestDist = abs(samples[bestIdx].timestampUTC.timeIntervalSince(date))
            while bestIdx > 0 && abs(samples[bestIdx - 1].timestampUTC.timeIntervalSince(date)) == bestDist {
                bestIdx -= 1
            }
            return samples[bestIdx]
        }
        let leftDist = abs(samples[lo - 1].timestampUTC.timeIntervalSince(date))
        let rightDist = abs(samples[lo].timestampUTC.timeIntervalSince(date))
        var bestIdx = (rightDist < leftDist) ? lo : (lo - 1)
        let bestDist = min(leftDist, rightDist)
        while bestIdx > 0 && abs(samples[bestIdx - 1].timestampUTC.timeIntervalSince(date)) == bestDist {
            bestIdx -= 1
        }
        return samples[bestIdx]
    }
}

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

    private static func formatRationalTime(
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

    private static func appendStudioMetadataXML(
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

    private static func renderMulticamTimeline(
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
    func saveManifestOnly(_ take: ShowTakeSidecar) throws -> URL
    func loadAll() throws -> [ShowTakeSidecar]
    func exportURLs(for take: ShowTakeSidecar) -> [URL]
    func delete(_ take: ShowTakeSidecar) throws
}

public extension ShowTakeSidecarPersistence {
    @discardableResult
    func saveManifestOnly(_ take: ShowTakeSidecar) throws -> URL {
        try save(take)
    }
}

/// File-backed atomic store under `Library/Application Support/StageCam/Takes/`.
public final class FileShowTakeSidecarStore: ShowTakeSidecarPersistence, @unchecked Sendable {
    public let baseDirectory: URL
    private let backgroundTaskDriver: any BackgroundTaskDriver

    public init(
        baseDirectory: URL = FileShowTakeSidecarStore.defaultDirectory(),
        backgroundTaskDriver: any BackgroundTaskDriver = SystemBackgroundTaskDriver.shared
    ) {
        self.baseDirectory = baseDirectory
        self.backgroundTaskDriver = backgroundTaskDriver
    }

    public static func defaultDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("StageCam/Takes", isDirectory: true)
    }

    public func takeDirectory(for take: ShowTakeSidecar) -> URL {
        baseDirectory.appendingPathComponent(take.folderName, isDirectory: true)
    }

    private static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            try container.encode(ShowTakeISO8601Codec.formatFractional(date))
        }
        return encoder
    }

    private static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let str = try container.decode(String.self)
            if let date = ShowTakeISO8601Codec.parse(str) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(str)")
        }
        return decoder
    }

    /// Persists ONLY durable `show-take.json` atomically during live cue/cut logging, deferring
    /// `take.fcpxml` and `track.gpx` rendering until take finalization or explicit export.
    /// Removes any previously rendered derived files so stale exports (including stale `track.gpx`)
    /// can never be served alongside a newer manifest.
    @discardableResult
    public func saveManifestOnly(_ take: ShowTakeSidecar) throws -> URL {
        let sanitized = take.sanitizedForPrivacy()
        let bgTask = BackgroundTaskAssertion.begin(
            name: "StageCam.SidecarManifest.\(sanitized.folderName)",
            driver: backgroundTaskDriver
        )
        defer { bgTask.end() }

        let fm = FileManager.default
        let dir = takeDirectory(for: sanitized)
        try StorageProtection.ensureDirectory(at: baseDirectory, excludeFromBackup: false, protect: true)
        try StorageProtection.ensureDirectory(at: dir, excludeFromBackup: false, protect: true)

        let encoder = Self.makeJSONEncoder()
        let jsonURL = dir.appendingPathComponent("show-take.json")
        try StorageProtection.writeProtectedAtomically(try encoder.encode(sanitized), to: jsonURL)

        // Invalidate previously rendered derived files so `exportURLs(for:)` rebuilds them fresh
        // from the latest `show-take.json`. Fail closed if a stale `track.gpx` cannot be removed
        // after GPS opt-out.
        let gpxURL = dir.appendingPathComponent("track.gpx")
        if fm.fileExists(atPath: gpxURL.path) {
            if !sanitized.locationTaggingEnabled {
                try fm.removeItem(at: gpxURL)
            } else {
                try? fm.removeItem(at: gpxURL)
            }
        }
        let fcpxmlURL = dir.appendingPathComponent("take.fcpxml")
        if fm.fileExists(atPath: fcpxmlURL.path) {
            try? fm.removeItem(at: fcpxmlURL)
        }

        try? StorageProtection.applyFileProtection(at: dir)
        return jsonURL
    }

    @discardableResult
    public func save(_ take: ShowTakeSidecar) throws -> URL {
        // Re-enforce privacy invariant before writing to disk.
        let sanitized = take.sanitizedForPrivacy()
        let bgTask = BackgroundTaskAssertion.begin(
            name: "StageCam.SidecarWrite.\(sanitized.folderName)",
            driver: backgroundTaskDriver
        )
        defer { bgTask.end() }

        let fm = FileManager.default
        let dir = takeDirectory(for: sanitized)
        try StorageProtection.ensureDirectory(at: baseDirectory, excludeFromBackup: false, protect: true)

        // Stage JSON, optional GPX, and FCPXML into a hidden sibling directory first, then
        // atomically swap/move into place so partial writes never leave mismatched or stale
        // GPS files alongside an updated manifest.
        let stagingDir = baseDirectory.appendingPathComponent(
            ".staging-\(sanitized.folderName)-\(UUID().uuidString)",
            isDirectory: true
        )
        try StorageProtection.ensureDirectory(at: stagingDir, excludeFromBackup: false, protect: true)
        defer {
            if fm.fileExists(atPath: stagingDir.path) {
                try? fm.removeItem(at: stagingDir)
            }
        }

        let encoder = Self.makeJSONEncoder()
        let stagedJSONURL = stagingDir.appendingPathComponent("show-take.json")
        try StorageProtection.writeProtectedAtomically(try encoder.encode(sanitized), to: stagedJSONURL)

        if let gpx = GPXTrackExporter.render(sanitized) {
            let stagedGPXURL = stagingDir.appendingPathComponent("track.gpx")
            try StorageProtection.writeProtectedAtomically(Data(gpx.utf8), to: stagedGPXURL)
        }

        let stagedFCPXMLURL = stagingDir.appendingPathComponent("take.fcpxml")
        let fcpxml = FCPXMLTakeExporter.render(
            sanitized,
            frameRate: FCPXMLTakeExporter.resolvedFrameRate(for: sanitized)
        )
        try StorageProtection.writeProtectedAtomically(Data(fcpxml.utf8), to: stagedFCPXMLURL)

        if fm.fileExists(atPath: dir.path) {
            _ = try fm.replaceItemAt(dir, withItemAt: stagingDir)
        } else {
            try fm.moveItem(at: stagingDir, to: dir)
        }
        try? StorageProtection.applyFileProtection(at: dir)

        return dir.appendingPathComponent("show-take.json")
    }

    public func loadAll() throws -> [ShowTakeSidecar] {
        guard FileManager.default.fileExists(atPath: baseDirectory.path) else { return [] }
        let dirs = try FileManager.default.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        let decoder = Self.makeJSONDecoder()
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

    /// Rebuilds missing `take.fcpxml` and opt-in `track.gpx` from the durable on-disk `show-take.json`
    /// (for example on explicit mid-take export or after an unclean crash during live recording).
    public func rebuildDerivedExportsIfNeeded(for take: ShowTakeSidecar) throws {
        let fm = FileManager.default
        let dir = takeDirectory(for: take)
        let jsonURL = dir.appendingPathComponent("show-take.json")
        guard fm.fileExists(atPath: jsonURL.path) else { return }

        let fcpxmlURL = dir.appendingPathComponent("take.fcpxml")
        let gpxURL = dir.appendingPathComponent("track.gpx")
        let needsFCPXML = !fm.fileExists(atPath: fcpxmlURL.path)
        let mightNeedGPX = take.locationTaggingEnabled
            && (take.startLocation != nil || !take.locationTrack.isEmpty)
            && !fm.fileExists(atPath: gpxURL.path)

        guard needsFCPXML || mightNeedGPX else { return }

        // Always source rebuilt exports from durable on-disk `show-take.json` AND intersect GPS
        // consent with the caller's `take.locationTaggingEnabled` so a stale snapshot never
        // recreates `track.gpx` after GPS opt-out.
        let data = try Data(contentsOf: jsonURL)
        let diskTake = try Self.makeJSONDecoder().decode(ShowTakeSidecar.self, from: data)
        let sanitized = diskTake.sanitizedForPrivacy(
            locationTaggingEnabled: diskTake.locationTaggingEnabled && take.locationTaggingEnabled
        )

        if needsFCPXML {
            let fcpxml = FCPXMLTakeExporter.render(
                sanitized,
                frameRate: FCPXMLTakeExporter.resolvedFrameRate(for: sanitized)
            )
            try StorageProtection.writeProtectedAtomically(Data(fcpxml.utf8), to: fcpxmlURL)
        }
        if mightNeedGPX, let gpx = GPXTrackExporter.render(sanitized) {
            try StorageProtection.writeProtectedAtomically(Data(gpx.utf8), to: gpxURL)
        }
    }

    public func exportURLs(for take: ShowTakeSidecar) -> [URL] {
        try? rebuildDerivedExportsIfNeeded(for: take)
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

/// Per-clip timing context passed during lossless QuickTime tagging so split files from a long
/// take each carry their true clip start UTC timestamp and clip-relative cue offsets (dropping
/// any cues outside `[clipStartUTC, clipEndUTC]`).
public struct ClipMetadataContext: Equatable, Hashable, Sendable {
    public var clipStartUTC: Date?
    public var clipDurationSeconds: Double?

    public init(clipStartUTC: Date? = nil, clipDurationSeconds: Double? = nil) {
        self.clipStartUTC = clipStartUTC
        if let dur = clipDurationSeconds, dur.isFinite, dur > 0 {
            self.clipDurationSeconds = dur
        } else {
            self.clipDurationSeconds = nil
        }
    }

    /// Upper bound of the clip window (`clipStartUTC + clipDurationSeconds`), when both are known.
    public var clipEndUTC: Date? {
        guard let clipStartUTC, let clipDurationSeconds else { return nil }
        return clipStartUTC.addingTimeInterval(clipDurationSeconds)
    }
}

/// A cue marker projected into a specific clip's relative timeline (`markerUTC - clipStartUTC`).
public struct ClipRelativeCue: Equatable, Hashable, Sendable {
    public let offsetSeconds: Double
    public let marker: ShowCueMarker

    public init(offsetSeconds: Double, marker: ShowCueMarker) {
        self.offsetSeconds = offsetSeconds
        self.marker = marker
    }
}

#if canImport(AVFoundation)
/// Losslessly remuxes an existing `.mov` or `.mp4` clip using `AVAssetExportPresetPassthrough`
/// (zero video/audio re-encoding) to embed QuickTime/MP4 show title, camera angle/model/firmware,
/// clip-relative creation date, clip-relative cue markers summary, and opt-in ISO-6709 GPS location
/// while merging existing source camera metadata (and stripping source location keys when GPS is off).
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

    /// Computes clip-relative cue offsets (`marker.timestampUTC - clipStartUTC`), strictly dropping
    /// any cue that occurred before `clipStartUTC` or after `clipEndUTC` (when known) as well as
    /// cue categories filtered out by `cuePreferences`.
    public static func clipRelativeCues(
        for take: ShowTakeSidecar,
        clipStartUTC: Date,
        clipEndUTC: Date? = nil,
        cuePreferences: VideoMetadataCuePreferences? = nil
    ) -> [ClipRelativeCue] {
        var results: [ClipRelativeCue] = []
        for marker in take.markers {
            if let cuePreferences, !cuePreferences.includes(cueType: marker.effectiveCueType) {
                continue
            }
            let offset = marker.timestampUTC.timeIntervalSince(clipStartUTC)
            guard offset.isFinite, offset >= 0 else { continue }
            if let clipEndUTC, marker.timestampUTC > clipEndUTC {
                continue
            }
            results.append(ClipRelativeCue(offsetSeconds: offset, marker: marker))
        }
        return results
    }

    /// Identifies any AVFoundation metadata item carrying GPS coordinates, location names/notes,
    /// or compass/direction metadata so source location atoms are stripped whenever GPS video
    /// embedding is disabled.
    public static func isLocationMetadataItem(_ item: AVMetadataItem) -> Bool {
        if item.commonKey == .commonKeyLocation {
            return true
        }
        if let identifier = item.identifier {
            switch identifier {
            case .commonIdentifierLocation,
                 .quickTimeMetadataLocationISO6709,
                 .quickTimeMetadataLocationName,
                 .quickTimeMetadataLocationNote,
                 .quickTimeMetadataLocationRole,
                 .quickTimeMetadataLocationBody,
                 .quickTimeMetadataLocationDate,
                 .quickTimeMetadataLocationHorizontalAccuracyInMeters,
                 .quickTimeUserDataLocationISO6709,
                 .quickTimeMetadataDirectionFacing,
                 .quickTimeMetadataDirectionMotion:
                return true
            default:
                let raw = identifier.rawValue.lowercased()
                if raw.contains("location")
                    || raw.contains("gps")
                    || raw.contains("loci")
                    || raw.contains("©xyz")
                    || raw.contains("%a9xyz")
                    || raw.contains("+xyz")
                    || raw.contains("direction.facing")
                    || raw.contains("direction.motion")
                {
                    return true
                }
            }
        }
        if let metadataKey = item.key as? AVMetadataKey {
            switch metadataKey {
            case .commonKeyLocation,
                 .quickTimeMetadataKeyLocationISO6709,
                 .quickTimeMetadataKeyLocationName,
                 .quickTimeMetadataKeyLocationNote,
                 .quickTimeMetadataKeyLocationRole,
                 .quickTimeMetadataKeyLocationBody,
                 .quickTimeMetadataKeyLocationDate,
                 .quickTimeUserDataKeyLocationISO6709,
                 .quickTimeMetadataKeyDirectionFacing,
                 .quickTimeMetadataKeyDirectionMotion:
                return true
            default:
                break
            }
        }
        if let fourCC = item.key as? NSNumber {
            let code = fourCC.uint32Value
            // QuickTime `©xyz` (0xA978797A) and ISO 14496-12 `loci` (0x6C6F6369) location atoms.
            if code == 0xA978797A || code == 0x6C6F6369 {
                return true
            }
        }
        if let stringKey = item.key as? String {
            let lower = stringKey.lowercased()
            if lower.contains("location") || lower.contains("©xyz") || lower.contains("loci") || lower.contains("gps") {
                return true
            }
        }
        return false
    }

    /// Merges existing source camera metadata items with newly generated StageCam metadata items:
    /// - Preserves unrelated source camera metadata (make, model, software, vendor tags).
    /// - Replaces source items whose identifier or common key collides with `newItems`.
    /// - Strictly strips ALL source and new location metadata items when `allowLocation == false`.
    public static func mergedMetadataItems(
        existing sourceItems: [AVMetadataItem],
        adding newItems: [AVMetadataItem],
        allowLocation: Bool
    ) -> [AVMetadataItem] {
        let safeNewItems = allowLocation
            ? newItems
            : newItems.filter { !isLocationMetadataItem($0) }

        let newIdentifiers = Set(safeNewItems.compactMap(\.identifier))
        let newCommonKeys = Set(safeNewItems.compactMap(\.commonKey))

        var merged: [AVMetadataItem] = []
        merged.reserveCapacity(sourceItems.count + safeNewItems.count)

        for item in sourceItems {
            if !allowLocation && isLocationMetadataItem(item) {
                continue
            }
            if let id = item.identifier, newIdentifiers.contains(id) {
                continue
            }
            if let commonKey = item.commonKey, newCommonKeys.contains(commonKey) {
                continue
            }
            // When writing a fresh location atom, drop legacy location variants so only the
            // vetted StageCam ISO-6709 coordinate remains.
            if allowLocation && newCommonKeys.contains(.commonKeyLocation) && isLocationMetadataItem(item) {
                continue
            }
            merged.append(item)
        }

        merged.append(contentsOf: safeNewItems)
        return merged
    }

    /// Builds the `AVMetadataItem` array from a `ShowTakeSidecar`, optional `TakeCameraRecord`,
    /// optional `ClipMetadataContext` (for split-clip creation date and clip-relative cues), and
    /// optional `VideoMetadataPreferences`.
    ///
    /// Hard privacy gate: NEVER emits a location atom unless GPS embedding is permitted by take
    /// policy AND current preference AND explicit video-embed consent (when preferences are supplied)
    /// AND a valid location sample exists. Raw hardware identifiers are never emitted.
    public static func makeMetadataItems(
        take: ShowTakeSidecar,
        camera: TakeCameraRecord? = nil,
        clipContext: ClipMetadataContext? = nil,
        preferences: VideoMetadataPreferences? = nil,
        allowGPSInVideo: Bool? = nil
    ) -> [AVMetadataItem] {
        let effectivePrefs = preferences ?? take.metadataPolicy?.asVideoMetadataPreferences ?? .nleMulticam
        let effectiveAllowGPS: Bool = {
            guard take.locationTaggingEnabled else { return false }
            if let policy = take.metadataPolicy {
                guard policy.locationTaggingEnabled && policy.embedGPSInVideo else { return false }
            }
            if let preferences, !preferences.sensitive.embedGPSInVideo {
                return false
            }
            if let explicitAllow = allowGPSInVideo, !explicitAllow {
                return false
            }
            return true
        }()

        let effectiveClipStartUTC = clipContext?.clipStartUTC ?? camera?.startedAtUTC ?? take.startedAtUTC
        let effectiveClipEndUTC = clipContext?.clipEndUTC

        var items: [AVMetadataItem] = []

        // 1. Title
        var titleParts: [String] = []
        if effectivePrefs.identity.showTitle {
            titleParts.append(take.displayTitle)
        }
        if effectivePrefs.identity.takeNumber, let takeNum = take.takeNumber {
            titleParts.append("Take \(takeNum)")
        }
        if let camera {
            let trimmedRole = camera.role.trimmingCharacters(in: .whitespacesAndNewlines)
            if effectivePrefs.identity.role && effectivePrefs.identity.cameraName {
                titleParts.append(camera.angleDisplayName)
            } else if effectivePrefs.identity.cameraName {
                titleParts.append(camera.nickname)
            } else if effectivePrefs.identity.role && !trimmedRole.isEmpty {
                titleParts.append(trimmedRole)
            }
        }
        if !titleParts.isEmpty {
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = titleParts.joined(separator: " — ") as NSString
            items.append(title)
        }

        // 2. Description (camera/angle details, scene, timecode/drift, clip-relative cues, opt-in manual venue)
        var descParts: [String] = []
        if effectivePrefs.identity.takeNumber, let takeNum = take.takeNumber {
            descParts.append("Take: \(takeNum)")
        }
        if let scene = take.scene?.trimmingCharacters(in: .whitespacesAndNewlines), !scene.isEmpty {
            descParts.append("Scene: \(scene)")
        }
        if let camera {
            let trimmedRole = camera.role.trimmingCharacters(in: .whitespacesAndNewlines)
            if effectivePrefs.identity.role && effectivePrefs.identity.cameraName {
                descParts.append("Angle: \(camera.angleDisplayName)")
            } else if effectivePrefs.identity.cameraName {
                descParts.append("Angle: \(camera.nickname)")
            } else if effectivePrefs.identity.role && !trimmedRole.isEmpty {
                descParts.append("Angle: \(trimmedRole)")
            }
            if effectivePrefs.identity.editorTags, let alias = camera.cameraAlias, !alias.isEmpty {
                descParts.append("Camera Alias: \(alias)")
            }
            if effectivePrefs.identity.model {
                descParts.append("Camera: \(camera.modelName)")
            }
            if effectivePrefs.identity.firmware, let fw = camera.firmwareVersion {
                descParts.append("Firmware: \(fw)")
            }
            if let tc = camera.timecodeAtStart {
                descParts.append("Start TC: \(tc)")
            }
            if effectivePrefs.sync.driftSummary,
               let drift = take.timecodeDrift?.record(for: camera.cameraID)
            {
                descParts.append(
                    String(
                        format: "TC Drift: %+.2ff",
                        locale: Locale(identifier: "en_US_POSIX"),
                        drift.driftFrames
                    )
                )
            }
        }

        // Clip-relative cue offsets (markerUTC - clipStartUTC), dropping cues outside [clipStartUTC, clipEndUTC].
        let relativeCues = clipRelativeCues(
            for: take,
            clipStartUTC: effectiveClipStartUTC,
            clipEndUTC: effectiveClipEndUTC,
            cuePreferences: effectivePrefs.cues
        )
        if !relativeCues.isEmpty {
            let summary = relativeCues.map { cue in
                let sec = max(0, Int(cue.offsetSeconds.rounded()))
                return String(format: "%02d:%02d %@", sec / 60, sec % 60, cue.marker.label)
            }.joined(separator: "; ")
            descParts.append("Cues: \(summary)")
        }

        // Clip-relative director cuts when enabled.
        if effectivePrefs.cues.directorCuts, let directorCues = take.directorCues, !directorCues.isEmpty {
            let inWindowCuts = directorCues.compactMap { cue -> String? in
                let offset = cue.timestampUTC.timeIntervalSince(effectiveClipStartUTC)
                guard offset.isFinite, offset >= 0 else { return nil }
                if let effectiveClipEndUTC, cue.timestampUTC > effectiveClipEndUTC {
                    return nil
                }
                let sec = max(0, Int(offset.rounded()))
                return String(format: "%02d:%02d %@", sec / 60, sec % 60, cue.targetAngleName)
            }
            if !inWindowCuts.isEmpty {
                descParts.append("Cuts: \(inWindowCuts.joined(separator: "; "))")
            }
        }

        // Opt-in local manual venue label ONLY (never reverse geocoded).
        if let venueLabel = VideoMetadataEffectivePolicy.effectiveManualVenueLabel(
            take: take,
            currentPreferences: effectivePrefs
        ) {
            descParts.append("Venue: \(venueLabel)")
        }

        if !descParts.isEmpty {
            let desc = AVMutableMetadataItem()
            desc.identifier = .commonIdentifierDescription
            desc.value = descParts.joined(separator: " | ") as NSString
            items.append(desc)
        }

        // 3. Creation Date: stamp actual clip start UTC (NOT take.startedAtUTC for split clips).
        if effectivePrefs.sync.creationUTC {
            let created = AVMutableMetadataItem()
            created.identifier = .commonIdentifierCreationDate
            created.value = ShowTakeISO8601Codec.formatWholeSeconds(effectiveClipStartUTC) as NSString
            items.append(created)
        }

        // 4. Hard privacy gate: write ISO-6709 location ONLY when explicitly opted in.
        if effectiveAllowGPS, let location = take.startLocation ?? take.locationTrack.first {
            let locItem = AVMutableMetadataItem()
            locItem.identifier = .commonIdentifierLocation
            locItem.value = location.iso6709String as NSString
            items.append(locItem)
        }

        return items
    }

    /// Writes a lossless passthrough copy of `sourceURL` to `destinationURL` with metadata merged
    /// onto existing source camera metadata (stripping source location keys when GPS is off).
    /// Exports to a staging file first and atomically replaces `destinationURL` only on success so
    /// original footage and existing exports are never lost on error.
    public static func injectLosslessly(
        sourceURL: URL,
        destinationURL: URL,
        take: ShowTakeSidecar,
        camera: TakeCameraRecord? = nil,
        clipContext: ClipMetadataContext? = nil,
        preferences: VideoMetadataPreferences? = nil,
        allowGPSInVideo: Bool? = nil,
        fileType: AVFileType = .mov,
        backgroundTaskDriver: any BackgroundTaskDriver = SystemBackgroundTaskDriver.shared
    ) async throws {
        let canonicalSource = sourceURL.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalDest = destinationURL.standardizedFileURL.resolvingSymlinksInPath()
        guard canonicalSource != canonicalDest else {
            throw InjectionError.sameSourceAndDestination
        }

        let effectiveAllowGPS: Bool = {
            guard take.locationTaggingEnabled else { return false }
            if let policy = take.metadataPolicy {
                guard policy.locationTaggingEnabled && policy.embedGPSInVideo else { return false }
            }
            if let preferences, !preferences.sensitive.embedGPSInVideo {
                return false
            }
            if let explicitAllow = allowGPSInVideo, !explicitAllow {
                return false
            }
            return true
        }()

        let ext = destinationURL.pathExtension.isEmpty ? "mov" : destinationURL.pathExtension
        let stagingURL = destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".stagecam-remux-\(UUID().uuidString).\(ext)")
        defer {
            if FileManager.default.fileExists(atPath: stagingURL.path) {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }

        let exportTask = Task<Void, Error> {
            let asset = AVURLAsset(url: canonicalSource)
            guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                throw InjectionError.cannotCreateExportSession
            }
            guard session.supportedFileTypes.contains(fileType) else {
                throw InjectionError.unsupportedFileType
            }
            let existingItems = (try? await asset.load(.metadata)) ?? []
            let newItems = makeMetadataItems(
                take: take,
                camera: camera,
                clipContext: clipContext,
                preferences: preferences,
                allowGPSInVideo: effectiveAllowGPS
            )
            session.metadata = mergedMetadataItems(
                existing: existingItems,
                adding: newItems,
                allowLocation: effectiveAllowGPS
            )
            try await session.export(to: stagingURL, as: fileType)
        }

        let bgTask = BackgroundTaskAssertion.begin(
            name: "StageCam.MetadataRemux.\(destinationURL.lastPathComponent)",
            driver: backgroundTaskDriver
        ) {
            exportTask.cancel()
        }
        defer { bgTask.end() }

        try await withTaskCancellationHandler {
            try await exportTask.value
        } onCancel: {
            exportTask.cancel()
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: stagingURL)
        } else {
            try FileManager.default.moveItem(at: stagingURL, to: destinationURL)
        }
        try? StorageProtection.applyFileProtection(at: destinationURL)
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
