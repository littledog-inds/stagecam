import Foundation
#if canImport(AVFoundation)
@preconcurrency import AVFoundation
#endif
#if canImport(CoreMedia)
import CoreMedia
#endif

// MARK: - Android Companion `manifest.json` Schema (v1 Legacy Segmented + v2 Enriched Consolidated)

/// Clock-sync observation captured by Android Camera Node at Start or Stop.
public struct AndroidClockSyncObservation: Codable, Equatable, Hashable, Sendable {
    public var source: String
    public var offsetMs: Double
    public var uncertaintyMs: Double
    public var observedAtUtcMs: Int64
    public var roundTripMs: Int64?
    public var sampleCount: Int?

    public init(
        source: String,
        offsetMs: Double,
        uncertaintyMs: Double,
        observedAtUtcMs: Int64,
        roundTripMs: Int64? = nil,
        sampleCount: Int? = nil
    ) {
        self.source = source
        self.offsetMs = offsetMs
        self.uncertaintyMs = uncertaintyMs
        self.observedAtUtcMs = observedAtUtcMs
        self.roundTripMs = roundTripMs
        self.sampleCount = sampleCount
    }
}

/// Camera2 optics, exposure, and color-space telemetry serialized in Android `manifest.json`.
public struct AndroidCameraOpticsMetadata: Codable, Equatable, Hashable, Sendable {
    public var lensBucket: String?
    public var lensDisplayLabel: String?
    public var focalLengthMm: Double?
    public var focalLengthEquivalent35mm: Int?
    public var sensorPhysicalWidthMm: Double?
    public var sensorPhysicalHeightMm: Double?
    public var apertureFNumber: Double?
    public var isoSensitivity: Int?
    public var exposureTimeNs: Int64?
    public var colorStandard: String?
    public var colorTransfer: String?
    public var colorRange: String?
    public var whiteBalanceMode: String?
    public var stabilizationMode: String?
    public var timestampSource: String?

    public init(
        lensBucket: String? = nil,
        lensDisplayLabel: String? = nil,
        focalLengthMm: Double? = nil,
        focalLengthEquivalent35mm: Int? = nil,
        sensorPhysicalWidthMm: Double? = nil,
        sensorPhysicalHeightMm: Double? = nil,
        apertureFNumber: Double? = nil,
        isoSensitivity: Int? = nil,
        exposureTimeNs: Int64? = nil,
        colorStandard: String? = nil,
        colorTransfer: String? = nil,
        colorRange: String? = nil,
        whiteBalanceMode: String? = nil,
        stabilizationMode: String? = nil,
        timestampSource: String? = nil
    ) {
        self.lensBucket = lensBucket
        self.lensDisplayLabel = lensDisplayLabel
        self.focalLengthMm = focalLengthMm
        self.focalLengthEquivalent35mm = focalLengthEquivalent35mm
        self.sensorPhysicalWidthMm = sensorPhysicalWidthMm
        self.sensorPhysicalHeightMm = sensorPhysicalHeightMm
        self.apertureFNumber = apertureFNumber
        self.isoSensitivity = isoSensitivity
        self.exposureTimeNs = exposureTimeNs
        self.colorStandard = colorStandard
        self.colorTransfer = colorTransfer
        self.colorRange = colorRange
        self.whiteBalanceMode = whiteBalanceMode
        self.stabilizationMode = stabilizationMode
        self.timestampSource = timestampSource
    }
}

/// Audio input route captured by Android Camera Node (built-in mic, USB-C interface, optional LTC channel).
public struct AndroidAudioRouteMetadata: Codable, Equatable, Hashable, Sendable {
    public var routeCategory: String
    public var deviceLabel: String?
    public var isUsbAudioInterface: Bool
    public var ltcChannelDesignation: String?
    public var sampleRateHz: Int
    public var channelCount: Int
    public var encoding: String

    public init(
        routeCategory: String,
        deviceLabel: String? = nil,
        isUsbAudioInterface: Bool = false,
        ltcChannelDesignation: String? = nil,
        sampleRateHz: Int = 48_000,
        channelCount: Int = 1,
        encoding: String = "aac-lc"
    ) {
        self.routeCategory = routeCategory
        self.deviceLabel = deviceLabel
        self.isUsbAudioInterface = isUsbAudioInterface
        self.ltcChannelDesignation = ltcChannelDesignation
        self.sampleRateHz = sampleRateHz
        self.channelCount = channelCount
        self.encoding = encoding
    }

    private enum CodingKeys: String, CodingKey {
        case routeCategory, deviceLabel, isUsbAudioInterface, ltcChannelDesignation
        case sampleRateHz, channelCount, encoding
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.routeCategory = try c.decode(String.self, forKey: .routeCategory)
        self.deviceLabel = try c.decodeIfPresent(String.self, forKey: .deviceLabel)
        self.isUsbAudioInterface = try c.decodeIfPresent(Bool.self, forKey: .isUsbAudioInterface) ?? false
        self.ltcChannelDesignation = try c.decodeIfPresent(String.self, forKey: .ltcChannelDesignation)
        self.sampleRateHz = try c.decodeIfPresent(Int.self, forKey: .sampleRateHz) ?? 48_000
        self.channelCount = try c.decodeIfPresent(Int.self, forKey: .channelCount) ?? 1
        self.encoding = try c.decodeIfPresent(String.self, forKey: .encoding) ?? "aac-lc"
    }
}

