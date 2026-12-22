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

/// Live cue/chapter marker tapped by the operator during a take (`show-take.json`).
public struct ShowCueMarker: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var timestampUTC: Date
    public var elapsedSeconds: Double
    public var label: String
    public var note: String?

    public init(
        id: UUID = UUID(),
        timestampUTC: Date,
        elapsedSeconds: Double,
        label: String,
        note: String? = nil
    ) {
        self.id = id
        self.timestampUTC = timestampUTC
        self.elapsedSeconds = max(0, elapsedSeconds.isFinite ? elapsedSeconds : 0)
        self.label = label
        self.note = note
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
        self.startedAtUTC = startedAtUTC
        self.stoppedAtUTC = stoppedAtUTC
        self.confirmedStart = confirmedStart
        self.confirmedStop = confirmedStop
    }

    private enum CodingKeys: String, CodingKey {
        case cameraID, nickname, role, modelName, firmwareVersion
        case frameRate, mixedFrameRateOverride
        case timecodeAtStart, timecodeAtStop, startedAtUTC, stoppedAtUTC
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
        mixedFrameRateOverrideActive: Bool = false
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
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, showTitle, startedAtUTC, stoppedAtUTC
        case locationTaggingEnabled, startLocation, locationTrack
        case cameras, markers, frameRateAuditStatus, mixedFrameRateOverrideActive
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
            mixedFrameRateOverrideActive: mixedFrameRateOverrideActive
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

    public static func decode(from data: Data) throws -> ShowTakeSidecar {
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
        return try decoder.decode(ShowTakeSidecar.self, from: data)
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try container.encode(fmt.string(from: date))
        }
        return try encoder.encode(self)
    }
}
