import Foundation
import Insta360Protocol
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

// MARK: - Core Status & Firmware-Gating Types

/// Indicates which capability layers contributed to a resolved `CameraFeatureProfile`.
public enum CameraFeatureProfileSource: String, Codable, CaseIterable, Hashable, Sendable {
    /// Layer 1: bundled `camera-catalog.json` defaults (available even offline).
    case catalog
    /// Layer 2: driver / OpenCine capability profiles (`DJICaptureCapabilityProfile`, `LunaModel`, `ZoomBTA1GATTProfile`, etc.).
    case driver
    /// Layer 3: live runtime hardware probes (phone lenses, active shooting mode/resolution/color, live firmware/zoom clamp).
    case liveRuntime

    public var displayName: String {
        switch self {
        case .catalog: "Catalog"
        case .driver: "Driver"
        case .liveRuntime: "Live"
        }
    }
}

/// Origin of the effective firmware version evaluated against firmware-gated capability rules.
public enum FirmwareVersionSource: String, Codable, Equatable, Hashable, Sendable {
    case liveTelemetry
    case lastSeenInventory
    case recordedWhenTested
    case unknown

    public var displayName: String {
        switch self {
        case .liveTelemetry: "Live Telemetry"
        case .lastSeenInventory: "Last Seen"
        case .recordedWhenTested: "Recorded at Test"
        case .unknown: "Unknown"
        }
    }
}

/// Honest support and write-verification state for one normalized camera capability.
public enum CameraFeatureState: Equatable, Hashable, Sendable {
    /// Hardware and active driver support this feature (verified writable or confirmed active).
    case supported(detail: String? = nil)
    /// Hardware/catalog supports this feature, or telemetry is read-only, while remote writes are not active.
    case readOnly(reason: String)
    /// Hardware/catalog declares the feature, but remote wire bytes or per-body behavior are not yet verified.
    case unverified(reason: String)
    /// Temporarily unavailable due to live shooting mode, resolution, color profile, playback, or recording state.
    case modeLimited(reason: String)
    /// Blocked because the camera's known firmware is below the required version (or confirmed firmware is mandatory).
    case firmwareRequired(minimumVersion: String, currentVersion: String?, reason: String)
    /// Hardware does not support this feature.
    case unsupported(reason: String? = nil)

    /// `true` only when remote interactive control/use is verified and currently permitted.
    public var isInteractive: Bool {
        if case .supported = self { return true }
        return false
    }

    /// `true` when the feature exists on hardware (even if currently read-only, mode-limited, or unverified).
    public var isPresentOnHardware: Bool {
        if case .unsupported = self { return false }
        return true
    }

    public var badgeLabel: String {
        switch self {
        case .supported: "Supported"
        case .readOnly: "Read-Only"
        case .unverified: "Unverified"
        case .modeLimited: "Mode-Limited"
        case .firmwareRequired: "FW Required"
        case .unsupported: "Unsupported"
        }
    }

    public var detailText: String? {
        switch self {
        case .supported(let detail): detail
        case .readOnly(let reason): reason
        case .unverified(let reason): reason
        case .modeLimited(let reason): reason
        case .firmwareRequired(_, _, let reason): reason
        case .unsupported(let reason): reason
        }
    }
}

/// Declarative firmware-version gate attached to a capability descriptor or zoom stop.
public struct FeatureFirmwareRequirement: Codable, Equatable, Hashable, Sendable {
    /// Minimum dotted numeric firmware version required (e.g. `"01.02.1149"`).
    public let minimumFirmware: String
    /// When `true`, unknown/unreported firmware blocks the feature until confirmed at or above `minimumFirmware`.
    /// When `false` (default), unknown firmware allows optimistic probing with `unknownFirmwareNote`.
    public let requiresConfirmedFirmware: Bool
    /// Advisory note surfaced when firmware is unknown or non-comparable.
    public let unknownFirmwareNote: String?

    public init(
        minimumFirmware: String,
        requiresConfirmedFirmware: Bool = false,
        unknownFirmwareNote: String? = nil
    ) {
        self.minimumFirmware = minimumFirmware.trimmingCharacters(in: .whitespacesAndNewlines)
        self.requiresConfirmedFirmware = requiresConfirmedFirmware
        self.unknownFirmwareNote = unknownFirmwareNote
    }

    /// Evaluates `effectiveFirmware` against this requirement using `FirmwareCatalog.compareStrictNumericVersions`.
    public func evaluate(effectiveFirmware: String?) -> FeatureFirmwareEvaluation {
        let cleaned = effectiveFirmware?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let current = cleaned, !current.isEmpty else {
            if requiresConfirmedFirmware {
                return .unknownBlocked(
                    minimumFirmware: minimumFirmware,
                    reason: "Requires confirmed firmware \(minimumFirmware) or newer (current firmware unknown)."
                )
            }
            return .unknownAllowed(
                note: unknownFirmwareNote ?? "Requires firmware \(minimumFirmware) or newer."
            )
        }

        guard let order = FirmwareCatalog.compareStrictNumericVersions(current, minimumFirmware) else {
            if requiresConfirmedFirmware {
                return .unknownBlocked(
                    minimumFirmware: minimumFirmware,
                    reason: "Requires firmware \(minimumFirmware) or newer (current '\(current)' cannot be compared)."
                )
            }
            return .unknownAllowed(
                note: unknownFirmwareNote ?? "Requires firmware \(minimumFirmware) or newer (current: \(current))."
            )
        }

        switch order {
        case .orderedAscending:
            return .belowMinimum(
                currentFirmware: current,
                minimumFirmware: minimumFirmware,
                reason: "Requires firmware \(minimumFirmware) or newer (current: \(current))."
            )
        case .orderedSame, .orderedDescending:
            return .satisfied(currentFirmware: current)
        }
    }

    /// Applies this firmware requirement to a `CameraFeatureState` without downgrading `.unsupported`.
    public func apply(to state: CameraFeatureState, effectiveFirmware: String?) -> CameraFeatureState {
        if case .unsupported = state {
            return state
        }
        switch evaluate(effectiveFirmware: effectiveFirmware) {
        case .satisfied:
            return state
        case .belowMinimum(let current, let minimum, let reason):
            return .firmwareRequired(minimumVersion: minimum, currentVersion: current, reason: reason)
        case .unknownBlocked(let minimum, let reason):
            return .firmwareRequired(minimumVersion: minimum, currentVersion: effectiveFirmware, reason: reason)
        case .unknownAllowed(let note):
            if case .supported(let existing) = state, let note, !note.isEmpty {
                let merged = existing.map { "\($0) · \(note)" } ?? note
                return .supported(detail: merged)
            }
            return state
        }
    }
}

/// Evaluation result of a `FeatureFirmwareRequirement` against the resolved camera firmware.
public enum FeatureFirmwareEvaluation: Equatable, Hashable, Sendable {
    case satisfied(currentFirmware: String)
    case belowMinimum(currentFirmware: String, minimumFirmware: String, reason: String)
    case unknownAllowed(note: String?)
    case unknownBlocked(minimumFirmware: String, reason: String)

    public var isAllowed: Bool {
        switch self {
        case .satisfied, .unknownAllowed: true
        case .belowMinimum, .unknownBlocked: false
        }
    }

    public var blockReason: String? {
        switch self {
        case .belowMinimum(_, _, let reason), .unknownBlocked(_, let reason):
            reason
        case .satisfied, .unknownAllowed:
            nil
        }
    }

    public var advisoryNote: String? {
        if case .unknownAllowed(let note) = self { return note }
        return nil
    }
}

// MARK: - Normalized Zoom Stop & Feature Group Descriptors

/// One brand-neutral selectable zoom stop (physical optical lens OR digital/hybrid crop stop),
/// paired with live mode, resolution, color, and firmware availability.
public struct CameraZoomStopOption: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayLabel: String
    public let zoomFactor: Double
    /// `true` when backed by a dedicated physical optical lens/sensor; `false` for digital/hybrid/sensor-crop zoom.
    public let isOpticalNative: Bool
    /// Optional 35 mm equivalent focal length in millimeters (e.g. `13`, `24`, `70`, `120`).
    public let focalLengthEquivalentMm: Int?
    /// Backing `OpticalLens` descriptor when this stop corresponds to an optical lens or phone lens entry.
    public let opticalLens: OpticalLens?
    /// Live availability after evaluating shooting mode, resolution ceiling, color profile, and firmware gate.
    public let availability: OpticalLensAvailability
    /// Optional firmware version requirement attached to this stop.
    public let firmwareRequirement: FeatureFirmwareRequirement?
    /// Optional operator-facing advisory note (for example unknown-firmware clamp warning on Pocket 4 Pro `18x`).
    public let advisoryNote: String?

    public init(
        id: String? = nil,
        displayLabel: String? = nil,
        zoomFactor: Double,
        isOpticalNative: Bool,
        focalLengthEquivalentMm: Int? = nil,
        opticalLens: OpticalLens? = nil,
        availability: OpticalLensAvailability = .available,
        firmwareRequirement: FeatureFirmwareRequirement? = nil,
        advisoryNote: String? = nil
    ) {
        let label = displayLabel ?? OpticalLens.formatZoomLabel(zoomFactor)
        self.id = id ?? (isOpticalNative ? OpticalLens.defaultID(forZoomFactor: zoomFactor) : Self.digitalID(forZoomFactor: zoomFactor))
        self.displayLabel = label
        self.zoomFactor = zoomFactor
        self.isOpticalNative = isOpticalNative
        self.focalLengthEquivalentMm = focalLengthEquivalentMm
        self.opticalLens = opticalLens
        self.availability = availability
        self.firmwareRequirement = firmwareRequirement
        self.advisoryNote = advisoryNote
    }

    public var isAvailable: Bool { availability.isAvailable }
    public var unavailableReason: String? { availability.unavailableReason }

    public static func digitalID(forZoomFactor factor: Double) -> String {
        "digital-\(OpticalLens.formatZoomLabel(factor))"
    }
}

