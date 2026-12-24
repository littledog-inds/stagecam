import Foundation

/// Validated WGS-84 location fix matching StageCamKit's `show-take.json` schema v1.
/// Never written into FCPXML exports (privacy invariant).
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
}

/// Operator cue category tapped live during a take (`show-take.json`).
public enum ShowCueType: String, Codable, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case mark
    case highlight
    case sloMo
    case segment
    case badTake

    public var id: String { rawValue }

    public var defaultLabelPrefix: String {
        switch self {
        case .mark: "Cue"
        case .highlight: "Highlight"
        case .sloMo: "Slo-Mo"
        case .segment: "Segment"
        case .badTake: "Bad Take"
        }
    }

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

/// Live cue/chapter marker tapped by the operator during a take (`show-take.json`).
public struct ShowCueMarker: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var timestampUTC: Date
    public var elapsedSeconds: Double
    public var label: String
    public var note: String?
    public var cueType: ShowCueType?
    public var rangeStartOffsetSeconds: Double?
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

    public var effectiveCueType: ShowCueType {
        cueType ?? .mark
    }
}

/// Transition style logged by `LiveDirectorService` and `VirtualLiveSwitcherService`.
public enum LiveDirectorTransitionStyle: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case cut
    case dissolve
}

/// One live angle-switching cue logged into `show-take.json` by `LiveDirectorService` / `VirtualLiveSwitcherService`.
public struct LiveDirectorCue: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var timestampUTC: Date
    public var elapsedSeconds: Double
    public var targetCameraID: UUID
    public var targetAngleName: String
    public var reason: String
    public var isWideSafetyFallback: Bool
    public var requestedLensLabel: String?
    public var transitionStyle: LiveDirectorTransitionStyle?
    public var transitionDurationSeconds: Double?
    public var latencyOffsetSeconds: Double?
    public var previousProgramCameraID: UUID?
    public var rawElapsedSeconds: Double?

    public init(
        id: UUID = UUID(),
        timestampUTC: Date,
        elapsedSeconds: Double,
        targetCameraID: UUID,
        targetAngleName: String,
        reason: String,
        isWideSafetyFallback: Bool = false,
        requestedLensLabel: String? = nil,
        transitionStyle: LiveDirectorTransitionStyle? = nil,
        transitionDurationSeconds: Double? = nil,
        latencyOffsetSeconds: Double? = nil,
        previousProgramCameraID: UUID? = nil,
        rawElapsedSeconds: Double? = nil
    ) {
        self.id = id
        self.timestampUTC = timestampUTC
        self.elapsedSeconds = max(0, elapsedSeconds.isFinite ? elapsedSeconds : 0)
        self.targetCameraID = targetCameraID
        self.targetAngleName = targetAngleName
        self.reason = reason
        self.isWideSafetyFallback = isWideSafetyFallback
        self.requestedLensLabel = requestedLensLabel
        self.transitionStyle = transitionStyle
        if let dur = transitionDurationSeconds, dur.isFinite, dur > 0 {
            self.transitionDurationSeconds = min(max(dur, 0.1), 5.0)
        } else {
            self.transitionDurationSeconds = nil
        }
        if let lat = latencyOffsetSeconds, lat.isFinite {
            self.latencyOffsetSeconds = min(max(lat, 0.0), 2.0)
        } else {
            self.latencyOffsetSeconds = nil
        }
        self.previousProgramCameraID = previousProgramCameraID
        if let raw = rawElapsedSeconds, raw.isFinite {
            self.rawElapsedSeconds = max(0, raw)
        } else {
            self.rawElapsedSeconds = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestampUTC, elapsedSeconds, targetCameraID, targetAngleName
        case reason, isWideSafetyFallback, requestedLensLabel
        case transitionStyle, transitionDurationSeconds, latencyOffsetSeconds
        case previousProgramCameraID, rawElapsedSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let timestampUTC = try c.decode(Date.self, forKey: .timestampUTC)
        let elapsedSeconds = try c.decodeIfPresent(Double.self, forKey: .elapsedSeconds) ?? 0
        let targetCameraID = try c.decode(UUID.self, forKey: .targetCameraID)
        let targetAngleName = try c.decode(String.self, forKey: .targetAngleName)
        let reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        let isWideSafetyFallback = try c.decodeIfPresent(Bool.self, forKey: .isWideSafetyFallback) ?? false
        let requestedLensLabel = try c.decodeIfPresent(String.self, forKey: .requestedLensLabel)
        let rawStyle = try c.decodeIfPresent(String.self, forKey: .transitionStyle)
        let transitionStyle = rawStyle.flatMap(LiveDirectorTransitionStyle.init(rawValue:))
        let transitionDurationSeconds = try c.decodeIfPresent(Double.self, forKey: .transitionDurationSeconds)
        let latencyOffsetSeconds = try c.decodeIfPresent(Double.self, forKey: .latencyOffsetSeconds)
        let previousProgramCameraID = try c.decodeIfPresent(UUID.self, forKey: .previousProgramCameraID)
        let rawElapsedSeconds = try c.decodeIfPresent(Double.self, forKey: .rawElapsedSeconds)
        self.init(
            id: id,
            timestampUTC: timestampUTC,
            elapsedSeconds: elapsedSeconds,
            targetCameraID: targetCameraID,
            targetAngleName: targetAngleName,
            reason: reason,
            isWideSafetyFallback: isWideSafetyFallback,
            requestedLensLabel: requestedLensLabel,
            transitionStyle: transitionStyle,
            transitionDurationSeconds: transitionDurationSeconds,
            latencyOffsetSeconds: latencyOffsetSeconds,
            previousProgramCameraID: previousProgramCameraID,
            rawElapsedSeconds: rawElapsedSeconds
        )
    }

    public var effectiveTransitionStyle: LiveDirectorTransitionStyle {
        transitionStyle ?? .cut
    }
}

