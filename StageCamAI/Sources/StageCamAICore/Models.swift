import Foundation

/// Errors thrown by the local macOS AI editor pipeline, guardrails, or FCPXML exporter.
public enum EditorError: LocalizedError, Equatable, Sendable {
    case noAngles
    case duplicateAngleID(String)
    case duplicateCueID(UUID)
    case nonLocalMediaURL(String)
    case missingMediaFile(String)
    case missingVideoTrack(String)
    case videoDecodeFailed(String)
    case outputOverwritesInput(String)
    case invalidGuardrailConfig(String)
    case invalidTimelineDuration(Double)
    case invalidTakeManifest(String)
    case missingAudioTrack(String)
    case audioDecodeFailed(String)
    case unsupportedFrameRate(String)
    case invalidFCPXML(String)
    case invalidCLIArgument(String)

    public var errorDescription: String? {
        switch self {
        case .noAngles:
            "At least one camera angle is required."
        case .duplicateAngleID(let id):
            "Duplicate camera angle identifier: '\(id)'."
        case .duplicateCueID(let id):
            "Duplicate live cue marker identifier: '\(id.uuidString)'."
        case .nonLocalMediaURL(let value):
            "Offline policy violation: path must reside on a local volume with a file:// URL, got '\(value)'."
        case .missingMediaFile(let path):
            "Local media file does not exist: '\(path)'."
        case .missingVideoTrack(let path):
            "No video track found in local media file: '\(path)'."
        case .videoDecodeFailed(let path):
            "Could not decode any video frames from local media file: '\(path)'."
        case .outputOverwritesInput(let path):
            "Refusing to overwrite input file with FCPXML output: '\(path)'."
        case .invalidGuardrailConfig(let detail):
            "Invalid editorial guardrail configuration: \(detail)"
        case .invalidTimelineDuration(let seconds):
            "Timeline duration must be a positive finite number of seconds (got \(seconds))."
        case .invalidTakeManifest(let detail):
            "Failed to parse StageCam show-take.json manifest: \(detail)"
        case .missingAudioTrack(let path):
            "No audio track found in local media file: '\(path)'."
        case .audioDecodeFailed(let detail):
            "Local audio decode failed: \(detail)"
        case .unsupportedFrameRate(let value):
            "Unsupported frame rate '\(value)'. Supported rates: 23.976, 24, 25, 29.97, 30, 50, 59.94, 60."
        case .invalidFCPXML(let detail):
            "Generated FCPXML failed XMLDocument validation: \(detail)"
        case .invalidCLIArgument(let detail):
            detail
        }
    }
}

/// Validates that URLs are local `file://` URLs residing on a local (non-network-mounted) volume.
public enum LocalStoragePolicy {
    /// Checks whether a URL uses the `file` scheme and resides on a confirmed local volume
    /// (failing closed when volume locality is false or cannot be determined).
    public static func validateLocalURL(
        _ url: URL,
        volumeLocalityProbe: @Sendable (URL) -> Bool? = defaultVolumeIsLocal
    ) throws {
        guard url.isFileURL else {
            throw EditorError.nonLocalMediaURL(url.absoluteString)
        }
        let probeURL = nearestExistingAncestor(for: url.standardizedFileURL).resolvingSymlinksInPath()
        guard volumeLocalityProbe(probeURL) == true else {
            throw EditorError.nonLocalMediaURL(url.path)
        }
    }

    /// Default macOS volume locality probe using `URLResourceKey.volumeIsLocalKey`.
    public static func defaultVolumeIsLocal(_ url: URL) -> Bool? {
        try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal
    }

    private static func nearestExistingAncestor(for url: URL) -> URL {
        var current = url
        let fm = FileManager.default
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            current = parent
        }
        return current
    }
}

