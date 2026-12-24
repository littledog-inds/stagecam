import Foundation
#if canImport(AVFoundation)
@preconcurrency import AVFoundation
#endif
#if canImport(CoreMedia)
import CoreMedia
#endif

// MARK: - LAN Clock Sync Observations

/// Lifecycle phase when a LAN clock offset observation was captured.
public enum PhoneClockObservationPhase: String, Codable, Equatable, Hashable, Sendable {
    case start
    case periodic
    case stop

    public init(from decoder: any Decoder) throws {
        let single = try decoder.singleValueContainer()
        let raw = try single.decode(String.self).lowercased()
        switch raw {
        case "start": self = .start
        case "stop": self = .stop
        default: self = .periodic
        }
    }
}

/// Controller-delivered LAN clock offset (`nodeClock - controllerClock`) and symmetric uncertainty
/// (`RTT / 2`) observation captured at recording start, periodic sync, or recording stop.
public struct PhoneClockObservation: Codable, Equatable, Hashable, Sendable {
    public var phase: PhoneClockObservationPhase
    /// Estimated clock offset in milliseconds (`nodeClock - controllerClock`).
    public var offsetMs: Double
    /// Symmetric upper bound on synchronization error (`RTT / 2`) in milliseconds.
    public var uncertaintyMs: Double
    public var roundTripMs: Int64?
    public var sampleCount: Int
    public var observedAtControllerUTC: Date
    public var observedAtNodeUTC: Date?

    public init?(
        phase: PhoneClockObservationPhase,
        offsetMs: Double,
        uncertaintyMs: Double,
        roundTripMs: Int64? = nil,
        sampleCount: Int = 1,
        observedAtControllerUTC: Date = Date(),
        observedAtNodeUTC: Date? = nil
    ) {
        guard offsetMs.isFinite, uncertaintyMs.isFinite, uncertaintyMs >= 0 else { return nil }
        self.phase = phase
        self.offsetMs = offsetMs
        self.uncertaintyMs = min(uncertaintyMs, 60_000.0)
        self.roundTripMs = roundTripMs.map { max(0, $0) }
        self.sampleCount = max(1, sampleCount)
        self.observedAtControllerUTC = observedAtControllerUTC
        self.observedAtNodeUTC = observedAtNodeUTC
    }

    public init?(
        phase: PhoneClockObservationPhase,
        estimate: PhoneClockSyncEstimate,
        observedAtControllerUTC: Date = Date(),
        observedAtNodeUTC: Date? = nil
    ) {
        self.init(
            phase: phase,
            offsetMs: estimate.offsetMs,
            uncertaintyMs: estimate.uncertaintyMs,
            roundTripMs: estimate.roundTripMs,
            sampleCount: estimate.sampleCount,
            observedAtControllerUTC: observedAtControllerUTC,
            observedAtNodeUTC: observedAtNodeUTC
        )
    }

    private enum CodingKeys: String, CodingKey {
        case phase, offsetMs, uncertaintyMs, roundTripMs, sampleCount
        case observedAtControllerUTC, observedAtNodeUTC
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let phase = try c.decodeIfPresent(PhoneClockObservationPhase.self, forKey: .phase) ?? .periodic
        let offsetMs = try c.decode(Double.self, forKey: .offsetMs)
        let uncertaintyMs = try c.decode(Double.self, forKey: .uncertaintyMs)
        let roundTripMs = try c.decodeIfPresent(Int64.self, forKey: .roundTripMs)
        let sampleCount = try c.decodeIfPresent(Int.self, forKey: .sampleCount) ?? 1
        let observedAtControllerUTC = try c.decodeIfPresent(Date.self, forKey: .observedAtControllerUTC) ?? Date()
        let observedAtNodeUTC = try c.decodeIfPresent(Date.self, forKey: .observedAtNodeUTC)
        guard let validated = PhoneClockObservation(
            phase: phase,
            offsetMs: offsetMs,
            uncertaintyMs: uncertaintyMs,
            roundTripMs: roundTripMs,
            sampleCount: sampleCount,
            observedAtControllerUTC: observedAtControllerUTC,
            observedAtNodeUTC: observedAtNodeUTC
        ) else {
            throw DecodingError.dataCorruptedError(
                forKey: .offsetMs,
                in: c,
                debugDescription: "Non-finite or negative clock sync observation."
            )
        }
        self = validated
    }
}

// MARK: - Versioned Optional LAN Take Context & Idempotent Cues

/// Optional versioned take identity and metadata policy delivered by an authenticated controller
/// on `startRecording` or `syncTakeContext`.
///
/// Privacy invariant: `cameraAlias` is always human-readable (never a raw UUID, MAC, or IP),
/// and no device hardware identifiers or unconsented GPS coordinates are carried here.
public struct PhoneNodeTakeContext: Codable, Equatable, Hashable, Sendable {
    public var metadataExtensionVersion: Int
    public var showID: UUID?
    public var showTitle: String?
    public var takeNumber: Int?
    public var scene: String?
    public var cameraAlias: String?
    public var cameraNickname: String?
    public var cameraRole: String?
    public var takeStartedAtUTC: Date?
    public var metadataPolicy: TakeMetadataPolicySnapshot?
    public var startClockObservation: PhoneClockObservation?

    public init(
        metadataExtensionVersion: Int = PhoneCameraProtocol.metadataExtensionVersion,
        showID: UUID? = nil,
        showTitle: String? = nil,
        takeNumber: Int? = nil,
        scene: String? = nil,
        cameraAlias: String? = nil,
        cameraNickname: String? = nil,
        cameraRole: String? = nil,
        takeStartedAtUTC: Date? = nil,
        metadataPolicy: TakeMetadataPolicySnapshot? = nil,
        startClockObservation: PhoneClockObservation? = nil
    ) {
        self.metadataExtensionVersion = max(1, metadataExtensionVersion)
        self.showID = showID
        self.showTitle = Self.cleanText(showTitle, maxLength: 120)
        self.takeNumber = takeNumber.map { max(1, $0) }
        self.scene = Self.cleanText(scene, maxLength: 80)
        self.cameraAlias = Self.sanitizeSafeIdentifier(cameraAlias)
        self.cameraNickname = Self.cleanText(cameraNickname, maxLength: 80)
        self.cameraRole = Self.cleanText(cameraRole, maxLength: 80)
        self.takeStartedAtUTC = takeStartedAtUTC
        self.metadataPolicy = metadataPolicy
        self.startClockObservation = startClockObservation
    }

    private enum CodingKeys: String, CodingKey {
        case metadataExtensionVersion
        case showID, showTitle, takeNumber, scene
        case cameraAlias, cameraNickname, cameraRole
        case takeStartedAtUTC, metadataPolicy, startClockObservation
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            metadataExtensionVersion: try c.decodeIfPresent(Int.self, forKey: .metadataExtensionVersion)
                ?? PhoneCameraProtocol.metadataExtensionVersion,
            showID: try c.decodeIfPresent(UUID.self, forKey: .showID),
            showTitle: try c.decodeIfPresent(String.self, forKey: .showTitle),
            takeNumber: try c.decodeIfPresent(Int.self, forKey: .takeNumber),
            scene: try c.decodeIfPresent(String.self, forKey: .scene),
            cameraAlias: try c.decodeIfPresent(String.self, forKey: .cameraAlias),
            cameraNickname: try c.decodeIfPresent(String.self, forKey: .cameraNickname),
            cameraRole: try c.decodeIfPresent(String.self, forKey: .cameraRole),
            takeStartedAtUTC: try c.decodeIfPresent(Date.self, forKey: .takeStartedAtUTC),
            metadataPolicy: try c.decodeIfPresent(TakeMetadataPolicySnapshot.self, forKey: .metadataPolicy),
            startClockObservation: try c.decodeIfPresent(PhoneClockObservation.self, forKey: .startClockObservation)
        )
    }

    /// Returns a privacy-sanitized copy enforcing the effective node policy before persisting to
    /// local disk so unconsented manual venue labels, GPS flags, or suppressed identity fields are
    /// NEVER retained in `.stagecam-node.json`.
    public func sanitized(for policy: PhoneNodeEffectiveMetadataPolicy) -> PhoneNodeTakeContext {
        var sanitizedPolicy = metadataPolicy
        if sanitizedPolicy != nil {
            if !policy.embedManualVenueLabel {
                sanitizedPolicy?.venueName = false
                sanitizedPolicy?.manualVenueLabel = nil
            }
            if !policy.embedGPSInVideo {
                sanitizedPolicy?.locationTaggingEnabled = false
                sanitizedPolicy?.embedGPSInVideo = false
            }
        }
        return PhoneNodeTakeContext(
            metadataExtensionVersion: metadataExtensionVersion,
            showID: policy.embedShowTitle ? showID : nil,
            showTitle: policy.embedShowTitle ? showTitle : nil,
            takeNumber: policy.embedTakeNumber ? takeNumber : nil,
            scene: policy.embedScene ? scene : nil,
            cameraAlias: policy.embedCameraAlias ? cameraAlias : nil,
            cameraNickname: policy.embedCameraName ? cameraNickname : nil,
            cameraRole: policy.embedRole ? cameraRole : nil,
            takeStartedAtUTC: takeStartedAtUTC,
            metadataPolicy: sanitizedPolicy,
            startClockObservation: startClockObservation
        )
    }

    /// Rejects raw UUIDs, IPv4 addresses, and MAC addresses so sensitive hardware/network identifiers
    /// are never stamped as a camera alias or QuickTime camera identifier.
    public static func sanitizeSafeIdentifier(_ raw: String?) -> String? {
        guard let cleaned = QuickTimeStudioMetadata.sanitizeHumanReadableIdentifier(raw) else {
            return nil
        }
        if looksLikeIPv4(cleaned) || looksLikeMACAddress(cleaned) {
            return nil
        }
        return String(cleaned.prefix(40))
    }

    private static func cleanText(_ raw: String?, maxLength: Int) -> String? {
        guard let raw else { return nil }
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(maxLength))
    }

    private static func looksLikeIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty, part.count <= 3, let num = Int(part) else { return false }
            return (0...255).contains(num)
        }
    }

    private static func looksLikeMACAddress(_ value: String) -> Bool {
        let sep: Character = value.contains(":") ? ":" : "-"
        let parts = value.split(separator: sep, omittingEmptySubsequences: false)
        guard parts.count == 6 else { return false }
        return parts.allSatisfy { part in
            part.count == 2 && part.allSatisfy { $0.isHexDigit }
        }
    }
}

