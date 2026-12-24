import Foundation

// MARK: - Profile & Level Enums

/// Selectable preset profiles for video & show metadata.
/// `.custom` is always derived from current field values rather than stored as a separate flag
/// so the displayed profile can never drift out of sync with individual toggles.
public enum VideoMetadataProfile: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case minimal
    case nleMulticam
    case broadcast
    case custom

    public var id: String { rawValue }

    /// Presets selectable by the operator (`.custom` is derived automatically).
    public static let selectablePresets: [VideoMetadataProfile] = [
        .minimal,
        .nleMulticam,
        .broadcast,
    ]

    public var displayName: String {
        switch self {
        case .minimal: "Minimal"
        case .nleMulticam: "NLE Multicam"
        case .broadcast: "Broadcast"
        case .custom: "Custom"
        }
    }

    public var shortDescription: String {
        switch self {
        case .minimal:
            "Essential show title, take number, camera name, creation UTC, and song cues."
        case .nleMulticam:
            "Recommended for Final Cut Pro / Resolve multicam: full identity, roles, sync, cues, and lens/audio context."
        case .broadcast:
            "Maximum editorial & engineering metadata: verified timecode policy, full optics, and ambient audio context."
        case .custom:
            "Tailored combination of metadata fields."
        }
    }
}

/// Timecode handling policy for sidecars and lossless QuickTime tagging.
public enum VideoTimecodePolicy: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    /// Keep existing camera-reported timecode untouched.
    case preserveExisting
    /// Generate/stamp timecode when pre-roll jam or clock verification succeeds.
    case generateWhenVerified

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .preserveExisting: "Preserve Existing"
        case .generateWhenVerified: "Generate When Verified"
        }
    }

    public var detailDescription: String {
        switch self {
        case .preserveExisting: "Retains camera-reported timecode without synthesizing new tracks."
        case .generateWhenVerified: "Allows verified pre-roll timecode generation when supported."
        }
    }
}

/// Depth of camera optics & color metadata captured in sidecars / tagging.
public enum VideoOpticsMetadataLevel: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case off
    case lensAndColor
    case full

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: "Off"
        case .lensAndColor: "Lens & Color"
        case .full: "Full Optics"
        }
    }
}

/// Depth of audio context metadata captured alongside takes.
public enum VideoAudioContextLevel: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case off
    case source
    case sourceAndSPL

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: "Off"
        case .source: "Source Only"
        case .sourceAndSPL: "Source & Uncalibrated Room Level"
        }
    }

    /// Explicit measurement semantics for ambient room level estimates.
    public static let uncalibratedRoomLevelUnit = "dBFS"
    public static let uncalibratedRoomLevelCalibrated = false
}

/// Explicit uncalibrated room-level metadata record guaranteeing ambient iPad Sound Check
/// readings are never misrepresented as calibrated Class-1/Class-2 SPL measurements.
public struct AudioRoomLevelSemantics: Codable, Equatable, Hashable, Sendable {
    public let unit: String
    public let calibrated: Bool

    public static let uncalibratedDBFS = AudioRoomLevelSemantics(
        unit: VideoAudioContextLevel.uncalibratedRoomLevelUnit,
        calibrated: VideoAudioContextLevel.uncalibratedRoomLevelCalibrated
    )

    public init(unit: String = "dBFS", calibrated: Bool = false) {
        self.unit = unit
        self.calibrated = calibrated
    }
}

/// Offload file delivery mode persisted in `VideoMetadataPreferences.output`.
public enum VideoOffloadMode: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    /// Save camera original or `.LRF` proxy byte-for-byte without QuickTime metadata remuxing.
    case original
    /// Losslessly remux into QuickTime `.mov` (`AVAssetExportPresetPassthrough`) with selected metadata.
    case taggedQuickTime

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .original: "Original (Untouched)"
        case .taggedQuickTime: "Tagged QuickTime (.mov)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .original: "Original"
        case .taggedQuickTime: "Tagged .mov"
        }
    }

    public var detailDescription: String {
        switch self {
        case .original:
            "Leaves camera files untouched byte-for-byte (no passthrough remux)."
        case .taggedQuickTime:
            "Losslessly remuxes to QuickTime .mov (zero re-encoding), merging source camera metadata."
        }
    }
}

// MARK: - Grouped Metadata Preference Sections

/// Identity metadata toggles for show, take, and camera angle labeling.
public struct VideoMetadataIdentityPreferences: Codable, Equatable, Hashable, Sendable {
    public var showTitle: Bool
    public var takeNumber: Bool
    public var cameraName: Bool
    public var role: Bool
    public var model: Bool
    public var firmware: Bool
    public var editorTags: Bool

    public static let minimal = VideoMetadataIdentityPreferences(
        showTitle: true,
        takeNumber: true,
        cameraName: true,
        role: false,
        model: false,
        firmware: false,
        editorTags: false
    )

    public static let nleMulticam = VideoMetadataIdentityPreferences(
        showTitle: true,
        takeNumber: true,
        cameraName: true,
        role: true,
        model: true,
        firmware: true,
        editorTags: true
    )

    public static let broadcast = VideoMetadataIdentityPreferences(
        showTitle: true,
        takeNumber: true,
        cameraName: true,
        role: true,
        model: true,
        firmware: true,
        editorTags: true
    )