/// Normalized lens and zoom capability descriptor for one camera body.
public struct LensAndZoomCapabilities: Equatable, Hashable, Sendable {
    public let opticalProfile: OpticalLensProfile
    public let captureContext: OpticalCaptureContext
    /// All declared optical and digital stops ordered ascending by zoom factor.
    public let stops: [CameraZoomStopOption]
    /// Honest remote write support (`.supported` only when active session/driver verifies zoom writes).
    public let zoomWriteSupport: CameraFeatureState
    /// `true` when lens/zoom changes require confirmed `.stopped` state (e.g. iPhone/Android Camera Nodes).
    public let requiresStoppedForZoomWrite: Bool
    /// Non-nil when ALL zoom/lens writes are currently blocked (e.g. `D-Log2`, playback mode, recording lock on phone nodes).
    public let writeBlockReason: String?
    /// Live reported zoom factor from telemetry, if observed on the current connection.
    public let liveReportedZoomFactor: Double?
    /// Optional firmware clamp or version note surfaced to operators.
    public let firmwareClampNote: String?

    public init(
        opticalProfile: OpticalLensProfile,
        captureContext: OpticalCaptureContext = OpticalCaptureContext(),
        stops: [CameraZoomStopOption],
        zoomWriteSupport: CameraFeatureState,
        requiresStoppedForZoomWrite: Bool = false,
        writeBlockReason: String? = nil,
        liveReportedZoomFactor: Double? = nil,
        firmwareClampNote: String? = nil
    ) {
        self.opticalProfile = opticalProfile
        self.captureContext = captureContext
        self.stops = stops
        self.zoomWriteSupport = zoomWriteSupport
        self.requiresStoppedForZoomWrite = requiresStoppedForZoomWrite
        self.writeBlockReason = writeBlockReason
        self.liveReportedZoomFactor = liveReportedZoomFactor
        self.firmwareClampNote = firmwareClampNote
    }

    /// Physical optical-native lens stops (`isOpticalNative == true`).
    public var opticalStops: [CameraZoomStopOption] {
        stops.filter(\.isOpticalNative)
    }

    /// Digital, hybrid, or sensor-crop zoom stops (`isOpticalNative == false`).
    public var digitalStops: [CameraZoomStopOption] {
        stops.filter { !$0.isOpticalNative }
    }

    public var hasMultipleOpticalLenses: Bool {
        opticalStops.count > 1
    }

    public var hasDigitalZoom: Bool {
        !digitalStops.isEmpty
    }

    /// `true` when the camera exposes more than one selectable optical/digital stop (omitted on Action 6 / Nano / BTA-1).
    public var hasSelectableStops: Bool {
        stops.count > 1
    }

    /// All currently legal (available) stop zoom factors.
    public var legalZoomFactors: [Double] {
        stops.filter(\.isAvailable).map(\.zoomFactor)
    }

    /// `true` when a specific stop can currently be triggered via remote zoom/lens write.
    public func isStopInteractive(_ stop: CameraZoomStopOption) -> Bool {
        zoomWriteSupport.isInteractive && writeBlockReason == nil && stop.isAvailable
    }

    /// Returns the discrete stop matching `zoomFactor` within `OpticalLensProfile.zoomMatchTolerance`,
    /// preserving physical optical-lens handoff boundaries (for example Pocket 4 Pro lens position
    /// 650 at ~2.995x stays on the 1x wide sensor and never matches the 3x telephoto stop).
    public func matchingStop(forZoomFactor zoomFactor: Double) -> CameraZoomStopOption? {
        guard zoomFactor.isFinite, zoomFactor > 0 else { return nil }
        guard let candidate = stops.min(by: { lhs, rhs in
            abs(lhs.zoomFactor - zoomFactor) < abs(rhs.zoomFactor - zoomFactor)
        }),
            abs(candidate.zoomFactor - zoomFactor) <= OpticalLensProfile.zoomMatchTolerance
        else {
            return nil
        }
        if candidate.isOpticalNative, hasMultipleOpticalLenses {
            guard activeOpticalStop(forZoomFactor: zoomFactor)?.id == candidate.id else {
                return nil
            }
        }
        return candidate
    }

    /// Returns the currently engaged physical optical lens stop for `zoomFactor` (handoff semantics).
    public func activeOpticalStop(forZoomFactor zoomFactor: Double) -> CameraZoomStopOption? {
        guard zoomFactor.isFinite, zoomFactor > 0 else { return nil }
        let optical = opticalStops
        guard !optical.isEmpty else { return nil }
        return optical.last(where: { $0.zoomFactor <= zoomFactor + 1e-6 }) ?? optical.first
    }

    /// Compact operator-facing lock summary when one or more stops are restricted by mode/resolution/color/firmware.
    public var activeRestrictionSummary: String? {
        if let writeBlockReason {
            return writeBlockReason
        }
        let unavailableReasons = stops.compactMap(\.unavailableReason)
        if let first = unavailableReasons.first {
            return first
        }
        return firmwareClampNote
    }
}

/// Normalized exposure, focus, aperture, and color capability descriptor.
public struct ExposureAndOpticsCapabilities: Equatable, Hashable, Sendable {
    public let manualExposure: CameraFeatureState
    public let evCompensation: CameraFeatureState
    public let whiteBalance: CameraFeatureState
    public let variableAperture: CameraFeatureState
    public let focusMode: CameraFeatureState
    public let tapToFocus: CameraFeatureState
    public let fovSelection: CameraFeatureState
    public let colorModes: [OpticalColorProfile]

    public init(
        manualExposure: CameraFeatureState = .unsupported(),
        evCompensation: CameraFeatureState = .unsupported(),
        whiteBalance: CameraFeatureState = .unsupported(),
        variableAperture: CameraFeatureState = .unsupported(),
        focusMode: CameraFeatureState = .unsupported(),
        tapToFocus: CameraFeatureState = .unsupported(),
        fovSelection: CameraFeatureState = .unsupported(),
        colorModes: [OpticalColorProfile] = []
    ) {
        self.manualExposure = manualExposure
        self.evCompensation = evCompensation
        self.whiteBalance = whiteBalance
        self.variableAperture = variableAperture
        self.focusMode = focusMode
        self.tapToFocus = tapToFocus
        self.fovSelection = fovSelection
        self.colorModes = colorModes
    }
}

/// Normalized audio meter scale reported by a camera or audio recorder.
public enum CameraAudioMeterScale: String, Codable, Equatable, Hashable, Sendable {
    case dbfs
    case segment15MappedDBFS
    case unreported
    case unsupported

    public var displayName: String {
        switch self {
        case .dbfs: "dBFS (-60…0)"
        case .segment15MappedDBFS: "15-Segment → dBFS (-60…0)"
        case .unreported: "Unreported"
        case .unsupported: "Unsupported"
        }
    }
}

/// Normalized audio metering, gain, and DSP capability descriptor.
public struct AudioCapabilities: Equatable, Hashable, Sendable {
    public let meterScale: CameraAudioMeterScale
    public let gainRangeDB: ClosedRange<Double>?
    public let audioChannelControl: CameraFeatureState
    public let vocalBoost: CameraFeatureState
    public let directionalAudio: CameraFeatureState
    public let windNoiseReduction: CameraFeatureState
    public let micSource: CameraFeatureState

    public init(
        meterScale: CameraAudioMeterScale = .unsupported,
        gainRangeDB: ClosedRange<Double>? = nil,
        audioChannelControl: CameraFeatureState = .unsupported(),
        vocalBoost: CameraFeatureState = .unsupported(),
        directionalAudio: CameraFeatureState = .unsupported(),
        windNoiseReduction: CameraFeatureState = .unsupported(),
        micSource: CameraFeatureState = .unsupported()
    ) {
        self.meterScale = meterScale
        self.gainRangeDB = gainRangeDB
        self.audioChannelControl = audioChannelControl
        self.vocalBoost = vocalBoost
        self.directionalAudio = directionalAudio
        self.windNoiseReduction = windNoiseReduction
        self.micSource = micSource
    }
}

/// Normalized gimbal pan/tilt, Shot Recall, and subject-tracking capability descriptor.
public struct GimbalAndFramingCapabilities: Equatable, Hashable, Sendable {
    public let panTiltRecenter: CameraFeatureState
    public let panRangeDegrees: ClosedRange<Double>?
    public let shotRecall: CameraFeatureState
    public let builtInTracking: CameraFeatureState

    public init(
        panTiltRecenter: CameraFeatureState = .unsupported(),
        panRangeDegrees: ClosedRange<Double>? = nil,
        shotRecall: CameraFeatureState = .unsupported(),
        builtInTracking: CameraFeatureState = .unsupported()
    ) {
        self.panTiltRecenter = panTiltRecenter
        self.panRangeDegrees = panRangeDegrees
        self.shotRecall = shotRecall
        self.builtInTracking = builtInTracking
    }
}

/// Normalized body hardware, auditorium stealth, safety lock, timecode, and media offload capabilities.
public struct BodyAndStealthCapabilities: Equatable, Hashable, Sendable {
    public let tallyLED: CameraFeatureState
    public let beepMute: CameraFeatureState
    public let screenSleep: CameraFeatureState
    public let voiceControlLock: CameraFeatureState
    public let timecodeRead: CameraFeatureState
    public let timecodeJam: CameraFeatureState
    public let mediaOffload: CameraFeatureState

    public init(
        tallyLED: CameraFeatureState = .unsupported(),
        beepMute: CameraFeatureState = .unsupported(),
        screenSleep: CameraFeatureState = .unsupported(),
        voiceControlLock: CameraFeatureState = .unsupported(),
        timecodeRead: CameraFeatureState = .unsupported(),
        timecodeJam: CameraFeatureState = .unsupported(),
        mediaOffload: CameraFeatureState = .unsupported()
    ) {
        self.tallyLED = tallyLED
        self.beepMute = beepMute
        self.screenSleep = screenSleep
        self.voiceControlLock = voiceControlLock
        self.timecodeRead = timecodeRead
        self.timecodeJam = timecodeJam
        self.mediaOffload = mediaOffload
    }
}

/// Normalized control transport and live preview capability descriptor.
public struct TransportAndPreviewCapabilities: Equatable, Hashable, Sendable {
    public let controlTransport: CameraControlTransport
    public let transportState: CameraFeatureState
    public let supportsStationWiFi: Bool
    public let supportsDirectSoftAP: Bool
    public let isBLEOnly: Bool
    public let livePreview: CameraFeatureState
    public let previewCodecs: [String]
    public let protocolEvidence: String?

