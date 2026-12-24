import Foundation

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