    public init(
        showTitle: Bool = true,
        takeNumber: Bool = true,
        cameraName: Bool = true,
        role: Bool = true,
        model: Bool = true,
        firmware: Bool = true,
        editorTags: Bool = true
    ) {
        self.showTitle = showTitle
        self.takeNumber = takeNumber
        self.cameraName = cameraName
        self.role = role
        self.model = model
        self.firmware = firmware
        self.editorTags = editorTags
    }

    private enum CodingKeys: String, CodingKey {
        case showTitle, takeNumber, cameraName, role, model, firmware, editorTags
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            showTitle: try c.decodeIfPresent(Bool.self, forKey: .showTitle) ?? true,
            takeNumber: try c.decodeIfPresent(Bool.self, forKey: .takeNumber) ?? true,
            cameraName: try c.decodeIfPresent(Bool.self, forKey: .cameraName) ?? true,
            role: try c.decodeIfPresent(Bool.self, forKey: .role) ?? true,
            model: try c.decodeIfPresent(Bool.self, forKey: .model) ?? true,
            firmware: try c.decodeIfPresent(Bool.self, forKey: .firmware) ?? true,
            editorTags: try c.decodeIfPresent(Bool.self, forKey: .editorTags) ?? true
        )
    }

    public var enabledCount: Int {
        [showTitle, takeNumber, cameraName, role, model, firmware, editorTags].filter { $0 }.count
    }
}

/// Timing, clock, and timecode metadata preferences.
public struct VideoMetadataSyncPreferences: Codable, Equatable, Hashable, Sendable {
    public var creationUTC: Bool
    public var clockEstimate: Bool
    public var timecodePolicy: VideoTimecodePolicy
    public var driftSummary: Bool

    public static let minimal = VideoMetadataSyncPreferences(
        creationUTC: true,
        clockEstimate: false,
        timecodePolicy: .preserveExisting,
        driftSummary: false
    )

    public static let nleMulticam = VideoMetadataSyncPreferences(
        creationUTC: true,
        clockEstimate: true,
        timecodePolicy: .preserveExisting,
        driftSummary: true
    )

    public static let broadcast = VideoMetadataSyncPreferences(
        creationUTC: true,
        clockEstimate: true,
        timecodePolicy: .generateWhenVerified,
        driftSummary: true
    )

    public init(
        creationUTC: Bool = true,
        clockEstimate: Bool = true,
        timecodePolicy: VideoTimecodePolicy = .preserveExisting,
        driftSummary: Bool = true
    ) {
        self.creationUTC = creationUTC
        self.clockEstimate = clockEstimate
        self.timecodePolicy = timecodePolicy
        self.driftSummary = driftSummary
    }

    private enum CodingKeys: String, CodingKey {
        case creationUTC, clockEstimate, timecodePolicy, driftSummary
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawPolicy = try c.decodeIfPresent(String.self, forKey: .timecodePolicy)
        let policy = rawPolicy.flatMap(VideoTimecodePolicy.init(rawValue:)) ?? .preserveExisting
        self.init(
            creationUTC: try c.decodeIfPresent(Bool.self, forKey: .creationUTC) ?? true,
            clockEstimate: try c.decodeIfPresent(Bool.self, forKey: .clockEstimate) ?? true,
            timecodePolicy: policy,
            driftSummary: try c.decodeIfPresent(Bool.self, forKey: .driftSummary) ?? true
        )
    }
}

/// Live cue, chapter, and switcher-cut metadata preferences.
public struct VideoMetadataCuePreferences: Codable, Equatable, Hashable, Sendable {
    public var songs: Bool
    public var highlights: Bool
    public var directorCuts: Bool
    /// Planned QuickTime playback chapter track support (stored in schema; upcoming engine capability).
    public var quickTimeChapters: Bool
    /// Planned live timed-metadata track support (stored in schema; upcoming engine capability).
    public var liveTimedMetadata: Bool

    public static let minimal = VideoMetadataCuePreferences(
        songs: true,
        highlights: false,
        directorCuts: false,
        quickTimeChapters: false,
        liveTimedMetadata: false
    )

    public static let nleMulticam = VideoMetadataCuePreferences(
        songs: true,
        highlights: true,
        directorCuts: true,
        quickTimeChapters: true,
        liveTimedMetadata: false
    )

    public static let broadcast = VideoMetadataCuePreferences(
        songs: true,
        highlights: true,
        directorCuts: true,
        quickTimeChapters: true,
        liveTimedMetadata: true
    )

    public init(
        songs: Bool = true,
        highlights: Bool = true,
        directorCuts: Bool = true,
        quickTimeChapters: Bool = true,
        liveTimedMetadata: Bool = false
    ) {
        self.songs = songs
        self.highlights = highlights
        self.directorCuts = directorCuts
        self.quickTimeChapters = quickTimeChapters
        self.liveTimedMetadata = liveTimedMetadata
    }

