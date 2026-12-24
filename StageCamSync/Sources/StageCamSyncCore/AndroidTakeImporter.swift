import Foundation
import AVFoundation
import CoreMedia

// MARK: - Android Camera Node `manifest.json` Reader (macOS StageCamSync)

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
        fragmentIntervalSeconds: Double = 2.0,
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

    public var preferredSingleFileName: String? {
        for candidate in [primaryFile, consolidatedFile] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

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

    public var effectiveStartClockSync: AndroidClockSyncObservation? {
        if let start = clockSyncStart { return start }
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

public enum AndroidResolvedTakeMedia: Equatable, Hashable, Sendable {
    case singleFile(URL)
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

public enum AndroidEditorialTimecodeOutcome: Equatable, Hashable, Sendable {
    case authoredNewTrack(startTimecode: SMPTETimecode, frameRate: LTCFrameRate)
    case deferredToSidecarOnly(source: String, uncertaintyMs: Double, reason: String)
    case noneAvailable
}

public struct AndroidEditorialChapter: Equatable, Hashable, Sendable {
    public var startSeconds: Double
    public var title: String

    public init(startSeconds: Double, title: String) {
        self.startSeconds = max(0, startSeconds.isFinite ? startSeconds : 0)
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct AndroidEditorialHandoffResult: Equatable, Sendable {
    public var destinationURL: URL
    public var manifest: AndroidTakeManifest
    public var resolvedMedia: AndroidResolvedTakeMedia
    public var timecodeOutcome: AndroidEditorialTimecodeOutcome
    public var authoredChapters: [AndroidEditorialChapter]
    public var inspectedClip: InspectedMediaClip
    public var relinkOriginalFileName: String

    public init(
        destinationURL: URL,
        manifest: AndroidTakeManifest,
        resolvedMedia: AndroidResolvedTakeMedia,
        timecodeOutcome: AndroidEditorialTimecodeOutcome,
        authoredChapters: [AndroidEditorialChapter],
        inspectedClip: InspectedMediaClip,
        relinkOriginalFileName: String
    ) {
        self.destinationURL = destinationURL
        self.manifest = manifest
        self.resolvedMedia = resolvedMedia
        self.timecodeOutcome = timecodeOutcome
        self.authoredChapters = authoredChapters
        self.inspectedClip = inspectedClip
        self.relinkOriginalFileName = relinkOriginalFileName
    }
}

public enum AndroidTakeImporterError: Error, LocalizedError, Equatable, Sendable {
    case manifestNotFound(String)
    case invalidManifest(String)
    case unsafeFileName(String)
    case noPlayableMediaFiles(String)
    case sameSourceAndDestination
    case stampingFailed(String)
    case verificationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .manifestNotFound(let path):
            "Android manifest.json not found at \(path)."
        case .invalidManifest(let detail):
            "Invalid Android manifest.json: \(detail)"
        case .unsafeFileName(let name):
            "Refusing unsafe relative filename '\(name)' in Android manifest.json."
        case .noPlayableMediaFiles(let dir):
            "No playable Android take media files found in \(dir)."
        case .sameSourceAndDestination:
            "Destination .mov path must not overwrite any raw Android source clip."
        case .stampingFailed(let detail):
            "Android editorial .mov stamping failed: \(detail)"
        case .verificationFailed(let detail):
            "Post-stamp readback verification failed: \(detail)"
        }
    }
}

/// Imports consolidated single-file and legacy multi-segment Android Camera Node takes on macOS
/// and produces verified QuickTime `.mov` editorial deliverables (`tmcd` + `chap` + ProApps studio
/// metadata) ready for `SyncEngine` and Final Cut Pro FCPXML v1.11 export without touching originals.
public enum AndroidTakeImporter {
    public static let defaultMaxTimecodeUncertaintyMs: Double = 50.0

    private static let verifiedTimecodeSources: Set<String> = [
        "hardware_verified",
        "ltc_verified",
        "lan_ntp",
        "lan_ntp_4ts",
        "ptp",
        "clock_synced",
    ]

    public static func loadManifestIfPresent(in directory: URL) -> AndroidTakeManifest? {
        let manifestURL = directory.standardizedFileURL.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path),
              let data = try? Data(contentsOf: manifestURL)
        else { return nil }
        return try? JSONDecoder().decode(AndroidTakeManifest.self, from: data)
    }

    public static func loadManifest(in takeDirectory: URL) throws -> AndroidTakeManifest {
        let manifestURL = takeDirectory.standardizedFileURL.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw AndroidTakeImporterError.manifestNotFound(manifestURL.path)
        }
        do {
            let data = try Data(contentsOf: manifestURL)
            return try JSONDecoder().decode(AndroidTakeManifest.self, from: data)
        } catch {
            throw AndroidTakeImporterError.invalidManifest(error.localizedDescription)
        }
    }

    public static func resolveMedia(
        for manifest: AndroidTakeManifest,
        in takeDirectory: URL
    ) throws -> AndroidResolvedTakeMedia {
        let baseDir = takeDirectory.standardizedFileURL
        let fm = FileManager.default

        if let primaryName = manifest.preferredSingleFileName {
            try validateSafeRelativeFileName(primaryName)
            let url = baseDir.appendingPathComponent(primaryName)
            if fm.fileExists(atPath: url.path) {
                return .singleFile(url)
            }
        }

        var segments: [URL] = []
        var seen: Set<String> = []
        for segName in manifest.segments {
            try validateSafeRelativeFileName(segName)
            let url = baseDir.appendingPathComponent(segName)
            if fm.fileExists(atPath: url.path), seen.insert(segName).inserted {
                segments.append(url)
            }
        }
        if segments.count == 1 {
            return .singleFile(segments[0])
        }
        if segments.count > 1 {
            return .legacySegments(segments)
        }
        throw AndroidTakeImporterError.noPlayableMediaFiles(baseDir.path)
    }

    /// Evaluates whether the Android manifest's clock-sync observation qualifies to stamp a
    /// frame-accurate QuickTime `tmcd` track (requires verified provenance AND `uncertaintyMs <= maxAllowed`).
    public static func evaluateTimecode(
        for manifest: AndroidTakeManifest,
        maxAllowedUncertaintyMs: Double = defaultMaxTimecodeUncertaintyMs,
        timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!
    ) -> AndroidEditorialTimecodeOutcome {
        guard let obs = manifest.effectiveStartClockSync,
              let firstFrameDate = manifest.resolvedFirstFrameDateUTC
        else {
            return .noneAvailable
        }
        let normalizedSource = obs.source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard verifiedTimecodeSources.contains(normalizedSource) else {
            return .deferredToSidecarOnly(
                source: obs.source,
                uncertaintyMs: obs.uncertaintyMs,
                reason: "Clock sync source '\(obs.source)' is unverified; stored in sidecar only."
            )
        }
        guard obs.uncertaintyMs.isFinite, obs.uncertaintyMs >= 0, obs.uncertaintyMs <= maxAllowedUncertaintyMs else {
            return .deferredToSidecarOnly(
                source: obs.source,
                uncertaintyMs: obs.uncertaintyMs,
                reason: String(
                    format: "Clock uncertainty %.1f ms exceeds %.1f ms threshold; stored in sidecar only.",
                    locale: Locale(identifier: "en_US_POSIX"),
                    obs.uncertaintyMs,
                    maxAllowedUncertaintyMs
                )
            )
        }

        let rate = LTCFrameRate.recommended(for: Double(max(1, manifest.frameRate)))
        let tc = wallClockTimecode(for: firstFrameDate, rate: rate, timeZone: timeZone)
        return .authoredNewTrack(startTimecode: tc, frameRate: rate)
    }

    /// Projects deduplicated Android `manifest.cues` into clip-relative QuickTime chapter markers.
    public static func buildChapters(
        from manifest: AndroidTakeManifest,
        clipDurationSeconds: Double
    ) -> [AndroidEditorialChapter] {
        guard clipDurationSeconds.isFinite, clipDurationSeconds > 0 else { return [] }
        let originMs = manifest.firstFrameUtcMs
            ?? manifest.resolvedFirstFrameDateUTC.map { Int64(($0.timeIntervalSince1970 * 1000.0).rounded()) }

        var byId: [String: AndroidTakeCueEntry] = [:]
        var orderedIds: [String] = []
        for cue in manifest.cues {
            let key = cue.id.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard !key.isEmpty else { continue }
            if byId[key] == nil { orderedIds.append(key) }
            byId[key] = cue
        }

        var chapters: [AndroidEditorialChapter] = []
        for key in orderedIds {
            guard let cue = byId[key] else { continue }
            let cueType = cue.cueType.trimmingCharacters(in: .whitespacesAndNewlines)
            if cueType == "badTake" { continue }
            let trimmed = cue.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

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
            if cueType == "highlight", !trimmed.lowercased().hasPrefix("highlight:") {
                title = "Highlight: \(trimmed)"
            } else if cueType == "sloMo", !trimmed.lowercased().hasPrefix("slo-mo:") {
                title = "Slo-Mo: \(trimmed)"
            } else {
                title = trimmed
            }
            chapters.append(AndroidEditorialChapter(startSeconds: offsetSec, title: title))
        }

        chapters.sort { $0.startSeconds < $1.startSeconds }
        var deduped: [AndroidEditorialChapter] = []
        for ch in chapters {
            if let last = deduped.last, abs(ch.startSeconds - last.startSeconds) < 0.05 {
                deduped[deduped.count - 1] = ch
            } else {
                deduped.append(ch)
            }
        }
        return deduped
    }

    /// Produces a verified editorial QuickTime `.mov` from an Android take directory (consolidated
    /// single-file OR legacy multi-segment) with zero re-encoding, verified `tmcd` (when within
    /// `maxTimecodeUncertaintyMs`), `chap` chapters, and privacy-safe ProApps Studio metadata while
    /// keeping every raw source file completely untouched.
    public static func stampEditorialMOV(
        takeDirectory: URL,
        destinationURL: URL,
        maxTimecodeUncertaintyMs: Double = defaultMaxTimecodeUncertaintyMs,
        timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!
    ) async throws -> AndroidEditorialHandoffResult {
        let manifest = try loadManifest(in: takeDirectory)
        let resolved = try resolveMedia(for: manifest, in: takeDirectory)
        let canonicalDest = destinationURL.standardizedFileURL.resolvingSymlinksInPath()
        for src in resolved.allSourceURLs {
            if src.standardizedFileURL.resolvingSymlinksInPath() == canonicalDest {
                throw AndroidTakeImporterError.sameSourceAndDestination
            }
        }

        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let stagingURL = parentDir.appendingPathComponent(".stagecam-sync-android-\(UUID().uuidString).mov")
        defer {
            if FileManager.default.fileExists(atPath: stagingURL.path) {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }

        // Compute total source duration across single file or legacy segments before stamping.
        var totalDuration = CMTime.zero
        for srcURL in resolved.allSourceURLs {
            let asset = AVURLAsset(url: srcURL)
            let d = try await asset.load(.duration)
            if d.isNumeric && CMTimeCompare(d, .zero) > 0 {
                totalDuration = CMTimeAdd(totalDuration, d)
            }
        }
        let totalDurationSec = (totalDuration.isNumeric && totalDuration.seconds.isFinite) ? max(0, totalDuration.seconds) : 0
        guard totalDurationSec > 0 else {
            throw AndroidTakeImporterError.stampingFailed("Source Android take reported zero duration.")
        }

        let tcOutcome = evaluateTimecode(
            for: manifest,
            maxAllowedUncertaintyMs: maxTimecodeUncertaintyMs,
            timeZone: timeZone
        )
        let chapters = buildChapters(from: manifest, clipDurationSeconds: totalDurationSec)
        let metadata = buildQuickTimeMetadata(for: manifest)

        try await remuxPassthroughWithTracks(
            sourceURLs: resolved.allSourceURLs,
            stagingURL: stagingURL,
            totalDuration: totalDuration,
            timecodeOutcome: tcOutcome,
            chapters: chapters,
            metadata: metadata
        )

        // Mandatory post-stamp readback verification BEFORE promoting staging file into destinationURL.
        let verifiedClip = try await MediaInspector.inspect(
            url: stagingURL,
            fallbackFrameRate: LTCFrameRate.recommended(for: Double(max(1, manifest.frameRate)))
        )
        guard verifiedClip.hasVideo, verifiedClip.durationSeconds > 0 else {
            throw AndroidTakeImporterError.verificationFailed("Stamped .mov missing readable video track.")
        }
        switch tcOutcome {
        case .authoredNewTrack(let expectedTC, _):
            guard let readbackTC = verifiedClip.embeddedTimecode else {
                throw AndroidTakeImporterError.verificationFailed("Expected authored tmcd track but readback found none.")
            }
            guard readbackTC.timecode == expectedTC else {
                throw AndroidTakeImporterError.verificationFailed(
                    "Authored tmcd readback mismatch: expected \(expectedTC.formatted), found \(readbackTC.timecode.formatted)."
                )
            }
        case .deferredToSidecarOnly, .noneAvailable:
            guard verifiedClip.embeddedTimecode == nil else {
                throw AndroidTakeImporterError.verificationFailed(
                    "Unexpected tmcd track present when timecode was deferred/unverified."
                )
            }
        }
        if !chapters.isEmpty {
            let expectedTitles = chapters.map(\.title)
            guard verifiedClip.chapterTitles == expectedTitles else {
                throw AndroidTakeImporterError.verificationFailed(
                    "Chapter readback mismatch: expected \(expectedTitles), found \(verifiedClip.chapterTitles)."
                )
            }
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: stagingURL)
        } else {
            try FileManager.default.moveItem(at: stagingURL, to: destinationURL)
        }

        let finalInspected = try await MediaInspector.inspect(
            url: destinationURL,
            fallbackFrameRate: LTCFrameRate.recommended(for: Double(max(1, manifest.frameRate)))
        )
        return AndroidEditorialHandoffResult(
            destinationURL: destinationURL,
            manifest: manifest,
            resolvedMedia: resolved,
            timecodeOutcome: tcOutcome,
            authoredChapters: chapters,
            inspectedClip: finalInspected,
            relinkOriginalFileName: resolved.primarySourceURL.lastPathComponent
        )
    }

    // MARK: - Zero-Reencode Passthrough Remux + `tmcd` + `chap`

    private static func remuxPassthroughWithTracks(
        sourceURLs: [URL],
        stagingURL: URL,
        totalDuration: CMTime,
        timecodeOutcome: AndroidEditorialTimecodeOutcome,
        chapters: [AndroidEditorialChapter],
        metadata: [AVMetadataItem]
    ) async throws {
        let firstAsset = AVURLAsset(url: sourceURLs[0])
        let firstVideoTracks = try await firstAsset.loadTracks(withMediaType: .video)
        let firstAudioTracks = try await firstAsset.loadTracks(withMediaType: .audio)
        guard let firstVideoTrack = firstVideoTracks.first else {
            throw AndroidTakeImporterError.stampingFailed("Source Android clip has no video track.")
        }

        let writer = try AVAssetWriter(outputURL: stagingURL, fileType: .mov)
        writer.metadata = metadata

        let vDescs = (try? await firstVideoTrack.load(.formatDescriptions)) ?? []
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: vDescs.first
        )
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = (try? await firstVideoTrack.load(.preferredTransform)) ?? .identity
        if let scale = try? await firstVideoTrack.load(.naturalTimeScale), scale > 0 {
            videoInput.mediaTimeScale = scale
        }
        guard writer.canAdd(videoInput) else {
            throw AndroidTakeImporterError.stampingFailed("Writer rejected video passthrough input.")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if let firstAudioTrack = firstAudioTracks.first {
            let aDescs = (try? await firstAudioTrack.load(.formatDescriptions)) ?? []
            let aIn = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: nil,
                sourceFormatHint: aDescs.first
            )
            aIn.expectsMediaDataInRealTime = false
            if writer.canAdd(aIn) {
                writer.add(aIn)
                audioInput = aIn
            }
        }

        var tcInput: AVAssetWriterInput?
        var tcSample: CMSampleBuffer?
        if case .authoredNewTrack(let startTC, let frameRate) = timecodeOutcome {
            let (desc, sample) = try makeTimecodeSample(startTC: startTC, frameRate: frameRate, duration: totalDuration)
            let tIn = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: desc)
            tIn.expectsMediaDataInRealTime = false
            tIn.mediaTimeScale = CMTimeScale(frameRate.frameDuration.denominator)
            guard writer.canAdd(tIn) else {
                throw AndroidTakeImporterError.stampingFailed("Writer rejected tmcd input.")
            }
            writer.add(tIn)
            videoInput.addTrackAssociation(withTrackOf: tIn, type: AVAssetTrack.AssociationType.timecode.rawValue)
            tcInput = tIn
            tcSample = sample
        }

        var chapInput: AVAssetWriterInput?
        var chapSamples: [CMSampleBuffer] = []
        if !chapters.isEmpty {
            let built = try makeChapterSamples(chapters: chapters, totalDuration: totalDuration)
            if let firstDesc = built.first.flatMap({ CMSampleBufferGetFormatDescription($0) }) {
                let cIn = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: firstDesc)
                cIn.expectsMediaDataInRealTime = false
                cIn.extendedLanguageTag = "en"
                cIn.marksOutputTrackAsEnabled = false
                guard writer.canAdd(cIn) else {
                    throw AndroidTakeImporterError.stampingFailed("Writer rejected chapter text input.")
                }
                writer.add(cIn)
                videoInput.addTrackAssociation(withTrackOf: cIn, type: AVAssetTrack.AssociationType.chapterList.rawValue)
                chapInput = cIn
                chapSamples = built
            }
        }

        guard writer.startWriting() else {
            throw AndroidTakeImporterError.stampingFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        func waitReady(_ input: AVAssetWriterInput) async throws {
            var spins = 0
            while !input.isReadyForMoreMediaData {
                if writer.status != .writing {
                    throw AndroidTakeImporterError.stampingFailed(
                        writer.error?.localizedDescription ?? "AVAssetWriter stopped unexpectedly."
                    )
                }
                spins += 1
                if spins > 4_000 {
                    throw AndroidTakeImporterError.stampingFailed("Timed out waiting for writer readiness.")
                }
                try await Task.sleep(for: .milliseconds(1))
            }
        }

        // Write tmcd & chapter metadata tracks up front.
        if let tcInput, let tcSample {
            try await waitReady(tcInput)
            guard tcInput.append(tcSample) else {
                throw AndroidTakeImporterError.stampingFailed(writer.error?.localizedDescription ?? "Failed appending tmcd sample.")
            }
            tcInput.markAsFinished()
        }
        if let chapInput {
            for sample in chapSamples {
                try await waitReady(chapInput)
                guard chapInput.append(sample) else {
                    throw AndroidTakeImporterError.stampingFailed(writer.error?.localizedDescription ?? "Failed appending chapter sample.")
                }
            }
            chapInput.markAsFinished()
        }

        // Stream single-file or multi-segment video & audio samples monotonically with zero re-encoding.
        var segmentOffset = CMTime.zero
        var lastVideoPTS = CMTime.invalid
        var lastAudioPTS = CMTime.invalid

        for srcURL in sourceURLs {
            let segAsset = AVURLAsset(url: srcURL)
            let segDuration = try await segAsset.load(.duration)
            let vTracks = try await segAsset.loadTracks(withMediaType: .video)
            let aTracks = try await segAsset.loadTracks(withMediaType: .audio)
            guard let vTrack = vTracks.first else { continue }

            let reader = try AVAssetReader(asset: segAsset)
            let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
            vOut.alwaysCopiesSampleData = false
            guard reader.canAdd(vOut) else {
                throw AndroidTakeImporterError.stampingFailed("Cannot attach reader for \(srcURL.lastPathComponent).")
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
                throw AndroidTakeImporterError.stampingFailed(reader.error?.localizedDescription ?? "startReading failed")
            }

            var nextVideo = vOut.copyNextSampleBuffer()
            var nextAudio = aOut?.copyNextSampleBuffer()
            var segMinPTS = CMTime.invalid
            var segMaxEndPTS = CMTime.zero

            func ptsOf(_ sb: CMSampleBuffer) -> CMTime {
                let p = CMSampleBufferGetPresentationTimeStamp(sb)
                return p.isNumeric ? p : .zero
            }

            if let nv = nextVideo { segMinPTS = ptsOf(nv) }
            if let na = nextAudio {
                let ap = ptsOf(na)
                if !segMinPTS.isValid || CMTimeCompare(ap, segMinPTS) < 0 { segMinPTS = ap }
            }
            if !segMinPTS.isValid { segMinPTS = .zero }

            while nextVideo != nil || nextAudio != nil {
                let pickVideo: Bool
                if let nv = nextVideo, let na = nextAudio {
                    pickVideo = CMTimeCompare(ptsOf(nv), ptsOf(na)) <= 0
                } else {
                    pickVideo = (nextVideo != nil)
                }

                if pickVideo, let sb = nextVideo {
                    nextVideo = vOut.copyNextSampleBuffer()
                    let rawPTS = ptsOf(sb)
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
                        throw AndroidTakeImporterError.stampingFailed(writer.error?.localizedDescription ?? "Video append failed.")
                    }
                } else if let sb = nextAudio, let aIn = audioInput {
                    nextAudio = aOut?.copyNextSampleBuffer()
                    let rawPTS = ptsOf(sb)
                    let relPTS = CMTimeMaximum(.zero, CMTimeSubtract(rawPTS, segMinPTS))
                    var targetPTS = CMTimeAdd(segmentOffset, relPTS)
                    if lastAudioPTS.isValid && CMTimeCompare(targetPTS, lastAudioPTS) <= 0 {
                        targetPTS = CMTimeAdd(lastAudioPTS, CMTime(value: 1, timescale: max(48_000, targetPTS.timescale)))
                    }
                    lastAudioPTS = targetPTS
                    let retimed = try retimeSampleBuffer(sb, newPTS: targetPTS)
                    try await waitReady(aIn)
                    guard aIn.append(retimed) else {
                        throw AndroidTakeImporterError.stampingFailed(writer.error?.localizedDescription ?? "Audio append failed.")
                    }
                } else {
                    break
                }
            }

            if reader.status == .failed {
                writer.cancelWriting()
                throw AndroidTakeImporterError.stampingFailed(reader.error?.localizedDescription ?? "Reader failed.")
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
            throw AndroidTakeImporterError.stampingFailed(
                writer.error?.localizedDescription ?? "Writer finished with status \(writer.status.rawValue)."
            )
        }
    }

    private static func makeTimecodeSample(
        startTC: SMPTETimecode,
        frameRate: LTCFrameRate,
        duration: CMTime
    ) throws -> (CMTimeCodeFormatDescription, CMSampleBuffer) {
        let frameDur = CMTime(
            value: frameRate.frameDuration.numerator,
            timescale: CMTimeScale(frameRate.frameDuration.denominator)
        )
        let flags: UInt32 = (frameRate.isDropFrame ? kCMTimeCodeFlag_DropFrame : 0) | kCMTimeCodeFlag_24HourMax
        var desc: CMTimeCodeFormatDescription?
        let descStatus = CMTimeCodeFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32,
            frameDuration: frameDur,
            frameQuanta: UInt32(frameRate.nominalFramesPerSecond),
            flags: flags,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        guard descStatus == noErr, let desc else {
            throw AndroidTakeImporterError.stampingFailed("CMTimeCodeFormatDescriptionCreate failed (\(descStatus)).")
        }

        let frameNumber = Int32(startTC.frameIndex(for: frameRate))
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
            throw AndroidTakeImporterError.stampingFailed("tmcd CMBlockBuffer failed (\(bStatus)).")
        }
        let copyStatus = withUnsafeBytes(of: &bigEndian) { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: 4)
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            throw AndroidTakeImporterError.stampingFailed("tmcd copy failed (\(copyStatus)).")
        }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var size = 4
        var sb: CMSampleBuffer?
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
            sampleSizeArray: &size,
            sampleBufferOut: &sb
        )
        guard sbStatus == noErr, let sb else {
            throw AndroidTakeImporterError.stampingFailed("tmcd CMSampleBufferCreate failed (\(sbStatus)).")
        }
        return (desc, sb)
    }

    private static func makeChapterSamples(
        chapters: [AndroidEditorialChapter],
        totalDuration: CMTime
    ) throws -> [CMSampleBuffer] {
        let fontName = Array("Helvetica".utf8)
        let ftabSize = UInt32(8 + 2 + 2 + 1 + fontName.count)
        let totalSize = UInt32(46 + Int(ftabSize))
        var tx3g: [UInt8] = [
            UInt8((totalSize >> 24) & 0xFF), UInt8((totalSize >> 16) & 0xFF), UInt8((totalSize >> 8) & 0xFF), UInt8(totalSize & 0xFF),
            0x74, 0x78, 0x33, 0x67,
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
            0x66, 0x74, 0x61, 0x62,
            0x00, 0x01,
            0x00, 0x01,
            UInt8(fontName.count),
        ]
        tx3g.append(contentsOf: fontName)

        var desc: CMFormatDescription?
        let descStatus = tx3g.withUnsafeBytes { raw in
            CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData(
                allocator: kCFAllocatorDefault,
                bigEndianTextDescriptionData: raw.baseAddress!,
                size: tx3g.count,
                flavor: nil,
                mediaType: kCMMediaType_Text,
                formatDescriptionOut: &desc
            )
        }
        guard descStatus == noErr, let desc else {
            throw AndroidTakeImporterError.stampingFailed("tx3g description creation failed (\(descStatus)).")
        }

        let timescale: CMTimeScale = 600
        let endTime = CMTimeConvertScale(totalDuration, timescale: timescale, method: .default)
        var samples: [CMSampleBuffer] = []

        for idx in chapters.indices {
            let chapter = chapters[idx]
            let pts = CMTime(seconds: chapter.startSeconds, preferredTimescale: timescale)
            let nextPTS = (idx + 1 < chapters.count)
                ? CMTime(seconds: chapters[idx + 1].startSeconds, preferredTimescale: timescale)
                : endTime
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
                throw AndroidTakeImporterError.stampingFailed("Chapter block buffer failed (\(bStatus)).")
            }
            let copyStatus = payload.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: payload.count)
            }
            guard copyStatus == kCMBlockBufferNoErr else {
                throw AndroidTakeImporterError.stampingFailed("Chapter copy failed (\(copyStatus)).")
            }
            var timing = CMSampleTimingInfo(duration: dur, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
            var size = payload.count
            var sb: CMSampleBuffer?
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
                sampleSizeArray: &size,
                sampleBufferOut: &sb
            )
            guard sbStatus == noErr, let sb else {
                throw AndroidTakeImporterError.stampingFailed("Chapter sample creation failed (\(sbStatus)).")
            }
            samples.append(sb)
        }
        return samples
    }

    private static func buildQuickTimeMetadata(for manifest: AndroidTakeManifest) -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []

        func addQT(_ key: String, _ value: String?) {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = key as NSString
            item.value = trimmed as NSString
            items.append(item)
        }

        let showTitle = manifest.takeIdentity?.showTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAlias = manifest.takeIdentity?.cameraAlias ?? manifest.takeIdentity?.deviceLabel ?? "Android"
        let safeAlias = (UUID(uuidString: rawAlias) == nil) ? rawAlias : "Android"
        let role = manifest.takeIdentity?.cameraRole?.trimmingCharacters(in: .whitespacesAndNewlines)
        let angle = (role?.isEmpty == false) ? "\(role!) — \(safeAlias)" : safeAlias
        let showSlug = (showTitle ?? "AndroidTake")
            .unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" }
        let cleanShow = String(showSlug)
            .split(separator: "_", omittingEmptySubsequences: true)
            .joined(separator: "_")
            .prefix(24)
        let reel = cleanShow.isEmpty ? safeAlias : "\(cleanShow)_\(safeAlias)"

        addQT("com.apple.quicktime.make", "Android")
        addQT("com.apple.quicktime.model", manifest.takeIdentity?.deviceLabel ?? "Android Camera Node")
        addQT("com.apple.quicktime.software", "StageCam Android Companion")
        if let showTitle, !showTitle.isEmpty {
            addQT("com.apple.quicktime.title", showTitle)
        }
        addQT("com.apple.proapps.studio.reel", reel)
        addQT("com.apple.proapps.studio.scene", manifest.takeIdentity?.scene)
        if let takeNum = manifest.takeIdentity?.takeNumber {
            addQT("com.apple.proapps.studio.shot", String(format: "T%03d", takeNum))
        }
        addQT("com.apple.proapps.studio.angle", angle)
        addQT("com.apple.proapps.mio.cameraName", safeAlias)
        addQT("com.apple.quicktime.camera.identifier", safeAlias)
        return items
    }

    private static func retimeSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        newPTS: CMTime
    ) throws -> CMSampleBuffer {
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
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
            throw AndroidTakeImporterError.stampingFailed("CMSampleBufferCreateCopyWithNewTiming failed (\(status)).")
        }
        return copy
    }

    private static func validateSafeRelativeFileName(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("."),
              !trimmed.contains(".."),
              !trimmed.contains("/"),
              !trimmed.contains("\\")
        else {
            throw AndroidTakeImporterError.unsafeFileName(name)
        }
    }

    private static func wallClockTimecode(
        for date: Date,
        rate: LTCFrameRate,
        timeZone: TimeZone
    ) -> SMPTETimecode {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let h = comps.hour ?? 0
        let m = comps.minute ?? 0
        let s = comps.second ?? 0
        let fracSec = Double(comps.nanosecond ?? 0) / 1_000_000_000.0
        let secondsSinceMidnight = Double(h * 3600 + m * 60 + s) + fracSec
        let frameIndex = Int((secondsSinceMidnight * rate.exactFramesPerSecond).rounded())
        return SMPTETimecode.fromFrameIndex(frameIndex, frameRate: rate)
    }
}