/// Idempotent UUID cue payload delivered from an authenticated controller to a Camera Node.
/// Deduplicated strictly by `id` across brief Wi-Fi drops and reconnect reconciliations.
public struct PhoneNodeCuePayload: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var cueType: ShowCueType
    public var label: String
    public var note: String?
    public var timestampUTC: Date
    public var elapsedSeconds: Double?
    public var rangeStartOffsetSeconds: Double?
    public var rangeEndOffsetSeconds: Double?

    public init(
        id: UUID = UUID(),
        cueType: ShowCueType = .mark,
        label: String,
        note: String? = nil,
        timestampUTC: Date,
        elapsedSeconds: Double? = nil,
        rangeStartOffsetSeconds: Double? = nil,
        rangeEndOffsetSeconds: Double? = nil
    ) {
        self.id = id
        self.cueType = cueType
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        self.label = trimmedLabel.isEmpty ? cueType.defaultLabelPrefix : String(trimmedLabel.prefix(120))
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.note = (trimmedNote?.isEmpty == false) ? String(trimmedNote!.prefix(240)) : nil
        self.timestampUTC = timestampUTC
        self.elapsedSeconds = elapsedSeconds.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        let start = rangeStartOffsetSeconds.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        let end = rangeEndOffsetSeconds.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        if let start, let end {
            self.rangeStartOffsetSeconds = start
            self.rangeEndOffsetSeconds = max(start, end)
        } else {
            self.rangeStartOffsetSeconds = start
            self.rangeEndOffsetSeconds = end
        }
    }

    public init(from marker: ShowCueMarker) {
        self.init(
            id: marker.id,
            cueType: marker.effectiveCueType,
            label: marker.label,
            note: marker.note,
            timestampUTC: marker.timestampUTC,
            elapsedSeconds: marker.elapsedSeconds,
            rangeStartOffsetSeconds: marker.rangeStartOffsetSeconds,
            rangeEndOffsetSeconds: marker.rangeEndOffsetSeconds
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id, cueType, label, note, timestampUTC, elapsedSeconds
        case rangeStartOffsetSeconds, rangeEndOffsetSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(UUID.self, forKey: .id)
        let rawCueType = try c.decodeIfPresent(String.self, forKey: .cueType)
        let cueType = rawCueType.flatMap(ShowCueType.init(rawValue:)) ?? .mark
        let label = try c.decodeIfPresent(String.self, forKey: .label) ?? cueType.defaultLabelPrefix
        let note = try c.decodeIfPresent(String.self, forKey: .note)
        let timestampUTC = try c.decode(Date.self, forKey: .timestampUTC)
        let elapsedSeconds = try c.decodeIfPresent(Double.self, forKey: .elapsedSeconds)
        let rangeStart = try c.decodeIfPresent(Double.self, forKey: .rangeStartOffsetSeconds)
        let rangeEnd = try c.decodeIfPresent(Double.self, forKey: .rangeEndOffsetSeconds)
        self.init(
            id: id,
            cueType: cueType,
            label: label,
            note: note,
            timestampUTC: timestampUTC,
            elapsedSeconds: elapsedSeconds,
            rangeStartOffsetSeconds: rangeStart,
            rangeEndOffsetSeconds: rangeEnd
        )
    }

    public func asShowCueMarker(relativeTo takeStartUTC: Date) -> ShowCueMarker {
        let computedElapsed = max(0, timestampUTC.timeIntervalSince(takeStartUTC))
        return ShowCueMarker(
            id: id,
            timestampUTC: timestampUTC,
            elapsedSeconds: elapsedSeconds ?? computedElapsed,
            label: label,
            note: note,
            cueType: cueType,
            rangeStartOffsetSeconds: rangeStartOffsetSeconds,
            rangeEndOffsetSeconds: rangeEndOffsetSeconds
        )
    }
}

// MARK: - Local Node Privacy Consent & Fail-Closed Conjunction

/// On-device privacy consent toggles enforced locally by the iPhone Camera Node alongside
/// controller `TakeMetadataPolicySnapshot` (fail-closed conjunction).
///
/// Hard privacy invariants:
/// - Sensitive opt-ins (`allowManualVenueLabel`, `allowGPSInVideo`) ALWAYS default to `false`.
/// - Raw node UUID, MAC, IP, SSID, and audio port UIDs have NO toggle and are NEVER written
///   to movie metadata or local per-take sidecars.
public struct PhoneNodeLocalMetadataConsent: Codable, Equatable, Hashable, Sendable {
    public static let defaultsKey = "com.littledoginds.stagecam.phoneNodeLocalMetadataConsent"

    public var allowControllerIdentityMetadata: Bool
    public var allowCueChapters: Bool
    public var allowClockSyncedTimecode: Bool
    public var allowOpticsAndColorMetadata: Bool
    /// Strictly opt-in local gate for manual venue labels supplied by the controller (default `false`).
    public var allowManualVenueLabel: Bool
    /// Strictly opt-in local gate for GPS coordinates in stamped video (default `false`).
    public var allowGPSInVideo: Bool

    public static let `default` = PhoneNodeLocalMetadataConsent()

    public init(
        allowControllerIdentityMetadata: Bool = true,
        allowCueChapters: Bool = true,
        allowClockSyncedTimecode: Bool = true,
        allowOpticsAndColorMetadata: Bool = true,
        allowManualVenueLabel: Bool = false,
        allowGPSInVideo: Bool = false
    ) {
        self.allowControllerIdentityMetadata = allowControllerIdentityMetadata
        self.allowCueChapters = allowCueChapters
        self.allowClockSyncedTimecode = allowClockSyncedTimecode
        self.allowOpticsAndColorMetadata = allowOpticsAndColorMetadata
        self.allowManualVenueLabel = allowManualVenueLabel
        self.allowGPSInVideo = allowGPSInVideo
    }

    private enum CodingKeys: String, CodingKey {
        case allowControllerIdentityMetadata
        case allowCueChapters
        case allowClockSyncedTimecode
        case allowOpticsAndColorMetadata
        case allowManualVenueLabel
        case allowGPSInVideo
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            allowControllerIdentityMetadata: try c.decodeIfPresent(Bool.self, forKey: .allowControllerIdentityMetadata) ?? true,
            allowCueChapters: try c.decodeIfPresent(Bool.self, forKey: .allowCueChapters) ?? true,
            allowClockSyncedTimecode: try c.decodeIfPresent(Bool.self, forKey: .allowClockSyncedTimecode) ?? true,
            allowOpticsAndColorMetadata: try c.decodeIfPresent(Bool.self, forKey: .allowOpticsAndColorMetadata) ?? true,
            allowManualVenueLabel: try c.decodeIfPresent(Bool.self, forKey: .allowManualVenueLabel) ?? false,
            allowGPSInVideo: try c.decodeIfPresent(Bool.self, forKey: .allowGPSInVideo) ?? false
        )
    }

    public static func load(from userDefaults: UserDefaults) -> PhoneNodeLocalMetadataConsent {
        guard let data = userDefaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(PhoneNodeLocalMetadataConsent.self, from: data)
        else {
            return .default
        }
        return decoded
    }

    public func save(to userDefaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) {
            userDefaults.set(data, forKey: Self.defaultsKey)
        }
    }

    public static func clear(from userDefaults: UserDefaults) {
        userDefaults.removeObject(forKey: defaultsKey)
    }
}

/// Fail-closed conjunction of controller `TakeMetadataPolicySnapshot` and on-device
/// `PhoneNodeLocalMetadataConsent`.
public struct PhoneNodeEffectiveMetadataPolicy: Equatable, Hashable, Sendable {
    public let embedShowTitle: Bool
    public let embedTakeNumber: Bool
    public let embedScene: Bool
    public let embedCameraName: Bool
    public let embedRole: Bool
    public let embedCameraAlias: Bool
    public let embedModel: Bool
    public let embedFirmware: Bool
    public let embedCreationUTC: Bool
    public let embedChapters: Bool
    public let embedTimecode: Bool
    public let embedManualVenueLabel: Bool
    public let embedGPSInVideo: Bool
    public let opticsLevel: VideoOpticsMetadataLevel
    public let audioContextLevel: VideoAudioContextLevel
    public let cuePreferences: VideoMetadataCuePreferences

    public static func resolve(
        controllerPolicy: TakeMetadataPolicySnapshot?,
        localConsent: PhoneNodeLocalMetadataConsent
    ) -> PhoneNodeEffectiveMetadataPolicy {
        let id = controllerPolicy?.identity ?? .nleMulticam
        let sync = controllerPolicy?.sync ?? .nleMulticam
        let cues = controllerPolicy?.cues ?? .nleMulticam
        let camAudio = controllerPolicy?.cameraAudio ?? .nleMulticam

        let allowID = localConsent.allowControllerIdentityMetadata
        let effectiveCues = VideoMetadataCuePreferences(
            songs: cues.songs && localConsent.allowCueChapters,
            highlights: cues.highlights && localConsent.allowCueChapters,
            directorCuts: cues.directorCuts && localConsent.allowCueChapters,
            quickTimeChapters: cues.quickTimeChapters && localConsent.allowCueChapters,
            liveTimedMetadata: false
        )

        // When no controller policy was delivered (standalone local take), allow verified local
        // clock-synced timecode ONLY if an authenticated clock sync observation exists and local consent is on.
        let controllerAllowsTC: Bool = if let controllerPolicy {
            controllerPolicy.sync.timecodePolicy == .generateWhenVerified
        } else {
            false
        }

        let effectiveVenue = (controllerPolicy?.venueName ?? false) && localConsent.allowManualVenueLabel
        let effectiveGPS = (controllerPolicy?.locationTaggingEnabled ?? false)
            && (controllerPolicy?.embedGPSInVideo ?? false)
            && localConsent.allowGPSInVideo

        return PhoneNodeEffectiveMetadataPolicy(
            embedShowTitle: id.showTitle && allowID,
            embedTakeNumber: id.takeNumber && allowID,
            embedScene: id.showTitle && allowID,
            embedCameraName: id.cameraName && allowID,
            embedRole: id.role && allowID,
            embedCameraAlias: id.editorTags && allowID,
            embedModel: id.model && allowID,
            embedFirmware: id.firmware && allowID,
            embedCreationUTC: sync.creationUTC,
            embedChapters: effectiveCues.quickTimeChapters,
            embedTimecode: controllerAllowsTC && localConsent.allowClockSyncedTimecode,
            embedManualVenueLabel: effectiveVenue,
            embedGPSInVideo: effectiveGPS,
            opticsLevel: localConsent.allowOpticsAndColorMetadata ? camAudio.optics : .off,
            audioContextLevel: localConsent.allowOpticsAndColorMetadata ? camAudio.audioContext : .off,
            cuePreferences: effectiveCues
        )
    }