    private enum CodingKeys: String, CodingKey {
        case songs, highlights, directorCuts, quickTimeChapters, liveTimedMetadata
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            songs: try c.decodeIfPresent(Bool.self, forKey: .songs) ?? true,
            highlights: try c.decodeIfPresent(Bool.self, forKey: .highlights) ?? true,
            directorCuts: try c.decodeIfPresent(Bool.self, forKey: .directorCuts) ?? true,
            quickTimeChapters: try c.decodeIfPresent(Bool.self, forKey: .quickTimeChapters) ?? true,
            liveTimedMetadata: try c.decodeIfPresent(Bool.self, forKey: .liveTimedMetadata) ?? false
        )
    }

    /// Returns whether a given `ShowCueType` should be included in clip metadata summaries.
    public func includes(cueType: ShowCueType) -> Bool {
        switch cueType {
        case .segment:
            songs
        case .highlight, .sloMo:
            highlights
        case .mark, .badTake:
            songs || highlights
        }
    }
}

/// Camera optics and audio context metadata preferences.
public struct VideoMetadataCameraAudioPreferences: Codable, Equatable, Hashable, Sendable {
    public var optics: VideoOpticsMetadataLevel
    public var audioContext: VideoAudioContextLevel

    public static let minimal = VideoMetadataCameraAudioPreferences(
        optics: .off,
        audioContext: .off
    )

    public static let nleMulticam = VideoMetadataCameraAudioPreferences(
        optics: .lensAndColor,
        audioContext: .source
    )

    public static let broadcast = VideoMetadataCameraAudioPreferences(
        optics: .full,
        audioContext: .sourceAndSPL
    )

    public init(
        optics: VideoOpticsMetadataLevel = .lensAndColor,
        audioContext: VideoAudioContextLevel = .source
    ) {
        self.optics = optics
        self.audioContext = audioContext
    }

    private enum CodingKeys: String, CodingKey {
        case optics, audioContext
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawOptics = try c.decodeIfPresent(String.self, forKey: .optics)
        let rawAudio = try c.decodeIfPresent(String.self, forKey: .audioContext)
        self.init(
            optics: rawOptics.flatMap(VideoOpticsMetadataLevel.init(rawValue:)) ?? .lensAndColor,
            audioContext: rawAudio.flatMap(VideoAudioContextLevel.init(rawValue:)) ?? .source
        )
    }

    /// Explicit semantics for ambient room level readings when `.sourceAndSPL` is selected.
    public var roomLevelSemantics: AudioRoomLevelSemantics? {
        audioContext == .sourceAndSPL ? .uncalibratedDBFS : nil
    }
}

/// Output format & sidecar export toggles.
/// Note: internal `show-take.json` is ALWAYS retained on disk for take recovery even if `exportJSON` is off.
public struct VideoMetadataOutputPreferences: Codable, Equatable, Hashable, Sendable {
    public var offloadMode: VideoOffloadMode
    public var exportJSON: Bool
    public var exportFCPXML: Bool
    public var exportGPX: Bool

    public init(
        offloadMode: VideoOffloadMode = .taggedQuickTime,
        exportJSON: Bool = true,
        exportFCPXML: Bool = true,
        exportGPX: Bool = true
    ) {
        self.offloadMode = offloadMode
        self.exportJSON = exportJSON
        self.exportFCPXML = exportFCPXML
        self.exportGPX = exportGPX
    }

    private enum CodingKeys: String, CodingKey {
        case offloadMode, exportJSON, exportFCPXML, exportGPX
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawMode = try c.decodeIfPresent(String.self, forKey: .offloadMode)
        self.init(
            offloadMode: rawMode.flatMap(VideoOffloadMode.init(rawValue:)) ?? .taggedQuickTime,
            exportJSON: try c.decodeIfPresent(Bool.self, forKey: .exportJSON) ?? true,
            exportFCPXML: try c.decodeIfPresent(Bool.self, forKey: .exportFCPXML) ?? true,
            exportGPX: try c.decodeIfPresent(Bool.self, forKey: .exportGPX) ?? true
        )
    }
}

/// Strictly opt-in sensitive metadata controls.
/// Hard privacy invariants:
/// - Every flag defaults to `false`.
/// - Selecting ANY `VideoMetadataProfile` NEVER modifies any field in this struct.
/// - GPS capture remains anchored to `ControllerPreferences.locationTaggingEnabled` (single source of truth).
/// - `venueName` uses ONLY a local manual or preset label (NEVER Apple reverse geocoding).
/// - Raw hardware identifiers (`BLE UUID`, `phoneNodeID`, MAC, IP, SSID, serial) have NO toggle and are NEVER emitted.
public struct VideoMetadataSensitivePreferences: Codable, Equatable, Hashable, Sendable {
    /// Separate explicit consent gate required to write ISO-6709 GPS coordinates into exported QuickTime videos.
    /// Requires `ControllerPreferences.locationTaggingEnabled == true` AND take policy approval as well.
    public var embedGPSInVideo: Bool
    /// Opt-in flag allowing a local manual/preset venue label to be recorded in takes and tagged videos.
    /// StageCam NEVER calls reverse geocoding services.
    public var venueName: Bool
    /// Local operator-entered or venue-preset label (only emitted when `venueName == true`).
    public var manualVenueLabel: String
    /// Opt-in flag for compass heading metadata (strictly off by default; upcoming capability).
    public var compassHeading: Bool
    /// Opt-in flag for motion/IMU telemetry log (strictly off by default; upcoming capability).
    public var motionLog: Bool

    public init(
        embedGPSInVideo: Bool = false,
        venueName: Bool = false,
        manualVenueLabel: String = "",
        compassHeading: Bool = false,
        motionLog: Bool = false
    ) {
        self.embedGPSInVideo = embedGPSInVideo
        self.venueName = venueName
        self.manualVenueLabel = manualVenueLabel
        self.compassHeading = compassHeading
        self.motionLog = motionLog
        self.normalize()
    }