/// Supported frame rates expressed with exact rational FCPXML frame durations.
public enum RationalFrameRate: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case fps23_976 = "23.976"
    case fps24 = "24"
    case fps25 = "25"
    case fps29_97 = "29.97"
    case fps30 = "30"
    case fps50 = "50"
    case fps59_94 = "59.94"
    case fps60 = "60"

    /// Exact numerator of one frame duration in seconds (`frameDurationNumerator / timescale`).
    public var frameDurationNumerator: Int {
        switch self {
        case .fps23_976, .fps29_97, .fps59_94: 1001
        case .fps24, .fps25, .fps30, .fps50, .fps60: 1
        }
    }

    /// Exact denominator (timescale) of one frame duration in seconds.
    public var timescale: Int {
        switch self {
        case .fps23_976: 24_000
        case .fps24: 24
        case .fps25: 25
        case .fps29_97: 30_000
        case .fps30: 30
        case .fps50: 50
        case .fps59_94: 60_000
        case .fps60: 60
        }
    }

    /// Exact frames per second as a `Double`.
    public var framesPerSecond: Double {
        Double(timescale) / Double(frameDurationNumerator)
    }

    /// Exact duration of a single frame in seconds.
    public var frameDurationSeconds: Double {
        Double(frameDurationNumerator) / Double(timescale)
    }

    /// FCPXML `frameDuration` attribute string (e.g., `1/30s`, `1/50s`, or `1001/30000s`).
    public var fcpxmlFrameDuration: String {
        "\(frameDurationNumerator)/\(timescale)s"
    }

    /// FCPXML `tcFormat` attribute (`DF` for 29.97 / 59.94, `NDF` otherwise).
    public var fcpxmlTimecodeFormat: String {
        switch self {
        case .fps29_97, .fps59_94: "DF"
        default: "NDF"
        }
    }

    /// FCPXML standard format preset name for common HD/4K dimensions.
    public func fcpxmlFormatName(width: Int, height: Int) -> String {
        let rateSuffix: String = switch self {
        case .fps23_976: "2398"
        case .fps24: "24"
        case .fps25: "25"
        case .fps29_97: "2997"
        case .fps30: "30"
        case .fps50: "50"
        case .fps59_94: "5994"
        case .fps60: "60"
        }
        if width == 1920 && height == 1080 {
            return "FFVideoFormat1080p\(rateSuffix)"
        }
        if width == 3840 && height == 2160 {
            return "FFVideoFormat3840x2160p\(rateSuffix)"
        }
        return "FFVideoFormatRateUndefined"
    }

    /// Converts seconds to the nearest frame index (>= 0).
    public func frameIndex(forSeconds seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int((seconds * framesPerSecond).rounded())
    }

    /// Converts seconds to the ceiling frame count (>= 1 when seconds > 0) so floors never round under.
    public func ceilingFrames(forSeconds seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let raw = seconds * framesPerSecond
        let nearest = raw.rounded()
        if abs(raw - nearest) < 1e-9 {
            return Int(nearest)
        }
        return Int(ceil(raw))
    }

    /// Exact seconds corresponding to `frames`.
    public func seconds(forFrames frames: Int) -> Double {
        Double(frames) * frameDurationSeconds
    }

    /// Formats a frame count as an exact FCPXML rational time string (e.g., `0s` or `75/30s`).
    public func formatRationalTime(frames: Int) -> String {
        let clamped = max(0, frames)
        if clamped == 0 {
            return "0s"
        }
        return "\(clamped * frameDurationNumerator)/\(timescale)s"
    }

    /// Parses a supported frame-rate string or numeric value within tight tolerance; throws on unsupported rates.
    public static func parseStrict(_ raw: String) throws -> RationalFrameRate {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = RationalFrameRate(rawValue: trimmed) {
            return exact
        }
        if let numeric = Double(trimmed), let matched = exact(for: numeric) {
            return matched
        }
        throw EditorError.unsupportedFrameRate(trimmed)
    }

    /// Matches a numeric frame rate to a supported rational rate within `tolerance` fps, returning `nil` if unsupported.
    public static func exact(for fps: Double, tolerance: Double = 0.05) -> RationalFrameRate? {
        guard fps.isFinite, fps > 0 else { return nil }
        guard let candidate = Self.allCases.min(by: {
            abs($0.framesPerSecond - fps) < abs($1.framesPerSecond - fps)
        }) else {
            return nil
        }
        return abs(candidate.framesPerSecond - fps) <= tolerance ? candidate : nil
    }

    /// Maps an arbitrary numeric frame rate to the closest supported rational rate (for non-strict fallback metadata).
    public static func nearest(to fps: Double) -> RationalFrameRate {
        guard fps.isFinite, fps > 0 else { return .fps30 }
        return Self.allCases.min {
            abs($0.framesPerSecond - fps) < abs($1.framesPerSecond - fps)
        } ?? .fps30
    }
}