/// Editorial take identity captured in Android `manifest.json`.
public struct AndroidTakeIdentityMetadata: Codable, Equatable, Hashable, Sendable {
    public var showID: String?
    public var showTitle: String?
    public var takeNumber: Int?
    public var scene: String?
    public var cameraAlias: String?
    public var cameraRole: String?
    public var deviceLabel: String?

    public init(
        showID: String? = nil,
        showTitle: String? = nil,
        takeNumber: Int? = nil,
        scene: String? = nil,
        cameraAlias: String? = nil,
        cameraRole: String? = nil,
        deviceLabel: String? = nil
    ) {
        self.showID = showID
        self.showTitle = showTitle
        self.takeNumber = takeNumber
        self.scene = scene
        self.cameraAlias = cameraAlias
        self.cameraRole = cameraRole
        self.deviceLabel = deviceLabel
    }
}

/// Idempotent live UUID cue serialized in Android `manifest.json`.
public struct AndroidTakeCueEntry: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var label: String
    public var note: String?
    public var cueType: String
    public var timestampUtcMs: Int64?
    public var elapsedSeconds: Double?

    public init(
        id: String,
        label: String,
        note: String? = nil,
        cueType: String = "mark",
        timestampUtcMs: Int64? = nil,
        elapsedSeconds: Double? = nil
    ) {
        self.id = id
        self.label = label
        self.note = note
        self.cueType = cueType
        self.timestampUtcMs = timestampUtcMs
        self.elapsedSeconds = elapsedSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, note, cueType, timestampUtcMs, elapsedSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.label = try c.decode(String.self, forKey: .label)
        self.note = try c.decodeIfPresent(String.self, forKey: .note)
        self.cueType = try c.decodeIfPresent(String.self, forKey: .cueType) ?? "mark"
        self.timestampUtcMs = try c.decodeIfPresent(Int64.self, forKey: .timestampUtcMs)
        self.elapsedSeconds = try c.decodeIfPresent(Double.self, forKey: .elapsedSeconds)
    }
}

/// Decoded Android Companion `manifest.json` supporting both v2 consolidated single-file takes
/// and v1 legacy multi-segment (`segments: [...]`) takes.
public struct AndroidTakeManifest: Codable, Equatable, Hashable, Sendable {
    public var schemaVersion: Int
    public var takeID: String
    public var createdAtUtc: String
    public var stoppedAtUtc: String?
    public var videoCodec: String
    public var resolution: String
    public var frameRate: Int
    public var fragmentIntervalSeconds: Double
    public var containerFormat: String?
    public var primaryFile: String?
    public var consolidatedFile: String?
    public var consolidationStatus: String?
    public var originalSegmentCount: Int?
    public var clockOffsetMs: Double?
    public var clockUncertaintyMs: Double?
    public var firstVideoPtsUs: Int64?
    public var firstFrameUtcMs: Int64?
    public var firstFrameUtc: String?
    public var firstFrameNodeUtcMs: Int64?
    public var clockSyncStart: AndroidClockSyncObservation?
    public var clockSyncStop: AndroidClockSyncObservation?
    public var estimatedClockDriftPpm: Double?
    public var cameraOptics: AndroidCameraOpticsMetadata?
    public var audioRoute: AndroidAudioRouteMetadata?
    public var takeIdentity: AndroidTakeIdentityMetadata?
    public var cues: [AndroidTakeCueEntry]
    public var segments: [String]