    public mutating func normalize() {
        manualVenueLabel = String(
            manualVenueLabel
                .trimmingCharacters(in: .newlines)
                .prefix(120)
        )
    }

    /// Returns the trimmed local venue label only when `venueName == true` and non-empty.
    public var activeVenueLabel: String? {
        guard venueName else { return nil }
        let trimmed = manualVenueLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private enum CodingKeys: String, CodingKey {
        case embedGPSInVideo, venueName, manualVenueLabel, compassHeading, motionLog
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            embedGPSInVideo: try c.decodeIfPresent(Bool.self, forKey: .embedGPSInVideo) ?? false,
            venueName: try c.decodeIfPresent(Bool.self, forKey: .venueName) ?? false,
            manualVenueLabel: try c.decodeIfPresent(String.self, forKey: .manualVenueLabel) ?? "",
            compassHeading: try c.decodeIfPresent(Bool.self, forKey: .compassHeading) ?? false,
            motionLog: try c.decodeIfPresent(Bool.self, forKey: .motionLog) ?? false
        )
    }
}

// MARK: - Top-Level VideoMetadataPreferences

/// Complete grouped video & show metadata preferences stored inside `ControllerPreferences`.
public struct VideoMetadataPreferences: Codable, Equatable, Hashable, Sendable {
    public var identity: VideoMetadataIdentityPreferences
    public var sync: VideoMetadataSyncPreferences
    public var cues: VideoMetadataCuePreferences
    public var cameraAudio: VideoMetadataCameraAudioPreferences
    public var output: VideoMetadataOutputPreferences
    public var sensitive: VideoMetadataSensitivePreferences
    /// Optional operator-entered scene/act label stamped into new takes (never affects `resolvedProfile`).
    public var scene: String

    public static let minimal = VideoMetadataPreferences(
        identity: .minimal,
        sync: .minimal,
        cues: .minimal,
        cameraAudio: .minimal
    )

    public static let nleMulticam = VideoMetadataPreferences(
        identity: .nleMulticam,
        sync: .nleMulticam,
        cues: .nleMulticam,
        cameraAudio: .nleMulticam
    )

    public static let broadcast = VideoMetadataPreferences(
        identity: .broadcast,
        sync: .broadcast,
        cues: .broadcast,
        cameraAudio: .broadcast
    )

    public init(
        identity: VideoMetadataIdentityPreferences = .nleMulticam,
        sync: VideoMetadataSyncPreferences = .nleMulticam,
        cues: VideoMetadataCuePreferences = .nleMulticam,
        cameraAudio: VideoMetadataCameraAudioPreferences = .nleMulticam,
        output: VideoMetadataOutputPreferences = VideoMetadataOutputPreferences(),
        sensitive: VideoMetadataSensitivePreferences = VideoMetadataSensitivePreferences(),
        scene: String = ""
    ) {
        self.identity = identity
        self.sync = sync
        self.cues = cues
        self.cameraAudio = cameraAudio
        self.output = output
        self.sensitive = sensitive
        self.scene = scene
        self.normalize()
    }

    public mutating func normalize() {
        sensitive.normalize()
        scene = String(scene.trimmingCharacters(in: .newlines).prefix(80))
    }

    public var trimmedScene: String? {
        let cleaned = scene.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Derived profile computed strictly from current `(identity, sync, cues, cameraAudio)` values.
    /// Output delivery choices, scene labels, and sensitive opt-ins never distort the content profile.
    public var resolvedProfile: VideoMetadataProfile {
        if identity == .minimal && sync == .minimal && cues == .minimal && cameraAudio == .minimal {
            return .minimal
        }
        if identity == .nleMulticam && sync == .nleMulticam && cues == .nleMulticam && cameraAudio == .nleMulticam {
            return .nleMulticam
        }
        if identity == .broadcast && sync == .broadcast && cues == .broadcast && cameraAudio == .broadcast {
            return .broadcast
        }
        return .custom
    }

    /// Applies one of the selectable content profiles (`.minimal`, `.nleMulticam`, `.broadcast`).
    /// Hard privacy guarantee: NEVER modifies `sensitive` opt-ins (`embedGPSInVideo`, `venueName`,
    /// `manualVenueLabel`, `compassHeading`, `motionLog`), `output`, or `scene`.
    public mutating func apply(profile: VideoMetadataProfile) {
        switch profile {
        case .minimal:
            identity = .minimal
            sync = .minimal
            cues = .minimal
            cameraAudio = .minimal
        case .nleMulticam:
            identity = .nleMulticam
            sync = .nleMulticam
            cues = .nleMulticam
            cameraAudio = .nleMulticam
        case .broadcast:
            identity = .broadcast
            sync = .broadcast
            cues = .broadcast
            cameraAudio = .broadcast
        case .custom:
            break
        }
    }

    private enum CodingKeys: String, CodingKey {
        case identity, sync, cues, cameraAudio, output, sensitive, scene
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            identity: try c.decodeIfPresent(VideoMetadataIdentityPreferences.self, forKey: .identity) ?? .nleMulticam,
            sync: try c.decodeIfPresent(VideoMetadataSyncPreferences.self, forKey: .sync) ?? .nleMulticam,
            cues: try c.decodeIfPresent(VideoMetadataCuePreferences.self, forKey: .cues) ?? .nleMulticam,
            cameraAudio: try c.decodeIfPresent(VideoMetadataCameraAudioPreferences.self, forKey: .cameraAudio) ?? .nleMulticam,
            output: try c.decodeIfPresent(VideoMetadataOutputPreferences.self, forKey: .output) ?? VideoMetadataOutputPreferences(),
            sensitive: try c.decodeIfPresent(VideoMetadataSensitivePreferences.self, forKey: .sensitive) ?? VideoMetadataSensitivePreferences(),
            scene: try c.decodeIfPresent(String.self, forKey: .scene) ?? ""
        )
    }
}