/// Editorial role of a camera angle in a multicam live shoot.
public enum AngleRole: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case wideSafety = "wide"
    case closeUp = "closeup"
    case medium = "medium"
    case instrument = "instrument"
    case handheld = "handheld"
    case stageLeft = "stage-left"
    case stageRight = "stage-right"
    case custom = "custom"

    /// Infers a normalized editorial role and safety-angle flag from free-form StageCam role or nickname text.
    public static func infer(from text: String) -> (role: AngleRole, isWideSafety: Bool) {
        let normalized = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")

        if normalized.contains("wide") || normalized.contains("safety") || normalized.contains("master") || normalized.contains("full stage") {
            return (.wideSafety, true)
        }
        if normalized.contains("close") || normalized.contains("tight") || normalized.contains("solo") || normalized.contains("face") {
            return (.closeUp, false)
        }
        if normalized.contains("piano") || normalized.contains("instrument") || normalized.contains("keys") || normalized.contains("violin") || normalized.contains("guitar") {
            return (.instrument, false)
        }
        if normalized.contains("handheld") || normalized.contains("roam") || normalized.contains("mobile") {
            return (.handheld, false)
        }
        if normalized.contains("stage left") || normalized.contains("left") {
            return (.stageLeft, false)
        }
        if normalized.contains("stage right") || normalized.contains("right") {
            return (.stageRight, false)
        }
        if normalized.contains("medium") || normalized.contains("mid") {
            return (.medium, false)
        }
        return (.custom, false)
    }
}

/// Dedicated external master audio track (e.g., DJI Mic 3 internal float recording or Zoom recorder WAV).
public struct MasterAudioInput: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var displayName: String
    public var mediaURL: URL
    public var timeOffsetSeconds: Double
    public var durationSeconds: Double?
    public var audioChannels: Int
    public var audioSampleRate: Int

    public init(
        id: String = "master-audio",
        displayName: String = "Master Audio",
        mediaURL: URL,
        timeOffsetSeconds: Double = 0,
        durationSeconds: Double? = nil,
        audioChannels: Int = 2,
        audioSampleRate: Int = 48_000
    ) {
        self.id = id
        self.displayName = displayName
        self.mediaURL = mediaURL
        self.timeOffsetSeconds = timeOffsetSeconds.isFinite ? timeOffsetSeconds : 0
        self.durationSeconds = durationSeconds.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.audioChannels = max(1, audioChannels)
        self.audioSampleRate = max(8_000, audioSampleRate)
    }

    public func validateLocalURL(
        volumeLocalityProbe: @Sendable (URL) -> Bool? = LocalStoragePolicy.defaultVolumeIsLocal
    ) throws {
        try LocalStoragePolicy.validateLocalURL(mediaURL, volumeLocalityProbe: volumeLocalityProbe)
    }
}