    public init(
        controlTransport: CameraControlTransport,
        transportState: CameraFeatureState? = nil,
        supportsStationWiFi: Bool = false,
        supportsDirectSoftAP: Bool = false,
        isBLEOnly: Bool = false,
        livePreview: CameraFeatureState = .unsupported(),
        previewCodecs: [String] = [],
        protocolEvidence: String? = nil
    ) {
        self.controlTransport = controlTransport
        self.transportState = transportState ?? .supported(detail: protocolEvidence ?? controlTransport.displayName)
        self.supportsStationWiFi = supportsStationWiFi
        self.supportsDirectSoftAP = supportsDirectSoftAP
        self.isBLEOnly = isBLEOnly
        self.livePreview = livePreview
        self.previewCodecs = previewCodecs
        self.protocolEvidence = protocolEvidence
    }
}

// MARK: - Read-Only Capabilities Summary View Models (Brand-Neutral)

/// One read-only capability row rendered in Camera Inspector and Gear Inventory views.
public struct CameraCapabilityRow: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let value: String?
    public let state: CameraFeatureState

    public init(id: String, title: String, value: String? = nil, state: CameraFeatureState) {
        self.id = id
        self.title = title
        self.value = value
        self.state = state
    }
}

/// One grouped read-only capability section backed strictly by `CameraFeatureProfile`.
public struct CameraCapabilitySection: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let systemImage: String
    public let rows: [CameraCapabilityRow]

    public init(id: String, title: String, systemImage: String, rows: [CameraCapabilityRow]) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.rows = rows
    }
}

// MARK: - Layer 2 & Layer 3 Resolution Inputs

/// Layer 2: Driver / OpenCine capability inputs layered over catalog defaults.
public enum CameraFeatureDriverProfile: Sendable {
    case none
    case dji(
        model: CameraModel,
        modelId: Int? = nil,
        captureProfile: CameraCaptureProfile? = nil,
        controlCapabilities: DJICameraControlCapabilities? = nil,
        stealthCapability: DJIStealthCapability? = nil,
        voiceControlCapability: DJIVoiceControlCapability? = nil,
        shotRecallCapability: ShotRecallCapability? = nil,
        opticalLensProfileOverride: OpticalLensProfile? = nil
    )
    case insta360Luna(
        model: LunaModel?,
        transportSupportsZoomWrites: Bool = false
    )
    case insta360GPSRemote(
        model: Insta360CE80Model?
    )
    case phoneNode(
        platform: PhoneNodePlatform? = nil,
        opticalLensProfileOverride: OpticalLensProfile? = nil,
        shotRecallCapability: ShotRecallCapability? = nil
    )
    case zoomBTA1(
        profile: ZoomBTA1GATTProfile
    )
}

/// Layer 3: Live runtime probes (most specific layer) layered over catalog and driver profiles.
public struct CameraFeatureRuntimeProbe: Equatable, Sendable {
    public var telemetryFirmware: String?
    /// Optional newer firmware version recorded in Gear Inventory when live telemetry is unavailable
    /// (preserved distinctly from `KitCamera.firmwareWhenTested`).
    public var lastSeenInventoryFirmware: String?
    public var captureContext: OpticalCaptureContext
    public var recordingState: RecordingState
    public var linkStatus: CameraLinkStatus
    public var isInPlaybackMode: Bool
    public var reportedZoomFactor: Double?
    public var lastAcceptedZoomRequest: AcceptedZoomRequest?
    public var phoneLenses: [PhoneLensDescriptor]?
    public var phonePlatform: PhoneNodePlatform?
    public var liveAudioMeterReported: Bool
    public var liveTimecodeReported: Bool
    /// Optional explicit live zoom write override from an active session (for example a future driver exposing zoom writes).
    public var supportsLiveZoomWrites: Bool?
    /// Generic firmware-version gates keyed by discrete zoom stop factor (e.g. `18.0`).
    public var extraStopFirmwareRequirements: [Double: FeatureFirmwareRequirement]
    /// Generic firmware-version gates keyed by normalized feature key
    /// (`"zoomWrites"`, `"manualExposure"`, `"variableAperture"`, `"focusMode"`, `"tapToFocus"`,
    /// `"gimbal"`, `"shotRecall"`, `"builtInTracking"`, `"tallyLED"`, `"beepMute"`,
    /// `"screenSleep"`, `"voiceControlLock"`, `"timecodeRead"`, `"timecodeJam"`, `"mediaOffload"`, `"livePreview"`).
    public var extraFeatureFirmwareRequirements: [String: FeatureFirmwareRequirement]

    public init(
        telemetryFirmware: String? = nil,
        lastSeenInventoryFirmware: String? = nil,
        captureContext: OpticalCaptureContext = OpticalCaptureContext(),
        recordingState: RecordingState = .unknown,
        linkStatus: CameraLinkStatus = .disconnected,
        isInPlaybackMode: Bool = false,
        reportedZoomFactor: Double? = nil,
        lastAcceptedZoomRequest: AcceptedZoomRequest? = nil,
        phoneLenses: [PhoneLensDescriptor]? = nil,
        phonePlatform: PhoneNodePlatform? = nil,
        liveAudioMeterReported: Bool = false,
        liveTimecodeReported: Bool = false,
        supportsLiveZoomWrites: Bool? = nil,
        extraStopFirmwareRequirements: [Double: FeatureFirmwareRequirement] = [:],
        extraFeatureFirmwareRequirements: [String: FeatureFirmwareRequirement] = [:]
    ) {
        self.telemetryFirmware = telemetryFirmware
        self.lastSeenInventoryFirmware = lastSeenInventoryFirmware
        self.captureContext = captureContext
        self.recordingState = recordingState
        self.linkStatus = linkStatus
        self.isInPlaybackMode = isInPlaybackMode
        self.reportedZoomFactor = reportedZoomFactor
        self.lastAcceptedZoomRequest = lastAcceptedZoomRequest
        self.phoneLenses = phoneLenses
        self.phonePlatform = phonePlatform
        self.liveAudioMeterReported = liveAudioMeterReported
        self.liveTimecodeReported = liveTimecodeReported
        self.supportsLiveZoomWrites = supportsLiveZoomWrites
        self.extraStopFirmwareRequirements = extraStopFirmwareRequirements
        self.extraFeatureFirmwareRequirements = extraFeatureFirmwareRequirements
    }
}

// MARK: - Unified Brand-Neutral CameraFeatureProfile

/// Unified, brand-neutral hardware capability profile for any camera or recorder in StageCam.
///
/// Resolves capabilities cleanly across three layers (most specific wins):
/// 1. **Catalog defaults** (`camera-catalog.json` / `CameraCatalogEntry`) — works offline.
/// 2. **Driver / OpenCine capability profiles** (`DJICaptureCapabilityProfile`, `DJICameraControlCapabilities`,
///    `DJIStealthCapability`, `DJIVoiceControlCapability`, `ShotRecallCapability`, `LunaModel`, `ZoomBTA1GATTProfile`).
/// 3. **Live runtime probes** (connected phone lenses, active shooting mode / resolution / color locks,
///    resolved firmware version gates, live firmware clamp feedback, and playback/recording safety locks).
public struct CameraFeatureProfile: Equatable, Hashable, Sendable {
    /// Canonical firmware requirement for DJI Osmo Pocket 4 Pro `18x` digital zoom (Nov 2026+ firmware).
    /// Older firmware clamps requests to `12x` and reports actual zoom back; when firmware is unknown
    /// over DUML, optimistic probing is permitted with an operator-facing note.
    public static let pocket4Pro18xFirmwareRequirement = FeatureFirmwareRequirement(
        minimumFirmware: "01.02.1149",
        requiresConfirmedFirmware: false,
        unknownFirmwareNote: "18x requires Nov 2026+ firmware (01.02.1149+); older firmware clamps to 12x."
    )

    public let modelID: String
    public let modelName: String
    public let vendor: String
    public let family: CameraFamily
    public let effectiveFirmware: String?
    public let firmwareSource: FirmwareVersionSource
    public let sources: Set<CameraFeatureProfileSource>

    public let lensAndZoom: LensAndZoomCapabilities
    public let exposureAndOptics: ExposureAndOpticsCapabilities
    public let audio: AudioCapabilities
    public let gimbalAndFraming: GimbalAndFramingCapabilities
    public let bodyAndStealth: BodyAndStealthCapabilities
    public let transportAndPreview: TransportAndPreviewCapabilities

    public init(
        modelID: String,
        modelName: String,
        vendor: String,
        family: CameraFamily,
        effectiveFirmware: String? = nil,
        firmwareSource: FirmwareVersionSource = .unknown,
        sources: Set<CameraFeatureProfileSource>,
        lensAndZoom: LensAndZoomCapabilities,
        exposureAndOptics: ExposureAndOpticsCapabilities,
        audio: AudioCapabilities,
        gimbalAndFraming: GimbalAndFramingCapabilities,
        bodyAndStealth: BodyAndStealthCapabilities,
        transportAndPreview: TransportAndPreviewCapabilities
    ) {
        self.modelID = modelID
        self.modelName = modelName
        self.vendor = vendor
        self.family = family
        self.effectiveFirmware = effectiveFirmware
        self.firmwareSource = firmwareSource
        self.sources = sources
        self.lensAndZoom = lensAndZoom
        self.exposureAndOptics = exposureAndOptics
        self.audio = audio
        self.gimbalAndFraming = gimbalAndFraming
        self.bodyAndStealth = bodyAndStealth
        self.transportAndPreview = transportAndPreview
    }

    /// Resolves effective firmware strictly in priority order:
    /// (1) live telemetry firmware, else (2) Gear Inventory `lastSeenFirmware`,
    /// else (3) `KitCamera.firmwareWhenTested`, else `nil`.
    public static func resolveEffectiveFirmware(
        liveTelemetryFirmware: String?,
        lastSeenInventoryFirmware: String? = nil,
        recordedFirmwareWhenTested: String?
    ) -> (version: String?, source: FirmwareVersionSource) {
        if let live = liveTelemetryFirmware?.trimmingCharacters(in: .whitespacesAndNewlines),
           !live.isEmpty
        {
            return (live, .liveTelemetry)
        }
        if let lastSeen = lastSeenInventoryFirmware?.trimmingCharacters(in: .whitespacesAndNewlines),
           !lastSeen.isEmpty
        {
            return (lastSeen, .lastSeenInventory)
        }
        if let tested = recordedFirmwareWhenTested?.trimmingCharacters(in: .whitespacesAndNewlines),
           !tested.isEmpty
        {
            return (tested, .recordedWhenTested)
        }
        return (nil, .unknown)
    }

    // MARK: - Primary 3-Layer Resolver