// MARK: - Immutable Take Policy Snapshot & Export/Embed Policy Gate

/// Immutable metadata & privacy policy snapshot captured at take start inside `ShowTakeSidecar`.
/// At export or video-embed time, sensitive fields require BOTH this take-start snapshot AND
/// current operator preferences AND explicit video-embed consent (revocation always wins).
public struct TakeMetadataPolicySnapshot: Codable, Equatable, Hashable, Sendable {
    public var profile: VideoMetadataProfile
    public var identity: VideoMetadataIdentityPreferences
    public var sync: VideoMetadataSyncPreferences
    public var cues: VideoMetadataCuePreferences
    public var cameraAudio: VideoMetadataCameraAudioPreferences
    public var output: VideoMetadataOutputPreferences
    public var locationTaggingEnabled: Bool
    public var embedGPSInVideo: Bool
    public var venueName: Bool
    public var manualVenueLabel: String?
    public var compassHeading: Bool
    public var motionLog: Bool
    public var roomLevelSemantics: AudioRoomLevelSemantics?
    public var capturedAtUTC: Date

    public init(
        profile: VideoMetadataProfile,
        identity: VideoMetadataIdentityPreferences,
        sync: VideoMetadataSyncPreferences,
        cues: VideoMetadataCuePreferences,
        cameraAudio: VideoMetadataCameraAudioPreferences,
        output: VideoMetadataOutputPreferences,
        locationTaggingEnabled: Bool,
        embedGPSInVideo: Bool,
        venueName: Bool = false,
        manualVenueLabel: String? = nil,
        compassHeading: Bool = false,
        motionLog: Bool = false,
        roomLevelSemantics: AudioRoomLevelSemantics? = nil,
        capturedAtUTC: Date = Date()
    ) {
        self.profile = profile
        self.identity = identity
        self.sync = sync
        self.cues = cues
        self.cameraAudio = cameraAudio
        self.output = output
        self.locationTaggingEnabled = locationTaggingEnabled
        self.embedGPSInVideo = locationTaggingEnabled ? embedGPSInVideo : false
        self.venueName = venueName
        let trimmedVenue = manualVenueLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.manualVenueLabel = (venueName && trimmedVenue?.isEmpty == false) ? trimmedVenue : nil
        self.compassHeading = compassHeading
        self.motionLog = motionLog
        self.roomLevelSemantics = roomLevelSemantics ?? cameraAudio.roomLevelSemantics
        self.capturedAtUTC = capturedAtUTC
    }

    /// Captures a snapshot from the active `ControllerPreferences` at take start.
    public static func capture(
        from preferences: ControllerPreferences,
        at timestampUTC: Date
    ) -> TakeMetadataPolicySnapshot {
        let vm = preferences.videoMetadata
        return TakeMetadataPolicySnapshot(
            profile: vm.resolvedProfile,
            identity: vm.identity,
            sync: vm.sync,
            cues: vm.cues,
            cameraAudio: vm.cameraAudio,
            output: vm.output,
            locationTaggingEnabled: preferences.locationTaggingEnabled,
            embedGPSInVideo: preferences.locationTaggingEnabled && vm.sensitive.embedGPSInVideo,
            venueName: vm.sensitive.venueName,
            manualVenueLabel: vm.sensitive.activeVenueLabel,
            compassHeading: vm.sensitive.compassHeading,
            motionLog: vm.sensitive.motionLog,
            roomLevelSemantics: vm.cameraAudio.roomLevelSemantics,
            capturedAtUTC: timestampUTC
        )
    }

    /// Re-enforces the GPS privacy invariant on a policy snapshot (e.g. during mid-take revocation).
    public func sanitizedForPrivacy(locationTaggingEnabled enabled: Bool) -> TakeMetadataPolicySnapshot {
        var copy = self
        if !enabled {
            copy.locationTaggingEnabled = false
            copy.embedGPSInVideo = false
        }
        return copy
    }

    /// Reconstructs a `VideoMetadataPreferences` value from this policy snapshot.
    public var asVideoMetadataPreferences: VideoMetadataPreferences {
        VideoMetadataPreferences(
            identity: identity,
            sync: sync,
            cues: cues,
            cameraAudio: cameraAudio,
            output: output,
            sensitive: VideoMetadataSensitivePreferences(
                embedGPSInVideo: locationTaggingEnabled && embedGPSInVideo,
                venueName: venueName,
                manualVenueLabel: manualVenueLabel ?? "",
                compassHeading: compassHeading,
                motionLog: motionLog
            )
        )
    }