/// A synchronized camera angle supplied to the local AI editor.
public struct AngleInput: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var displayName: String
    public var role: AngleRole
    public var isWideSafety: Bool
    public var isProgramAudio: Bool
    public var mediaURL: URL
    public var timeOffsetSeconds: Double
    public var durationSeconds: Double?
    public var width: Int
    public var height: Int
    public var frameRate: Double
    public var hasAudio: Bool
    public var audioChannels: Int
    public var audioSampleRate: Int

    public init(
        id: String,
        displayName: String,
        role: AngleRole,
        isWideSafety: Bool? = nil,
        isProgramAudio: Bool = false,
        mediaURL: URL,
        timeOffsetSeconds: Double = 0,
        durationSeconds: Double? = nil,
        width: Int = 1920,
        height: Int = 1080,
        frameRate: Double = 30.0,
        hasAudio: Bool = true,
        audioChannels: Int = 2,
        audioSampleRate: Int = 48_000
    ) {
        self.id = id
        self.displayName = displayName
        self.role = role
        self.isWideSafety = isWideSafety ?? (role == .wideSafety)
        self.isProgramAudio = isProgramAudio
        self.mediaURL = mediaURL
        self.timeOffsetSeconds = timeOffsetSeconds.isFinite ? timeOffsetSeconds : 0
        self.durationSeconds = durationSeconds.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.width = max(16, width)
        self.height = max(16, height)
        self.frameRate = (frameRate.isFinite && frameRate > 0) ? frameRate : 30.0
        self.hasAudio = hasAudio
        self.audioChannels = max(1, audioChannels)
        self.audioSampleRate = max(8_000, audioSampleRate)
    }

    /// Converts a multicam timeline timestamp into this angle's source-clip timestamp.
    public func sourceTime(forTimelineTime timelineSeconds: Double) -> Double {
        timelineSeconds - timeOffsetSeconds
    }

    /// Converts a source-clip timestamp into multicam timeline time.
    public func timelineTime(forSourceTime sourceSeconds: Double) -> Double {
        sourceSeconds + timeOffsetSeconds
    }

    /// Verifies that `mediaURL` is a local `file://` URL on a local volume (never remote HTTP/HTTPS or SMB).
    public func validateLocalURL(
        volumeLocalityProbe: @Sendable (URL) -> Bool? = LocalStoragePolicy.defaultVolumeIsLocal
    ) throws {
        try LocalStoragePolicy.validateLocalURL(mediaURL, volumeLocalityProbe: volumeLocalityProbe)
    }
}