    public func asVideoMetadataPreferences(manualVenueLabel: String? = nil) -> VideoMetadataPreferences {
        let activeVenue = embedManualVenueLabel ? (manualVenueLabel ?? "") : ""
        return VideoMetadataPreferences(
            identity: VideoMetadataIdentityPreferences(
                showTitle: embedShowTitle,
                takeNumber: embedTakeNumber,
                cameraName: embedCameraName,
                role: embedRole,
                model: embedModel,
                firmware: embedFirmware,
                editorTags: embedCameraAlias
            ),
            sync: VideoMetadataSyncPreferences(
                creationUTC: embedCreationUTC,
                clockEstimate: true,
                timecodePolicy: embedTimecode ? .generateWhenVerified : .preserveExisting,
                driftSummary: true
            ),
            cues: cuePreferences,
            cameraAudio: VideoMetadataCameraAudioPreferences(
                optics: opticsLevel,
                audioContext: audioContextLevel
            ),
            output: VideoMetadataOutputPreferences(offloadMode: .taggedQuickTime),
            sensitive: VideoMetadataSensitivePreferences(
                embedGPSInVideo: embedGPSInVideo,
                venueName: embedManualVenueLabel && !activeVenue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                manualVenueLabel: activeVenue,
                compassHeading: false,
                motionLog: false
            )
        )
    }
}

// MARK: - Real Device Optics, Color & Audio Route Snapshots (Zero Hardcoded Constants)

/// Raw hardware optical readings captured directly from an `AVCaptureDevice` on iOS 26.
public struct PhoneNodeOpticsMeasurement: Equatable, Hashable, Sendable {
    public let lens: PhoneCameraLens
    public let nominalFocalLengthIn35mmFilm: Double?
    public let videoFieldOfViewDegrees: Double?
    public let physicalCameraID: String?

    public init(
        lens: PhoneCameraLens,
        nominalFocalLengthIn35mmFilm: Double?,
        videoFieldOfViewDegrees: Double?,
        physicalCameraID: String? = nil
    ) {
        self.lens = lens
        self.nominalFocalLengthIn35mmFilm = nominalFocalLengthIn35mmFilm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.videoFieldOfViewDegrees = videoFieldOfViewDegrees.flatMap { ($0.isFinite && $0 > 1.0 && $0 < 179.0) ? $0 : nil }
        self.physicalCameraID = physicalCameraID
    }
}

/// Pure device-optics calculator replacing hardcoded `3.0x` telephoto assumptions with real
/// iOS 26 `nominalFocalLengthIn35mmFilm` and `activeFormat.videoFieldOfView` measurements.
public enum PhoneNodeOpticsCalculator {
    /// Computes 35mm equivalent focal length in millimeters directly from hardware APIs:
    /// prefers `AVCaptureDevice.nominalFocalLengthIn35mmFilm` (iOS 26+), falling back to horizontal
    /// 35mm sensor math (`36 / (2 * tan(fov / 2))`) from `activeFormat.videoFieldOfView`.
    /// Returns `nil` when hardware reports neither value (never fabricates constants).
    public static func focalLength35mmEquivalent(
        nominalFocalLengthIn35mmFilm: Double?,
        videoFieldOfViewDegrees: Double?
    ) -> Double? {
        if let nominal = nominalFocalLengthIn35mmFilm, nominal.isFinite, nominal > 1.0, nominal < 2000.0 {
            return nominal
        }
        if let fov = videoFieldOfViewDegrees, fov.isFinite, fov > 1.0, fov < 179.0 {
            let halfRad = (fov * .pi / 180.0) / 2.0
            let denom = 2.0 * tan(halfRad)
            guard denom.isFinite, denom > 1e-6 else { return nil }
            let focal = 36.0 / denom
            return (focal.isFinite && focal > 1.0 && focal < 2000.0) ? focal : nil
        }
        return nil
    }

    /// Derives `PhoneLensDescriptor` values directly from hardware measurements across rear cameras,
    /// computing relative zoom factors against the actual wide (`1x`) camera's focal length instead
    /// of assuming every iPhone telephoto is `3.0x`.
    public static func buildLensDescriptors(from measurements: [PhoneNodeOpticsMeasurement]) -> [PhoneLensDescriptor] {
        var focalByLens: [PhoneCameraLens: Double] = [:]
        for item in measurements {
            if let focal = focalLength35mmEquivalent(
                nominalFocalLengthIn35mmFilm: item.nominalFocalLengthIn35mmFilm,
                videoFieldOfViewDegrees: item.videoFieldOfViewDegrees
            ) {
                focalByLens[item.lens] = focal
            }
        }

        let wideReferenceFocal = focalByLens[.wide]
        let order: [PhoneCameraLens] = [.ultraWide, .wide, .telephoto, .superTelephoto]
        var descriptors: [PhoneLensDescriptor] = []

        for lens in order {
            guard let measurement = measurements.first(where: { $0.lens == lens }) else { continue }
            let focal = focalByLens[lens]
            let zoomFactor: Double
            if lens == .wide {
                zoomFactor = 1.0
            } else if let focal, let wideRef = wideReferenceFocal, wideRef > 0 {
                let rawRatio = focal / wideRef
                zoomFactor = normalizeZoomFactor(rawRatio)
            } else {
                zoomFactor = lens.defaultZoomFactor
            }

            let label = OpticalLens.formatZoomLabel(zoomFactor)
            let focalInt = focal.map { Int($0.rounded()) }
            descriptors.append(
                PhoneLensDescriptor(
                    lens: lens,
                    displayLabel: label,
                    zoomFactor: zoomFactor,
                    physicalCameraID: measurement.physicalCameraID,
                    focalLengthEquivalentMm: focalInt,
                    videoFieldOfViewDegrees: measurement.videoFieldOfViewDegrees
                )
            )
        }
        return descriptors
    }

    private static func normalizeZoomFactor(_ raw: Double) -> Double {
        guard raw.isFinite, raw > 0 else { return 1.0 }
        let clamped = min(max(raw, 0.2), 50.0)
        // Round to nearest 0.1x for clean NLE/UI stop labels (e.g. 0.5x, 1x, 2x, 3x, 4x, 5x, 3.2x).
        let roundedTenth = (clamped * 10.0).rounded() / 10.0
        if abs(roundedTenth - 1.0) <= 0.05 { return 1.0 }
        // Snap near-integer telephoto ratios within 4% (e.g. 120/24=5.0, 72/24=3.0, 96/24=4.0, 12.8/24=0.53 -> 0.5).
        let nearestInt = roundedTenth.rounded()
        if nearestInt >= 2.0, abs(roundedTenth - nearestInt) <= 0.15 {
            return nearestInt
        }
        return roundedTenth
    }
}

/// Real device optics, active color pipeline, and start-of-take exposure values captured directly
/// from `AVCaptureDevice` and `CMFormatDescription`.
public struct PhoneNodeOpticsSnapshot: Codable, Equatable, Hashable, Sendable {
    public var lens: PhoneCameraLens
    public var zoomFactor: Double
    public var nominalFocalLengthIn35mmFilm: Double?
    public var videoFieldOfViewDegrees: Double?
    public var lensApertureFNumber: Double?
    public var startISO: Double?
    public var startExposureDurationSeconds: Double?
    public var startWhiteBalanceKelvin: Double?
    public var startWhiteBalanceTint: Double?
    public var colorSpace: String?
    public var colorPrimaries: String?
    public var transferFunction: String?
    public var yCbCrMatrix: String?
    public var videoCodec: String?
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var nominalFrameRate: Double?

    public init(
        lens: PhoneCameraLens,
        zoomFactor: Double,
        nominalFocalLengthIn35mmFilm: Double? = nil,
        videoFieldOfViewDegrees: Double? = nil,
        lensApertureFNumber: Double? = nil,
        startISO: Double? = nil,
        startExposureDurationSeconds: Double? = nil,
        startWhiteBalanceKelvin: Double? = nil,
        startWhiteBalanceTint: Double? = nil,
        colorSpace: String? = nil,
        colorPrimaries: String? = nil,
        transferFunction: String? = nil,
        yCbCrMatrix: String? = nil,
        videoCodec: String? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        nominalFrameRate: Double? = nil
    ) {
        self.lens = lens
        self.zoomFactor = (zoomFactor.isFinite && zoomFactor > 0) ? zoomFactor : lens.defaultZoomFactor
        self.nominalFocalLengthIn35mmFilm = nominalFocalLengthIn35mmFilm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.videoFieldOfViewDegrees = videoFieldOfViewDegrees.flatMap { ($0.isFinite && $0 > 0 && $0 < 180) ? $0 : nil }
        self.lensApertureFNumber = lensApertureFNumber.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.startISO = startISO.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.startExposureDurationSeconds = startExposureDurationSeconds.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.startWhiteBalanceKelvin = startWhiteBalanceKelvin.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.startWhiteBalanceTint = startWhiteBalanceTint.flatMap { $0.isFinite ? $0 : nil }
        self.colorSpace = colorSpace
        self.colorPrimaries = colorPrimaries
        self.transferFunction = transferFunction
        self.yCbCrMatrix = yCbCrMatrix
        self.videoCodec = videoCodec
        self.pixelWidth = pixelWidth.flatMap { $0 > 0 ? $0 : nil }
        self.pixelHeight = pixelHeight.flatMap { $0 > 0 ? $0 : nil }
        self.nominalFrameRate = nominalFrameRate.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
    }