    /// Builds a unified `CameraFeatureProfile` for `camera` by layering:
    /// 1. Catalog entry matched from `catalog`
    /// 2. Driver / OpenCine capability profile (`driver`)
    /// 3. Live runtime probe (`probe`)
    public static func resolve(
        camera: KitCamera,
        catalog: CameraCatalog = .bundled,
        driver: CameraFeatureDriverProfile = .none,
        probe: CameraFeatureRuntimeProbe = CameraFeatureRuntimeProbe()
    ) -> CameraFeatureProfile {
        let catalogEntry = catalog.match(
            modelName: camera.modelName,
            bleModelId: camera.modelId,
            family: camera.family
        ) ?? camera.bleAdvertisedName.flatMap {
            catalog.match(modelName: $0, bleModelId: camera.modelId, family: camera.family)
        }

        let resolvedFW = resolveEffectiveFirmware(
            liveTelemetryFirmware: probe.telemetryFirmware,
            lastSeenInventoryFirmware: probe.lastSeenInventoryFirmware,
            recordedFirmwareWhenTested: camera.firmwareWhenTested
        )

        let driverPlatform: PhoneNodePlatform? = {
            if let probePlatform = probe.phonePlatform { return probePlatform }
            if case .phoneNode(let platform, _, _) = driver { return platform }
            return nil
        }()

        return resolveLayers(
            modelID: catalogEntry?.id ?? CameraCatalog.fallbackModelID(forModelName: camera.modelName),
            modelName: catalogEntry?.modelName ?? camera.modelName,
            vendor: catalogEntry?.vendor ?? defaultVendor(for: camera.family, phonePlatform: driverPlatform),
            family: camera.family,
            catalogEntry: catalogEntry,
            camera: camera,
            driver: driver,
            probe: probe,
            effectiveFirmware: resolvedFW.version,
            firmwareSource: resolvedFW.source
        )
    }

    /// Builds an offline or catalog-backed `CameraFeatureProfile` directly from a `CameraCatalogEntry`
    /// (for example in Gear Inventory or Catalog Reference views).
    public static func resolve(
        catalogEntry: CameraCatalogEntry,
        lastSeenFirmware: String? = nil,
        recordedFirmware: String? = nil,
        driver: CameraFeatureDriverProfile = .none,
        probe: CameraFeatureRuntimeProbe = CameraFeatureRuntimeProbe()
    ) -> CameraFeatureProfile {
        let resolvedFW = resolveEffectiveFirmware(
            liveTelemetryFirmware: probe.telemetryFirmware,
            lastSeenInventoryFirmware: probe.lastSeenInventoryFirmware ?? lastSeenFirmware,
            recordedFirmwareWhenTested: recordedFirmware
        )
        return resolveLayers(
            modelID: catalogEntry.id,
            modelName: catalogEntry.modelName,
            vendor: catalogEntry.vendor,
            family: catalogEntry.family,
            catalogEntry: catalogEntry,
            camera: nil,
            driver: driver,
            probe: probe,
            effectiveFirmware: resolvedFW.version,
            firmwareSource: resolvedFW.source
        )
    }

    /// Builds an honest, vendor-neutral unknown/unlisted profile when an inventory unit does not
    /// match any catalog entry and has no active driver session (never fabricates DJI capabilities).
    public static func unlisted(
        modelID: String,
        modelName: String,
        lastSeenFirmware: String? = nil,
        verifiedFirmware: String? = nil
    ) -> CameraFeatureProfile {
        let resolvedFW = resolveEffectiveFirmware(
            liveTelemetryFirmware: nil,
            lastSeenInventoryFirmware: lastSeenFirmware,
            recordedFirmwareWhenTested: verifiedFirmware
        )
        return CameraFeatureProfile(
            modelID: modelID,
            modelName: modelName,
            vendor: "Unlisted",
            family: .iPhoneCamera,
            effectiveFirmware: resolvedFW.version,
            firmwareSource: resolvedFW.source,
            sources: [],
            lensAndZoom: LensAndZoomCapabilities(
                opticalProfile: .none,
                stops: [],
                zoomWriteSupport: .unverified(reason: "Unlisted model; connect to probe capabilities.")
            ),
            exposureAndOptics: ExposureAndOpticsCapabilities(),
            audio: AudioCapabilities(meterScale: .unreported),
            gimbalAndFraming: GimbalAndFramingCapabilities(),
            bodyAndStealth: BodyAndStealthCapabilities(),
            transportAndPreview: TransportAndPreviewCapabilities(
                controlTransport: .manualOnly,
                transportState: .unverified(reason: "Unlisted model; no catalog or active driver profile matched."),
                supportsStationWiFi: false,
                supportsDirectSoftAP: false,
                isBLEOnly: false,
                livePreview: .unverified(reason: "Unlisted model; live preview support unknown."),
                previewCodecs: [],
                protocolEvidence: "Unlisted / Inventory Only"
            )
        )
    }

    // MARK: - Read-Only Capabilities Summary Sections

    /// Normalized read-only sections for Camera Inspector and Gear Inventory views (zero model-name branching).
    public var capabilitySections: [CameraCapabilitySection] {
        let opticalLabel = lensAndZoom.opticalStops.map(\.displayLabel).joined(separator: " · ")
        let digitalLabel = lensAndZoom.digitalStops.map(\.displayLabel).joined(separator: " · ")
        let zoomSummaryValue: String? = {
            var parts: [String] = []
            if !opticalLabel.isEmpty { parts.append("Optical \(opticalLabel)") }
            if !digitalLabel.isEmpty { parts.append("Digital \(digitalLabel)") }
            return parts.isEmpty ? nil : parts.joined(separator: " | ")
        }()
        let zoomState: CameraFeatureState = {
            if let block = lensAndZoom.writeBlockReason, lensAndZoom.zoomWriteSupport.isInteractive {
                return .modeLimited(reason: block)
            }
            return lensAndZoom.zoomWriteSupport
        }()

        let colorSummary = exposureAndOptics.colorModes.isEmpty
            ? nil
            : exposureAndOptics.colorModes.map(\.displayName).joined(separator: ", ")

        let panSummary: String? = gimbalAndFraming.panRangeDegrees.map { range in
            "\(Int(range.lowerBound.rounded()))° to +\(Int(range.upperBound.rounded()))°"
        }

        let codecsSummary = transportAndPreview.previewCodecs.isEmpty
            ? nil
            : transportAndPreview.previewCodecs.joined(separator: " / ")

        let transportTopology: String = {
            var parts: [String] = []
            if transportAndPreview.supportsStationWiFi { parts.append("Station Wi-Fi") }
            if transportAndPreview.supportsDirectSoftAP { parts.append("Direct SoftAP") }
            if transportAndPreview.isBLEOnly { parts.append("BLE Only") }
            if parts.isEmpty { parts.append(transportAndPreview.controlTransport.displayName) }
            return parts.joined(separator: " · ")
        }()

        let audioMeterState: CameraFeatureState = switch audio.meterScale {
        case .dbfs, .segment15MappedDBFS: .supported(detail: audio.meterScale.displayName)
        case .unreported: .readOnly(reason: "Not yet reported by camera")
        case .unsupported: .unsupported()
        }

        let liveTakeSwitchingValue: String
        let liveTakeSwitchingState: CameraFeatureState
        if !lensAndZoom.hasSelectableStops {
            liveTakeSwitchingValue = "N/A"
            liveTakeSwitchingState = .unsupported()
        } else if !lensAndZoom.zoomWriteSupport.isInteractive {
            liveTakeSwitchingValue = lensAndZoom.zoomWriteSupport.badgeLabel
            liveTakeSwitchingState = lensAndZoom.zoomWriteSupport
        } else if lensAndZoom.requiresStoppedForZoomWrite {
            liveTakeSwitchingValue = "Stopped Only"
            liveTakeSwitchingState = .modeLimited(reason: "Requires confirmed stopped state")
        } else {
            liveTakeSwitchingValue = "Live-Safe"
            liveTakeSwitchingState = .supported(detail: "Safe while recording")
        }

        return [
            CameraCapabilitySection(
                id: "lens-zoom",
                title: "Lens & Zoom",
                systemImage: "camera.aperture",
                rows: [
                    CameraCapabilityRow(
                        id: "zoom-stops",
                        title: "Optical / Digital Stops",
                        value: zoomSummaryValue ?? "Fixed",
                        state: zoomState
                    ),
                    CameraCapabilityRow(
                        id: "zoom-recording-safety",
                        title: "Live-Take Switching",
                        value: liveTakeSwitchingValue,
                        state: liveTakeSwitchingState
                    ),
                ]
            ),
            CameraCapabilitySection(
                id: "exposure-optics",
                title: "Exposure & Optics",
                systemImage: "camera.filters",
                rows: [
                    CameraCapabilityRow(id: "manual-expo", title: "Manual Shutter / ISO", state: exposureAndOptics.manualExposure),
                    CameraCapabilityRow(id: "ev-comp", title: "EV Compensation", state: exposureAndOptics.evCompensation),
                    CameraCapabilityRow(id: "wb", title: "White Balance", state: exposureAndOptics.whiteBalance),
                    CameraCapabilityRow(id: "aperture", title: "Variable Aperture", state: exposureAndOptics.variableAperture),
                    CameraCapabilityRow(id: "focus-mode", title: "Focus Mode", state: exposureAndOptics.focusMode),
                    CameraCapabilityRow(id: "tap-focus", title: "Tap-to-Focus", state: exposureAndOptics.tapToFocus),
                    CameraCapabilityRow(
                        id: "color-modes",
                        title: "Color Profiles",
                        value: colorSummary,
                        state: colorSummary != nil ? .supported(detail: colorSummary) : .unsupported()
                    ),
                ]
            ),
            CameraCapabilitySection(
                id: "audio",
                title: "Audio",
                systemImage: "waveform",
                rows: [
                    CameraCapabilityRow(id: "audio-meter", title: "Level Meter", value: audio.meterScale.displayName, state: audioMeterState),
                    CameraCapabilityRow(id: "audio-channel", title: "Audio Channel", state: audio.audioChannelControl),
                    CameraCapabilityRow(id: "directional-audio", title: "Directional Mic", state: audio.directionalAudio),
                    CameraCapabilityRow(id: "wind-nr", title: "Wind Noise Reduction", state: audio.windNoiseReduction),
                    CameraCapabilityRow(id: "mic-source", title: "Mic Source", state: audio.micSource),
                ]
            ),
            CameraCapabilitySection(
                id: "gimbal-framing",
                title: "Gimbal & Framing",
                systemImage: "scope",
                rows: [
                    CameraCapabilityRow(id: "gimbal-move", title: "Pan / Tilt / Recenter", value: panSummary, state: gimbalAndFraming.panTiltRecenter),
                    CameraCapabilityRow(id: "shot-recall", title: "Shot Recall Presets", state: gimbalAndFraming.shotRecall),
                    CameraCapabilityRow(id: "tracking", title: "Built-In Tracking", state: gimbalAndFraming.builtInTracking),
                ]
            ),
            CameraCapabilitySection(
                id: "body-stealth",
                title: "Body & Stealth",
                systemImage: "moon.stars",
                rows: [
                    CameraCapabilityRow(id: "tally-led", title: "Tally LED Control", state: bodyAndStealth.tallyLED),
                    CameraCapabilityRow(id: "beep-mute", title: "Beep / Mute Control", state: bodyAndStealth.beepMute),
                    CameraCapabilityRow(id: "screen-sleep", title: "Screen Sleep / Toggle", state: bodyAndStealth.screenSleep),
                    CameraCapabilityRow(id: "voice-lock", title: "Voice Control Lock", state: bodyAndStealth.voiceControlLock),
                    CameraCapabilityRow(id: "timecode-read", title: "Timecode Read", state: bodyAndStealth.timecodeRead),
                    CameraCapabilityRow(id: "timecode-jam", title: "Timecode Jam", state: bodyAndStealth.timecodeJam),
                    CameraCapabilityRow(id: "media-offload", title: "Media Offload", state: bodyAndStealth.mediaOffload),
                ]
            ),
            CameraCapabilitySection(
                id: "transport-preview",
                title: "Transport & Preview",
                systemImage: "antenna.radiowaves.left.and.right",
                rows: [
                    CameraCapabilityRow(
                        id: "transport",
                        title: "Control Transport",
                        value: transportTopology,
                        state: transportAndPreview.transportState
                    ),
                    CameraCapabilityRow(
                        id: "live-preview",
                        title: "Live Preview",
                        value: codecsSummary,
                        state: transportAndPreview.livePreview
                    ),
                ]
            ),
        ]
    }