    private enum CodingKeys: String, CodingKey {
        case profile, identity, sync, cues, cameraAudio, output
        case locationTaggingEnabled, embedGPSInVideo
        case venueName, manualVenueLabel, compassHeading, motionLog
        case roomLevelSemantics, capturedAtUTC
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawProfile = try c.decodeIfPresent(String.self, forKey: .profile)
        let identity = try c.decodeIfPresent(VideoMetadataIdentityPreferences.self, forKey: .identity) ?? .nleMulticam
        let sync = try c.decodeIfPresent(VideoMetadataSyncPreferences.self, forKey: .sync) ?? .nleMulticam
        let cues = try c.decodeIfPresent(VideoMetadataCuePreferences.self, forKey: .cues) ?? .nleMulticam
        let cameraAudio = try c.decodeIfPresent(VideoMetadataCameraAudioPreferences.self, forKey: .cameraAudio) ?? .nleMulticam
        let output = try c.decodeIfPresent(VideoMetadataOutputPreferences.self, forKey: .output) ?? VideoMetadataOutputPreferences()
        let locEnabled = try c.decodeIfPresent(Bool.self, forKey: .locationTaggingEnabled) ?? false
        let embedGPS = try c.decodeIfPresent(Bool.self, forKey: .embedGPSInVideo) ?? false
        let venueName = try c.decodeIfPresent(Bool.self, forKey: .venueName) ?? false
        let manualVenueLabel = try c.decodeIfPresent(String.self, forKey: .manualVenueLabel)
        let compassHeading = try c.decodeIfPresent(Bool.self, forKey: .compassHeading) ?? false
        let motionLog = try c.decodeIfPresent(Bool.self, forKey: .motionLog) ?? false
        let roomLevelSemantics = try c.decodeIfPresent(AudioRoomLevelSemantics.self, forKey: .roomLevelSemantics)
        let capturedAtUTC = try c.decodeIfPresent(Date.self, forKey: .capturedAtUTC) ?? Date(timeIntervalSince1970: 0)
        let profile = rawProfile.flatMap(VideoMetadataProfile.init(rawValue:)) ?? VideoMetadataPreferences(
            identity: identity, sync: sync, cues: cues, cameraAudio: cameraAudio
        ).resolvedProfile
        self.init(
            profile: profile,
            identity: identity,
            sync: sync,
            cues: cues,
            cameraAudio: cameraAudio,
            output: output,
            locationTaggingEnabled: locEnabled,
            embedGPSInVideo: embedGPS,
            venueName: venueName,
            manualVenueLabel: manualVenueLabel,
            compassHeading: compassHeading,
            motionLog: motionLog,
            roomLevelSemantics: roomLevelSemantics,
            capturedAtUTC: capturedAtUTC
        )
    }
}

/// Evaluates effective export and video-embed permissions by intersecting immutable take policy
/// snapshots with current operator preferences (revocation always wins).
public enum VideoMetadataEffectivePolicy {
    /// Hard privacy rule for embedding GPS coordinates into QuickTime / MP4 video files:
    /// requires `takePolicy AND currentPreference AND explicitVideoEmbedConsent`.
    public static func allowsGPSVideoEmbedding(
        take: ShowTakeSidecar,
        currentLocationTaggingEnabled: Bool,
        currentPreferences: VideoMetadataPreferences
    ) -> Bool {
        guard take.locationTaggingEnabled else { return false }
        guard currentLocationTaggingEnabled else { return false }
        guard currentPreferences.sensitive.embedGPSInVideo else { return false }
        if let policy = take.metadataPolicy {
            guard policy.locationTaggingEnabled && policy.embedGPSInVideo else { return false }
        }
        return true
    }

    /// Hard privacy rule for exporting `track.gpx`:
    /// requires `takePolicy AND currentLocationTaggingEnabled AND output.exportGPX`.
    public static func allowsGPXExport(
        take: ShowTakeSidecar,
        currentLocationTaggingEnabled: Bool,
        currentPreferences: VideoMetadataPreferences
    ) -> Bool {
        guard take.locationTaggingEnabled else { return false }
        guard currentLocationTaggingEnabled else { return false }
        guard currentPreferences.output.exportGPX else { return false }
        if let policy = take.metadataPolicy {
            guard policy.locationTaggingEnabled else { return false }
        }
        return true
    }

    /// Resolves the manual local venue label only when both take policy and current preference opt in.
    /// Never uses reverse geocoding.
    public static func effectiveManualVenueLabel(
        take: ShowTakeSidecar,
        currentPreferences: VideoMetadataPreferences
    ) -> String? {
        guard currentPreferences.sensitive.venueName else { return nil }
        if let policy = take.metadataPolicy {
            guard policy.venueName else { return nil }
            if let snapshotLabel = policy.manualVenueLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
               !snapshotLabel.isEmpty
            {
                return snapshotLabel
            }
        }
        return currentPreferences.sensitive.activeVenueLabel
    }
}

// MARK: - Stable Show-Scoped Camera Alias Generator