    /// Returns a privacy/policy-filtered copy matching `VideoOpticsMetadataLevel`.
    public func filtered(for level: VideoOpticsMetadataLevel) -> PhoneNodeOpticsSnapshot? {
        switch level {
        case .off:
            return nil
        case .lensAndColor:
            return PhoneNodeOpticsSnapshot(
                lens: lens,
                zoomFactor: zoomFactor,
                nominalFocalLengthIn35mmFilm: nominalFocalLengthIn35mmFilm,
                videoFieldOfViewDegrees: videoFieldOfViewDegrees,
                lensApertureFNumber: lensApertureFNumber,
                startISO: nil,
                startExposureDurationSeconds: nil,
                startWhiteBalanceKelvin: nil,
                startWhiteBalanceTint: nil,
                colorSpace: colorSpace,
                colorPrimaries: colorPrimaries,
                transferFunction: transferFunction,
                yCbCrMatrix: yCbCrMatrix,
                videoCodec: videoCodec,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                nominalFrameRate: nominalFrameRate
            )
        case .full:
            return self
        }
    }

    /// Maps `AVCaptureColorSpace` identifiers and optional `CMFormatDescription` extensions into
    /// explicit, non-hardcoded color space / primaries / transfer function descriptors.
    public static func resolveColorDescriptors(
        captureColorSpaceName: String,
        formatPrimaries: String? = nil,
        formatTransfer: String? = nil,
        formatMatrix: String? = nil
    ) -> (colorSpace: String, primaries: String, transfer: String, matrix: String?) {
        let defaultPrimaries: String
        let defaultTransfer: String
        let defaultMatrix: String?
        switch captureColorSpaceName {
        case "sRGB":
            defaultPrimaries = "ITU_R_709_2"
            defaultTransfer = "ITU_R_709_2"
            defaultMatrix = "ITU_R_709_2"
        case "P3_D65":
            defaultPrimaries = "P3_D65"
            defaultTransfer = "ITU_R_709_2"
            defaultMatrix = "ITU_R_709_2"
        case "HLG_BT2020":
            defaultPrimaries = "ITU_R_2020"
            defaultTransfer = "ITU_R_2100_HLG"
            defaultMatrix = "ITU_R_2020"
        case "AppleLog":
            defaultPrimaries = "ITU_R_2020"
            defaultTransfer = "AppleLog"
            defaultMatrix = "ITU_R_2020"
        case "AppleLog2":
            defaultPrimaries = "AppleWideGamut"
            defaultTransfer = "AppleLog2"
            defaultMatrix = "ITU_R_2020"
        default:
            defaultPrimaries = formatPrimaries ?? "Unknown"
            defaultTransfer = formatTransfer ?? "Unknown"
            defaultMatrix = formatMatrix
        }
        return (
            colorSpace: captureColorSpaceName,
            primaries: (formatPrimaries?.isEmpty == false) ? formatPrimaries! : defaultPrimaries,
            transfer: (formatTransfer?.isEmpty == false) ? formatTransfer! : defaultTransfer,
            matrix: (formatMatrix?.isEmpty == false) ? formatMatrix : defaultMatrix
        )
    }