    public init(
        schemaVersion: Int = 2,
        takeID: String,
        createdAtUtc: String,
        stoppedAtUtc: String? = nil,
        videoCodec: String,
        resolution: String,
        frameRate: Int,
        fragmentIntervalSeconds: Double,
        containerFormat: String? = nil,
        primaryFile: String? = nil,
        consolidatedFile: String? = nil,
        consolidationStatus: String? = nil,
        originalSegmentCount: Int? = nil,
        clockOffsetMs: Double? = nil,
        clockUncertaintyMs: Double? = nil,
        firstVideoPtsUs: Int64? = nil,
        firstFrameUtcMs: Int64? = nil,
        firstFrameUtc: String? = nil,
        firstFrameNodeUtcMs: Int64? = nil,
        clockSyncStart: AndroidClockSyncObservation? = nil,
        clockSyncStop: AndroidClockSyncObservation? = nil,
        estimatedClockDriftPpm: Double? = nil,
        cameraOptics: AndroidCameraOpticsMetadata? = nil,
        audioRoute: AndroidAudioRouteMetadata? = nil,
        takeIdentity: AndroidTakeIdentityMetadata? = nil,
        cues: [AndroidTakeCueEntry] = [],
        segments: [String] = []
    ) {
        self.schemaVersion = schemaVersion
        self.takeID = takeID
        self.createdAtUtc = createdAtUtc
        self.stoppedAtUtc = stoppedAtUtc
        self.videoCodec = videoCodec
        self.resolution = resolution
        self.frameRate = frameRate
        self.fragmentIntervalSeconds = fragmentIntervalSeconds
        self.containerFormat = containerFormat
        self.primaryFile = primaryFile
        self.consolidatedFile = consolidatedFile
        self.consolidationStatus = consolidationStatus
        self.originalSegmentCount = originalSegmentCount
        self.clockOffsetMs = clockOffsetMs
        self.clockUncertaintyMs = clockUncertaintyMs
        self.firstVideoPtsUs = firstVideoPtsUs
        self.firstFrameUtcMs = firstFrameUtcMs
        self.firstFrameUtc = firstFrameUtc
        self.firstFrameNodeUtcMs = firstFrameNodeUtcMs
        self.clockSyncStart = clockSyncStart
        self.clockSyncStop = clockSyncStop
        self.estimatedClockDriftPpm = estimatedClockDriftPpm
        self.cameraOptics = cameraOptics
        self.audioRoute = audioRoute
        self.takeIdentity = takeIdentity
        self.cues = cues
        self.segments = segments
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, takeID, createdAtUtc, stoppedAtUtc
        case videoCodec, resolution, frameRate, fragmentIntervalSeconds
        case containerFormat, primaryFile, consolidatedFile, consolidationStatus, originalSegmentCount
        case clockOffsetMs, clockUncertaintyMs
        case firstVideoPtsUs, firstFrameUtcMs, firstFrameUtc, firstFrameNodeUtcMs
        case clockSyncStart, clockSyncStop, estimatedClockDriftPpm
        case cameraOptics, audioRoute, takeIdentity, cues, segments
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.takeID = try c.decode(String.self, forKey: .takeID)
        self.createdAtUtc = try c.decode(String.self, forKey: .createdAtUtc)
        self.stoppedAtUtc = try c.decodeIfPresent(String.self, forKey: .stoppedAtUtc)
        self.videoCodec = try c.decode(String.self, forKey: .videoCodec)
        self.resolution = try c.decode(String.self, forKey: .resolution)
        self.frameRate = try c.decode(Int.self, forKey: .frameRate)
        self.fragmentIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .fragmentIntervalSeconds) ?? 2.0
        self.containerFormat = try c.decodeIfPresent(String.self, forKey: .containerFormat)
        self.primaryFile = try c.decodeIfPresent(String.self, forKey: .primaryFile)
        self.consolidatedFile = try c.decodeIfPresent(String.self, forKey: .consolidatedFile)
        self.consolidationStatus = try c.decodeIfPresent(String.self, forKey: .consolidationStatus)
        self.originalSegmentCount = try c.decodeIfPresent(Int.self, forKey: .originalSegmentCount)
        self.clockOffsetMs = try c.decodeIfPresent(Double.self, forKey: .clockOffsetMs)
        self.clockUncertaintyMs = try c.decodeIfPresent(Double.self, forKey: .clockUncertaintyMs)
        self.firstVideoPtsUs = try c.decodeIfPresent(Int64.self, forKey: .firstVideoPtsUs)
        self.firstFrameUtcMs = try c.decodeIfPresent(Int64.self, forKey: .firstFrameUtcMs)
        self.firstFrameUtc = try c.decodeIfPresent(String.self, forKey: .firstFrameUtc)
        self.firstFrameNodeUtcMs = try c.decodeIfPresent(Int64.self, forKey: .firstFrameNodeUtcMs)
        self.clockSyncStart = try c.decodeIfPresent(AndroidClockSyncObservation.self, forKey: .clockSyncStart)
        self.clockSyncStop = try c.decodeIfPresent(AndroidClockSyncObservation.self, forKey: .clockSyncStop)
        self.estimatedClockDriftPpm = try c.decodeIfPresent(Double.self, forKey: .estimatedClockDriftPpm)
        self.cameraOptics = try c.decodeIfPresent(AndroidCameraOpticsMetadata.self, forKey: .cameraOptics)
        self.audioRoute = try c.decodeIfPresent(AndroidAudioRouteMetadata.self, forKey: .audioRoute)
        self.takeIdentity = try c.decodeIfPresent(AndroidTakeIdentityMetadata.self, forKey: .takeIdentity)
        self.cues = try c.decodeIfPresent([AndroidTakeCueEntry].self, forKey: .cues) ?? []
        self.segments = try c.decodeIfPresent([String].self, forKey: .segments) ?? []
    }

    /// Preferred consolidated single-file name when present (`primaryFile ?? consolidatedFile`).
    public var preferredSingleFileName: String? {
        for candidate in [primaryFile, consolidatedFile] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    /// Resolved controller-aligned first-frame UTC date (falling back to `firstFrameUtc` / `createdAtUtc`).
    public var resolvedFirstFrameDateUTC: Date? {
        if let ms = firstFrameUtcMs {
            return Date(timeIntervalSince1970: Double(ms) / 1000.0)
        }
        if let iso = firstFrameUtc, let parsed = Self.parseISO8601(iso) {
            return parsed
        }
        if let created = Self.parseISO8601(createdAtUtc) {
            if let offsetMs = clockSyncStart?.offsetMs ?? clockOffsetMs, offsetMs.isFinite {
                return created.addingTimeInterval(-offsetMs / 1000.0)
            }
            return created
        }
        return nil
    }

    /// Best available start clock observation for timecode provenance & uncertainty checks.
    public var effectiveStartClockSync: AndroidClockSyncObservation? {
        if let start = clockSyncStart {
            return start
        }
        if let offset = clockOffsetMs, let unc = clockUncertaintyMs, offset.isFinite, unc.isFinite {
            let obsMs = firstFrameUtcMs ?? Int64((Self.parseISO8601(createdAtUtc)?.timeIntervalSince1970 ?? 0) * 1000.0)
            return AndroidClockSyncObservation(
                source: "lan_ntp",
                offsetMs: offset,
                uncertaintyMs: unc,
                observedAtUtcMs: obsMs
            )
        }
        return nil
    }

    private static let isoFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoWhole = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    static func parseISO8601(_ raw: String) -> Date? {
        if let d = try? isoFractional.parse(raw) { return d }
        if let d = try? isoWhole.parse(raw) { return d }
        return nil
    }
}