/// Per-camera metadata captured across a take in `show-take.json`.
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
    public var startedAtUTC: Date?
    public var stoppedAtUTC: Date?
    public var confirmedStart: Bool
    public var confirmedStop: Bool
    public var cameraAlias: String?
    public var timecodeSource: String?
    public var timecodeUncertaintyMs: Double?
    public var originalFileName: String?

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
        startedAtUTC: Date? = nil,
        stoppedAtUTC: Date? = nil,
        confirmedStart: Bool = false,
        confirmedStop: Bool = false,
        cameraAlias: String? = nil,
        timecodeSource: String? = nil,
        timecodeUncertaintyMs: Double? = nil,
        originalFileName: String? = nil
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
        self.startedAtUTC = startedAtUTC
        self.stoppedAtUTC = stoppedAtUTC
        self.confirmedStart = confirmedStart
        self.confirmedStop = confirmedStop
        self.cameraAlias = cameraAlias
        self.timecodeSource = timecodeSource
        self.timecodeUncertaintyMs = timecodeUncertaintyMs
        self.originalFileName = originalFileName
    }

    private enum CodingKeys: String, CodingKey {
        case cameraID, nickname, role, modelName, firmwareVersion
        case frameRate, mixedFrameRateOverride
        case timecodeAtStart, timecodeAtStop, startedAtUTC, stoppedAtUTC
        case confirmedStart, confirmedStop
        case cameraAlias, timecodeSource, timecodeUncertaintyMs, originalFileName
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
        self.startedAtUTC = try c.decodeIfPresent(Date.self, forKey: .startedAtUTC)
        self.stoppedAtUTC = try c.decodeIfPresent(Date.self, forKey: .stoppedAtUTC)
        self.confirmedStart = try c.decodeIfPresent(Bool.self, forKey: .confirmedStart) ?? false
        self.confirmedStop = try c.decodeIfPresent(Bool.self, forKey: .confirmedStop) ?? false
        self.cameraAlias = try c.decodeIfPresent(String.self, forKey: .cameraAlias)
        self.timecodeSource = try c.decodeIfPresent(String.self, forKey: .timecodeSource)
        self.timecodeUncertaintyMs = try c.decodeIfPresent(Double.self, forKey: .timecodeUncertaintyMs)
        self.originalFileName = try c.decodeIfPresent(String.self, forKey: .originalFileName)
    }

    public var angleDisplayName: String {
        let trimmedRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedRole.isEmpty ? nickname : "\(trimmedRole) — \(nickname)"
    }
}