    /// Compact human-readable summary for QuickTime description metadata.
    public var compactDescriptionSummary: String? {
        var parts: [String] = []
        if let mm = nominalFocalLengthIn35mmFilm {
            parts.append("\(Int(mm.rounded()))mm")
        }
        if let f = lensApertureFNumber {
            parts.append(String(format: "f/%.1f", locale: Locale(identifier: "en_US_POSIX"), f))
        }
        if let fov = videoFieldOfViewDegrees {
            parts.append(String(format: "FOV %.1fdeg", locale: Locale(identifier: "en_US_POSIX"), fov))
        }
        if let cs = colorSpace, !cs.isEmpty {
            parts.append(cs)
        }
        if let iso = startISO {
            parts.append("ISO \(Int(iso.rounded()))")
        }
        if let shutter = startExposureDurationSeconds, shutter > 0 {
            let denom = Int((1.0 / shutter).rounded())
            if denom >= 2 {
                parts.append("1/\(denom)s")
            } else {
                parts.append(String(format: "%.2fs", locale: Locale(identifier: "en_US_POSIX"), shutter))
            }
        }
        if let wb = startWhiteBalanceKelvin {
            parts.append("\(Int(wb.rounded()))K")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

/// Real `AVAudioSession` input route snapshot captured on the iPhone Camera Node.
/// Hard privacy invariant: NEVER stores `AVAudioSessionPortDescription.uid` (which may embed
/// Bluetooth MAC addresses or USB hardware serials).
public struct PhoneNodeAudioRouteSnapshot: Codable, Equatable, Hashable, Sendable {
    public var portType: String
    public var portName: String
    public var channelCount: Int
    public var sampleRateHz: Double?
    public var isExternalInterface: Bool
    /// Optional human-readable channel designation (e.g. `"USB-C Interface"`, `"LTC / Line In"`, `"Built-In Mic"`).
    public var channelDesignation: String?

    public init(
        portType: String,
        portName: String,
        channelCount: Int = 1,
        sampleRateHz: Double? = nil,
        isExternalInterface: Bool? = nil,
        channelDesignation: String? = nil
    ) {
        let trimmedType = portType.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = portName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.portType = trimmedType.isEmpty ? "unknown" : trimmedType
        self.portName = trimmedName.isEmpty ? "Audio Input" : String(trimmedName.prefix(80))
        self.channelCount = max(0, channelCount)
        self.sampleRateHz = sampleRateHz.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let inferredExternal = Self.isExternalPortType(self.portType)
        self.isExternalInterface = isExternalInterface ?? inferredExternal
        if let explicit = channelDesignation?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            self.channelDesignation = String(explicit.prefix(80))
        } else {
            self.channelDesignation = Self.defaultDesignation(portType: self.portType, portName: self.portName)
        }
    }

    public static func isExternalPortType(_ portType: String) -> Bool {
        let lower = portType.lowercased()
        return lower.contains("usb")
            || lower.contains("linein")
            || lower.contains("thunderbolt")
            || lower.contains("hdmi")
            || lower.contains("avb")
            || lower.contains("firewire")
    }

    public static func defaultDesignation(portType: String, portName: String) -> String {
        let lowerType = portType.lowercased()
        let lowerName = portName.lowercased()
        if lowerName.contains("ltc") || lowerName.contains("tentacle") || lowerName.contains("deity") || lowerName.contains("timecode") {
            return "LTC / Timecode Input"
        }
        if lowerType.contains("usb") {
            return "USB-C Audio Interface"
        }
        if lowerType.contains("linein") {
            return "External Line Input"
        }
        if lowerType.contains("headset") {
            return "Wired Headset Mic"
        }
        if lowerType.contains("bluetooth") {
            return "Bluetooth Mic"
        }
        if lowerType.contains("builtin") {
            return "Built-In Microphone"
        }
        return portName
    }
}

// MARK: - First-Frame `startPTS` Alignment & Clock-Drift Timing Record

/// Exact per-take timing record anchored to `AVCaptureMovieFileOutput`'s first-frame `startPTS`
/// (iOS 18.2+) and Start/Stop LAN clock-offset + uncertainty observations.
public struct PhoneNodeTimingRecord: Codable, Equatable, Hashable, Sendable {
    public var startPTSValue: Int64?
    public var startPTSTimescale: Int32?
    public var startPTSSeconds: Double?
    /// Measured delay between first-frame `startPTS` and delegate callback wall-clock sampling (ms).
    public var callbackLatencyMs: Double?
    /// Exact first-frame timestamp in node wall-clock UTC (`callbackWallUTC - callbackLatency`).
    public var firstFrameNodeUTC: Date
    /// First-frame timestamp projected into controller UTC using `startClockObservation` (`nodeUTC - offset`).
    public var firstFrameControllerUTC: Date?
    public var stoppedAtNodeUTC: Date?
    public var startClockObservation: PhoneClockObservation?
    public var stopClockObservation: PhoneClockObservation?
    /// Estimated node-vs-controller clock drift in parts per million when both Start and Stop
    /// clock observations are available across a take >= 1 second.
    public var estimatedClockDriftPPM: Double?

    public init(
        startPTSValue: Int64? = nil,
        startPTSTimescale: Int32? = nil,
        startPTSSeconds: Double? = nil,
        callbackLatencyMs: Double? = nil,
        firstFrameNodeUTC: Date,
        firstFrameControllerUTC: Date? = nil,
        stoppedAtNodeUTC: Date? = nil,
        startClockObservation: PhoneClockObservation? = nil,
        stopClockObservation: PhoneClockObservation? = nil,
        estimatedClockDriftPPM: Double? = nil
    ) {
        self.startPTSValue = startPTSValue
        self.startPTSTimescale = startPTSTimescale
        self.startPTSSeconds = startPTSSeconds.flatMap { $0.isFinite ? $0 : nil }
        self.callbackLatencyMs = callbackLatencyMs.flatMap { $0.isFinite ? $0 : nil }
        self.firstFrameNodeUTC = firstFrameNodeUTC
        self.firstFrameControllerUTC = firstFrameControllerUTC
        self.stoppedAtNodeUTC = stoppedAtNodeUTC
        self.startClockObservation = startClockObservation
        self.stopClockObservation = stopClockObservation
        self.estimatedClockDriftPPM = estimatedClockDriftPPM.flatMap { $0.isFinite ? $0 : nil }
    }

    /// Computes exact first-frame UTC from `startPTS` and the capture session's synchronization clock
    /// at the moment `fileOutput(_:didStartRecordingTo:startPTS:from:)` fired.
    public static func alignFirstFrame(
        startPTSValue: Int64?,
        startPTSTimescale: Int32?,
        startPTSSeconds: Double?,
        syncClockNowSeconds: Double?,
        callbackWallUTC: Date,
        startClockObservation: PhoneClockObservation?
    ) -> PhoneNodeTimingRecord {
        let latencySeconds: Double?
        if let pts = startPTSSeconds, let syncNow = syncClockNowSeconds,
           pts.isFinite, syncNow.isFinite
        {
            let delta = syncNow - pts
            // Reject mismatched clock domains (e.g. > 5s difference); otherwise preserve sub-ms latency.
            if delta >= -0.5 && delta <= 5.0 {
                latencySeconds = delta
            } else {
                latencySeconds = nil
            }
        } else {
            latencySeconds = nil
        }

        let firstFrameNodeUTC = callbackWallUTC.addingTimeInterval(-(latencySeconds ?? 0.0))
        let firstFrameControllerUTC: Date? = startClockObservation.map { obs in
            firstFrameNodeUTC.addingTimeInterval(-obs.offsetMs / 1000.0)
        }

        return PhoneNodeTimingRecord(
            startPTSValue: startPTSValue,
            startPTSTimescale: startPTSTimescale,
            startPTSSeconds: startPTSSeconds,
            callbackLatencyMs: latencySeconds.map { $0 * 1000.0 },
            firstFrameNodeUTC: firstFrameNodeUTC,
            firstFrameControllerUTC: firstFrameControllerUTC,
            stoppedAtNodeUTC: nil,
            startClockObservation: startClockObservation,
            stopClockObservation: nil,
            estimatedClockDriftPPM: nil
        )
    }

    /// Applies an updated or late-arriving clock observation during the take.
    /// Hard honesty guarantees:
    /// - Preserves the original start-of-take clock observation so mid-take reconnects never shift
    ///   `firstFrameControllerUTC` or distort drift math.
    /// - NEVER promotes a late `.periodic` sample into `startClockObservation` (a late estimate
    ///   cannot certify start-of-take timecode across an unobserved offline interval).
    public mutating func applyClockObservation(_ observation: PhoneClockObservation) {
        switch observation.phase {
        case .start:
            if startClockObservation == nil {
                startClockObservation = observation
                firstFrameControllerUTC = firstFrameNodeUTC.addingTimeInterval(-observation.offsetMs / 1000.0)
            }
        case .periodic, .stop:
            stopClockObservation = observation
        }
        recomputeDriftPPM()
    }

    /// True ONLY when first-frame `startPTS` was valid AND measured against the capture session
    /// synchronization clock within a sane latency bound (never a raw delayed callback `Date()`).
    public var hasVerifiedStartPTSAlignment: Bool {
        startPTSSeconds != nil && callbackLatencyMs != nil
    }

    /// Records the node stop timestamp and optional Stop-phase LAN clock observation, computing
    /// drift in PPM when both Start and Stop observations exist.
    public mutating func recordStop(atNodeUTC: Date, stopClockObservation: PhoneClockObservation? = nil) {
        stoppedAtNodeUTC = atNodeUTC
        if let stopClockObservation {
            self.stopClockObservation = stopClockObservation
        }
        recomputeDriftPPM()
    }

    private mutating func recomputeDriftPPM() {
        guard let startObs = startClockObservation,
              let stopObs = stopClockObservation
        else { return }
        let spanSeconds = stopObs.observedAtControllerUTC.timeIntervalSince(startObs.observedAtControllerUTC)
        guard spanSeconds.isFinite, spanSeconds >= 1.0 else { return }
        let deltaOffsetMs = stopObs.offsetMs - startObs.offsetMs
        let ppm = (deltaOffsetMs / (spanSeconds * 1000.0)) * 1_000_000.0
        if ppm.isFinite {
            estimatedClockDriftPPM = ppm
        }
    }

    /// Best-available first-frame UTC for mapping controller-originated cue timestamps into clip time.
    public var referenceFirstFrameUTC: Date {
        firstFrameControllerUTC ?? firstFrameNodeUTC
    }

    /// Builds a `QuickTimeTimecodeStampRequest` for post-stop `tmcd` stamping when enabled by
    /// effective policy and backed by a Start LAN clock observation.
    ///
    /// Timecode honesty guarantee:
    /// - Requires valid first-frame `startPTS` synchronization (`hasVerifiedStartPTSAlignment`);
    ///   when alignment fell back to callback wall-clock time, marks source as `.cameraEstimated`
    ///   so `QuickTimeMovieStampingEngine` keeps it sidecar-only instead of authoring an inaccurate `tmcd`.
    /// - When `uncertaintyMs > 50 ms`, `QuickTimeMovieStampingEngine` automatically defers `tmcd`
    ///   to sidecar-only instead of fabricating an inaccurate embedded timecode track.
    public func makeTimecodeStampRequest(
        fps: Double,
        policy: PhoneNodeEffectiveMetadataPolicy,
        preferDropFrame: Bool = true
    ) -> QuickTimeTimecodeStampRequest? {
        guard policy.embedTimecode,
              let startObs = startClockObservation,
              startObs.phase == .start,
              let controllerFirstFrameUTC = firstFrameControllerUTC
        else {
            return nil
        }
        let rate = QuickTimeTimecodeRate.resolve(fps: fps, preferDropFrame: preferDropFrame)
        let startTC = Self.smpteTimecodeFromUTC(controllerFirstFrameUTC, rate: rate)
        let provenance: QuickTimeTimecodeSource = hasVerifiedStartPTSAlignment ? .clockSynced : .cameraEstimated
        return QuickTimeTimecodeStampRequest(
            startTimecode: startTC,
            rate: rate,
            source: provenance,
            uncertaintyMs: startObs.uncertaintyMs
        )
    }

    /// Converts a UTC timestamp's time-of-day into a valid `QuickTimeSMPTETimecode` for `rate`,
    /// guaranteed never to emit a skipped SMPTE drop-frame label.
    public static func smpteTimecodeFromUTC(
        _ date: Date,
        rate: QuickTimeTimecodeRate
    ) -> QuickTimeSMPTETimecode {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let comps = cal.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let secondsSinceMidnight = Double((comps.hour ?? 0) * 3600 + (comps.minute ?? 0) * 60 + (comps.second ?? 0))
            + Double(comps.nanosecond ?? 0) / 1_000_000_000.0
        let frameIndex = Int64((secondsSinceMidnight * rate.exactFramesPerSecond).rounded())
        return QuickTimeSMPTETimecode.fromFrameNumber(frameIndex, rate: rate)
    }
}

// MARK: - Idempotent UUID Cue Journal

/// Idempotent per-take cue journal maintained on the iPhone Camera Node.
/// Deduplicates cues strictly by UUID so repeated relays or reconnect reconciliations across
/// brief Wi-Fi drops never create duplicate chapters.
public struct PhoneNodeCueJournal: Codable, Equatable, Hashable, Sendable {
    private var cuesByID: [UUID: PhoneNodeCuePayload] = [:]

    public init(cues: [PhoneNodeCuePayload] = []) {
        for cue in cues {
            cuesByID[cue.id] = cue
        }
    }

    public var count: Int { cuesByID.count }
    public var isEmpty: Bool { cuesByID.isEmpty }

    /// Chronologically ordered list of all deduplicated cues.
    public var orderedCues: [PhoneNodeCuePayload] {
        cuesByID.values.sorted { lhs, rhs in
            if lhs.timestampUTC != rhs.timestampUTC {
                return lhs.timestampUTC < rhs.timestampUTC
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    /// Inserts or updates a cue by UUID. Returns `true` if newly inserted or modified.
    @discardableResult
    public mutating func upsert(_ cue: PhoneNodeCuePayload) -> Bool {
        if cuesByID[cue.id] == cue {
            return false
        }
        cuesByID[cue.id] = cue
        return true
    }

    /// Reconciles an entire controller cue list idempotently. Returns the count of newly inserted or updated cues.
    @discardableResult
    public mutating func reconcile(_ cues: [PhoneNodeCuePayload]) -> Int {
        var changed = 0
        for cue in cues where upsert(cue) {
            changed += 1
        }
        return changed
    }

    public mutating func clear() {
        cuesByID.removeAll(keepingCapacity: false)
    }

    /// Projects journaled cues into clip-relative `QuickTimeChapterMarker`s anchored to the exact
    /// first-frame UTC timestamp (`firstFrameControllerUTC` when clock-synced, else `firstFrameNodeUTC`).
    public func makeChapterMarkers(
        firstFrameUTC: Date,
        clipDurationSeconds: Double,
        policy: PhoneNodeEffectiveMetadataPolicy
    ) -> [QuickTimeChapterMarker] {
        guard policy.embedChapters, clipDurationSeconds.isFinite, clipDurationSeconds > 0 else {
            return []
        }

        var raw: [QuickTimeChapterMarker] = []
        for cue in orderedCues {
            guard cue.cueType != .badTake else { continue }
            guard policy.cuePreferences.includes(cueType: cue.cueType) else { continue }
            let offset = cue.timestampUTC.timeIntervalSince(firstFrameUTC)
            guard offset.isFinite, offset >= -0.25, offset < clipDurationSeconds - 0.01 else {
                continue
            }
            let clampedOffset = max(0, offset)
            let trimmed = cue.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let prefix = cue.cueType == .highlight ? "Highlight: "
                : (cue.cueType == .sloMo ? "Slo-Mo: " : "")
            let title: String
            if !prefix.isEmpty && !trimmed.lowercased().hasPrefix(prefix.lowercased()) {
                title = "\(prefix)\(trimmed)"
            } else {
                title = trimmed
            }
            raw.append(QuickTimeChapterMarker(startSeconds: clampedOffset, title: title))
        }

        raw.sort { $0.startSeconds < $1.startSeconds }
        var deduped: [QuickTimeChapterMarker] = []
        for ch in raw where !ch.title.isEmpty {
            if let last = deduped.last, abs(ch.startSeconds - last.startSeconds) < 0.05 {
                deduped[deduped.count - 1] = ch
            } else {
                deduped.append(ch)
            }
        }
        return deduped
    }
}

// MARK: - Pre-Roll `movieOutput.metadata` Builder

#if canImport(AVFoundation)
/// Synchronous, non-throwing builder for static pre-roll `AVCaptureMovieFileOutput.metadata`.
///
/// Hard safety & privacy guarantees:
/// - Runs in microseconds before `startRecording(to:recordingDelegate:)` — never delays recording.
/// - Respects fail-closed conjunction of controller policy AND local node consent.
/// - NEVER writes raw node UUID, MAC address, IP address, or unconsented GPS coordinates.
public enum PhoneNodeQuickTimeMetadataBuilder {
    public static func buildStudioMetadata(
        takeContext: PhoneNodeTakeContext?,
        localConsent: PhoneNodeLocalMetadataConsent,
        deviceDisplayName: String,
        originalFileName: String? = nil
    ) -> QuickTimeStudioMetadata? {
        let policy = PhoneNodeEffectiveMetadataPolicy.resolve(
            controllerPolicy: takeContext?.metadataPolicy,
            localConsent: localConsent
        )
        let explicitAlias = PhoneNodeTakeContext.sanitizeSafeIdentifier(takeContext?.cameraAlias)
        let fallbackNameAlias = policy.embedCameraName
            ? (PhoneNodeTakeContext.sanitizeSafeIdentifier(takeContext?.cameraNickname)
                ?? PhoneNodeTakeContext.sanitizeSafeIdentifier(deviceDisplayName))
            : nil
        let alias = policy.embedCameraAlias ? (explicitAlias ?? fallbackNameAlias) : nil
        let cameraName = policy.embedCameraName
            ? (takeContext?.cameraNickname ?? deviceDisplayName)
            : nil
        let angle: String? = {
            if policy.embedRole && policy.embedCameraName {
                if let role = takeContext?.cameraRole, !role.isEmpty, let name = cameraName {
                    return "\(role) — \(name)"
                }
                return takeContext?.cameraRole ?? cameraName
            } else if policy.embedRole {
                return takeContext?.cameraRole
            } else if policy.embedCameraName {
                return cameraName
            }
            return nil
        }()
        let shot = (policy.embedTakeNumber ? takeContext?.takeNumber : nil)
            .map { String(format: "T%03d", $0) }
        let scene = policy.embedScene ? takeContext?.scene : nil
        let reel: String? = {
            guard policy.embedShowTitle, let showTitle = takeContext?.showTitle, !showTitle.isEmpty else {
                return alias
            }
            let compact = showTitle.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" }
            let token = String(compact).split(separator: "_", omittingEmptySubsequences: true).joined(separator: "_")
            let prefix = String(token.prefix(24))
            if let alias, !alias.isEmpty {
                return prefix.isEmpty ? alias : "\(prefix)_\(alias)"
            }
            return prefix.isEmpty ? nil : prefix
        }()

        let studio = QuickTimeStudioMetadata(
            reel: reel,
            scene: scene,
            shot: shot,
            angle: angle,
            cameraName: cameraName,
            cameraIdentifier: alias,
            originalFileName: originalFileName
        )
        if studio.reel == nil && studio.scene == nil && studio.shot == nil
            && studio.angle == nil && studio.cameraName == nil && studio.cameraIdentifier == nil
        {
            return nil
        }
        return studio
    }

    public static func makePreRollMetadataItems(
        takeContext: PhoneNodeTakeContext?,
        localConsent: PhoneNodeLocalMetadataConsent,
        deviceDisplayName: String,
        deviceModelName: String,
        optics: PhoneNodeOpticsSnapshot? = nil,
        createdAtUTC: Date = Date()
    ) -> [AVMetadataItem] {
        let policy = PhoneNodeEffectiveMetadataPolicy.resolve(
            controllerPolicy: takeContext?.metadataPolicy,
            localConsent: localConsent
        )
        var items: [AVMetadataItem] = []

        // 1. Common Title
        var titleParts: [String] = []
        if policy.embedShowTitle, let showTitle = takeContext?.showTitle, !showTitle.isEmpty {
            titleParts.append(showTitle)
        }
        if policy.embedTakeNumber, let takeNum = takeContext?.takeNumber {
            titleParts.append("Take \(takeNum)")
        }
        let camLabel: String? = {
            let name = takeContext?.cameraNickname ?? deviceDisplayName
            let role = takeContext?.cameraRole
            if policy.embedRole && policy.embedCameraName {
                if let role, !role.isEmpty { return "\(role) — \(name)" }
                return name
            } else if policy.embedCameraName {
                return name
            } else if policy.embedRole, let role, !role.isEmpty {
                return role
            }
            return nil
        }()
        if let camLabel, !camLabel.isEmpty {
            titleParts.append(camLabel)
        }
        if !titleParts.isEmpty {
            let item = AVMutableMetadataItem()
            item.identifier = .commonIdentifierTitle
            item.value = titleParts.joined(separator: " — ") as NSString
            items.append(item)
        }

        // 2. Common Description (static take identity, scene, alias, model, opt-in venue, optics)
        var descParts: [String] = []
        if policy.embedTakeNumber, let takeNum = takeContext?.takeNumber {
            descParts.append("Take: \(takeNum)")
        }
        if policy.embedScene, let scene = takeContext?.scene, !scene.isEmpty {
            descParts.append("Scene: \(scene)")
        }
        if policy.embedCameraAlias,
           let alias = PhoneNodeTakeContext.sanitizeSafeIdentifier(takeContext?.cameraAlias)
        {
            descParts.append("Camera Alias: \(alias)")
        }
        if policy.embedModel, !deviceModelName.isEmpty {
            descParts.append("Camera: \(deviceModelName)")
        }
        if policy.embedManualVenueLabel,
           let venue = takeContext?.metadataPolicy?.manualVenueLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !venue.isEmpty
        {
            descParts.append("Venue: \(venue)")
        }
        if let filteredOptics = optics?.filtered(for: policy.opticsLevel),
           let opticsText = filteredOptics.compactDescriptionSummary
        {
            descParts.append("Optics: \(opticsText)")
        }
        if !descParts.isEmpty {
            let item = AVMutableMetadataItem()
            item.identifier = .commonIdentifierDescription
            item.value = descParts.joined(separator: " | ") as NSString
            items.append(item)
        }

        // 3. Creation Date UTC
        if policy.embedCreationUTC {
            let item = AVMutableMetadataItem()
            item.identifier = .commonIdentifierCreationDate
            item.value = ShowTakeISO8601Codec.formatWholeSeconds(createdAtUTC) as NSString
            items.append(item)
        }

        // 4. QuickTime Software & Model
        let software = AVMutableMetadataItem()
        software.identifier = .quickTimeMetadataSoftware
        software.value = "StageCam" as NSString
        items.append(software)

        if policy.embedModel, !deviceModelName.isEmpty {
            let model = AVMutableMetadataItem()
            model.identifier = .quickTimeMetadataModel
            model.value = deviceModelName as NSString
            items.append(model)
        }

        // 5. ProApps Studio Keys & Sanitized Human-Readable Camera Identifier (NEVER raw UUID/MAC/IP)
        if let studio = buildStudioMetadata(
            takeContext: takeContext,
            localConsent: localConsent,
            deviceDisplayName: deviceDisplayName
        ) {
            func appendQTKey(_ key: String, _ value: String?) {
                guard let value, !value.isEmpty else { return }
                let item = AVMutableMetadataItem()
                item.keySpace = .quickTimeMetadata
                item.key = key as NSString
                item.dataType = kCMMetadataBaseDataType_UTF8 as String
                item.value = value as NSString
                items.append(item)
            }
            appendQTKey("com.apple.proapps.studio.reel", studio.reel)
            appendQTKey("com.apple.proapps.studio.scene", studio.scene)
            appendQTKey("com.apple.proapps.studio.shot", studio.shot)
            appendQTKey("com.apple.proapps.studio.angle", studio.angle)
            appendQTKey("com.apple.proapps.mio.cameraName", studio.cameraName)
            if let safeIdentifier = PhoneNodeTakeContext.sanitizeSafeIdentifier(studio.cameraIdentifier) {
                appendQTKey("com.apple.quicktime.camera.identifier", safeIdentifier)
            }
        }

        return items
    }
}
#endif

// MARK: - Durable Local Per-Take JSON Sidecar

/// Post-stop stamping lifecycle recorded in each take's local sidecar.
public enum PhoneNodeStampingStatus: String, Codable, Equatable, Hashable, Sendable {
    case pending
    case stamped
    case skipped
    case failed
}

/// Durable local per-take JSON sidecar stored alongside each recorded `.mov` on the iPhone Camera
/// Node (`<clipStem>.stagecam-node.json`) so every recording remains independently identifiable
/// even if controller Wi-Fi drops completely mid-take.
///
/// Privacy invariant: NEVER persists raw node UUID, MAC, IP, SSID, audio port UID, or unconsented GPS.
public struct PhoneNodeLocalSidecar: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let sidecarExtension = "stagecam-node.json"

    public var schemaVersion: Int
    public var takeID: UUID
    public var clipFileName: String
    public var stampedClipFileName: String?
    public var stampingStatus: PhoneNodeStampingStatus
    public var stampingError: String?
    public var timecodeOutcomeSummary: String?
    public var deviceDisplayName: String
    public var deviceModelName: String
    public var osVersion: String
    public var resolution: PresetResolution
    public var frameRate: Double
    public var movieFragmentIntervalSeconds: Double
    public var takeContext: PhoneNodeTakeContext?
    public var timing: PhoneNodeTimingRecord
    public var optics: PhoneNodeOpticsSnapshot?
    public var audioRoute: PhoneNodeAudioRouteSnapshot?
    public var cues: [PhoneNodeCuePayload]
    public var localConsent: PhoneNodeLocalMetadataConsent
    public var studioMetadata: QuickTimeStudioMetadata?
    public var updatedAtUTC: Date

    public init(
        schemaVersion: Int = PhoneNodeLocalSidecar.currentSchemaVersion,
        takeID: UUID,
        clipFileName: String,
        stampedClipFileName: String? = nil,
        stampingStatus: PhoneNodeStampingStatus = .pending,
        stampingError: String? = nil,
        timecodeOutcomeSummary: String? = nil,
        deviceDisplayName: String,
        deviceModelName: String,
        osVersion: String,
        resolution: PresetResolution,
        frameRate: Double,
        movieFragmentIntervalSeconds: Double,
        takeContext: PhoneNodeTakeContext? = nil,
        timing: PhoneNodeTimingRecord,
        optics: PhoneNodeOpticsSnapshot? = nil,
        audioRoute: PhoneNodeAudioRouteSnapshot? = nil,
        cues: [PhoneNodeCuePayload] = [],
        localConsent: PhoneNodeLocalMetadataConsent = .default,
        studioMetadata: QuickTimeStudioMetadata? = nil,
        updatedAtUTC: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.takeID = takeID
        self.clipFileName = clipFileName
        self.stampedClipFileName = stampedClipFileName
        self.stampingStatus = stampingStatus
        self.stampingError = stampingError
        self.timecodeOutcomeSummary = timecodeOutcomeSummary
        self.deviceDisplayName = deviceDisplayName
        self.deviceModelName = deviceModelName
        self.osVersion = osVersion
        self.resolution = resolution
        self.frameRate = frameRate
        self.movieFragmentIntervalSeconds = movieFragmentIntervalSeconds
        let resolvedPolicy = PhoneNodeEffectiveMetadataPolicy.resolve(
            controllerPolicy: takeContext?.metadataPolicy,
            localConsent: localConsent
        )
        self.takeContext = takeContext?.sanitized(for: resolvedPolicy)
        self.timing = timing
        self.optics = optics
        self.audioRoute = audioRoute
        self.cues = cues
        self.localConsent = localConsent
        self.studioMetadata = studioMetadata
        self.updatedAtUTC = updatedAtUTC
    }

    public var effectivePolicy: PhoneNodeEffectiveMetadataPolicy {
        PhoneNodeEffectiveMetadataPolicy.resolve(
            controllerPolicy: takeContext?.metadataPolicy,
            localConsent: localConsent
        )
    }

    /// Reconstructs a `ShowTakeSidecar`, `TakeCameraRecord`, and `VideoMetadataPreferences` directly
    /// from this persisted local sidecar so post-stop stamping (including crash-recovery retries on
    /// next launch) succeeds even when no controller is connected.
    public func makeStampingInputs(
        timecodeRequest: QuickTimeTimecodeStampRequest?
    ) -> (take: ShowTakeSidecar, camera: TakeCameraRecord, preferences: VideoMetadataPreferences) {
        let policy = effectivePolicy
        let venueLabel = policy.embedManualVenueLabel ? takeContext?.metadataPolicy?.manualVenueLabel : nil
        let prefs = policy.asVideoMetadataPreferences(manualVenueLabel: venueLabel)
        let firstFrameUTC = timing.referenceFirstFrameUTC
        let cameraID = takeID
        let camName = policy.embedCameraName ? (takeContext?.cameraNickname ?? deviceDisplayName) : ""
        let camRole = policy.embedRole ? (takeContext?.cameraRole ?? "") : ""
        let explicitAlias = PhoneNodeTakeContext.sanitizeSafeIdentifier(takeContext?.cameraAlias)
        let fallbackNameAlias = policy.embedCameraName
            ? PhoneNodeTakeContext.sanitizeSafeIdentifier(camName)
            : nil
        let safeAlias = policy.embedCameraAlias ? (explicitAlias ?? fallbackNameAlias) : nil
        let verifiedTCString = (timecodeRequest?.isEligibleForEmbeddedTrack == true)
            ? timecodeRequest?.startTimecode.formatted
            : nil
        let camera = TakeCameraRecord(
            cameraID: cameraID,
            nickname: camName,
            role: camRole,
            modelName: deviceModelName,
            firmwareVersion: osVersion,
            frameRate: frameRate,
            timecodeAtStart: verifiedTCString,
            startedAtUTC: firstFrameUTC,
            stoppedAtUTC: timing.stoppedAtNodeUTC,
            confirmedStart: true,
            confirmedStop: timing.stoppedAtNodeUTC != nil,
            cameraAlias: safeAlias,
            timecodeSource: timecodeRequest?.source,
            timecodeUncertaintyMs: timecodeRequest?.uncertaintyMs,
            originalFileName: clipFileName,
            exportedFileName: stampedClipFileName
        )
        let markers = cues.map { $0.asShowCueMarker(relativeTo: firstFrameUTC) }
        let policySnapshot = TakeMetadataPolicySnapshot(
            profile: prefs.resolvedProfile,
            identity: prefs.identity,
            sync: prefs.sync,
            cues: prefs.cues,
            cameraAudio: prefs.cameraAudio,
            output: prefs.output,
            locationTaggingEnabled: false,
            embedGPSInVideo: false,
            venueName: prefs.sensitive.venueName,
            manualVenueLabel: prefs.sensitive.activeVenueLabel,
            compassHeading: false,
            motionLog: false,
            capturedAtUTC: firstFrameUTC
        )
        let take = ShowTakeSidecar(
            id: takeID,
            showTitle: policy.embedShowTitle ? (takeContext?.showTitle ?? "") : "",
            startedAtUTC: firstFrameUTC,
            stoppedAtUTC: timing.stoppedAtNodeUTC,
            locationTaggingEnabled: false,
            cameras: [camera],
            markers: markers,
            showID: takeContext?.showID,
            takeNumber: policy.embedTakeNumber ? takeContext?.takeNumber : nil,
            scene: policy.embedScene ? takeContext?.scene : nil,
            metadataPolicy: policySnapshot
        )
        return (take, camera, prefs)
    }
}

/// Atomic file store for `PhoneNodeLocalSidecar` files written next to recorded `.mov` clips.
public enum PhoneNodeLocalSidecarStore {
    public static func sidecarURL(forMovieURL movieURL: URL) -> URL {
        let dir = movieURL.deletingLastPathComponent()
        let stem = movieURL.deletingPathExtension().lastPathComponent
        return dir.appendingPathComponent("\(stem).\(PhoneNodeLocalSidecar.sidecarExtension)")
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            try container.encode(ShowTakeISO8601Codec.formatFractional(date))
        }
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            if let iso = try? container.decode(String.self),
               let parsed = ShowTakeISO8601Codec.parse(iso)
            {
                return parsed
            }
            if let refSeconds = try? container.decode(Double.self), refSeconds.isFinite {
                return Date(timeIntervalSinceReferenceDate: refSeconds)
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected ISO-8601 date string or reference timestamp."
            )
        }
        return decoder
    }

    public static func save(_ sidecar: PhoneNodeLocalSidecar, forMovieURL movieURL: URL) throws {
        let targetURL = sidecarURL(forMovieURL: movieURL)
        let dir = targetURL.deletingLastPathComponent()
        try StorageProtection.ensureDirectory(at: dir, excludeFromBackup: true, protect: true)
        let data = try makeEncoder().encode(sidecar)
        try StorageProtection.writeProtectedAtomically(data, to: targetURL)
        try? StorageProtection.setExcludedFromBackup(true, at: targetURL)
    }

    public static func load(forMovieURL movieURL: URL) throws -> PhoneNodeLocalSidecar? {
        let targetURL = sidecarURL(forMovieURL: movieURL)
        guard FileManager.default.fileExists(atPath: targetURL.path) else { return nil }
        let data = try Data(contentsOf: targetURL)
        return try makeDecoder().decode(PhoneNodeLocalSidecar.self, from: data)
    }

    public static func remove(forMovieURL movieURL: URL) {
        let targetURL = sidecarURL(forMovieURL: movieURL)
        if FileManager.default.fileExists(atPath: targetURL.path) {
            try? FileManager.default.removeItem(at: targetURL)
        }
    }
}

// MARK: - Post-Stop Stamping Coordinator (Crash-Safe Isolated Copy + Launch Retry)

/// Coordinates post-stop QuickTime `.mov` stamping (`tmcd` + `chap` + ProApps studio metadata)
/// for iPhone Camera Node recordings using the shared `QuickTimeStampingQueue` and
/// `PendingStampIndexStore`.
///
/// Hard crash-safety guarantees:
/// - Runs strictly AFTER `AVCaptureMovieFileOutput` finishes closing the raw `.mov`.
/// - ALWAYS stamps onto an isolated destination copy (`<stem>_stamped.mov`), NEVER mutating the
///   raw `.mov` in place — force-killing during recording or stamping ALWAYS leaves a valid playable `.mov`.
/// - Pauses immediately when a new recording begins or device thermal state hits `.serious`/`.critical`.
/// - Persists `pending-stamps.json` so any stamp interrupted by force-kill automatically resumes on next launch.
public actor PhoneNodePostStopStamper {
    public let recordingsDirectory: URL
    private let queue: QuickTimeStampingQueue
    private let outcomeTracker = LockedStampOutcomeTracker()

    public init(
        recordingsDirectory: URL,
        isRecordingActive: @escaping @Sendable () async -> Bool = defaultQuickTimeStampingNotRecording,
        thermalStateProvider: @escaping @Sendable () -> ProcessInfo.ThermalState = defaultQuickTimeStampingThermalState,
        executor: @escaping QuickTimeStampExecutor = defaultQuickTimeStampExecute
    ) throws {
        self.recordingsDirectory = recordingsDirectory
        let tracker = outcomeTracker
        let wrappedExecutor: QuickTimeStampExecutor = { src, dst, req in
            let result = try await executor(src, dst, req)
            tracker.record(result.timecodeOutcome, forDestinationFileName: dst.lastPathComponent)
            return result
        }
        self.queue = try QuickTimeStampingQueue(
            baseDirectory: recordingsDirectory,
            isRecordingActive: isRecordingActive,
            thermalStateProvider: thermalStateProvider,
            executor: wrappedExecutor
        )
    }

    public static func stampedFileName(forRawFileName rawFileName: String) -> String {
        let stem = (rawFileName as NSString).deletingPathExtension
        let ext = (rawFileName as NSString).pathExtension
        let safeExt = ext.isEmpty ? "mov" : ext
        return "\(stem)_stamped.\(safeExt)"
    }

    public func pendingEntries() async -> [PendingStampEntry] {
        await queue.pendingEntries()
    }

    /// Enqueues a newly finalized raw `.mov` clip for isolated post-stop QuickTime stamping.
    /// Returns the persisted `PendingStampEntry`, or `nil` if the file doesn't exist.
    @discardableResult
    public func enqueuePostStopStamp(
        rawMovieURL: URL,
        sidecar: PhoneNodeLocalSidecar,
        clipDurationSeconds: Double
    ) async throws -> PendingStampEntry? {
        guard FileManager.default.fileExists(atPath: rawMovieURL.path) else {
            return nil
        }

        let policy = sidecar.effectivePolicy
        let timecodeRequest = sidecar.timing.makeTimecodeStampRequest(
            fps: sidecar.frameRate,
            policy: policy
        )
        let journal = PhoneNodeCueJournal(cues: sidecar.cues)
        let chapters = journal.makeChapterMarkers(
            firstFrameUTC: sidecar.timing.referenceFirstFrameUTC,
            clipDurationSeconds: clipDurationSeconds,
            policy: policy
        )

        let rawFileName = rawMovieURL.lastPathComponent
        let destFileName = Self.stampedFileName(forRawFileName: rawFileName)

        // Pass an explicitly empty `QuickTimeStudioMetadata()` when identity metadata is suppressed
        // so `QuickTimeMovieStampingEngine` never synthesizes fallback ProApps studio keys from the
        // camera record when `studioMetadata == nil`.
        let effectiveStudioMetadata = sidecar.studioMetadata ?? QuickTimeStudioMetadata()
        let opticsSummary = sidecar.optics?.filtered(for: policy.opticsLevel)?.compactDescriptionSummary

        let entry = PendingStampEntry(
            id: sidecar.takeID.uuidString,
            sourceRelativePath: rawFileName,
            destinationRelativePath: destFileName,
            originalFileName: rawFileName,
            takeID: sidecar.takeID,
            cameraID: sidecar.takeID,
            allowGPSInVideo: policy.embedGPSInVideo,
            timecodeRequest: timecodeRequest,
            chapters: chapters,
            studioMetadata: effectiveStudioMetadata,
            opticsSummary: opticsSummary
        )

        var updatedSidecar = sidecar
        updatedSidecar.stampingStatus = .pending
        updatedSidecar.stampingError = nil
        if let tcReq = timecodeRequest, let reason = tcReq.sidecarOnlyReason {
            updatedSidecar.timecodeOutcomeSummary = reason
        }
        updatedSidecar.updatedAtUTC = Date()
        try? PhoneNodeLocalSidecarStore.save(updatedSidecar, forMovieURL: rawMovieURL)

        try await queue.enqueue(entry)
        return entry
    }

    /// Immediately pauses/cancels any active post-stop stamping because a new recording is starting.
    public func pauseForRecording() async {
        try? await queue.pauseForRecording()
    }

    /// Immediately pauses/cancels any active post-stop stamping because thermal pressure rose to
    /// `.serious` or `.critical`, retaining the job cleanly in `pending-stamps.json`.
    public func pauseForThermal() async {
        try? await queue.pauseForThermal()
    }

    /// Cancels and removes any queued or active stamp entry associated with `rawFileName`
    /// before the operator deletes the clip.
    public func cancelAndRemove(forRawFileName rawFileName: String) async {
        try? await queue.cancelAndRemove(sourceRelativePath: rawFileName)
    }

    /// Recovers any finalized `.stagecam-node.json` sidecars still marked `.pending` whose clip
    /// was never written to `pending-stamps.json`, OR whose stamped `.mov` already finished
    /// before a crash stopped the sidecar status update.
    public func recoverFinalizedPendingSidecars() async {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: recordingsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let existingEntries = await queue.pendingEntries()
        let queuedSources = Set(existingEntries.map(\.sourceRelativePath))
        let suffix = ".\(PhoneNodeLocalSidecar.sidecarExtension)"

        for file in files where file.lastPathComponent.hasSuffix(suffix) {
            let stem = String(file.lastPathComponent.dropLast(suffix.count))
            let rawURL = recordingsDirectory.appendingPathComponent("\(stem).mov")
            guard FileManager.default.fileExists(atPath: rawURL.path) else { continue }
            guard !queuedSources.contains(rawURL.lastPathComponent) else { continue }
            guard var sidecar = try? PhoneNodeLocalSidecarStore.load(forMovieURL: rawURL),
                  sidecar.stampingStatus == .pending,
                  let stoppedUTC = sidecar.timing.stoppedAtNodeUTC
            else { continue }

            let stampedName = Self.stampedFileName(forRawFileName: rawURL.lastPathComponent)
            let stampedURL = recordingsDirectory.appendingPathComponent(stampedName)
            if FileManager.default.fileExists(atPath: stampedURL.path) {
                // Reconcile crash between queue removal and sidecar update: verify the stamped
                // movie is playable and repair sidecar status, or discard and re-enqueue if corrupt.
                var stampedPlayable = false
                #if canImport(AVFoundation)
                let stampedAsset = AVURLAsset(url: stampedURL)
                if let dur = try? await stampedAsset.load(.duration).seconds,
                   dur.isFinite, dur > 0,
                   let tracks = try? await stampedAsset.load(.tracks),
                   !tracks.isEmpty
                {
                    stampedPlayable = true
                }
                #else
                stampedPlayable = true
                #endif
                if stampedPlayable {
                    sidecar.stampedClipFileName = stampedName
                    sidecar.stampingStatus = .stamped
                    sidecar.stampingError = nil
                    sidecar.updatedAtUTC = Date()
                    try? PhoneNodeLocalSidecarStore.save(sidecar, forMovieURL: rawURL)
                    continue
                } else {
                    try? FileManager.default.removeItem(at: stampedURL)
                }
            }

            let fallbackDuration = max(0.1, stoppedUTC.timeIntervalSince(sidecar.timing.firstFrameNodeUTC))
            #if canImport(AVFoundation)
            let asset = AVURLAsset(url: rawURL)
            let loadedDuration = (try? await asset.load(.duration).seconds) ?? fallbackDuration
            let effectiveDuration = (loadedDuration.isFinite && loadedDuration > 0) ? loadedDuration : fallbackDuration
            #else
            let effectiveDuration = fallbackDuration
            #endif
            _ = try? await enqueuePostStopStamp(
                rawMovieURL: rawURL,
                sidecar: sidecar,
                clipDurationSeconds: effectiveDuration
            )
        }
    }

    /// Drains queued post-stop stamps serially when idle and thermally safe, reconstructing take
    /// context from persisted `.stagecam-node.json` sidecars so crash-recovered jobs succeed offline.
    @discardableResult
    public func drainIfSafe() async -> QuickTimeStampingQueue.DrainOutcome {
        await recoverFinalizedPendingSidecars()
        let entriesBefore = await queue.pendingEntries()
        guard !entriesBefore.isEmpty else { return .idle }

        var takesByID: [UUID: ShowTakeSidecar] = [:]
        var sidecarsByEntryID: [String: (movieURL: URL, sidecar: PhoneNodeLocalSidecar)] = [:]

        for entry in entriesBefore {
            let movieURL = recordingsDirectory.appendingPathComponent(entry.sourceRelativePath)
            if let sidecar = try? PhoneNodeLocalSidecarStore.load(forMovieURL: movieURL) {
                sidecarsByEntryID[entry.id] = (movieURL, sidecar)
                let inputs = sidecar.makeStampingInputs(timecodeRequest: entry.timecodeRequest)
                if let takeID = entry.takeID {
                    takesByID[takeID] = inputs.take
                }
            }
        }

        let outcome: QuickTimeStampingQueue.DrainOutcome
        do {
            outcome = try await queue.processPending(
                takesByID: takesByID,
                preferences: nil
            )
        } catch {
            return .idle
        }

        // Update persisted companion sidecars for entries that completed or failed during this drain.
        let entriesAfter = await queue.pendingEntries()
        let remainingByID = Dictionary(uniqueKeysWithValues: entriesAfter.map { ($0.id, $0) })

        for entry in entriesBefore {
            guard var record = sidecarsByEntryID[entry.id] else { continue }
            // Never recreate a deleted sidecar if the operator removed the raw clip mid-drain.
            guard FileManager.default.fileExists(atPath: record.movieURL.path) else {
                outcomeTracker.take(forDestinationFileName: entry.destinationRelativePath)
                continue
            }
            if let stillPending = remainingByID[entry.id] {
                if stillPending.status == .failed {
                    record.sidecar.stampingStatus = .failed
                    record.sidecar.stampingError = stillPending.lastError
                    record.sidecar.updatedAtUTC = Date()
                    try? PhoneNodeLocalSidecarStore.save(record.sidecar, forMovieURL: record.movieURL)
                }
            } else {
                let destURL = recordingsDirectory.appendingPathComponent(entry.destinationRelativePath)
                let actualOutcome = outcomeTracker.take(forDestinationFileName: entry.destinationRelativePath)
                if FileManager.default.fileExists(atPath: destURL.path) {
                    record.sidecar.stampedClipFileName = entry.destinationRelativePath
                    record.sidecar.stampingStatus = .stamped
                    record.sidecar.stampingError = nil
                    if let actualOutcome {
                        record.sidecar.timecodeOutcomeSummary = Self.formatTimecodeOutcome(
                            actualOutcome,
                            uncertaintyMs: entry.timecodeRequest?.uncertaintyMs
                        )
                    }
                    record.sidecar.updatedAtUTC = Date()
                    try? PhoneNodeLocalSidecarStore.save(record.sidecar, forMovieURL: record.movieURL)
                }
            }
        }

        return outcome
    }

    private static func formatTimecodeOutcome(
        _ outcome: QuickTimeTimecodeStampOutcome,
        uncertaintyMs: Double?
    ) -> String? {
        switch outcome {
        case .noneRequested:
            return nil
        case .authoredNewTrack(let startTC, let rate, _):
            if let unc = uncertaintyMs, unc.isFinite {
                return "Authored tmcd \(startTC.formatted) (\(rate.rawValue), ±\(String(format: "%.1f", unc))ms)"
            }
            return "Authored tmcd \(startTC.formatted) (\(rate.rawValue))"
        case .preservedExistingNative(let frame):
            if let frame {
                return "Preserved existing native tmcd (start frame \(frame))"
            }
            return "Preserved existing native tmcd"
        case .deferredToSidecarOnly(_, _, let reason):
            return reason
        }
    }
}

private final class LockedStampOutcomeTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [String: QuickTimeTimecodeStampOutcome] = [:]

    func record(_ outcome: QuickTimeTimecodeStampOutcome, forDestinationFileName fileName: String) {
        lock.withLock {
            outcomes[fileName] = outcome
        }
    }

    @discardableResult
    func take(forDestinationFileName fileName: String) -> QuickTimeTimecodeStampOutcome? {
        lock.withLock {
            outcomes.removeValue(forKey: fileName)
        }
    }
}