/// Resolved source media on disk for an Android Camera Node take directory.
public enum AndroidResolvedTakeMedia: Equatable, Hashable, Sendable {
    /// Modern single consolidated playable file (`primaryFile` / `consolidatedFile` or 1-segment take).
    case singleFile(URL)
    /// Legacy multi-segment rolling MP4 take (`segments: ["seg_00000.mp4", ...]`).
    case legacySegments([URL])

    public var primarySourceURL: URL {
        switch self {
        case .singleFile(let url): url
        case .legacySegments(let urls): urls[0]
        }
    }

    public var allSourceURLs: [URL] {
        switch self {
        case .singleFile(let url): [url]
        case .legacySegments(let urls): urls
        }
    }
}

public enum AndroidTakeHandoffError: Error, LocalizedError, Equatable, Sendable {
    case manifestNotFound(String)
    case invalidManifest(String)
    case unsafeFileName(String)
    case noPlayableMediaFiles(String)
    case segmentAssemblyFailed(String)

    public var errorDescription: String? {
        switch self {
        case .manifestNotFound(let path):
            "Android take manifest.json not found at \(path)."
        case .invalidManifest(let detail):
            "Invalid Android take manifest.json: \(detail)"
        case .unsafeFileName(let name):
            "Refusing unsafe relative filename '\(name)' in Android manifest.json."
        case .noPlayableMediaFiles(let dir):
            "No playable Android take media files found in \(dir)."
        case .segmentAssemblyFailed(let detail):
            "Failed to assemble legacy segmented Android take: \(detail)"
        }
    }
}

/// Complete verified outcome of handing an Android Camera Node take off to `QuickTimeMovieStampingEngine`.
public struct AndroidTakeHandoffResult: Equatable, Sendable {
    public var manifest: AndroidTakeManifest
    public var resolvedMedia: AndroidResolvedTakeMedia
    public var stampResult: QuickTimeStampResult
    public var studioMetadata: QuickTimeStudioMetadata
    public var relinkRecord: ClipRelinkRecord

    public init(
        manifest: AndroidTakeManifest,
        resolvedMedia: AndroidResolvedTakeMedia,
        stampResult: QuickTimeStampResult,
        studioMetadata: QuickTimeStudioMetadata,
        relinkRecord: ClipRelinkRecord
    ) {
        self.manifest = manifest
        self.resolvedMedia = resolvedMedia
        self.stampResult = stampResult
        self.studioMetadata = studioMetadata
        self.relinkRecord = relinkRecord
    }
}

// MARK: - Editorial `.mov` Handoff Bridge