/// Complete per-take sidecar manifest matching StageCamKit's `show-take.json` schema v1.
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
    public var frameRateAuditStatus: String?
    public var mixedFrameRateOverrideActive: Bool
    public var directorCues: [LiveDirectorCue]?
    public var showID: UUID?
    public var takeNumber: Int?
    public var scene: String?

    public init(
        schemaVersion: Int = ShowTakeSidecar.currentSchemaVersion,
        id: UUID = UUID(),
        showTitle: String,
        startedAtUTC: Date,
        stoppedAtUTC: Date? = nil,
        locationTaggingEnabled: Bool = false,
        startLocation: LocationSample? = nil,
        locationTrack: [LocationSample] = [],
        cameras: [TakeCameraRecord] = [],
        markers: [ShowCueMarker] = [],
        frameRateAuditStatus: String? = nil,
        mixedFrameRateOverrideActive: Bool = false,
        directorCues: [LiveDirectorCue]? = nil,
        showID: UUID? = nil,
        takeNumber: Int? = nil,
        scene: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.showTitle = showTitle
        self.startedAtUTC = startedAtUTC
        self.stoppedAtUTC = stoppedAtUTC
        self.locationTaggingEnabled = locationTaggingEnabled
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
        self.directorCues = directorCues
        self.showID = showID
        self.takeNumber = takeNumber
        self.scene = scene
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, showTitle, startedAtUTC, stoppedAtUTC
        case locationTaggingEnabled, startLocation, locationTrack
        case cameras, markers, frameRateAuditStatus, mixedFrameRateOverrideActive
        case directorCues, showID, takeNumber, scene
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
        let directorCues = try c.decodeIfPresent([LiveDirectorCue].self, forKey: .directorCues)
        let showID = try c.decodeIfPresent(UUID.self, forKey: .showID)
        let takeNumber = try c.decodeIfPresent(Int.self, forKey: .takeNumber)
        let scene = try c.decodeIfPresent(String.self, forKey: .scene)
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
            directorCues: directorCues,
            showID: showID,
            takeNumber: takeNumber,
            scene: scene
        )
    }

    public var displayTitle: String {
        let trimmed = showTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled Show" : trimmed
    }

    public var durationSeconds: Double? {
        guard let stoppedAtUTC else { return nil }
        return max(0, stoppedAtUTC.timeIntervalSince(startedAtUTC))
    }

    /// Loads and decodes a `show-take.json` file (preserving fractional and whole-second ISO-8601 UTC dates).
    public static func load(from url: URL) throws -> ShowTakeSidecar {
        let data = try Data(contentsOf: url)
        return try decode(from: data)
    }

    private static let isoFractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoWholeSecondStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    public static func decode(from data: Data) throws -> ShowTakeSidecar {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let str = try container.decode(String.self)
            if let date = try? Self.isoFractionalStyle.parse(str) {
                return date
            }
            if let date = try? Self.isoWholeSecondStyle.parse(str) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(str)")
        }
        return try decoder.decode(ShowTakeSidecar.self, from: data)
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            let ref = date.timeIntervalSinceReferenceDate
            if ref.isFinite {
                let roundedMs = (ref * 1000.0).rounded()
                let adjusted = Date(timeIntervalSinceReferenceDate: (roundedMs + 0.1) / 1000.0)
                try container.encode(Self.isoFractionalStyle.format(adjusted))
            } else {
                try container.encode(Self.isoFractionalStyle.format(date))
            }
        }
        return try encoder.encode(self)
    }
}
