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

/// Live cue/chapter marker tapped by the operator during a take.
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
        mixedFrameRateOverrideActive: Bool = false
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
/// UTC start timestamps, and live tapped cue markers at exact rational frame positions.
public enum FCPXMLTakeExporter {
    public static func render(_ take: ShowTakeSidecar, fps: Int = 30) -> String {
        let safeFPS = max(1, fps)
        let frameDuration = "1/\(safeFPS)s"
        let maxMarkerEnd = take.markers.map { $0.elapsedSeconds + (1.0 / Double(safeFPS)) }.max() ?? 0
        let spanSec = max(take.durationSeconds ?? 0, maxMarkerEnd)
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

        // Emit live tapped cue markers as FCPXML markers on the take spine.
        for marker in take.markers {
            let startFrame = max(0, Int((marker.elapsedSeconds * Double(safeFPS)).rounded()))
            let noteAttr = marker.note.map { #" note="\#(xmlEscape($0))""# } ?? ""
            lines.append(
                #"              <marker start="\#(startFrame)/\#(safeFPS)s" duration="\#(frameDuration)" value="\#(xmlEscape(marker.label))"\#(noteAttr)/>"#
            )
        }

        // Emit per-camera angle metadata as connected metadata markers / notes.
        // GPS coordinates stay strictly in show-take.json and track.gpx (never embedded in FCPXML).
        for (idx, cam) in take.cameras.enumerated() {
            var parts = [cam.angleDisplayName, cam.modelName]
            if let fw = cam.firmwareVersion { parts.append("FW \(fw)") }
            if let tc = cam.timecodeAtStart { parts.append("TC \(tc)") }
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
        let sanitized = ShowTakeSidecar(
            schemaVersion: take.schemaVersion,
            id: take.id,
            showTitle: take.showTitle,
            startedAtUTC: take.startedAtUTC,
            stoppedAtUTC: take.stoppedAtUTC,
            locationTaggingEnabled: take.locationTaggingEnabled,
            startLocation: take.startLocation,
            locationTrack: take.locationTrack,
            cameras: take.cameras,
            markers: take.markers,
            frameRateAuditStatus: take.frameRateAuditStatus,
            mixedFrameRateOverrideActive: take.mixedFrameRateOverrideActive
        )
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
        let fcpxml = FCPXMLTakeExporter.render(sanitized)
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
        let sanitized = ShowTakeSidecar(
            schemaVersion: take.schemaVersion,
            id: take.id,
            showTitle: take.showTitle,
            startedAtUTC: take.startedAtUTC,
            stoppedAtUTC: take.stoppedAtUTC,
            locationTaggingEnabled: take.locationTaggingEnabled,
            startLocation: take.startLocation,
            locationTrack: take.locationTrack,
            cameras: take.cameras,
            markers: take.markers,
            frameRateAuditStatus: take.frameRateAuditStatus,
            mixedFrameRateOverrideActive: take.mixedFrameRateOverrideActive
        )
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