/// Live cue marker imported from StageCam's `show-take.json` sidecar (`ShowCueMarker` schema).
public struct TakeCueMarker: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var timestampUTC: Date?
    public var elapsedSeconds: Double
    public var label: String
    public var note: String?
    /// Optional cue category (`mark`, `highlight`, `sloMo`, `segment`, `badTake`; `nil` in legacy sidecars).
    public var cueType: String?
    /// Optional ranged clip start offset in seconds from take start (`>= 0`).
    public var rangeStartOffsetSeconds: Double?
    /// Optional ranged clip end offset in seconds from take start (`>= rangeStartOffsetSeconds`).
    public var rangeEndOffsetSeconds: Double?

    public init(
        id: UUID = UUID(),
        timestampUTC: Date? = nil,
        elapsedSeconds: Double,
        label: String,
        note: String? = nil,
        cueType: String? = nil,
        rangeStartOffsetSeconds: Double? = nil,
        rangeEndOffsetSeconds: Double? = nil
    ) {
        self.id = id
        self.timestampUTC = timestampUTC
        self.elapsedSeconds = (elapsedSeconds.isFinite && elapsedSeconds >= 0) ? elapsedSeconds : 0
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

    /// True when this cue is a Mistake / Bad Take review marker (`cueType == "badTake"`),
    /// which must be preserved as a review marker without triggering automatic camera switches.
    public var isBadTake: Bool {
        normalizedCueType == "badtake"
    }

    /// True when this cue is a Song / Segment chapter marker (`cueType == "segment"`).
    public var isSegment: Bool {
        normalizedCueType == "segment"
    }

    /// FCPXML `<keyword value="..."/>` label for ranged cues (`Highlight`, `Slo-Mo`, etc.).
    public var fcpxmlKeywordValue: String {
        switch normalizedCueType {
        case "highlight": "Highlight"
        case "slomo": "Slo-Mo"
        case "segment": "Segment"
        case "badtake": "Bad Take"
        default: "Cue"
        }
    }

    private var normalizedCueType: String? {
        cueType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// Per-camera record decoded from StageCam's `show-take.json` sidecar (`TakeCameraRecord` schema).
public struct TakeCameraMetadata: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID { cameraID }
    public var cameraID: UUID
    public var nickname: String
    public var role: String
    public var modelName: String
    public var firmwareVersion: String?
    public var frameRate: Double?
    public var timecodeAtStart: String?
    public var timecodeAtStop: String?
    public var cameraAlias: String?

    public init(
        cameraID: UUID = UUID(),
        nickname: String,
        role: String,
        modelName: String,
        firmwareVersion: String? = nil,
        frameRate: Double? = nil,
        timecodeAtStart: String? = nil,
        timecodeAtStop: String? = nil,
        cameraAlias: String? = nil
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.role = role
        self.modelName = modelName
        self.firmwareVersion = firmwareVersion
        self.frameRate = frameRate
        self.timecodeAtStart = timecodeAtStart
        self.timecodeAtStop = timecodeAtStop
        let trimmedAlias = cameraAlias?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cameraAlias = (trimmedAlias?.isEmpty == false) ? trimmedAlias : nil
    }

    public var angleDisplayName: String {
        let trimmedRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedRole.isEmpty ? nickname : "\(trimmedRole) — \(nickname)"
    }
}

/// Decodable mirror of StageCamKit's `show-take.json` sidecar manifest.
/// Intentionally omits GPS location fields so location data can never leak into AI editor exports.
public struct TakeSidecarManifest: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var id: UUID
    public var showTitle: String
    public var startedAtUTC: Date
    public var stoppedAtUTC: Date?
    public var cameras: [TakeCameraMetadata]
    public var markers: [TakeCueMarker]
    public var frameRateAuditStatus: String?
    public var showID: UUID?
    public var takeNumber: Int?
    public var scene: String?

    public init(
        schemaVersion: Int = 1,
        id: UUID = UUID(),
        showTitle: String,
        startedAtUTC: Date,
        stoppedAtUTC: Date? = nil,
        cameras: [TakeCameraMetadata] = [],
        markers: [TakeCueMarker] = [],
        frameRateAuditStatus: String? = nil,
        showID: UUID? = nil,
        takeNumber: Int? = nil,
        scene: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.showTitle = showTitle
        self.startedAtUTC = startedAtUTC
        self.stoppedAtUTC = stoppedAtUTC
        self.cameras = cameras
        self.markers = markers
        self.frameRateAuditStatus = frameRateAuditStatus
        self.showID = showID
        self.takeNumber = takeNumber
        let trimmedScene = scene?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.scene = (trimmedScene?.isEmpty == false) ? trimmedScene : nil
    }

    public var displayTitle: String {
        let trimmed = showTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled Show" : trimmed
    }

    public var durationSeconds: Double? {
        guard let stoppedAtUTC else { return nil }
        return max(0, stoppedAtUTC.timeIntervalSince(startedAtUTC))
    }

    /// Loads and decodes a `show-take.json` file from a local `file://` URL on a local volume.
    public static func load(
        from url: URL,
        volumeLocalityProbe: @Sendable (URL) -> Bool? = LocalStoragePolicy.defaultVolumeIsLocal
    ) throws -> TakeSidecarManifest {
        try LocalStoragePolicy.validateLocalURL(url, volumeLocalityProbe: volumeLocalityProbe)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw EditorError.invalidTakeManifest("Could not read '\(url.path)': \(error.localizedDescription)")
        }
        return try decode(from: data)
    }

    private static let isoFractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoWholeSecondStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    /// Decodes `show-take.json` data with StageCam's fractional/standard ISO-8601 UTC date strategy
    /// and rejects duplicate live cue marker IDs.
    public static func decode(from data: Data) throws -> TakeSidecarManifest {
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
        let manifest: TakeSidecarManifest
        do {
            manifest = try decoder.decode(TakeSidecarManifest.self, from: data)
        } catch {
            throw EditorError.invalidTakeManifest(error.localizedDescription)
        }
        var seenCueIDs = Set<UUID>()
        for marker in manifest.markers {
            guard seenCueIDs.insert(marker.id).inserted else {
                throw EditorError.duplicateCueID(marker.id)
            }
        }
        return manifest
    }
}

/// Visual quality metrics computed locally for one angle at a single source-clip timestamp.
public struct FrameSample: Codable, Equatable, Sendable {
    public var timestampSeconds: Double
    public var faceCount: Int
    public var primaryFaceCoverage: Double
    public var framingScore: Double
    public var sharpness: Double
    public var motionMagnitude: Double
    public var occlusionScore: Double
    public var confidence: Double