/// Generates privacy-safe, deterministic, human-readable show-scoped camera aliases (`CAM-A`, `CAM-B`, ...)
/// so sidecars and NLE exports never need raw hardware identifiers (BLE UUID, phoneNodeID, MAC, IP, SSID, serial).
public enum ShowCameraAliasGenerator {
    /// Formats a 0-based index into cinema-style letters: `0 -> CAM-A`, `25 -> CAM-Z`, `26 -> CAM-AA`.
    public static func alias(forIndex index: Int) -> String {
        var n = max(0, index)
        var letters = ""
        repeat {
            let scalar = UnicodeScalar(65 + (n % 26))!
            letters.insert(Character(scalar), at: letters.startIndex)
            n = (n / 26) - 1
        } while n >= 0
        return "CAM-\(letters)"
    }

    /// Resolves or allocates a stable alias for `cameraID` inside `existingAliases`.
    public static func resolveOrAssign(
        for cameraID: UUID,
        in existingAliases: inout [UUID: String]
    ) -> String {
        if let existing = existingAliases[cameraID], !existing.isEmpty {
            return existing
        }
        let used = Set(existingAliases.values)
        var idx = existingAliases.count
        while used.contains(alias(forIndex: idx)) {
            idx += 1
        }
        let assigned = alias(forIndex: idx)
        existingAliases[cameraID] = assigned
        return assigned
    }
}

// MARK: - Honest Per-Camera Metadata Capability Matrix

/// Honest capability delivery classification for the "Review This Kit" matrix.
public enum MetadataCapabilitySupport: String, CaseIterable, Equatable, Hashable, Sendable {
    /// Captured natively or verified live on the camera / node.
    case supported
    /// Written losslessly via QuickTime passthrough remux during Wireless Clip Offload.
    case onOffload
    /// Recorded in local take sidecars (`show-take.json` / `take.fcpxml` / `track.gpx`) only.
    case sidecarOnly
    /// Not supported on this camera family or currently disabled / unimplemented.
    case unavailable

    public var label: String {
        switch self {
        case .supported: "Supported"
        case .onOffload: "On Offload"
        case .sidecarOnly: "Sidecar Only"
        case .unavailable: "Unavailable"
        }
    }
}

/// One row in a camera's honest metadata capability matrix.
public struct CameraMetadataCapabilityRow: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let feature: String
    public let support: MetadataCapabilitySupport
    public let detail: String

    public init(
        id: String,
        feature: String,
        support: MetadataCapabilitySupport,
        detail: String
    ) {
        self.id = id
        self.feature = feature
        self.support = support
        self.detail = detail
    }
}

/// Per-camera metadata capability summary displayed in Preferences > Video & Show Metadata > Review This Kit.
public struct CameraMetadataCapabilitySummary: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let cameraName: String
    public let role: String
    public let modelName: String
    public let family: CameraFamily
    public let cameraAlias: String?
    public let rows: [CameraMetadataCapabilityRow]

    public init(
        id: UUID,
        cameraName: String,
        role: String,
        modelName: String,
        family: CameraFamily,
        cameraAlias: String? = nil,
        rows: [CameraMetadataCapabilityRow]
    ) {
        self.id = id
        self.cameraName = cameraName
        self.role = role
        self.modelName = modelName
        self.family = family
        self.cameraAlias = cameraAlias
        self.rows = rows
    }

    public var displayHeader: String {
        let trimmedRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedRole.isEmpty ? cameraName : "\(trimmedRole) — \(cameraName)"
    }
}