    // MARK: - Internal Layered Resolution Engine

    private static func resolveLayers(
        modelID: String,
        modelName: String,
        vendor: String,
        family: CameraFamily,
        catalogEntry: CameraCatalogEntry?,
        camera: KitCamera?,
        driver: CameraFeatureDriverProfile,
        probe: CameraFeatureRuntimeProbe,
        effectiveFirmware: String?,
        firmwareSource: FirmwareVersionSource
    ) -> CameraFeatureProfile {
        var sources: Set<CameraFeatureProfileSource> = []
        if catalogEntry != nil { sources.insert(.catalog) }

        // --- Layer 1: Catalog Defaults ---
        var opticalProfile = catalogOpticalLensProfile(from: catalogEntry)
        var zoomWriteSupport: CameraFeatureState = {
            let stopCount = opticalProfile.zoomStops.count
            if stopCount <= 1 {
                return .unsupported(reason: "Single fixed focal length.")
            }
            return .unverified(reason: "Connect camera to verify remote zoom writes.")
        }()
        var requiresStoppedForZoomWrite = (family == .iPhoneCamera)
        var stopFirmwareRequirements: [Double: FeatureFirmwareRequirement] = [:]
        if catalogEntry?.id == "dji-osmo-pocket-4-pro" {
            stopFirmwareRequirements[18.0] = pocket4Pro18xFirmwareRequirement
        }

        var manualExposure: CameraFeatureState = .unsupported()
        var evCompensation: CameraFeatureState = .unsupported()
        var whiteBalance: CameraFeatureState = .unsupported()
        var variableAperture: CameraFeatureState = .unsupported()
        var focusMode: CameraFeatureState = .unsupported()
        var tapToFocus: CameraFeatureState = .unsupported()
        var fovSelection: CameraFeatureState = .unsupported()
        var colorModes: [OpticalColorProfile] = []

        var audioMeterScale: CameraAudioMeterScale = .unsupported
        let gainRangeDB: ClosedRange<Double>? = nil
        var audioChannelControl: CameraFeatureState = .unsupported()
        var vocalBoost: CameraFeatureState = .unsupported()
        var directionalAudio: CameraFeatureState = .unsupported()
        var windNoiseReduction: CameraFeatureState = .unsupported()
        var micSource: CameraFeatureState = .unsupported()

        var panTiltRecenter: CameraFeatureState = (catalogEntry?.capabilities.gimbal == true)
            ? .unverified(reason: "Gimbal declared in catalog; connect camera to verify remote control.")
            : .unsupported()
        var panRangeDegrees: ClosedRange<Double>? = nil
        var shotRecall: CameraFeatureState = (catalogEntry?.capabilities.gimbal == true || catalogEntry?.capabilities.multiLens == true)
            ? .unverified(reason: "Connect camera to verify Shot Recall support.")
            : .unsupported()
        var builtInTracking: CameraFeatureState = (catalogEntry?.capabilities.builtInTracking == true)
            ? .unverified(reason: "Tracking declared in catalog; connect camera to verify remote control.")
            : .unsupported()

        var tallyLED: CameraFeatureState = .unsupported()
        var beepMute: CameraFeatureState = .unsupported()
        var screenSleep: CameraFeatureState = .unsupported()
        var voiceControlLock: CameraFeatureState = .unsupported()
        var timecodeRead: CameraFeatureState = {
            if family == .iPhoneCamera {
                return .unverified(reason: "Camera Node does not embed hardware timecode unless confirmed live.")
            }
            return (catalogEntry?.capabilities.timecodeRead == true)
                ? .supported(detail: "Catalog timecode readback")
                : .unsupported()
        }()
        var timecodeJam: CameraFeatureState = .unsupported()
        var mediaOffload: CameraFeatureState = .unsupported()

        var controlTransport: CameraControlTransport = catalogEntry?.controlTransport ?? defaultTransport(for: family)
        var transportState: CameraFeatureState = {
            if let entry = catalogEntry {
                switch entry.supportStatus {
                case .supported:
                    return .supported(detail: entry.controlTransport.displayName)
                case .experimental, .planned:
                    return .unverified(reason: "\(entry.supportStatus.displayName) catalog profile (\(entry.controlTransport.displayName)).")
                }
            }
            return .unverified(reason: "Unlisted model; no active driver profile.")
        }()
        var supportsStationWiFi = (controlTransport == .wifiStation)
        var supportsDirectSoftAP = (family == .djiStation || family == .insta360Luna)
        var isBLEOnly = (controlTransport == .bleGPSRemote || controlTransport == .bleDirect)
        var livePreview: CameraFeatureState = {
            guard catalogEntry?.capabilities.livePreview == true else { return .unsupported() }
            if family == .iPhoneCamera {
                return .supported(detail: "Low-bitrate LAN JPEG preview")
            }
            return .supported(detail: catalogEntry?.capabilities.hevc == true ? "HEVC live preview" : "Live preview")
        }()
        var previewCodecs: [String] = {
            guard catalogEntry?.capabilities.livePreview == true else { return [] }
            if family == .iPhoneCamera { return ["JPEG"] }
            return catalogEntry?.capabilities.hevc == true ? ["HEVC", "H.264"] : ["H.264"]
        }()
        var protocolEvidence: String? = nil

        // --- Layer 2: Driver / OpenCine Capability Profiles ---
        switch driver {
        case .none:
            break

        case let .dji(
            model,
            modelId,
            captureProfileOverride,
            controlCapsOverride,
            stealthOverride,
            voiceOverride,
            shotRecallOverride,
            lensOverride
        ):
            sources.insert(.driver)
            let captureProfile = captureProfileOverride ?? model.captureProfile ?? DJICaptureCapabilityProfile.make(for: model)
            let controlCaps = controlCapsOverride ?? DJICameraControlCapabilities.make(for: model)
            let stealthCap = stealthOverride ?? DJIStealthCapability.make(for: model)
            // Never substitute a name-based catalog BLE model ID as hardware evidence for Action 6 PID 0x000A.
            let resolvedModelId = modelId ?? camera?.modelId
            let voiceCap = voiceOverride ?? DJIVoiceControlCapability.make(for: model, modelId: resolvedModelId)
            let derivedLensProfile = lensOverride ?? OpticalLensProfile.from(djiCaptureProfile: captureProfile)
            let shotCap = shotRecallOverride ?? ShotRecallCapability.make(
                forDJIModel: model,
                opticalLensProfile: derivedLensProfile
            )

            opticalProfile = derivedLensProfile
            requiresStoppedForZoomWrite = false
            if controlCaps.supportsZoom && derivedLensProfile.zoomStops.count > 1 {
                zoomWriteSupport = .supported(detail: "Live-safe 0x02/0xB8 zoom")
            } else {
                zoomWriteSupport = .unsupported(reason: "\(model.name) has a single fixed focal length.")
            }

            if model.isPocket4Pro && derivedLensProfile.zoomStops.contains(where: { abs($0 - 18.0) <= OpticalLensProfile.zoomMatchTolerance }) {
                stopFirmwareRequirements[18.0] = pocket4Pro18xFirmwareRequirement
            }

            manualExposure = (controlCaps.supportsExposureMode && controlCaps.supportsShutter && controlCaps.supportsISO)
                ? .supported(detail: controlCaps.supportsISOCeiling ? "Auto / Manual + ISO Ceiling" : "Auto / Manual")
                : .unsupported()
            evCompensation = controlCaps.supportsEVCompensation ? .supported(detail: "Live-safe ±3 EV") : .unsupported()
            whiteBalance = controlCaps.supportsWhiteBalance ? .supported(detail: "Live-safe Auto / 2000–10000K") : .unsupported()
            variableAperture = controlCaps.supportsApertureStrategy ? .supported(detail: "Mechanical aperture strategy") : .unsupported()
            focusMode = controlCaps.supportsFocusMode ? .supported(detail: "AF-S / AF-C") : .unsupported()
            tapToFocus = controlCaps.supportsTapFocus ? .supported(detail: "Live-safe tap focus") : .unsupported()
            fovSelection = controlCaps.supportsFOV ? .supported(detail: "Pre-roll FOV / stabilization") : .unsupported()
            colorModes = (captureProfile.labels.colorModes ?? []).map(OpticalColorProfile.init(djiColorMode:))

            audioMeterScale = controlCaps.isSupportedBody
                ? (model.family == .pocket ? .segment15MappedDBFS : .dbfs)
                : .unsupported
            audioChannelControl = controlCaps.supportsAudioChannel ? .supported(detail: "Mono / Stereo / Spatial") : .unsupported()
            vocalBoost = controlCaps.supportsVocalBoost ? .supported(detail: "Pre-roll Vocal Boost") : .unsupported()
            directionalAudio = controlCaps.supportsDirectionalAudio ? .supported(detail: "All / Front / Front & Back") : .unsupported()
            windNoiseReduction = controlCaps.supportsWindNoiseReduction ? .supported(detail: "Pre-roll Wind NR") : .unsupported()
            micSource = controlCaps.isSupportedBody
                ? .readOnly(reason: "Direct DJI Mic pairing managed on camera body")
                : .unsupported()

            if controlCaps.supportsGimbal {
                panTiltRecenter = .supported(detail: "Live-safe pan / tilt / recenter")
                panRangeDegrees = DJIGimbalPanPolicy.usablePanRange(for: model)
            } else {
                panTiltRecenter = .unsupported()
                panRangeDegrees = nil
            }
            shotRecall = shotCap.isSupported
                ? .supported(detail: shotCap.summaryReason)
                : .unsupported(reason: shotCap.summaryReason)
            builtInTracking = controlCaps.supportsSubjectTracking
                ? .supported(detail: "Live-safe ActiveTrack")
                : .unsupported()

            tallyLED = stealthState(for: stealthCap.tallyLEDStatus, supported: stealthCap.supportsTallyLED, explanation: stealthCap.statusExplanation)
            beepMute = stealthState(for: stealthCap.beepVolumeStatus, supported: stealthCap.supportsBeepVolume, explanation: stealthCap.statusExplanation)
            screenSleep = controlCaps.isSupportedBody
                ? .unverified(reason: "No verified DUML screen sleep opcode.")
                : .unsupported()
            voiceControlLock = voiceCap.isSupported
                ? .supported(detail: "Wire-confirmed Action 6 PID 0x000A kill-switch")
                : .unsupported(reason: voiceCap.statusExplanation)
            if model.family == .nano {
                timecodeRead = .unsupported(reason: "Osmo Nano does not report body timecode.")
            } else if controlCaps.isSupportedBody {
                timecodeRead = .supported(detail: "DUML timecode readback")
            } else {
                timecodeRead = .unsupported()
            }
            timecodeJam = .unsupported(reason: "DJI station DUML exposes timecode readback only (sync via LTC chirp).")
            mediaOffload = captureProfile.controls[.media] == .supported
                ? .supported(detail: "Wireless HTTP / DUML media offload")
                : .unsupported()

            controlTransport = .wifiStation
            supportsStationWiFi = true
            supportsDirectSoftAP = controlCaps.isSupportedBody
            isBLEOnly = false
            livePreview = controlCaps.isSupportedBody
                ? .supported(detail: "5 GHz live preview")
                : .unsupported()
            previewCodecs = controlCaps.isSupportedBody ? ["HEVC", "H.264"] : []
            let djiEvidence = "OpenCine DJI DUML (\(model.datalinkPort == 9004 ? "port 9004" : "port \(model.datalinkPort)"))"
            protocolEvidence = djiEvidence
            transportState = controlCaps.isSupportedBody
                ? .supported(detail: djiEvidence)
                : .unsupported(reason: "\(model.name) is not a supported Osmo camera body.")

        case let .insta360Luna(lunaModel, transportSupportsZoomWrites):
            sources.insert(.driver)
            if let lunaModel {
                opticalProfile = Insta360LunaModelGate.opticalLensProfile(for: lunaModel)
                let hasStops = opticalProfile.zoomStops.count > 1
                if hasStops && transportSupportsZoomWrites && lunaModel.hardwareQualified {
                    zoomWriteSupport = .supported(detail: "TCP 6666 zoom control")
                } else if hasStops && !lunaModel.hardwareQualified {
                    zoomWriteSupport = .unverified(reason: "\(lunaModel.name) zoom writes await hardware verification.")
                } else if hasStops {
                    zoomWriteSupport = .readOnly(reason: "Connect Luna session to enable zoom writes.")
                } else {
                    zoomWriteSupport = .unsupported()
                }
                let lunaEvidence = lunaModel.hardwareQualified
                    ? "OpenCine Insta360Apple (BE80 + TCP 6666, hardware-qualified)"
                    : "OpenCine Insta360Apple (BE80 + TCP 6666, untested body)"
                protocolEvidence = lunaEvidence
                transportState = lunaModel.hardwareQualified
                    ? .supported(detail: lunaEvidence)
                    : .unverified(reason: lunaEvidence)
            } else {
                // Keep catalog defaults (e.g. Luna Ultra 1x/3x optical) honestly unverified until option 48 identifies the body.
                if opticalProfile.zoomStops.count > 1 {
                    zoomWriteSupport = .unverified(reason: "Awaiting option-48 Luna body identification before enabling zoom writes.")
                }
                let lunaEvidence = "OpenCine Insta360Apple (BE80 + TCP 6666, awaiting body ID)"
                protocolEvidence = lunaEvidence
                transportState = .unverified(reason: lunaEvidence)
            }
            requiresStoppedForZoomWrite = false
            gimbalAndFramingDefaultsForLuna(
                catalogEntry: catalogEntry,
                panTiltRecenter: &panTiltRecenter,
                shotRecall: &shotRecall,
                builtInTracking: &builtInTracking
            )
            audioMeterScale = .unreported
            timecodeRead = .unsupported(reason: "Luna protocol does not expose body timecode readback.")
            mediaOffload = .unverified(reason: "Luna wireless media offload is not yet implemented.")
            controlTransport = .wifiStation
            supportsStationWiFi = true
            supportsDirectSoftAP = true
            isBLEOnly = false
            livePreview = .supported(detail: "TCP 6666 live video stream")
            previewCodecs = ["HEVC", "H.264"]

        case let .insta360GPSRemote(ce80Model):
            sources.insert(.driver)
            opticalProfile = .singleLens
            zoomWriteSupport = .unsupported(reason: "BLE CE80 GPS Remote controls shutter and mode only.")
            requiresStoppedForZoomWrite = false
            audioMeterScale = .unsupported
            panTiltRecenter = .unsupported()
            shotRecall = .unsupported(reason: "BLE CE80 protocol has no gimbal or lens recall.")
            builtInTracking = .unsupported()
            tallyLED = .unsupported()
            beepMute = .unsupported()
            screenSleep = (ce80Model?.supportsScreenToggle == true)
                ? .supported(detail: "CE82 screen wake/sleep toggle")
                : .unsupported()
            voiceControlLock = .unsupported()
            timecodeRead = .unsupported()
            timecodeJam = .unsupported()
            mediaOffload = .unsupported()
            controlTransport = .bleGPSRemote
            supportsStationWiFi = false
            supportsDirectSoftAP = false
            isBLEOnly = true
            livePreview = .unsupported(reason: "BLE-only CE80 remote has no video stream.")
            previewCodecs = []
            if let ce80Model {
                let ce80Evidence = "Insta360 CE80 BLE peripheral (\(ce80Model.displayName), toggle shutter)"
                protocolEvidence = ce80Evidence
                transportState = .supported(detail: ce80Evidence)
            } else {
                let ce80Evidence = "Insta360 CE80 BLE peripheral (unqualified model)"
                protocolEvidence = ce80Evidence
                transportState = .unsupported(reason: "Model is not qualified for Insta360 CE80 control.")
            }

        case let .phoneNode(platform, lensOverride, shotRecallOverride):
            sources.insert(.driver)
            requiresStoppedForZoomWrite = true
            let effectivePlatform = probe.phonePlatform ?? platform
            let platformLabel: String = switch effectivePlatform {
            case .android: "Android Camera2 Node"
            case .ios: "iPhone Camera Node"
            case .unknown, nil: "Mobile Camera Node"
            }
            if let lensOverride {
                opticalProfile = lensOverride
                if opticalProfile.zoomStops.count > 1 {
                    zoomWriteSupport = .supported(detail: "\(platformLabel) lens switching (while stopped)")
                } else {
                    zoomWriteSupport = .unsupported(reason: "Single rear lens reported.")
                }
            } else {
                // Catalog-only phone lenses remain honestly unverified until a live node reports its rear lenses.
                zoomWriteSupport = .unverified(reason: "Awaiting live \(platformLabel) rear lens report.")
            }
            manualExposure = .readOnly(reason: "Exposure managed locally on Camera Node.")
            evCompensation = .unsupported()
            whiteBalance = .readOnly(reason: "White balance managed locally on Camera Node.")
            audioMeterScale = .dbfs
            panTiltRecenter = .unsupported(reason: "No motorized gimbal on phone body.")
            if let shotRecallOverride {
                shotRecall = shotRecallOverride.isSupported
                    ? .supported(detail: shotRecallOverride.summaryReason)
                    : .unsupported(reason: shotRecallOverride.summaryReason)
            } else if lensOverride != nil {
                shotRecall = opticalProfile.isMultiLens
                    ? .supported(detail: "Optical lens shot stops while stopped.")
                    : .unsupported()
            } else {
                shotRecall = .unverified(reason: "Awaiting live \(platformLabel) rear lens report.")
            }
            builtInTracking = .unsupported()
            if probe.liveTimecodeReported || camera?.capabilities[.readTimecode] == .confirmed {
                timecodeRead = .supported(detail: "Node-reported timecode")
            } else {
                timecodeRead = .unsupported(reason: "Camera Node does not currently embed recording timecode (uses 4-timestamp LAN clock offset).")
            }
            timecodeJam = .unsupported(reason: "4-timestamp LAN clock sync estimates clock offset only; does not jam recording timecode.")
            mediaOffload = .readOnly(reason: "Crash-safe fragmented movies stored locally on node.")
            controlTransport = .lanPeer
            supportsStationWiFi = true
            supportsDirectSoftAP = false
            isBLEOnly = false
            livePreview = .supported(detail: "Low-bitrate LAN JPEG preview")
            previewCodecs = ["JPEG"]
            let lanEvidence = "StageCam LAN TCP (\(PhoneCameraProtocol.serviceType))"
            protocolEvidence = lanEvidence
            transportState = .supported(detail: lanEvidence)

        case let .zoomBTA1(bta1Profile):
            sources.insert(.driver)
            opticalProfile = .none
            zoomWriteSupport = .unsupported(reason: "Dedicated audio/transport recorder with no lens zoom.")
            requiresStoppedForZoomWrite = false
            audioMeterScale = bta1Profile.isCommandTransmissionPermitted ? .dbfs : .unreported
            panTiltRecenter = .unsupported()
            shotRecall = .unsupported(reason: "No gimbal or lens control.")
            builtInTracking = .unsupported()
            tallyLED = .unsupported()
            beepMute = .unsupported()
            screenSleep = .unsupported()
            voiceControlLock = .unsupported()
            timecodeRead = .unsupported()
            timecodeJam = .unsupported()
            mediaOffload = .unsupported()
            controlTransport = .bleDirect
            supportsStationWiFi = false
            supportsDirectSoftAP = false
            isBLEOnly = true
            livePreview = .unsupported(reason: "Zoom BTA-1 BLE exposes transport and telemetry only.")
            previewCodecs = []
            let bta1Evidence = "\(bta1Profile.evidence.rawValue): \(bta1Profile.evidenceNote)"
            protocolEvidence = bta1Evidence
            transportState = bta1Profile.isCommandTransmissionPermitted
                ? .supported(detail: bta1Evidence)
                : .unverified(reason: bta1Evidence)
        }

        // --- Layer 3: Live Runtime Probes (Most Specific Wins) ---
        let hasLiveProbe = probe.linkStatus.isConnected
            || probe.telemetryFirmware != nil
            || probe.phoneLenses != nil
            || probe.reportedZoomFactor != nil
            || probe.captureContext != OpticalCaptureContext()
            || !probe.extraStopFirmwareRequirements.isEmpty
            || !probe.extraFeatureFirmwareRequirements.isEmpty
            || probe.supportsLiveZoomWrites != nil
        if hasLiveProbe {
            sources.insert(.liveRuntime)
        }

        // Phone runtime physical lens probe overrides catalog/default lenses.
        // Validate zoom factors strictly within a realistic positive range (<= 100x) before ID generation
        // so malformed remote payloads can never overflow integer formatting.
        if let livePhoneLenses = probe.phoneLenses {
            let validLenses = livePhoneLenses.filter { $0.zoomFactor.isFinite && $0.zoomFactor > 0 && $0.zoomFactor <= 100.0 }
            if !validLenses.isEmpty {
                let mapped = validLenses.map { descriptor -> OpticalLens in
                    OpticalLens(
                        id: OpticalLens.defaultID(forZoomFactor: descriptor.zoomFactor),
                        displayLabel: descriptor.displayLabel,
                        zoomFactor: descriptor.zoomFactor,
                        focalLengthEquivalentMm: descriptor.focalLengthEquivalentMm,
                        isOpticalNative: true
                    )
                }
                // Preserve any explicit non-optical sensor-crop lenses already declared on an override profile
                // unless the live probe already covers that exact zoom factor.
                let extraCropLenses = opticalProfile.lenses.filter { existing in
                    !existing.isOpticalNative
                        && !mapped.contains(where: { abs($0.zoomFactor - existing.zoomFactor) <= OpticalLensProfile.zoomMatchTolerance })
                }
                opticalProfile = OpticalLensProfile(
                    lenses: mapped + extraCropLenses,
                    modeRestrictions: opticalProfile.modeRestrictions,
                    resolutionRestrictions: opticalProfile.resolutionRestrictions,
                    colorRestrictions: opticalProfile.colorRestrictions
                )
                if opticalProfile.zoomStops.count > 1 {
                    if case .phoneNode = driver {
                        zoomWriteSupport = .supported(detail: "Live physical lenses verified (stopped-only switching)")
                    }
                    shotRecall = .supported(detail: "Optical lens shot stops while stopped.")
                } else {
                    zoomWriteSupport = .unsupported(reason: "Single rear lens reported.")
                    shotRecall = .unsupported(reason: "Single rear lens reported.")
                }
            }
        }

        if let explicitWriteSupport = probe.supportsLiveZoomWrites {
            if explicitWriteSupport && opticalProfile.zoomStops.count > 1 {
                zoomWriteSupport = .supported(detail: "Live session zoom writes enabled")
            } else if !explicitWriteSupport && opticalProfile.zoomStops.count > 1 {
                zoomWriteSupport = .readOnly(reason: "Active session does not expose remote zoom writes.")
            }
        }

        // Merge generic stop firmware requirements (runtime overrides driver/catalog).
        for (factor, requirement) in probe.extraStopFirmwareRequirements {
            stopFirmwareRequirements[factor] = requirement
        }

        // Live audio/timecode telemetry confirmation.
        if probe.liveAudioMeterReported && audioMeterScale == .unreported {
            audioMeterScale = .dbfs
        }
        if probe.liveTimecodeReported && !timecodeRead.isInteractive {
            timecodeRead = .supported(detail: "Live timecode reported")
        }

        // Build per-stop optical vs. digital zoom descriptors with mode, resolution, color, and firmware gating.
        let stopBuild = buildZoomStops(
            opticalProfile: opticalProfile,
            context: probe.captureContext,
            effectiveFirmware: effectiveFirmware,
            stopFirmwareRequirements: stopFirmwareRequirements
        )

        // Compute effective write-block reason and firmware clamp note.
        var writeBlockReason = opticalProfile.zoomWriteBlockReason(in: probe.captureContext)
        if writeBlockReason == nil, probe.isInPlaybackMode {
            writeBlockReason = "Exit playback mode before zooming."
        }
        if writeBlockReason == nil,
           requiresStoppedForZoomWrite,
           probe.linkStatus.isConnected,
           !probe.recordingState.isConfirmedStopped
        {
            writeBlockReason = "Stop recording before switching lenses."
        }
        if writeBlockReason == nil, !zoomWriteSupport.isInteractive, stopBuild.stops.count > 1 {
            writeBlockReason = zoomWriteSupport.detailText
        }
        // When a mode/resolution/firmware restriction leaves <= 1 legal stop on a multi-stop body
        // (e.g. Pocket 3 Slow-Mo / Low-Light locking to 1x only), mark zoom writes blocked so the
        // remaining 1x pill is not enabled as a dead tap that the session driver rejects.
        if writeBlockReason == nil,
           zoomWriteSupport.isInteractive,
           stopBuild.stops.count > 1,
           stopBuild.stops.filter(\.isAvailable).count <= 1
        {
            writeBlockReason = stopBuild.stops.first(where: { !$0.isAvailable })?.unavailableReason
                ?? "Zoom is locked in the current shooting mode."
        }

        var firmwareClampNote: String? = stopBuild.advisoryNote
        if let lastReq = probe.lastAcceptedZoomRequest,
           let reported = probe.reportedZoomFactor,
           let ceiling = stopBuild.stops.map(\.zoomFactor).max(),
           let fwReq = matchingFirmwareRequirement(for: lastReq.requestedFactor, in: stopFirmwareRequirements),
           lastReq.observedFeedbackAfterAck,
           lastReq.requestedFactor.isFinite,
           abs(lastReq.requestedFactor - ceiling) <= OpticalLensProfile.zoomMatchTolerance,
           lastReq.requestedFactor > reported + 0.5
        {
            // Report a firmware clamp when firmware is NOT confirmed >= minimumFirmware AND
            // settled feedback sits at the known lower ceiling stop (e.g. 12x when 18x was
            // requested — whether started from 1x or 12x), preventing delayed 1x telemetry on
            // current firmware from misreporting a clamp.
            let isFirmwareConfirmedSatisfied: Bool = {
                if case .satisfied = fwReq.evaluate(effectiveFirmware: effectiveFirmware) { return true }
                return false
            }()
            let priorCeilingStop = stopBuild.stops
                .map(\.zoomFactor)
                .filter { $0 < lastReq.requestedFactor - 0.5 }
                .max()
            if !isFirmwareConfirmedSatisfied,
               let priorCeilingStop,
               abs(reported - priorCeilingStop) <= 0.25
            {
                firmwareClampNote = "Camera firmware clamped \(OpticalLens.formatZoomLabel(lastReq.requestedFactor)) to \(OpticalLens.formatZoomLabel(reported))."
            }
        }

        // Apply any generic feature-level firmware requirements from `probe.extraFeatureFirmwareRequirements`.
        func applyFW(_ key: String, to state: CameraFeatureState) -> CameraFeatureState {
            guard let req = probe.extraFeatureFirmwareRequirements[key] else { return state }
            return req.apply(to: state, effectiveFirmware: effectiveFirmware)
        }

        zoomWriteSupport = applyFW("zoomWrites", to: zoomWriteSupport)
        if case .firmwareRequired(_, _, let fwReason) = zoomWriteSupport, writeBlockReason == nil {
            writeBlockReason = fwReason
        }
        manualExposure = applyFW("manualExposure", to: manualExposure)
        evCompensation = applyFW("evCompensation", to: evCompensation)
        whiteBalance = applyFW("whiteBalance", to: whiteBalance)
        variableAperture = applyFW("variableAperture", to: variableAperture)
        focusMode = applyFW("focusMode", to: focusMode)
        tapToFocus = applyFW("tapToFocus", to: tapToFocus)
        fovSelection = applyFW("fovSelection", to: fovSelection)
        panTiltRecenter = applyFW("gimbal", to: panTiltRecenter)
        shotRecall = applyFW("shotRecall", to: shotRecall)
        builtInTracking = applyFW("builtInTracking", to: builtInTracking)
        tallyLED = applyFW("tallyLED", to: tallyLED)
        beepMute = applyFW("beepMute", to: beepMute)
        screenSleep = applyFW("screenSleep", to: screenSleep)
        voiceControlLock = applyFW("voiceControlLock", to: voiceControlLock)
        timecodeRead = applyFW("timecodeRead", to: timecodeRead)
        timecodeJam = applyFW("timecodeJam", to: timecodeJam)
        mediaOffload = applyFW("mediaOffload", to: mediaOffload)
        livePreview = applyFW("livePreview", to: livePreview)

        return CameraFeatureProfile(
            modelID: modelID,
            modelName: modelName,
            vendor: vendor,
            family: family,
            effectiveFirmware: effectiveFirmware,
            firmwareSource: firmwareSource,
            sources: sources,
            lensAndZoom: LensAndZoomCapabilities(
                opticalProfile: opticalProfile,
                captureContext: probe.captureContext,
                stops: stopBuild.stops,
                zoomWriteSupport: zoomWriteSupport,
                requiresStoppedForZoomWrite: requiresStoppedForZoomWrite,
                writeBlockReason: writeBlockReason,
                liveReportedZoomFactor: probe.reportedZoomFactor,
                firmwareClampNote: firmwareClampNote
            ),
            exposureAndOptics: ExposureAndOpticsCapabilities(
                manualExposure: manualExposure,
                evCompensation: evCompensation,
                whiteBalance: whiteBalance,
                variableAperture: variableAperture,
                focusMode: focusMode,
                tapToFocus: tapToFocus,
                fovSelection: fovSelection,
                colorModes: colorModes
            ),
            audio: AudioCapabilities(
                meterScale: audioMeterScale,
                gainRangeDB: gainRangeDB,
                audioChannelControl: audioChannelControl,
                vocalBoost: vocalBoost,
                directionalAudio: directionalAudio,
                windNoiseReduction: windNoiseReduction,
                micSource: micSource
            ),
            gimbalAndFraming: GimbalAndFramingCapabilities(
                panTiltRecenter: panTiltRecenter,
                panRangeDegrees: panRangeDegrees,
                shotRecall: shotRecall,
                builtInTracking: builtInTracking
            ),
            bodyAndStealth: BodyAndStealthCapabilities(
                tallyLED: tallyLED,
                beepMute: beepMute,
                screenSleep: screenSleep,
                voiceControlLock: voiceControlLock,
                timecodeRead: timecodeRead,
                timecodeJam: timecodeJam,
                mediaOffload: mediaOffload
            ),
            transportAndPreview: TransportAndPreviewCapabilities(
                controlTransport: controlTransport,
                transportState: transportState,
                supportsStationWiFi: supportsStationWiFi,
                supportsDirectSoftAP: supportsDirectSoftAP,
                isBLEOnly: isBLEOnly,
                livePreview: livePreview,
                previewCodecs: previewCodecs,
                protocolEvidence: protocolEvidence
            )
        )
    }