/// Bridges an Android Camera Node take directory (`manifest.json` + consolidated single-file `.mp4`
/// or legacy multi-segment `seg_*.mp4`) into `QuickTimeMovieStampingEngine` to produce a verified
/// editorial `.mov` with accurate `tmcd` (respecting `uncertaintyMs` threshold), `chap` chapters,
/// and privacy-safe ProApps Studio metadata while keeping every raw Android source file untouched.
public enum AndroidTakeEditorialHandoff {
    /// Loads and decodes `manifest.json` inside `takeDirectory`.
    public static func loadManifest(from takeDirectory: URL) throws -> AndroidTakeManifest {
        let manifestURL = takeDirectory.standardizedFileURL.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw AndroidTakeHandoffError.manifestNotFound(manifestURL.path)
        }
        do {
            let data = try Data(contentsOf: manifestURL)
            return try JSONDecoder().decode(AndroidTakeManifest.self, from: data)
        } catch {
            throw AndroidTakeHandoffError.invalidManifest(error.localizedDescription)
        }
    }

    /// Validates and resolves either the single consolidated file or ordered legacy segment files.
    public static func resolveMedia(
        for manifest: AndroidTakeManifest,
        in takeDirectory: URL
    ) throws -> AndroidResolvedTakeMedia {
        let baseDir = takeDirectory.standardizedFileURL
        let fm = FileManager.default

        if let primaryName = manifest.preferredSingleFileName {
            try validateSafeRelativeFileName(primaryName)
            let primaryURL = baseDir.appendingPathComponent(primaryName)
            if fm.fileExists(atPath: primaryURL.path) {
                return .singleFile(primaryURL)
            }
        }

        var resolvedSegments: [URL] = []
        var seen: Set<String> = []
        for segName in manifest.segments {
            try validateSafeRelativeFileName(segName)
            let segURL = baseDir.appendingPathComponent(segName)
            if fm.fileExists(atPath: segURL.path), seen.insert(segName).inserted {
                resolvedSegments.append(segURL)
            }
        }

        if resolvedSegments.count == 1 {
            return .singleFile(resolvedSegments[0])
        }
        if resolvedSegments.count > 1 {
            return .legacySegments(resolvedSegments)
        }
        throw AndroidTakeHandoffError.noPlayableMediaFiles(baseDir.path)
    }

    /// Maps Android clock-sync source string to `QuickTimeTimecodeSource` provenance.
    public static func mapTimecodeSource(_ rawSource: String) -> QuickTimeTimecodeSource {
        switch rawSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "hardware_verified":
            .hardwareVerified
        case "ltc_verified":
            .ltcVerified
        case "lan_ntp", "lan_ntp_4ts", "ptp", "clock_synced":
            .clockSynced
        case "controller_one_way_estimate", "camera_estimated", "local_device_clock":
            .cameraEstimated
        default:
            .sidecarFallback
        }
    }

    /// Derives a verified or sidecar-deferred `QuickTimeTimecodeStampRequest` from `manifest`.
    /// `QuickTimeMovieStampingEngine` will author an embedded `tmcd` track ONLY when provenance is
    /// verified AND `uncertaintyMs <= maxAllowedUncertaintyMs`.
    public static func deriveTimecodeRequest(
        from manifest: AndroidTakeManifest,
        maxAllowedUncertaintyMs: Double = QuickTimeTimecodeStampRequest.defaultMaxUncertaintyMs,
        timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!
    ) -> QuickTimeTimecodeStampRequest? {
        guard let obs = manifest.effectiveStartClockSync,
              let firstFrameDate = manifest.resolvedFirstFrameDateUTC
        else {
            return nil
        }

        let rate = QuickTimeTimecodeRate.resolve(fps: Double(max(1, manifest.frameRate)), preferDropFrame: false)
        let startTC = wallClockTimecode(for: firstFrameDate, rate: rate, timeZone: timeZone)
        let source = mapTimecodeSource(obs.source)
        return QuickTimeTimecodeStampRequest(
            startTimecode: startTC,
            rate: rate,
            source: source,
            uncertaintyMs: obs.uncertaintyMs,
            maxAllowedUncertaintyMs: maxAllowedUncertaintyMs
        )
    }

    /// Projects deduplicated Android `manifest.cues` into clip-relative QuickTime chapter markers.
    public static func buildChapters(
        from manifest: AndroidTakeManifest,
        clipDurationSeconds: Double
    ) -> [QuickTimeChapterMarker] {
        guard clipDurationSeconds.isFinite, clipDurationSeconds > 0 else { return [] }
        let originMs = manifest.firstFrameUtcMs
            ?? manifest.resolvedFirstFrameDateUTC.map { Int64(($0.timeIntervalSince1970 * 1000.0).rounded()) }

        var byId: [String: AndroidTakeCueEntry] = [:]
        var orderedIds: [String] = []
        for cue in manifest.cues {
            let key = cue.id.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard !key.isEmpty else { continue }
            if byId[key] == nil {
                orderedIds.append(key)
            }
            byId[key] = cue
        }

        var markers: [QuickTimeChapterMarker] = []
        for key in orderedIds {
            guard let cue = byId[key] else { continue }
            let cueType = cue.cueType.trimmingCharacters(in: .whitespacesAndNewlines)
            if cueType == "badTake" { continue }

            let trimmedLabel = cue.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLabel.isEmpty else { continue }

            let offsetSec: Double
            if let elapsed = cue.elapsedSeconds, elapsed.isFinite, elapsed >= 0 {
                offsetSec = elapsed
            } else if let tsMs = cue.timestampUtcMs, let originMs {
                offsetSec = max(0.0, Double(tsMs - originMs) / 1000.0)
            } else {
                continue
            }
            guard offsetSec < clipDurationSeconds - 0.01 else { continue }

            let title: String
            if cueType == "highlight", !trimmedLabel.lowercased().hasPrefix("highlight:") {
                title = "Highlight: \(trimmedLabel)"
            } else if cueType == "sloMo", !trimmedLabel.lowercased().hasPrefix("slo-mo:") {
                title = "Slo-Mo: \(trimmedLabel)"
            } else {
                title = trimmedLabel
            }
            markers.append(QuickTimeChapterMarker(startSeconds: offsetSec, title: title))
        }

        markers.sort { $0.startSeconds < $1.startSeconds }
        var deduped: [QuickTimeChapterMarker] = []
        for ch in markers {
            if let last = deduped.last, abs(ch.startSeconds - last.startSeconds) < 0.05 {
                deduped[deduped.count - 1] = ch
            } else {
                deduped.append(ch)
            }
        }
        return deduped
    }

    /// Builds privacy-safe ProApps Studio metadata from an Android manifest (never emits raw UUIDs).
    public static func buildStudioMetadata(
        from manifest: AndroidTakeManifest,
        sidecarTake: ShowTakeSidecar? = nil,
        originalFileName: String
    ) -> QuickTimeStudioMetadata {
        let showTitle = manifest.takeIdentity?.showTitle ?? sidecarTake?.displayTitle ?? "Android Take"
        let alias = QuickTimeStudioMetadata.sanitizeHumanReadableIdentifier(manifest.takeIdentity?.cameraAlias)
            ?? QuickTimeStudioMetadata.sanitizeHumanReadableIdentifier(manifest.takeIdentity?.deviceLabel)
            ?? "Android"
        let role = manifest.takeIdentity?.cameraRole?.trimmingCharacters(in: .whitespacesAndNewlines)
        let angleName: String
        if let role, !role.isEmpty {
            angleName = "\(role) — \(alias)"
        } else {
            angleName = alias
        }
        let showSlug = showTitle
            .unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" }
        let cleanShow = String(showSlug)
            .split(separator: "_", omittingEmptySubsequences: true)
            .joined(separator: "_")
            .prefix(24)
        let reel = cleanShow.isEmpty ? alias : "\(cleanShow)_\(alias)"
        let takeNum = manifest.takeIdentity?.takeNumber ?? sidecarTake?.takeNumber
        let shot = takeNum.map { String(format: "T%03d", $0) }
        let scene = manifest.takeIdentity?.scene ?? sidecarTake?.scene

        return QuickTimeStudioMetadata(
            reel: reel,
            scene: scene,
            shot: shot,
            angle: angleName,
            cameraName: alias,
            cameraIdentifier: alias,
            originalFileName: originalFileName
        )
    }

    #if canImport(AVFoundation) && canImport(CoreMedia)
    /// Hands off an Android Camera Node take directory (single-file `.mp4` or legacy segmented take)
    /// into `QuickTimeMovieStampingEngine.stamp(...)` to emit a verified editorial `.mov` with
    /// accurate `tmcd` (respecting `maxTimecodeUncertaintyMs`), `chap` chapters, and ProApps studio
    /// metadata while leaving every raw Android source file untouched byte-for-byte.
    public static func stampTake(
        takeDirectory: URL,
        destinationURL: URL,
        sidecarTake: ShowTakeSidecar? = nil,
        preferences: VideoMetadataPreferences? = nil,
        maxTimecodeUncertaintyMs: Double = QuickTimeTimecodeStampRequest.defaultMaxUncertaintyMs,
        timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!,
        verifyAllCompressedSamples: Bool = false,
        backgroundTaskDriver: any BackgroundTaskDriver = SystemBackgroundTaskDriver.shared
    ) async throws -> AndroidTakeHandoffResult {
        let manifest = try loadManifest(from: takeDirectory)
        let resolved = try resolveMedia(for: manifest, in: takeDirectory)

        var tempStitchedURL: URL?
        let sourceForStamping: URL
        switch resolved {
        case .singleFile(let fileURL):
            sourceForStamping = fileURL
        case .legacySegments(let segmentURLs):
            let parent = destinationURL.deletingLastPathComponent()
            try StorageProtection.ensureDirectory(at: parent, excludeFromBackup: false, protect: true)
            let stitchedURL = parent.appendingPathComponent(".stagecam-android-stitch-\(UUID().uuidString).mov")
            try await stitchSegmentsZeroReencode(segmentURLs: segmentURLs, to: stitchedURL)
            tempStitchedURL = stitchedURL
            sourceForStamping = stitchedURL
        }
        defer {
            if let stitched = tempStitchedURL, FileManager.default.fileExists(atPath: stitched.path) {
                try? FileManager.default.removeItem(at: stitched)
            }
        }

        let asset = AVURLAsset(url: sourceForStamping)
        let duration = try await asset.load(.duration)
        let durationSeconds = (duration.isNumeric && duration.seconds.isFinite) ? max(0, duration.seconds) : 0

        let tcRequest = deriveTimecodeRequest(
            from: manifest,
            maxAllowedUncertaintyMs: maxTimecodeUncertaintyMs,
            timeZone: timeZone
        )
        let chapters = buildChapters(from: manifest, clipDurationSeconds: durationSeconds)
        let originalFileName = resolved.primarySourceURL.lastPathComponent
        let studio = buildStudioMetadata(
            from: manifest,
            sidecarTake: sidecarTake,
            originalFileName: originalFileName
        )

        let stampRequest = QuickTimeStampRequest(
            take: sidecarTake,
            camera: nil,
            clipContext: ClipMetadataContext(
                clipStartUTC: manifest.resolvedFirstFrameDateUTC,
                clipDurationSeconds: durationSeconds
            ),
            preferences: preferences,
            allowGPSInVideo: false,
            timecode: tcRequest,
            chapters: chapters,
            studioMetadata: studio,
            verifyAllCompressedSamples: verifyAllCompressedSamples
        )

        let stampResult = try await QuickTimeMovieStampingEngine.stamp(
            sourceURL: sourceForStamping,
            destinationURL: destinationURL,
            request: stampRequest,
            backgroundTaskDriver: backgroundTaskDriver
        )

        let relink = ClipRelinkRecord(
            originalFileName: originalFileName,
            stampedFileName: destinationURL.lastPathComponent,
            cameraAlias: studio.cameraIdentifier,
            takeID: UUID(uuidString: manifest.takeID),
            takeNumber: manifest.takeIdentity?.takeNumber ?? sidecarTake?.takeNumber
        )

        return AndroidTakeHandoffResult(
            manifest: manifest,
            resolvedMedia: resolved,
            stampResult: stampResult,
            studioMetadata: studio,
            relinkRecord: relink
        )
    }

    /// Losslessly stitches ordered legacy Android segment files into a single `.mov` via
    /// `AVAssetReader` -> `AVAssetWriter` (`outputSettings: nil`, zero re-encoding).
    private static func stitchSegmentsZeroReencode(
        segmentURLs: [URL],
        to outputURL: URL
    ) async throws {
        guard !segmentURLs.isEmpty else {
            throw AndroidTakeHandoffError.segmentAssemblyFailed("No segment URLs provided.")
        }
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let firstAsset = AVURLAsset(url: segmentURLs[0])
        let firstVideoTracks = try await firstAsset.loadTracks(withMediaType: .video)
        let firstAudioTracks = try await firstAsset.loadTracks(withMediaType: .audio)
        guard let firstVideoTrack = firstVideoTracks.first else {
            throw AndroidTakeHandoffError.segmentAssemblyFailed("First segment contains no video track.")
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)

        let videoDescs = (try? await firstVideoTrack.load(.formatDescriptions)) ?? []
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: videoDescs.first
        )
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = (try? await firstVideoTrack.load(.preferredTransform)) ?? .identity
        if let scale = try? await firstVideoTrack.load(.naturalTimeScale), scale > 0 {
            videoInput.mediaTimeScale = scale
        }
        guard writer.canAdd(videoInput) else {
            throw AndroidTakeHandoffError.segmentAssemblyFailed("Writer rejected video passthrough input.")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if let firstAudioTrack = firstAudioTracks.first {
            let audioDescs = (try? await firstAudioTrack.load(.formatDescriptions)) ?? []
            let aIn = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: nil,
                sourceFormatHint: audioDescs.first
            )
            aIn.expectsMediaDataInRealTime = false
            if writer.canAdd(aIn) {
                writer.add(aIn)
                audioInput = aIn
            }
        }

        guard writer.startWriting() else {
            throw AndroidTakeHandoffError.segmentAssemblyFailed(
                writer.error?.localizedDescription ?? "AVAssetWriter failed to start."
            )
        }
        writer.startSession(atSourceTime: .zero)

        var segmentOffset = CMTime.zero
        var lastVideoPTS = CMTime.invalid
        var lastAudioPTS = CMTime.invalid

        func waitReady(_ input: AVAssetWriterInput) async throws {
            var spins = 0
            while !input.isReadyForMoreMediaData {
                if writer.status != .writing {
                    throw AndroidTakeHandoffError.segmentAssemblyFailed(
                        writer.error?.localizedDescription ?? "AVAssetWriter stopped unexpectedly."
                    )
                }
                spins += 1
                if spins > 4_000 {
                    throw AndroidTakeHandoffError.segmentAssemblyFailed("Timed out waiting for writer input readiness.")
                }
                try await Task.sleep(for: .milliseconds(1))
            }
        }

        for segURL in segmentURLs {
            let segAsset = AVURLAsset(url: segURL)
            let segDuration = try await segAsset.load(.duration)
            let vTracks = try await segAsset.loadTracks(withMediaType: .video)
            let aTracks = try await segAsset.loadTracks(withMediaType: .audio)
            guard let vTrack = vTracks.first else { continue }

            let reader = try AVAssetReader(asset: segAsset)
            let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
            vOut.alwaysCopiesSampleData = false
            guard reader.canAdd(vOut) else {
                throw AndroidTakeHandoffError.segmentAssemblyFailed("Cannot read video track from \(segURL.lastPathComponent).")
            }
            reader.add(vOut)

            var aOut: AVAssetReaderTrackOutput?
            if audioInput != nil, let aTrack = aTracks.first {
                let out = AVAssetReaderTrackOutput(track: aTrack, outputSettings: nil)
                out.alwaysCopiesSampleData = false
                if reader.canAdd(out) {
                    reader.add(out)
                    aOut = out
                }
            }

            guard reader.startReading() else {
                throw AndroidTakeHandoffError.segmentAssemblyFailed(
                    reader.error?.localizedDescription ?? "AVAssetReader failed on \(segURL.lastPathComponent)."
                )
            }

            var nextVideo = vOut.copyNextSampleBuffer()
            var nextAudio = aOut?.copyNextSampleBuffer()
            var segMinPTS = CMTime.invalid
            var segMaxEndPTS = CMTime.zero

            func samplePTS(_ sb: CMSampleBuffer) -> CMTime {
                let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                return pts.isNumeric ? pts : .zero
            }

            if let nv = nextVideo {
                segMinPTS = samplePTS(nv)
            }
            if let na = nextAudio {
                let aPTS = samplePTS(na)
                if !segMinPTS.isValid || CMTimeCompare(aPTS, segMinPTS) < 0 {
                    segMinPTS = aPTS
                }
            }
            if !segMinPTS.isValid { segMinPTS = .zero }

            while nextVideo != nil || nextAudio != nil {
                let pickVideo: Bool
                if let nv = nextVideo, let na = nextAudio {
                    pickVideo = CMTimeCompare(samplePTS(nv), samplePTS(na)) <= 0
                } else {
                    pickVideo = (nextVideo != nil)
                }

                if pickVideo, let sb = nextVideo {
                    nextVideo = vOut.copyNextSampleBuffer()
                    let rawPTS = samplePTS(sb)
                    let relPTS = CMTimeMaximum(.zero, CMTimeSubtract(rawPTS, segMinPTS))
                    var targetPTS = CMTimeAdd(segmentOffset, relPTS)
                    if lastVideoPTS.isValid && CMTimeCompare(targetPTS, lastVideoPTS) <= 0 {
                        targetPTS = CMTimeAdd(lastVideoPTS, CMTime(value: 1, timescale: max(600, targetPTS.timescale)))
                    }
                    lastVideoPTS = targetPTS
                    let dur = CMSampleBufferGetDuration(sb)
                    let endRel = CMTimeAdd(relPTS, dur.isNumeric && CMTimeCompare(dur, .zero) > 0 ? dur : .zero)
                    if CMTimeCompare(endRel, segMaxEndPTS) > 0 { segMaxEndPTS = endRel }

                    let retimed = try retimeSampleBuffer(sb, newPTS: targetPTS)
                    try await waitReady(videoInput)
                    guard videoInput.append(retimed) else {
                        throw AndroidTakeHandoffError.segmentAssemblyFailed(
                            writer.error?.localizedDescription ?? "Failed appending stitched video sample."
                        )
                    }
                } else if let sb = nextAudio, let aIn = audioInput {
                    nextAudio = aOut?.copyNextSampleBuffer()
                    let rawPTS = samplePTS(sb)
                    let relPTS = CMTimeMaximum(.zero, CMTimeSubtract(rawPTS, segMinPTS))
                    var targetPTS = CMTimeAdd(segmentOffset, relPTS)
                    if lastAudioPTS.isValid && CMTimeCompare(targetPTS, lastAudioPTS) <= 0 {
                        targetPTS = CMTimeAdd(lastAudioPTS, CMTime(value: 1, timescale: max(48_000, targetPTS.timescale)))
                    }
                    lastAudioPTS = targetPTS
                    let retimed = try retimeSampleBuffer(sb, newPTS: targetPTS)
                    try await waitReady(aIn)
                    guard aIn.append(retimed) else {
                        throw AndroidTakeHandoffError.segmentAssemblyFailed(
                            writer.error?.localizedDescription ?? "Failed appending stitched audio sample."
                        )
                    }
                } else {
                    break
                }
            }

            if reader.status == .failed {
                writer.cancelWriting()
                throw AndroidTakeHandoffError.segmentAssemblyFailed(
                    reader.error?.localizedDescription ?? "Segment read failed on \(segURL.lastPathComponent)."
                )
            }

            let advance = (segDuration.isNumeric && CMTimeCompare(segDuration, segMaxEndPTS) > 0)
                ? segDuration
                : segMaxEndPTS
            if advance.isNumeric && CMTimeCompare(advance, .zero) > 0 {
                segmentOffset = CMTimeAdd(segmentOffset, advance)
            }
        }

        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw AndroidTakeHandoffError.segmentAssemblyFailed(
                writer.error?.localizedDescription ?? "Stitched writer finished with status \(writer.status.rawValue)."
            )
        }
    }

    private static func retimeSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        newPTS: CMTime
    ) throws -> CMSampleBuffer {
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: 0,
            arrayToFill: nil,
            entriesNeededOut: &count
        )
        let entryCount = max(1, count)
        var timings = Array(
            repeating: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid),
            count: entryCount
        )
        let getStatus = CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: entryCount,
            arrayToFill: &timings,
            entriesNeededOut: nil
        )
        if getStatus == noErr, !timings.isEmpty {
            let origPTS = timings[0].presentationTimeStamp.isNumeric ? timings[0].presentationTimeStamp : .zero
            let delta = CMTimeSubtract(newPTS, origPTS)
            for idx in timings.indices {
                if timings[idx].presentationTimeStamp.isNumeric {
                    timings[idx].presentationTimeStamp = CMTimeAdd(timings[idx].presentationTimeStamp, delta)
                } else {
                    timings[idx].presentationTimeStamp = newPTS
                }
                if timings[idx].decodeTimeStamp.isNumeric {
                    timings[idx].decodeTimeStamp = CMTimeAdd(timings[idx].decodeTimeStamp, delta)
                }
            }
        } else {
            timings = [
                CMSampleTimingInfo(
                    duration: CMSampleBufferGetDuration(sampleBuffer),
                    presentationTimeStamp: newPTS,
                    decodeTimeStamp: .invalid
                ),
            ]
        }

        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: timings.count,
            sampleTimingArray: &timings,
            sampleBufferOut: &copy
        )
        guard status == noErr, let copy else {
            throw AndroidTakeHandoffError.segmentAssemblyFailed("CMSampleBufferCreateCopyWithNewTiming failed (\(status)).")
        }
        return copy
    }
    #endif

    // MARK: - Helpers

    private static func validateSafeRelativeFileName(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("."),
              !trimmed.contains(".."),
              !trimmed.contains("/"),
              !trimmed.contains("\\")
        else {
            throw AndroidTakeHandoffError.unsafeFileName(name)
        }
    }

    private static func wallClockTimecode(
        for date: Date,
        rate: QuickTimeTimecodeRate,
        timeZone: TimeZone
    ) -> QuickTimeSMPTETimecode {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let h = comps.hour ?? 0
        let m = comps.minute ?? 0
        let s = comps.second ?? 0
        let fracSec = Double(comps.nanosecond ?? 0) / 1_000_000_000.0
        let secondsSinceMidnight = Double(h * 3600 + m * 60 + s) + fracSec
        let frameNumber = Int64((secondsSinceMidnight * rate.exactFramesPerSecond).rounded())
        return QuickTimeSMPTETimecode.fromFrameNumber(frameNumber, rate: rate)
    }
}