    public init(
        timestampSeconds: Double,
        faceCount: Int,
        primaryFaceCoverage: Double = 0,
        framingScore: Double,
        sharpness: Double,
        motionMagnitude: Double = 0,
        occlusionScore: Double = 0,
        confidence: Double = 1.0
    ) {
        self.timestampSeconds = max(0, timestampSeconds.isFinite ? timestampSeconds : 0)
        self.faceCount = max(0, faceCount)
        self.primaryFaceCoverage = Self.clampUnit(primaryFaceCoverage)
        self.framingScore = Self.clampUnit(framingScore)
        self.sharpness = Self.clampUnit(sharpness)
        self.motionMagnitude = Self.clampUnit(motionMagnitude)
        self.occlusionScore = Self.clampUnit(occlusionScore)
        self.confidence = Self.clampUnit(confidence)
    }

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(1.0, max(0.0, value))
    }
}

/// Time-series of local visual analysis samples for a single camera angle in source-clip time `[0, durationSeconds)`.
public struct AngleAnalysisTimeline: Codable, Equatable, Sendable {
    public var angleID: String
    public var durationSeconds: Double
    public var samples: [FrameSample]

    public init(angleID: String, durationSeconds: Double, samples: [FrameSample]) {
        self.angleID = angleID
        self.durationSeconds = max(0, durationSeconds.isFinite ? durationSeconds : 0)
        self.samples = samples.sorted { $0.timestampSeconds < $1.timestampSeconds }
    }

    /// Returns the most recent sample at or before `sourceTimestampSeconds` ONLY when `sourceTimestampSeconds`
    /// lies within this clip's actual coverage `[0, durationSeconds)`. Returns `nil` outside clip bounds.
    public func sample(at sourceTimestampSeconds: Double) -> FrameSample? {
        guard !samples.isEmpty,
              durationSeconds > 0,
              sourceTimestampSeconds >= -1e-6,
              sourceTimestampSeconds < durationSeconds - 1e-6
        else {
            return nil
        }
        var low = 0
        var high = samples.count - 1
        var bestIndex = 0
        while low <= high {
            let mid = low + (high - low) / 2
            if samples[mid].timestampSeconds <= sourceTimestampSeconds + 1e-6 {
                bestIndex = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return samples[bestIndex]
    }
}

/// Editorial audio transition cues detected locally via AVFoundation DSP and SoundAnalysis.
public enum AudioTransitionKind: String, Codable, Equatable, Hashable, Sendable {
    case beat
    case phraseBoundary = "phrase-boundary"
    case applause
    case speechTransition = "speech-transition"

    public var displayLabel: String {
        switch self {
        case .beat: "beat onset"
        case .phraseBoundary: "phrase boundary"
        case .applause: "applause"
        case .speechTransition: "speech transition"
        }
    }
}

/// Local audio activity features computed for one analysis window.
public struct AudioWindowSample: Codable, Equatable, Sendable {
    public var timestampSeconds: Double
    public var rmsDB: Double
    public var onsetStrength: Double
    public var speechActivity: Double
    public var applauseConfidence: Double
    public var musicConfidence: Double
    public var silenceConfidence: Double
    public var transitions: [AudioTransitionKind]

    public init(
        timestampSeconds: Double,
        rmsDB: Double = -24.0,
        onsetStrength: Double = 0,
        speechActivity: Double = 0,
        applauseConfidence: Double = 0,
        musicConfidence: Double = 0,
        silenceConfidence: Double = 0,
        transitions: [AudioTransitionKind] = []
    ) {
        self.timestampSeconds = max(0, timestampSeconds.isFinite ? timestampSeconds : 0)
        self.rmsDB = rmsDB.isFinite ? rmsDB : -96.0
        self.onsetStrength = Self.clampUnit(onsetStrength)
        self.speechActivity = Self.clampUnit(speechActivity)
        self.applauseConfidence = Self.clampUnit(applauseConfidence)
        self.musicConfidence = Self.clampUnit(musicConfidence)
        self.silenceConfidence = Self.clampUnit(silenceConfidence)
        self.transitions = transitions
    }

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(1.0, max(0.0, value))
    }
}

/// Time-series of local audio analysis samples for the program audio track.
public struct AudioAnalysisTimeline: Codable, Equatable, Sendable {
    public var durationSeconds: Double
    public var samples: [AudioWindowSample]