    // MARK: - Stop Construction & Helpers

    private static func catalogOpticalLensProfile(from entry: CameraCatalogEntry?) -> OpticalLensProfile {
        guard let entry else { return .none }
        let opticalFactors = entry.capabilities.opticalStops.filter { $0.isFinite && $0 > 0 }
        let digitalFactors = entry.capabilities.digitalZoomStops.filter { $0.isFinite && $0 > 0 }
        guard !opticalFactors.isEmpty || !digitalFactors.isEmpty else {
            return .none
        }
        let lenses = opticalFactors.map { factor in
            OpticalLens(
                zoomFactor: factor,
                focalLengthEquivalentMm: nil,
                isOpticalNative: true
            )
        }
        return OpticalLensProfile(
            lenses: lenses,
            zoomStops: opticalFactors + digitalFactors
        )
    }

    private static func buildZoomStops(
        opticalProfile: OpticalLensProfile,
        context: OpticalCaptureContext,
        effectiveFirmware: String?,
        stopFirmwareRequirements: [Double: FeatureFirmwareRequirement]
    ) -> (stops: [CameraZoomStopOption], advisoryNote: String?) {
        let legalStops = opticalProfile.legalZoomStops(in: context)
        let candidateFactors = mergeStopFactors(
            opticalProfile.lenses.map(\.zoomFactor) + opticalProfile.zoomStops + legalStops
        )
        guard !candidateFactors.isEmpty else {
            return ([], nil)
        }

        let tolerance = OpticalLensProfile.zoomMatchTolerance
        var options: [CameraZoomStopOption] = []
        var firstAdvisory: String?

        for factor in candidateFactors {
            let matchedLens = opticalProfile.lenses.first(where: { abs($0.zoomFactor - factor) <= tolerance })
            let isOpticalNative = matchedLens?.isOpticalNative ?? false

            // 1. Evaluate mode / resolution / color availability.
            var availability: OpticalLensAvailability
            if let matchedLens {
                availability = opticalProfile.availability(of: matchedLens, in: context)
                if availability.isAvailable,
                   !legalStops.isEmpty,
                   !legalStops.contains(where: { abs($0 - factor) <= tolerance })
                {
                    availability = .unavailable(reason: restrictionReason(for: factor, in: opticalProfile, context: context))
                }
            } else {
                if legalStops.contains(where: { abs($0 - factor) <= tolerance }) {
                    availability = .available
                } else {
                    availability = .unavailable(reason: restrictionReason(for: factor, in: opticalProfile, context: context))
                }
            }

            // 2. Evaluate optional firmware requirement attached to this stop.
            let fwReq = matchingFirmwareRequirement(for: factor, in: stopFirmwareRequirements)
            var advisoryNote: String?
            if let fwReq {
                let eval = fwReq.evaluate(effectiveFirmware: effectiveFirmware)
                switch eval {
                case .satisfied:
                    break
                case .belowMinimum(_, _, let reason), .unknownBlocked(_, let reason):
                    if availability.isAvailable {
                        availability = .unavailable(reason: reason)
                    }
                case .unknownAllowed(let note):
                    advisoryNote = note
                    if firstAdvisory == nil, availability.isAvailable {
                        firstAdvisory = note
                    }
                }
            }

            let option = CameraZoomStopOption(
                id: matchedLens?.id ?? CameraZoomStopOption.digitalID(forZoomFactor: factor),
                displayLabel: matchedLens?.displayLabel ?? OpticalLens.formatZoomLabel(factor),
                zoomFactor: factor,
                isOpticalNative: isOpticalNative,
                focalLengthEquivalentMm: matchedLens?.focalLengthEquivalentMm,
                opticalLens: matchedLens,
                availability: availability,
                firmwareRequirement: fwReq,
                advisoryNote: advisoryNote
            )
            options.append(option)
        }

        return (options, firstAdvisory)
    }