/// Builds honest per-camera metadata capability summaries from actual kit cameras and preferences.
public enum CameraMetadataCapabilityMatrix {
    public static func summary(
        for camera: KitCamera,
        alias: String? = nil,
        preferences: ControllerPreferences
    ) -> CameraMetadataCapabilitySummary {
        let vm = preferences.videoMetadata
        let gpsOn = preferences.locationTaggingEnabled
        let gpsInVideo = gpsOn && vm.sensitive.embedGPSInVideo
        let taggingOnOffload = vm.output.offloadMode == .taggedQuickTime

        let rows: [CameraMetadataCapabilityRow]
        switch camera.family {
        case .djiStation:
            let hasVerifiedTC = camera.support(for: .readTimecode) == .confirmed
                || camera.support(for: .setTimecode) == .confirmed
            rows = [
                CameraMetadataCapabilityRow(
                    id: "identity",
                    feature: "Identity & Take Info",
                    support: taggingOnOffload ? .onOffload : .sidecarOnly,
                    detail: taggingOnOffload
                        ? "Tagged losslessly into QuickTime .mov on wireless offload and saved in show-take.json."
                        : "Offload Mode is Original (Untouched); identity stays in show-take.json & take.fcpxml."
                ),
                CameraMetadataCapabilityRow(
                    id: "timecode",
                    feature: "Timecode & Sync",
                    support: hasVerifiedTC ? .supported : .sidecarOnly,
                    detail: hasVerifiedTC
                        ? "Hardware timecode read/jam confirmed; start TC, UTC, and drift saved in sidecar."
                        : "UTC start/stop and clock offset saved in sidecar; native timecode not yet verified on this body."
                ),
                CameraMetadataCapabilityRow(
                    id: "cues",
                    feature: "Live Cue Markers",
                    support: taggingOnOffload ? .onOffload : .sidecarOnly,
                    detail: taggingOnOffload
                        ? "Clip-relative cues embedded on offload; full typed cues & keywords saved in FCPXML."
                        : "Saved in show-take.json and take.fcpxml."
                ),
                CameraMetadataCapabilityRow(
                    id: "optics",
                    feature: "Optics & Color",
                    support: .sidecarOnly,
                    detail: "Format, frame rate, and color telemetry saved in sidecar; DJI LAN does not expose per-frame lens EXIF."
                ),
                CameraMetadataCapabilityRow(
                    id: "audio",
                    feature: "Audio Context",
                    support: .sidecarOnly,
                    detail: "Audio source and uncalibrated room-level notes (dBFS, calibrated: false) stay in sidecar."
                ),
                CameraMetadataCapabilityRow(
                    id: "gps",
                    feature: "GPS Location Tagging",
                    support: gpsInVideo && taggingOnOffload ? .onOffload : (gpsOn ? .sidecarOnly : .unavailable),
                    detail: gpsInVideo && taggingOnOffload
                        ? "Opted in for both sidecar (track.gpx) and lossless QuickTime offload tagging."
                        : (gpsOn
                            ? "Opted in for sidecar & track.gpx only (video GPS embedding is off)."
                            : "Off by default; source location atoms are stripped on offload remux.")
                ),
                CameraMetadataCapabilityRow(
                    id: "motion",
                    feature: "Compass & Motion Log",
                    support: .unavailable,
                    detail: "Not yet implemented; off by default."
                ),
            ]

        case .iPhoneCamera:
            rows = [
                CameraMetadataCapabilityRow(
                    id: "identity",
                    feature: "Identity & Take Info",
                    support: .supported,
                    detail: "Recorded locally on iPhone in fragmented QuickTime .mov and matched in show-take.json."
                ),
                CameraMetadataCapabilityRow(
                    id: "timecode",
                    feature: "Timecode & Sync",
                    support: .sidecarOnly,
                    detail: "UTC start/stop timestamps and clock sync recorded in show-take.json."
                ),
                CameraMetadataCapabilityRow(
                    id: "cues",
                    feature: "Live Cue Markers",
                    support: .sidecarOnly,
                    detail: "Saved in show-take.json and take.fcpxml."
                ),
                CameraMetadataCapabilityRow(
                    id: "optics",
                    feature: "Optics & Color",
                    support: .sidecarOnly,
                    detail: "Active lens and video format recorded in sidecar."
                ),
                CameraMetadataCapabilityRow(
                    id: "audio",
                    feature: "Audio Context",
                    support: .sidecarOnly,
                    detail: "Live dBFS meter context recorded in sidecar; ambient estimates marked uncalibrated."
                ),
                CameraMetadataCapabilityRow(
                    id: "gps",
                    feature: "GPS Location Tagging",
                    support: gpsOn ? .sidecarOnly : .unavailable,
                    detail: gpsOn
                        ? "Recorded in controller sidecar & track.gpx only; Camera Node video stays GPS-free."
                        : "Off by default; no coordinates recorded."
                ),
                CameraMetadataCapabilityRow(
                    id: "motion",
                    feature: "Compass & Motion Log",
                    support: .unavailable,
                    detail: "Not yet implemented; off by default."
                ),
            ]

        case .insta360GPSRemote, .insta360Luna, .djiBluetooth, .insta360Bluetooth, .zoomBTA1:
            rows = [
                CameraMetadataCapabilityRow(
                    id: "identity",
                    feature: "Identity & Take Info",
                    support: .sidecarOnly,
                    detail: "Saved in show-take.json and take.fcpxml; wireless video offload tagging is DJI Wi-Fi only."
                ),
                CameraMetadataCapabilityRow(
                    id: "timecode",
                    feature: "Timecode & Sync",
                    support: .sidecarOnly,
                    detail: "UTC timestamps saved in sidecar."
                ),
                CameraMetadataCapabilityRow(
                    id: "cues",
                    feature: "Live Cue Markers",
                    support: .sidecarOnly,
                    detail: "Saved in show-take.json and take.fcpxml."
                ),
                CameraMetadataCapabilityRow(
                    id: "optics",
                    feature: "Optics & Color",
                    support: .unavailable,
                    detail: "Camera optics telemetry not available over this transport."
                ),
                CameraMetadataCapabilityRow(
                    id: "audio",
                    feature: "Audio Context",
                    support: camera.family == .zoomBTA1 ? .sidecarOnly : .unavailable,
                    detail: camera.family == .zoomBTA1
                        ? "Master audio role recorded in sidecar & FCPXML."
                        : "Audio context telemetry unavailable over this transport."
                ),
                CameraMetadataCapabilityRow(
                    id: "gps",
                    feature: "GPS Location Tagging",
                    support: gpsOn ? .sidecarOnly : .unavailable,
                    detail: gpsOn
                        ? "Controller GPS saved in sidecar & track.gpx only."
                        : "Off by default; no coordinates recorded."
                ),
                CameraMetadataCapabilityRow(
                    id: "motion",
                    feature: "Compass & Motion Log",
                    support: .unavailable,
                    detail: "Not yet implemented; off by default."
                ),
            ]
        }

        return CameraMetadataCapabilitySummary(
            id: camera.id,
            cameraName: camera.nickname,
            role: camera.role,
            modelName: camera.modelName,
            family: camera.family,
            cameraAlias: alias,
            rows: rows
        )
    }

    public static func summaries(
        for kit: ShowKit
    ) -> [CameraMetadataCapabilitySummary] {
        kit.cameras.map { cam in
            summary(
                for: cam,
                alias: kit.cameraAliases[cam.id],
                preferences: kit.preferences
            )
        }
    }
}