    public init(durationSeconds: Double, samples: [AudioWindowSample]) {
        self.durationSeconds = max(0, durationSeconds.isFinite ? durationSeconds : 0)
        self.samples = samples.sorted { $0.timestampSeconds < $1.timestampSeconds }
    }

    /// Returns the audio sample closest to `timestampSeconds` within `toleranceSeconds` using O(log N) binary search.
    public func sample(near timestampSeconds: Double, toleranceSeconds: Double) -> AudioWindowSample? {
        guard !samples.isEmpty else { return nil }
        var low = 0
        var high = samples.count
        while low < high {
            let mid = low + (high - low) / 2
            if samples[mid].timestampSeconds < timestampSeconds {
                low = mid + 1
            } else {
                high = mid
            }
        }

        var best: AudioWindowSample?
        var bestDistance = Double.infinity
        for idx in [low - 1, low] where idx >= 0 && idx < samples.count {
            let dist = abs(samples[idx].timestampSeconds - timestampSeconds)
            if dist < bestDistance {
                bestDistance = dist
                best = samples[idx]
            }
        }
        return bestDistance <= toleranceSeconds ? best : nil
    }
}

/// Specific visual failure that triggered a wide-angle safety fallback.
public enum SafetyFailureReason: String, Codable, Equatable, Hashable, Sendable {
    case lostSubjectFraming = "lost-subject-framing"
    case blur
    case occluded
    case lowConfidence = "low-confidence"
    case excessiveMotion = "excessive-motion"
    case missingSignal = "missing-signal"

    public var humanDescription: String {
        switch self {
        case .lostSubjectFraming: "subject/face framing lost"
        case .blur: "out-of-focus blur"
        case .occluded: "frame occluded or blocked"
        case .lowConfidence: "analysis confidence dropped"
        case .excessiveMotion: "excessive camera motion"
        case .missingSignal: "angle video signal unavailable"
        }
    }
}

/// Structured editorial reason for each cut in the timeline.
public enum CutReason: Codable, Equatable, Hashable, Sendable {
    case openingShot
    case liveCuePriority(label: String, note: String?)
    case wideSafetyFallback(trigger: SafetyFailureReason)
    case audioLedCut(kind: AudioTransitionKind)
    case editorialRefresh

    public var categoryKey: String {
        switch self {
        case .openingShot: "opening-shot"
        case .liveCuePriority: "live-cue-priority"
        case .wideSafetyFallback: "wide-safety-fallback"
        case .audioLedCut: "audio-led-cut"
        case .editorialRefresh: "editorial-refresh"
        }
    }

    public var summaryText: String {
        switch self {
        case .openingShot:
            return "Opening shot"
        case .liveCuePriority(let label, let note):
            if let note, !note.isEmpty {
                return "Live cue '\(label)' (\(note))"
            }
            return "Live cue '\(label)'"
        case .wideSafetyFallback(let trigger):
            return "Wide safety fallback (\(trigger.humanDescription))"
        case .audioLedCut(let kind):
            return "Audio-led cut (\(kind.displayLabel))"
        case .editorialRefresh:
            return "Editorial shot-length refresh"
        }
    }
}

/// Record of a live cue marker whose cut was suppressed to uphold the minimum shot duration guardrail.
public struct SuppressedCueNote: Codable, Equatable, Sendable {
    public var cueID: UUID
    public var label: String
    public var elapsedSeconds: Double
    public var reason: String

    public init(cueID: UUID, label: String, elapsedSeconds: Double, reason: String) {
        self.cueID = cueID
        self.label = label
        self.elapsedSeconds = elapsedSeconds
        self.reason = reason
    }
}

/// One non-destructive angle segment in the AI-proposed multicam edit decision timeline.
public struct EditDecision: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var angleID: String
    public var angleName: String
    public var startFrame: Int
    public var endFrame: Int
    public var startSeconds: Double
    public var endSeconds: Double
    public var reason: CutReason
    public var rationale: String
    public var confidence: Double