    private static func restrictionReason(
        for factor: Double,
        in profile: OpticalLensProfile,
        context: OpticalCaptureContext
    ) -> String {
        let label = OpticalLens.formatZoomLabel(factor)
        let tolerance = OpticalLensProfile.zoomMatchTolerance
        if let color = context.colorProfile, let r = profile.colorRestrictions[color] {
            if let maxF = r.maxZoomFactor, factor > maxF + tolerance {
                return r.reason ?? "\(label) is unavailable in \(color.displayName)."
            }
            if let allowed = r.allowedZoomStops, !allowed.contains(where: { abs($0 - factor) <= tolerance }) {
                return r.reason ?? "\(label) is unavailable in \(color.displayName)."
            }
        }
        if let mode = context.shootingMode, let r = profile.modeRestrictions[mode] {
            if let allowed = r.allowedZoomStops, !allowed.contains(where: { abs($0 - factor) <= tolerance }) {
                return r.reason ?? "\(label) is unavailable in \(mode.displayName) mode."
            }
            if let maxF = r.maxZoomFactor, factor > maxF + tolerance {
                return r.reason ?? "\(label) is unavailable in \(mode.displayName) mode."
            }
        }
        if let resolution = context.resolution, let r = profile.resolutionRestrictions[resolution] {
            if let maxF = r.maxZoomFactor, factor > maxF + tolerance {
                return r.reason ?? "\(resolution.displayName) caps zoom at \(OpticalLens.formatZoomLabel(maxF))."
            }
            if let allowed = r.allowedZoomStops, !allowed.contains(where: { abs($0 - factor) <= tolerance }) {
                return r.reason ?? "\(label) is unavailable at \(resolution.displayName)."
            }
        }
        return "\(label) is unavailable in the current shooting mode."
    }

    private static func matchingFirmwareRequirement(
        for factor: Double,
        in map: [Double: FeatureFirmwareRequirement]
    ) -> FeatureFirmwareRequirement? {
        for (stop, requirement) in map where abs(stop - factor) <= OpticalLensProfile.zoomMatchTolerance {
            return requirement
        }
        return nil
    }

    private static func mergeStopFactors(_ raw: [Double]) -> [Double] {
        var result: [Double] = []
        for value in raw where value.isFinite && value > 0 {
            if !result.contains(where: { abs($0 - value) <= OpticalLensProfile.zoomMatchTolerance }) {
                result.append(value)
            }
        }
        return result.sorted()
    }

    private static func stealthState(
        for status: DJIStealthVerificationStatus,
        supported: Bool,
        explanation: String
    ) -> CameraFeatureState {
        if supported {
            return .supported(detail: explanation)
        }
        switch status {
        case .verified:
            return .supported(detail: explanation)
        case .unverifiedDUML:
            return .unverified(reason: explanation)
        case .unsupported:
            return .unsupported(reason: explanation)
        }
    }

    private static func gimbalAndFramingDefaultsForLuna(
        catalogEntry: CameraCatalogEntry?,
        panTiltRecenter: inout CameraFeatureState,
        shotRecall: inout CameraFeatureState,
        builtInTracking: inout CameraFeatureState
    ) {
        let hasGimbal = catalogEntry?.capabilities.gimbal ?? true
        let hasTracking = catalogEntry?.capabilities.builtInTracking ?? true
        panTiltRecenter = hasGimbal
            ? .unverified(reason: "Luna gimbal pan/tilt commands are not yet wire-verified.")
            : .unsupported()
        shotRecall = .unverified(reason: "Luna Shot Recall is not yet verified on this transport.")
        builtInTracking = hasTracking
            ? .readOnly(reason: "Built-in tracking managed on Luna body.")
            : .unsupported()
    }

    private static func defaultVendor(
        for family: CameraFamily,
        phonePlatform: PhoneNodePlatform? = nil
    ) -> String {
        switch family {
        case .djiStation, .djiBluetooth: "DJI"
        case .insta360GPSRemote, .insta360Bluetooth, .insta360Luna: "Insta360"
        case .iPhoneCamera:
            phonePlatform == .android ? "Android" : "Apple"
        case .zoomBTA1: "Zoom"
        }
    }

    private static func defaultTransport(for family: CameraFamily) -> CameraControlTransport {
        switch family {
        case .djiStation, .insta360Luna: .wifiStation
        case .insta360GPSRemote: .bleGPSRemote
        case .djiBluetooth, .insta360Bluetooth, .zoomBTA1: .bleDirect
        case .iPhoneCamera: .lanPeer
        }
    }
}