    public var durationFrames: Int { max(0, endFrame - startFrame) }
    public var durationSeconds: Double { max(0, endSeconds - startSeconds) }

    public init(
        id: UUID = UUID(),
        angleID: String,
        angleName: String,
        startFrame: Int,
        endFrame: Int,
        startSeconds: Double,
        endSeconds: Double,
        reason: CutReason,
        rationale: String,
        confidence: Double
    ) {
        self.id = id
        self.angleID = angleID
        self.angleName = angleName
        self.startFrame = max(0, startFrame)
        self.endFrame = max(self.startFrame, endFrame)
        self.startSeconds = max(0, startSeconds)
        self.endSeconds = max(self.startSeconds, endSeconds)
        self.reason = reason
        self.rationale = rationale
        self.confidence = min(1.0, max(0.0, confidence.isFinite ? confidence : 0))
    }
}

/// Summary audit report emitted alongside every edit timeline.
public struct GuardrailReport: Codable, Equatable, Sendable {
    public var offlineOnlyExecution: Bool
    public var configuredMinShotDurationSeconds: Double
    public var shortestShotDurationSeconds: Double
    public var longestShotDurationSeconds: Double
    public var totalShots: Int
    public var audioLedCutCount: Int
    public var wideSafetyFallbackCount: Int
    public var liveCueHonoredCount: Int
    public var liveCueSuppressedCount: Int
    public var editorialRefreshCount: Int
    public var warnings: [String]

    public init(
        offlineOnlyExecution: Bool = true,
        configuredMinShotDurationSeconds: Double,
        shortestShotDurationSeconds: Double,
        longestShotDurationSeconds: Double,
        totalShots: Int,
        audioLedCutCount: Int,
        wideSafetyFallbackCount: Int,
        liveCueHonoredCount: Int,
        liveCueSuppressedCount: Int,
        editorialRefreshCount: Int,
        warnings: [String] = []
    ) {
        self.offlineOnlyExecution = offlineOnlyExecution
        self.configuredMinShotDurationSeconds = configuredMinShotDurationSeconds
        self.shortestShotDurationSeconds = shortestShotDurationSeconds
        self.longestShotDurationSeconds = longestShotDurationSeconds
        self.totalShots = totalShots
        self.audioLedCutCount = audioLedCutCount
        self.wideSafetyFallbackCount = wideSafetyFallbackCount
        self.liveCueHonoredCount = liveCueHonoredCount
        self.liveCueSuppressedCount = liveCueSuppressedCount
        self.editorialRefreshCount = editorialRefreshCount
        self.warnings = warnings
    }
}

/// Complete non-destructive edit decision timeline ready for FCPXML v1.11 export and human review.
public struct EditTimeline: Codable, Equatable, Sendable {
    public var showTitle: String
    public var frameRate: RationalFrameRate
    public var totalFrames: Int
    public var totalDurationSeconds: Double
    public var angles: [AngleInput]
    public var masterAudio: MasterAudioInput?
    public var programAudioAngleID: String?
    public var wideSafetyAngleID: String
    public var decisions: [EditDecision]
    public var cueMarkers: [TakeCueMarker]
    public var suppressedCues: [SuppressedCueNote]
    public var guardrailReport: GuardrailReport

    public init(
        showTitle: String,
        frameRate: RationalFrameRate,
        totalFrames: Int,
        totalDurationSeconds: Double,
        angles: [AngleInput],
        masterAudio: MasterAudioInput? = nil,
        programAudioAngleID: String?,
        wideSafetyAngleID: String,
        decisions: [EditDecision],
        cueMarkers: [TakeCueMarker],
        suppressedCues: [SuppressedCueNote],
        guardrailReport: GuardrailReport
    ) {
        self.showTitle = showTitle
        self.frameRate = frameRate
        self.totalFrames = totalFrames
        self.totalDurationSeconds = totalDurationSeconds
        self.angles = angles
        self.masterAudio = masterAudio
        self.programAudioAngleID = programAudioAngleID
        self.wideSafetyAngleID = wideSafetyAngleID
        self.decisions = decisions
        self.cueMarkers = cueMarkers
        self.suppressedCues = suppressedCues
        self.guardrailReport = guardrailReport
    }
}
