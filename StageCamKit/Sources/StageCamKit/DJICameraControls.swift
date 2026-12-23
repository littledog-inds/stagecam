import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

/// Safety classification for a DJI camera control.
public enum DJICameraControlSafetyClass: Equatable, Hashable, Sendable {
    /// Recording-locked setting: strictly blocked unless `telemetry.recording == .stopped`
    /// (refused when `.recording` or `.unknown`).
    case preRollOnly
    /// Safe to execute during a live take without affecting recording stability.
    case liveSafe
}

/// Outcome of one DJI camera control command.
public enum DJICameraControlOutcome: Equatable, Hashable, Sendable {
    /// Camera readback confirmed the target state (or action command ACK verified).
    case confirmed
    /// Camera returned `0x00` ACK and the requested value was recorded in `requestedControlState`,
    /// awaiting fresh camera readback before updating `controlState`.
    case acceptedAwaitingReadback
    /// Notify-only wire command (e.g. `0x04/0x01` virtual stick / `0x04/0x14` timed move) sent.
    case sentNoAck
    case blockedUnsupported(String)
    case blockedWhileRecording(String)
    case blockedRecordingStateUnknown(String)
    case blockedDisconnected(String)
    case blockedBusy(String)
    case invalidParameter(String)
    case refused(String)
    case timedOut
    case notSent(String)

    public var isSuccess: Bool {
        switch self {
        case .confirmed, .acceptedAwaitingReadback, .sentNoAck: true
        default: false
        }
    }

    public var userMessage: String? {
        switch self {
        case .confirmed, .acceptedAwaitingReadback, .sentNoAck:
            return nil
        case .blockedUnsupported(let msg),
             .blockedWhileRecording(let msg),
             .blockedRecordingStateUnknown(let msg),
             .blockedDisconnected(let msg),
             .blockedBusy(let msg),
             .invalidParameter(let msg),
             .refused(let msg),
             .notSent(let msg):
            return msg
        case .timedOut:
            return "Camera did not acknowledge the command in time."
        }
    }
}

/// Direction for one bounded virtual pan/tilt gimbal nudge.
public enum DJIGimbalNudgeDirection: String, CaseIterable, Hashable, Sendable {
    case up
    case down
    case left
    case right

    public var label: String {
        switch self {
        case .up: "Tilt Up"
        case .down: "Tilt Down"
        case .left: "Pan Left"
        case .right: "Pan Right"
        }
    }
}

/// Model-gated DJI control capabilities derived strictly from OpenCine's `CameraModel` and
/// `CameraCaptureProfile` / `DJICaptureCapabilityProfile`.
public struct DJICameraControlCapabilities: Equatable, Sendable {
    public let modelName: String
    public let isSupportedBody: Bool

    // Exposure & Color
    public let supportsExposureMode: Bool
    public let supportsShutter: Bool
    public let supportsISO: Bool
    public let supportsISOCeiling: Bool
    public let isoAutoRangeFloor: Int
    public let supportsEVCompensation: Bool
    public let supportsApertureStrategy: Bool
    public let supportsWhiteBalance: Bool

    // Lens & Focus
    public let supportsFocusMode: Bool
    public let supportsTapFocus: Bool
    public let supportsSubjectTracking: Bool
    public let supportsFOV: Bool
    public let supportsZoom: Bool

    // Audio DSP
    public let supportsAudioChannel: Bool
    public let supportsVocalBoost: Bool
    public let supportsWindNoiseReduction: Bool
    public let supportsDirectionalAudio: Bool

    // Gimbal
    public let supportsGimbal: Bool

    public var hasExposureSection: Bool {
        supportsExposureMode || supportsEVCompensation || supportsISOCeiling
            || supportsApertureStrategy || supportsWhiteBalance
    }

    public var hasFocusControls: Bool {
        supportsFocusMode || supportsTapFocus || supportsSubjectTracking || supportsFOV
    }

    public var hasAudioControls: Bool {
        supportsAudioChannel || supportsVocalBoost || supportsWindNoiseReduction || supportsDirectionalAudio
    }

    public var hasFocusOrAudioSection: Bool {
        hasFocusControls || hasAudioControls
    }

    public static func make(for model: CameraModel) -> DJICameraControlCapabilities {
        let profile = model.captureProfile ?? DJICaptureCapabilityProfile.make(for: model)
        let isOsmo = !model.isDrone
        let hasGimbal = isOsmo && (profile.hasGimbal ?? model.hasGimbal)
        let supportsFocusMode = isOsmo && (profile.supportsFocusMode ?? model.supportsFocusMode)
        let supportsTapFocus = isOsmo && (profile.supportsTapFocus ?? model.supportsTapFocus)
        let supportsAperture = isOsmo && (profile.supportsAperture ?? model.supportsAperture)
        let supportsZoom = isOsmo && (profile.supportsZoom ?? model.supportsZoom)
        let supportsISOCeiling = isOsmo && (profile.nativeISO.ceiling == true)
        let isPocketFamily = isOsmo && model.family == .pocket

        return DJICameraControlCapabilities(
            modelName: model.name,
            isSupportedBody: isOsmo,
            supportsExposureMode: isOsmo,
            supportsShutter: isOsmo,
            supportsISO: isOsmo,
            supportsISOCeiling: supportsISOCeiling,
            isoAutoRangeFloor: profile.isoAutoRangeFloor ?? 100,
            supportsEVCompensation: isOsmo,
            supportsApertureStrategy: supportsAperture,
            supportsWhiteBalance: isOsmo,
            supportsFocusMode: supportsFocusMode,
            supportsTapFocus: supportsTapFocus,
            supportsSubjectTracking: supportsTapFocus && hasGimbal,
            supportsFOV: isOsmo,
            supportsZoom: supportsZoom,
            supportsAudioChannel: isOsmo,
            supportsVocalBoost: isOsmo,
            supportsWindNoiseReduction: isOsmo,
            supportsDirectionalAudio: isPocketFamily,
            supportsGimbal: hasGimbal
        )
    }
}

/// Normalized normalized-coordinate focus point (`0...1`).
public struct DJIFocusPoint: Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = min(max(x, 0.0), 1.0)
        self.y = min(max(y, 0.0), 1.0)
    }

    public static let center = DJIFocusPoint(x: CamLensState.defaultX, y: CamLensState.defaultY)
}

/// Most recent ACK-accepted operator requests awaiting fresh camera readback
/// (`cam_expo_param`, `cam_image_effect`, `cam_video_param_v2`, `cam_lens_state`, `cam_fov`,
/// `cam_aperture_ctrl_strategy`, `0x02/0x8E` GET, `0x02/0xA0` GET, `0x04/0x50` GET, `0x04/0x05`).
///
/// Kept strictly separate from camera-reported `DJICameraControlState` and `CameraTelemetry` so a
/// `0x00` ACK never overwrites observed camera state before fresh camera telemetry arrives.
public struct DJIRequestedControlState: Equatable, Sendable {
    // Exposure & Color
    public var expoMode: ExpoMode?
    public var shutterDenom: Int?
    public var isoIndex: IsoIndex?
    public var isoLimit: IsoLimit?
    public var evComp: EvComp?
    public var apertureStrategy: ApertureStrategy?
    public var whiteBalance: WhiteBalance?

    // Lens & Focus
    public var focusMode: OpenCineCameraVocabulary.FocusMode?
    public var focusTrack: FocusTrackMode?
    public var focusPoint: DJIFocusPoint?
    public var fov: FovSetting?

    // Audio DSP
    public var audioChannel: AudioChannel?
    public var vocalBoost: VocalBoost?
    public var windNoiseReduction: WindNoiseReduction?
    public var directionalAudio: DirectionalAudio?

    // Gimbal
    public var gimbalMode: GimbalMode?
    public var gimbalSpeed: GimbalSpeed?

    // Format / Preset / Zoom
    public var presetName: String?
    public var videoFormat: VideoFormat?
    public var colorMode: ColorMode?
    public var frameRate: PresetFrameRate?
    public var zoomFactor: Double?
    public var opticalLensID: String?

    public init() {}
}

/// Camera-reported DJI control state rendered by `CameraInspectorView`.
/// Isolated from `DJIStationSession.telemetry` so inspector updates never re-render main tiles,
/// and never overwritten solely on `0x00` ACK before fresh camera readback arrives.
public struct DJICameraControlState: Equatable, Sendable {
    // Exposure & Color
    public var expoMode: ExpoMode?
    public var shutterDenom: Int?
    public var offeredShutterDenoms: [Int] = CamCapShutter.emptyCapVideoDenoms
    public var isoIndex: IsoIndex?
    public var liveISO: Int?
    public var offeredIsoIndices: [IsoIndex] = ColorMode.normal.isoIndices.filter { $0 != .iso160 }
    public var isoLimit: IsoLimit?
    public var offeredIsoLimits: [IsoLimit] = ColorMode.normal.isoAutoLimits
    public var isoAutoBase: Int = 100
    public var evComp: EvComp?
    public var meteredEv: EvComp?
    public var colorMode: ColorMode?
    public var apertureStrategy: ApertureStrategy?
    public var offeredApertureStrategies: [ApertureStrategy] = []
    public var irisHundredths: Int?
    public var whiteBalance: WhiteBalance?
    public var lastCustomKelvin: Int = 5600
    public var autoWhiteBalanceKelvin: Int?

    // Lens & Focus
    public var focusMode: OpenCineCameraVocabulary.FocusMode?
    public var focusTrack: FocusTrackMode?
    public var focusPoint: DJIFocusPoint = .center
    public var hasCameraFocusPoint = false
    public var trackingActive = false
    public var trackingSearching = false
    public var trackingBox: TrackingBox?
    public var fov: FovSetting?

    // Audio DSP
    public var audioChannel: AudioChannel?
    public var vocalBoost: VocalBoost?
    public var windNoiseReduction: WindNoiseReduction?
    public var directionalAudio: DirectionalAudio?
    public var hasAudioDspBlob = false

    // Gimbal
    public var gimbalFace: GimbalFace?
    public var gimbalMode: GimbalMode?
    public var gimbalSpeed: GimbalSpeed?

    public init() {}

    public var resolvedFocusOption: FocusOption? {
        FocusOption.resolve(mode: focusMode, track: focusTrack)
    }

    public var irisLabel: String? {
        guard let irisHundredths else { return nil }
        return ApertureStrategy.fNumberLabel(hundredths: irisHundredths)
    }

    public static func from(
        status: CameraStatus,
        model: CameraModel,
        previous: DJICameraControlState
    ) -> DJICameraControlState {
        var next = previous
        next.expoMode = status.expoMode
        next.shutterDenom = status.shutterDenom > 0 ? status.shutterDenom : nil
        next.offeredShutterDenoms = CamCapShutter.wheelDenoms(
            available: status.availableShutterDenoms.filter { $0 > 0 },
            current: status.shutterDenom
        )
        next.colorMode = status.colorMode
        let effectiveColor = status.colorMode ?? .normal
        next.isoIndex = status.isoIndex
        next.liveISO = status.iso > 0 ? status.iso : nil
        next.offeredIsoIndices = CamCapIso.wheelIndices(
            available: status.availableIsoIndices,
            fallback: effectiveColor.isoIndices
        ).filter { $0 != .iso160 }
        next.isoLimit = status.isoLimit
        next.offeredIsoLimits = effectiveColor.isoAutoLimits
        next.isoAutoBase = effectiveColor.isoAutoBase(for: model)
            ?? model.captureProfile?.isoAutoRangeFloor
            ?? 100
        next.evComp = status.evComp
        next.meteredEv = status.meteredEv

        if model.supportsAperture {
            next.apertureStrategy = status.apertureStrategy
            next.offeredApertureStrategies = !status.availableApertureStrategies.isEmpty
                ? status.availableApertureStrategies
                : ApertureStrategy.fallback(expoMode: status.expoMode, shootingMode: status.shootingMode)
            next.irisHundredths = status.irisHundredths
        } else {
            next.apertureStrategy = nil
            next.offeredApertureStrategies = []
            next.irisHundredths = nil
        }

        next.whiteBalance = status.whiteBalance
        if (2_000...10_000).contains(status.whiteBalanceKelvin) {
            next.lastCustomKelvin = status.whiteBalanceKelvin
        } else if let wb = status.whiteBalance, wb.mode == .custom, (2_000...10_000).contains(wb.kelvin) {
            next.lastCustomKelvin = wb.kelvin
        }
        next.autoWhiteBalanceKelvin = status.autoWhiteBalanceKelvin > 0 ? status.autoWhiteBalanceKelvin : nil

        next.focusMode = status.focusMode
        next.focusTrack = status.focusTrack
        if status.hasCameraFocusPoint {
            next.focusPoint = DJIFocusPoint(x: status.focusX, y: status.focusY)
            next.hasCameraFocusPoint = true
        }

        next.audioChannel = status.audioChannel
        next.vocalBoost = status.vocalBoost
        next.windNoiseReduction = status.windNR
        next.directionalAudio = status.directionalAudio
        next.hasAudioDspBlob = (status.audioDspBlob?.count ?? 0) >= DJIAudioDspBlobCodec.minimumBlobLength

        next.gimbalFace = status.gimbalFace
        if let family = status.gimbalModeFamily {
            next.gimbalMode = GimbalControl.modeFromFamily(family, current: next.gimbalMode ?? .follow)
        }
        if let params = status.gimbalParams {
            next.gimbalSpeed = params.speed ?? next.gimbalSpeed
            if let currentMode = next.gimbalMode {
                next.gimbalMode = GimbalControl.modeFromGet(params, commanded: currentMode)
            }
        }
        return next
    }
}

/// Capability-gated, safety-enforced DJI camera control service wrapping pinned `OpenCineDJI.Commands`.
///
/// Hard safety guarantees:
/// - Strictly blocks `.preRollOnly` settings unless `session.telemetry.recording == .stopped`
///   (refuses both `.recording` and `.unknown`).
/// - Allows `.liveSafe` controls (gimbal recenter/flip/mode/speed/pan-tilt, tap-focus, tracking,
///   EV, White Balance) during a take without blocking `startRecording()` / `stopRecording()`.
/// - Serializes control commands cleanly and verifies ACK (`0x00`) replies before updating state.
/// - Never sends `recordStop` or destabilizes an active recording.
@MainActor
public struct DJICameraControls {
    public let session: DJIStationSession

    public init(session: DJIStationSession) {
        self.session = session
    }

    // UI choice catalogs so App views depend only on `StageCamKit` (no direct OpenCine imports).
    public static let exposureModes: [ExpoMode] = [.auto, .manual]
    public static let evStops: [EvComp] = EvComp.allCases
    public static let zeroEV: EvComp = .zero
    public static let focusOptions: [FocusOption] = FocusOption.allCases
    public static let fovSettings: [FovSetting] = FovSetting.allCases
    public static let audioChannels: [AudioChannel] = [.mono, .stereo, .spatial]
    public static let vocalBoostChoices: [VocalBoost] = [.off, .on]
    public static let windNoiseChoices: [WindNoiseReduction] = [.off, .on]
    public static let directionalAudioChoices: [DirectionalAudio] = [.all, .front, .frontAndBack]
    public static let gimbalModes: [GimbalMode] = GimbalMode.pickerOrder
    public static let gimbalSpeeds: [GimbalSpeed] = GimbalSpeed.pickerOrder

    public static func shutterLabel(_ denom: Int) -> String {
        CamCapShutter.label(denom)
    }

    public static func whiteBalanceAuto(tint: Int) -> WhiteBalance {
        .auto(tint: tint)
    }

    public static func whiteBalanceCustom(kelvin: Int, tint: Int) -> WhiteBalance {
        .custom(kelvin: kelvin, tint: tint)
    }

    public static func evComp(thirds: Int) -> EvComp {
        EvComp(thirds: thirds)
    }

    public var capabilities: DJICameraControlCapabilities {
        DJICameraControlCapabilities.make(for: session.resolvedModel)
    }

    public var state: DJICameraControlState {
        session.controlState
    }

    public var requestedState: DJIRequestedControlState {
        session.requestedControlState
    }

    public var isBusy: Bool {
        session.isControlCommandInFlight
            || session.isCommandInFlight
            || session.isTestingCapabilities
            || session.isMediaBrowseHoldingCamera
    }

    /// True when a control with the given safety class is currently permitted to run.
    public func isAllowed(safety: DJICameraControlSafetyClass) -> Bool {
        guard session.linkStatus.isConnected, session.hasHealthyDatalinkForControls else {
            return false
        }
        guard !session.isTestingCapabilities,
              !session.isCommandInFlight,
              !session.isControlCommandInFlight,
              !session.isMediaBrowseHoldingCamera
        else {
            return false
        }
        switch safety {
        case .preRollOnly:
            return session.telemetry.recording == .stopped
        case .liveSafe:
            return true
        }
    }

    // MARK: - Read-only state refresh (safe while stopped or recording)

    /// Queries non-pushed DJI control states (Auto ISO ceiling, AF-C track mode, audio channel,
    /// Vocal Boost, audio DSP blob, gimbal params, tracking status) using read-only GET frames.
    public func refreshState() async {
        guard session.linkStatus.isConnected, session.hasHealthyDatalinkForControls else { return }
        guard !session.isTestingCapabilities,
              !session.isCommandInFlight,
              !session.isControlCommandInFlight,
              !session.isMediaBrowseHoldingCamera
        else {
            return
        }
        let caps = capabilities
        guard caps.isSupportedBody else { return }

        let startGen = session.currentGeneration
        session.setControlCommandInFlight(true)
        defer { session.setControlCommandInFlight(false) }

        let probeTimeout: Duration = min(session.controlReplyTimeout, .milliseconds(900))
        var probes: [Duml.Frame] = []
        if caps.supportsISOCeiling && IsoLimit.shouldGet(colorMode: session.controlState.colorMode) {
            probes.append(Commands.getIsoLimit())
        }
        if caps.supportsFocusMode {
            probes.append(Commands.getFocusTrack())
        }
        if caps.supportsFOV {
            probes.append(Commands.paramGet(.fov))
        }
        if caps.supportsAudioChannel {
            probes.append(Commands.getAudioChannel())
        }
        if caps.supportsVocalBoost {
            probes.append(Commands.getVocalBoost())
        }
        if caps.supportsWindNoiseReduction || caps.supportsDirectionalAudio {
            probes.append(Commands.audioDspGet())
        }
        if caps.supportsGimbal {
            probes.append(Commands.gimbalParamsGet())
        }
        if caps.supportsSubjectTracking {
            probes.append(Commands.pollTracking())
        }

        for frame in probes {
            guard !Task.isCancelled,
                  session.currentGeneration == startGen,
                  session.hasHealthyDatalinkForControls,
                  !session.isMediaBrowseHoldingCamera
            else { break }
            _ = await session.sendControlFrameAndAwaitReply(
                frame,
                expectedGeneration: startGen,
                timeout: probeTimeout
            )
        }
        session.syncControlStateFromRawStatus()
    }

    /// Operator-facing Pro-mode hint when manual exposure writes receive DUML status `0xE3`.
    public nonisolated static func manualExposureRefusalHint(statusCode: UInt8?) -> String? {
        guard statusCode == 0xE3 else { return nil }
        return "enable Pro mode on camera (0xE3)"
    }

    // MARK: - Exposure & Color

    /// Switches Auto / Manual exposure (`0x02/0x1E`). Strictly pre-roll only (`recording == .stopped`).
    /// Keeps requested value separate from camera-reported `controlState.expoMode` until fresh
    /// `cam_expo_param` readback confirms it.
    @discardableResult
    public func setExposureMode(_ mode: ExpoMode) async -> DJICameraControlOutcome {
        let refusalHint: ((UInt8?) -> String?)? = mode == .manual
            ? { Self.manualExposureRefusalHint(statusCode: $0) }
            : nil
        return await executeAckedWrite(
            name: "setExposureMode",
            detail: mode.label,
            supported: capabilities.supportsExposureMode,
            unsupportedReason: "\(session.camera.nickname) does not support remote exposure mode.",
            safety: .preRollOnly,
            frame: Commands.setExpoMode(mode),
            readbackRevision: { session.readbackRevisions.expoMode },
            recordRequest: { $0.expoMode = mode },
            clearRequest: { $0.expoMode = nil },
            isConfirmedByReadback: { session.controlState.expoMode == mode },
            refusalHint: refusalHint
        )
    }

    /// Sets Manual shutter speed `1/denom` (`0x02/0x28`). Strictly pre-roll only and requires Manual mode.
    @discardableResult
    public func setShutter(denom: Int) async -> DJICameraControlOutcome {
        let caps = capabilities
        guard caps.supportsShutter else {
            return fail(.blockedUnsupported("\(session.camera.nickname) does not support remote shutter speed."))
        }
        guard (1...16_000).contains(denom) else {
            return fail(.invalidParameter("Invalid shutter denominator 1/\(denom)."))
        }
        guard session.controlState.expoMode == .manual else {
            return fail(.invalidParameter("Confirm Manual exposure mode before changing shutter speed."))
        }
        let offered = session.controlState.offeredShutterDenoms
        if !offered.isEmpty && !offered.contains(denom) {
            return fail(.invalidParameter("\(session.camera.nickname) does not offer shutter 1/\(denom)."))
        }
        return await executeAckedWrite(
            name: "setShutter",
            detail: CamCapShutter.label(denom),
            supported: true,
            unsupportedReason: "",
            safety: .preRollOnly,
            frame: Commands.setShutter(denom: denom),
            readbackRevision: { session.readbackRevisions.shutter },
            recordRequest: { $0.shutterDenom = denom },
            clearRequest: { $0.shutterDenom = nil },
            isConfirmedByReadback: { session.controlState.shutterDenom == denom },
            refusalHint: { Self.manualExposureRefusalHint(statusCode: $0) }
        )
    }

    /// Sets ISO index (`0x02/0x2A`). Strictly pre-roll only.
    @discardableResult
    public func setISO(_ index: IsoIndex) async -> DJICameraControlOutcome {
        guard capabilities.supportsISO else {
            return fail(.blockedUnsupported("\(session.camera.nickname) does not support remote ISO."))
        }
        guard index != .iso160 else {
            return fail(.invalidParameter("ISO 160 is not a valid DJI wire ISO index."))
        }
        let offered = session.controlState.offeredIsoIndices
        if !offered.isEmpty && !offered.contains(index) {
            return fail(.invalidParameter("\(session.camera.nickname) does not offer ISO \(index.label) in this color mode."))
        }
        return await executeAckedWrite(
            name: "setISO",
            detail: index.label,
            supported: true,
            unsupportedReason: "",
            safety: .preRollOnly,
            frame: Commands.setIsoIndex(index),
            readbackRevision: { session.readbackRevisions.iso },
            recordRequest: { $0.isoIndex = index },
            clearRequest: { $0.isoIndex = nil },
            isConfirmedByReadback: { session.controlState.isoIndex == index },
            refusalHint: { Self.manualExposureRefusalHint(statusCode: $0) }
        )
    }

    /// Sets Auto ISO ceiling (`0x02/0x8E` pid `0x000F`). Strictly pre-roll only.
    @discardableResult
    public func setISOCeiling(_ limit: IsoLimit) async -> DJICameraControlOutcome {
        let caps = capabilities
        guard caps.supportsISOCeiling else {
            return fail(.blockedUnsupported("\(session.camera.nickname) does not support Auto ISO ceiling."))
        }
        let color = session.controlState.colorMode ?? .normal
        guard color.offersIsoAuto else {
            return fail(.invalidParameter("\(color.label) does not support Auto ISO ceiling."))
        }
        guard color.isoAutoLimits.contains(limit) else {
            return fail(.invalidParameter("Auto ISO ceiling \(limit.ceiling) is not valid for \(color.label)."))
        }
        return await executeAckedWrite(
            name: "setISOCeiling",
            detail: limit.label(base: session.controlState.isoAutoBase),
            supported: true,
            unsupportedReason: "",
            safety: .preRollOnly,
            frame: Commands.setIsoLimit(limit),
            readbackRevision: { session.readbackRevisions.isoLimit },
            recordRequest: { $0.isoLimit = limit },
            clearRequest: { $0.isoLimit = nil },
            isConfirmedByReadback: { session.controlState.isoLimit == limit },
            refusalHint: { Self.manualExposureRefusalHint(statusCode: $0) }
        )
    }

    /// Sets exposure compensation (`0x02/0x2E`, −3.0…+3.0 EV in 1/3 stops). Live-safe during recording.
    @discardableResult
    public func setEVCompensation(_ ev: EvComp) async -> DJICameraControlOutcome {
        await executeAckedWrite(
            name: "setEV",
            detail: ev.label,
            supported: capabilities.supportsEVCompensation,
            unsupportedReason: "\(session.camera.nickname) does not support EV compensation.",
            safety: .liveSafe,
            frame: Commands.setEv(ev),
            readbackRevision: { session.readbackRevisions.evComp },
            recordRequest: { $0.evComp = ev },
            clearRequest: { $0.evComp = nil },
            isConfirmedByReadback: { session.controlState.evComp == ev },
            refusalHint: { Self.manualExposureRefusalHint(statusCode: $0) }
        )
    }

    /// Sets Action 6 mechanical aperture strategy (`0x02/0x8E` pid `0x0044`). Action 6 only, pre-roll only.
    @discardableResult
    public func setApertureStrategy(_ strategy: ApertureStrategy) async -> DJICameraControlOutcome {
        guard capabilities.supportsApertureStrategy else {
            return fail(.blockedUnsupported("\(session.camera.nickname) does not have a variable aperture."))
        }
        let offered = session.controlState.offeredApertureStrategies
        if !offered.isEmpty && !offered.contains(strategy) {
            return fail(.invalidParameter("\(strategy.label) is unavailable in the current exposure/shooting mode."))
        }
        return await executeAckedWrite(
            name: "setApertureStrategy",
            detail: strategy.label,
            supported: true,
            unsupportedReason: "",
            safety: .preRollOnly,
            frame: strategy.setFrame,
            readbackRevision: { session.readbackRevisions.apertureStrategy },
            recordRequest: { $0.apertureStrategy = strategy },
            clearRequest: { $0.apertureStrategy = nil },
            isConfirmedByReadback: { session.controlState.apertureStrategy == strategy }
        )
    }

    /// Sets White Balance (`0x02/0x2C`: Auto with tint, or Custom 2000–10000 K + tint). Live-safe.
    @discardableResult
    public func setWhiteBalance(_ wb: WhiteBalance) async -> DJICameraControlOutcome {
        guard capabilities.supportsWhiteBalance else {
            return fail(.blockedUnsupported("\(session.camera.nickname) does not support remote white balance."))
        }
        let sanitized: WhiteBalance
        let detail: String
        switch wb.mode {
        case .auto:
            sanitized = .auto(tint: wb.tint)
            detail = sanitized.tint == 0 ? "Auto" : "Auto (tint \(sanitized.tint))"
        case .custom:
            let boundedK = min(max(wb.kelvin, 2_000), 10_000)
            let clampedK = ((boundedK + 50) / 100) * 100
            sanitized = .custom(kelvin: clampedK, tint: wb.tint)
            detail = sanitized.tint == 0 ? "\(clampedK)K" : "\(clampedK)K (tint \(sanitized.tint))"
        }
        let priorWB = session.controlState.whiteBalance
        // N20: Gate Pocket 3 WB tint writes on camera WB readback so non-zero tint is never
        // transmitted before readback establishes live WB state, and never confirmed unless fresh
        // `cam_image_effect` readback echoes the requested tint.
        if session.resolvedModel.isPocket3 && sanitized.tint != 0 && priorWB == nil {
            return fail(.invalidParameter("Wait for camera white balance readback before adjusting tint on \(session.camera.nickname)."))
        }
        let isTintOnlyChange: Bool = if let priorWB {
            priorWB.mode == sanitized.mode
                && (sanitized.mode == .auto || priorWB.kelvin == sanitized.kelvin)
                && priorWB.tint != sanitized.tint
        } else {
            false
        }
        return await executeAckedWrite(
            name: "setWhiteBalance",
            detail: detail,
            supported: true,
            unsupportedReason: "",
            safety: .liveSafe,
            frame: Commands.setWhiteBalance(sanitized),
            readbackRevision: { session.readbackRevisions.whiteBalance },
            recordRequest: {
                $0.whiteBalance = sanitized
                if session.resolvedModel.isPocket3 && sanitized.tint != 0 {
                    session.armPendingPocket3TintCheck(target: sanitized, isTintOnlyChange: isTintOnlyChange)
                } else {
                    session.clearPendingPocket3TintCheck()
                }
            },
            clearRequest: {
                $0.whiteBalance = nil
                session.clearPendingPocket3TintCheck()
            },
            isConfirmedByReadback: { session.controlState.whiteBalance == sanitized },
            readbackMismatchReason: {
                // For a tint-only change, an inline push arriving before/with the 0x00 ACK may
                // still be a delayed pre-ACK push carrying the old tint; allow the bounded
                // post-ACK window in `DJIStationSession` instead of immediately refusing inline.
                guard session.resolvedModel.isPocket3,
                      sanitized.tint != 0,
                      !isTintOnlyChange,
                      let reported = session.controlState.whiteBalance,
                      reported.mode == sanitized.mode,
                      (sanitized.mode == .auto || reported.kelvin == sanitized.kelvin),
                      reported.tint != sanitized.tint
                else { return nil }
                return "\(session.camera.nickname) did not apply WB tint \(sanitized.tint) (camera reported tint \(reported.tint))."
            }
        )
    }

    // MARK: - Lens & Focus (Pocket family + FOV)

    /// Sets Focus Mode (`0x02/0x24`: AF-S `.single` or AF-C `.continuous`). Pocket family only, pre-roll only.
    @discardableResult
    public func setFocusMode(_ mode: OpenCineCameraVocabulary.FocusMode) async -> DJICameraControlOutcome {
        await executeAckedWrite(
            name: "setFocusMode",
            detail: mode.label,
            supported: capabilities.supportsFocusMode,
            unsupportedReason: "\(session.camera.nickname) does not support focus mode selection.",
            safety: .preRollOnly,
            frame: Commands.setFocusMode(mode),
            readbackRevision: { session.readbackRevisions.focusMode },
            recordRequest: { $0.focusMode = mode },
            clearRequest: { $0.focusMode = nil },
            isConfirmedByReadback: { session.controlState.focusMode == mode }
        )
    }

    /// Sets AF-C focus tracking sub-mode (`0x02/0x8E` pid `0x003B`). Pocket family only, pre-roll only.
    @discardableResult
    public func setFocusTrackMode(_ track: FocusTrackMode) async -> DJICameraControlOutcome {
        await executeAckedWrite(
            name: "setFocusTrackMode",
            detail: track.label,
            supported: capabilities.supportsFocusMode,
            unsupportedReason: "\(session.camera.nickname) does not support AF-C focus tracking modes.",
            safety: .preRollOnly,
            frame: Commands.setFocusTrack(track),
            readbackRevision: { session.readbackRevisions.focusTrack },
            recordRequest: { $0.focusTrack = track },
            clearRequest: { $0.focusTrack = nil },
            isConfirmedByReadback: { session.controlState.focusTrack == track }
        )
    }

    /// Applies a unified `FocusOption` (AF-S or AF-C + `FocusTrackMode`) with sequential ACK verification.
    /// Keeps requested values separate from camera-reported `controlState` until fresh readback arrives.
    @discardableResult
    public func setFocusOption(_ option: FocusOption) async -> DJICameraControlOutcome {
        guard capabilities.supportsFocusMode else {
            return fail(.blockedUnsupported("\(session.camera.nickname) does not support focus mode selection."))
        }
        if let blocked = checkPreconditions(safety: .preRollOnly) {
            return fail(blocked)
        }
        let startGen = session.currentGeneration
        let startedAt = session.controlNow()
        let focusModeRevBefore = session.readbackRevisions.focusMode
        var trackRevBefore = session.readbackRevisions.focusTrack
        session.beginControlExecution(holdsRecordingLock: true)
        defer { session.endControlExecution(holdsRecordingLock: true) }

        let modeOutcome = await session.sendControlFrameAndAwaitReply(
            Commands.setFocusMode(option.focusMode),
            expectedGeneration: startGen
        )
        switch modeOutcome {
        case .accepted:
            guard session.currentGeneration == startGen else {
                return fail(.notSent("Connection changed during focus mode update."), expectedGeneration: startGen)
            }
            let modeConfirmed = session.readbackRevisions.focusMode != focusModeRevBefore
                && session.controlState.focusMode == option.focusMode
            session.updateRequestedControlState {
                $0.focusMode = modeConfirmed ? nil : option.focusMode
            }
        case .refused(let reason, _):
            session.appendControlLog(command: "setFocusOption", stage: "refused", startedAt: startedAt, detail: "\(option.label): \(reason)")
            return fail(.refused("\(session.camera.nickname) refused focus mode (\(reason))."), expectedGeneration: startGen)
        case .timedOut:
            session.appendControlLog(command: "setFocusOption", stage: "timedOut", startedAt: startedAt, detail: option.label)
            return fail(.timedOut, expectedGeneration: startGen)
        case .notSent:
            return fail(.notSent("Unable to send focus mode command."), expectedGeneration: startGen)
        }

        if let track = option.track {
            guard session.currentGeneration == startGen,
                  session.hasHealthyDatalinkForControls,
                  session.telemetry.recording == .stopped
            else {
                return fail(.notSent("Camera state changed before AF-C mode could be applied."), expectedGeneration: startGen)
            }
            trackRevBefore = session.readbackRevisions.focusTrack
            let trackOutcome = await session.sendControlFrameAndAwaitReply(
                Commands.setFocusTrack(track),
                expectedGeneration: startGen
            )
            switch trackOutcome {
            case .accepted:
                guard session.currentGeneration == startGen else {
                    return fail(.notSent("Connection changed during AF-C tracking update."), expectedGeneration: startGen)
                }
                let trackConfirmed = session.readbackRevisions.focusTrack != trackRevBefore
                    && session.controlState.focusTrack == track
                session.updateRequestedControlState {
                    $0.focusTrack = trackConfirmed ? nil : track
                }
            case .refused(let reason, _):
                session.appendControlLog(command: "setFocusOption(track)", stage: "refused", startedAt: startedAt, detail: "\(track.label): \(reason)")
                return fail(.refused("\(session.camera.nickname) refused AF-C mode (\(reason))."), expectedGeneration: startGen)
            case .timedOut:
                session.appendControlLog(command: "setFocusOption(track)", stage: "timedOut", startedAt: startedAt, detail: track.label)
                return fail(.timedOut, expectedGeneration: startGen)
            case .notSent:
                return fail(.notSent("Unable to send AF-C mode command."), expectedGeneration: startGen)
            }
        }

        let modeConfirmed = session.readbackRevisions.focusMode != focusModeRevBefore
            && session.controlState.focusMode == option.focusMode
        let trackConfirmed: Bool = if let track = option.track {
            session.readbackRevisions.focusTrack != trackRevBefore
                && session.controlState.focusTrack == track
        } else {
            true
        }
        let fullyConfirmed = modeConfirmed && trackConfirmed
        session.clearControlError()
        session.appendControlLog(
            command: "setFocusOption",
            stage: fullyConfirmed ? "confirmed" : "acceptedAwaitingReadback",
            startedAt: startedAt,
            detail: option.label
        )
        return fullyConfirmed ? .confirmed : .acceptedAwaitingReadback
    }

    /// Runs OpenCine's hardware-verified 4-write tap-to-focus sequence (`tapFocusPrepare` ->
    /// `tapFocusPoint` -> `tapFocusLiveHint` -> `tapFocusCommit`). Live-safe on Pocket bodies.
    @discardableResult
    public func tapToFocus(x: Double, y: Double) async -> DJICameraControlOutcome {
        guard capabilities.supportsTapFocus else {
            return fail(.blockedUnsupported("\(session.camera.nickname) does not support tap-to-focus."))
        }
        guard x.isFinite, y.isFinite else {
            return fail(.invalidParameter("Focus coordinates must be finite."))
        }
        if let blocked = checkPreconditions(safety: .liveSafe) {
            return fail(blocked)
        }
        let point = DJIFocusPoint(x: x, y: y)
        let fx = Float(point.x)
        let fy = Float(point.y)
        let detail = String(format: "(%.2f, %.2f)", point.x, point.y)
        let startGen = session.currentGeneration
        let startedAt = session.controlNow()

        session.beginControlExecution(holdsRecordingLock: false)
        defer { session.endControlExecution(holdsRecordingLock: false) }

        // 1. Prepare (0x02/0x22) — per OpenCine DjiAppleTapFocus, sent without waiting for ACK.
        guard session.sendControlFrameNoAck(Commands.tapFocusPrepare(), expectedGeneration: startGen) != nil else {
            return fail(.notSent("Unable to send tap-focus prepare."), expectedGeneration: startGen)
        }

        // 2. Focus point (0x02/0x30) — must ACK before continuing.
        let pointReply = await session.sendControlFrameAndAwaitReply(
            Commands.tapFocusPoint(fx, fy),
            expectedGeneration: startGen
        )
        switch pointReply {
        case .accepted:
            break
        case .refused(let reason, _):
            session.appendControlLog(command: "tapToFocus(point)", stage: "refused", startedAt: startedAt, detail: "\(detail) \(reason)")
            return fail(.refused("\(session.camera.nickname) refused tap focus (\(reason))."), expectedGeneration: startGen)
        case .timedOut:
            session.appendControlLog(command: "tapToFocus(point)", stage: "timedOut", startedAt: startedAt, detail: detail)
            return fail(.timedOut, expectedGeneration: startGen)
        case .notSent:
            return fail(.notSent("Connection changed during tap focus."), expectedGeneration: startGen)
        }

        // 3. AE live hint (0x02/0x68) — per OpenCine TapFocusTests, proceed to commit even if refused.
        guard session.currentGeneration == startGen, session.hasHealthyDatalinkForControls else {
            return fail(.notSent("Connection changed during tap focus."), expectedGeneration: startGen)
        }
        _ = await session.sendControlFrameAndAwaitReply(
            Commands.tapFocusLiveHint(),
            expectedGeneration: startGen,
            timeout: min(session.controlReplyTimeout, .milliseconds(800))
        )

        // 4. Commit (0x02/0x32) — final ACK verification.
        guard session.currentGeneration == startGen, session.hasHealthyDatalinkForControls else {
            return fail(.notSent("Connection changed during tap focus."), expectedGeneration: startGen)
        }
        let readbackBeforeCommit = session.readbackRevisions.focusPoint
        let commitReply = await session.sendControlFrameAndAwaitReply(
            Commands.tapFocusCommit(fx, fy),
            expectedGeneration: startGen
        )
        switch commitReply {
        case .accepted:
            guard session.currentGeneration == startGen else {
                return fail(.notSent("Connection changed during tap focus."), expectedGeneration: startGen)
            }
            let confirmedByReadback = session.readbackRevisions.focusPoint != readbackBeforeCommit
                && session.controlState.hasCameraFocusPoint
                && abs(session.controlState.focusPoint.x - point.x) < 0.02
                && abs(session.controlState.focusPoint.y - point.y) < 0.02
            session.updateRequestedControlState {
                $0.focusPoint = confirmedByReadback ? nil : point
            }
            session.clearControlError()
            session.appendControlLog(
                command: "tapToFocus",
                stage: confirmedByReadback ? "confirmed" : "acceptedAwaitingReadback",
                startedAt: startedAt,
                detail: detail
            )
            return confirmedByReadback ? .confirmed : .acceptedAwaitingReadback
        case .refused(let reason, _):
            session.appendControlLog(command: "tapToFocus(commit)", stage: "refused", startedAt: startedAt, detail: "\(detail) \(reason)")
            return fail(.refused("\(session.camera.nickname) refused focus commit (\(reason))."), expectedGeneration: startGen)
        case .timedOut:
            session.appendControlLog(command: "tapToFocus(commit)", stage: "timedOut", startedAt: startedAt, detail: detail)
            return fail(.timedOut, expectedGeneration: startGen)
        case .notSent:
            return fail(.notSent("Connection changed during tap focus."), expectedGeneration: startGen)
        }
    }

    /// Starts ActiveTrack subject tracking (`0x02/0xA6`) using center+size wire coordinates, then
    /// verifies subject acquisition via live `0x02/0x89` box or `0x02/0xA5` tracking poll before
    /// marking ActiveTrack locked or confirming `.builtInTracking`. Live-safe on Pocket bodies.
    @discardableResult
    public func startSubjectTracking(box: TrackingBox) async -> DJICameraControlOutcome {
        guard capabilities.supportsSubjectTracking else {
            return fail(.blockedUnsupported("\(session.camera.nickname) does not support subject tracking."))
        }
        guard box.x.isFinite, box.y.isFinite, box.width.isFinite, box.height.isFinite else {
            return fail(.invalidParameter("Tracking box coordinates must be finite."))
        }
        guard !box.isTooSmall else {
            return fail(.invalidParameter("Tracking box is too small (minimum side is \(Int(TrackingBox.mimoMinimumSide * 100))%)."))
        }
        guard box.minX >= 0, box.minY >= 0, box.maxX <= 1.001, box.maxY <= 1.001 else {
            return fail(.invalidParameter("Tracking box must lie within normalized 0…1 bounds."))
        }
        if let blocked = checkPreconditions(safety: .liveSafe) {
            return fail(blocked)
        }

        let trackID = session.nextTrackingBoxID()
        let frame = Commands.setTrackingBox(
            id: trackID,
            x: Float(box.centerX),
            y: Float(box.centerY),
            width: Float(box.width),
            height: Float(box.height)
        )
        let detail = String(format: "id=%u c=(%.2f,%.2f) sz=(%.2f,%.2f)", trackID, box.centerX, box.centerY, box.width, box.height)
        let startGen = session.currentGeneration
        let startedAt = session.controlNow()

        session.beginControlExecution(holdsRecordingLock: false)
        defer { session.endControlExecution(holdsRecordingLock: false) }

        // Clear any previous subject lock and arm `TrackingStartPolicy` BEFORE sending `0x02/0xA6`
        // so stale `0x02/0x89` pushes or `0x02/0xA5` polls from a prior subject cannot falsely
        // confirm the new target.
        session.beginTrackingSearch(requestedBox: box)

        let setReply = await session.sendControlFrameAndAwaitReply(frame, expectedGeneration: startGen)
        switch setReply {
        case .accepted:
            break
        case .refused(let reason, _):
            session.markTrackingIdle()
            session.appendControlLog(command: "startSubjectTracking", stage: "refused", startedAt: startedAt, detail: "\(detail): \(reason)")
            return fail(.refused("\(session.camera.nickname) refused subject tracking (\(reason))."), expectedGeneration: startGen)
        case .timedOut:
            session.markTrackingIdle()
            session.appendControlLog(command: "startSubjectTracking", stage: "timedOut", startedAt: startedAt, detail: detail)
            return fail(.timedOut, expectedGeneration: startGen)
        case .notSent:
            session.markTrackingIdle()
            return fail(.notSent("Unable to send subject tracking request."), expectedGeneration: startGen)
        }

        guard session.currentGeneration == startGen, session.hasHealthyDatalinkForControls else {
            session.markTrackingIdle()
            return fail(.notSent("Connection changed while starting subject tracking."), expectedGeneration: startGen)
        }

        // `0x02/0xA6` ACK only confirms the search request, not a subject lock.
        // Poll `0x02/0xA5` across a bounded acquisition window while also listening for `0x02/0x89`
        // live lock pushes matching `TrackingStartPolicy`.
        let acquireDeadline = session.controlNow() + session.trackingAcquireTimeout
        var lastPollError: DJICameraControlOutcome?

        while !Task.isCancelled {
            if session.controlState.trackingActive {
                session.clearControlError()
                session.appendControlLog(command: "startSubjectTracking", stage: "confirmed", startedAt: startedAt, detail: detail)
                return .confirmed
            }
            guard session.currentGeneration == startGen, session.hasHealthyDatalinkForControls else {
                session.markTrackingIdle()
                return fail(.notSent("Connection changed while confirming subject lock."), expectedGeneration: startGen)
            }

            let pollReply = await session.sendControlFrameAndAwaitReply(
                Commands.pollTracking(),
                expectedGeneration: startGen,
                timeout: min(session.controlReplyTimeout, .milliseconds(400))
            )
            guard session.currentGeneration == startGen else {
                session.markTrackingIdle()
                return fail(.notSent("Connection changed while confirming subject lock."), expectedGeneration: startGen)
            }
            if session.controlState.trackingActive {
                session.clearControlError()
                session.appendControlLog(command: "startSubjectTracking", stage: "confirmed", startedAt: startedAt, detail: detail)
                return .confirmed
            }

            switch pollReply {
            case .accepted(let payload):
                if case .locked(let lockedBox) = TrackingPoll.parse(payload) {
                    session.markTrackingLockedFromPoll(box: lockedBox ?? box)
                    if session.controlState.trackingActive {
                        session.clearControlError()
                        session.appendControlLog(command: "startSubjectTracking", stage: "confirmed", startedAt: startedAt, detail: detail)
                        return .confirmed
                    }
                }
                lastPollError = nil
            case .refused(let reason, _):
                lastPollError = .refused("\(session.camera.nickname) could not confirm subject tracking (\(reason)).")
            case .timedOut:
                lastPollError = .timedOut
            case .notSent:
                session.markTrackingIdle()
                return fail(.notSent("Unable to verify subject tracking lock."), expectedGeneration: startGen)
            }

            if session.controlNow() >= acquireDeadline {
                break
            }
            try? await session.controlSleep(session.trackingPollInterval)
        }

        if session.controlState.trackingActive {
            session.clearControlError()
            session.appendControlLog(command: "startSubjectTracking", stage: "confirmed", startedAt: startedAt, detail: detail)
            return .confirmed
        }

        session.markTrackingIdle()
        if let lastPollError {
            session.appendControlLog(command: "startSubjectTracking(poll)", stage: "failed", startedAt: startedAt, detail: lastPollError.userMessage)
            return fail(lastPollError, expectedGeneration: startGen)
        }
        session.appendControlLog(command: "startSubjectTracking", stage: "noLock", startedAt: startedAt, detail: detail)
        return fail(.refused("\(session.camera.nickname) did not lock onto a subject."), expectedGeneration: startGen)
    }

    /// Convenience helper to start subject tracking on a centered box (`0.28 × 0.36`).
    @discardableResult
    public func trackCenterSubject() async -> DJICameraControlOutcome {
        let box = TrackingBox.fromCenter(x: 0.5, y: 0.5, width: 0.28, height: 0.36)
        return await startSubjectTracking(box: box)
    }

    /// Clears ActiveTrack subject tracking (`0x02/0xA6` all-zero payload). Live-safe.
    @discardableResult
    public func clearSubjectTracking() async -> DJICameraControlOutcome {
        await executeAckedAction(
            name: "clearSubjectTracking",
            detail: "clear",
            supported: capabilities.supportsSubjectTracking,
            unsupportedReason: "\(session.camera.nickname) does not support subject tracking.",
            safety: .liveSafe,
            frame: Commands.clearTrackingBox()
        ) {
            session.markTrackingClearedByOperator()
        }
    }

    /// Sets FOV / stabilization mode (`0x02/0x8E` pid `0x0009`). Strictly pre-roll only.
    @discardableResult
    public func setFOV(_ fov: FovSetting) async -> DJICameraControlOutcome {
        await executeAckedWrite(
            name: "setFOV",
            detail: fov.label,
            supported: capabilities.supportsFOV,
            unsupportedReason: "\(session.camera.nickname) does not support FOV selection.",
            safety: .preRollOnly,
            frame: Commands.setFov(fov),
            readbackRevision: { session.readbackRevisions.fov },
            recordRequest: { $0.fov = fov },
            clearRequest: { $0.fov = nil },
            isConfirmedByReadback: { session.controlState.fov == fov }
        )
    }

    // MARK: - Audio DSP (pre-roll only)

    /// Sets Audio Channel (`0x02/0x8E` pid `0x0020`: Mono / Stereo / Spatial). Pre-roll only.
    @discardableResult
    public func setAudioChannel(_ channel: AudioChannel) async -> DJICameraControlOutcome {
        await executeAckedWrite(
            name: "setAudioChannel",
            detail: channel.label,
            supported: capabilities.supportsAudioChannel,
            unsupportedReason: "\(session.camera.nickname) does not support audio channel selection.",
            safety: .preRollOnly,
            frame: Commands.setAudioChannel(channel),
            readbackRevision: { session.readbackRevisions.audioChannel },
            recordRequest: { $0.audioChannel = channel },
            clearRequest: { $0.audioChannel = nil },
            isConfirmedByReadback: { session.controlState.audioChannel == channel }
        )
    }

    /// Sets Vocal Boost (`0x02/0x8E` pid `0x004C`: Off / On). Pre-roll only.
    @discardableResult
    public func setVocalBoost(_ boost: VocalBoost) async -> DJICameraControlOutcome {
        await executeAckedWrite(
            name: "setVocalBoost",
            detail: boost.label,
            supported: capabilities.supportsVocalBoost,
            unsupportedReason: "\(session.camera.nickname) does not support Vocal Boost.",
            safety: .preRollOnly,
            frame: Commands.setVocalBoost(boost),
            readbackRevision: { session.readbackRevisions.vocalBoost },
            recordRequest: { $0.vocalBoost = boost },
            clearRequest: { $0.vocalBoost = nil },
            isConfirmedByReadback: { session.controlState.vocalBoost == boost }
        )
    }

    /// Sets Wind Noise Reduction by fetching and losslessly patching the camera's length-preserving
    /// 26/27-byte Audio DSP blob (`0x02/0xA0` GET -> `DJIAudioDspBlobCodec` -> `0x02/0x9F` SET).
    /// Refuses unqualified models, truncated blobs, or unknown `@2` encodings cleanly. Pre-roll only.
    @discardableResult
    public func setWindNoiseReduction(_ wind: WindNoiseReduction) async -> DJICameraControlOutcome {
        await patchAndWriteAudioDSP(
            name: "setWindNoiseReduction",
            detail: wind.label,
            supported: capabilities.supportsWindNoiseReduction,
            unsupportedReason: "\(session.camera.nickname) does not support Wind Noise Reduction.",
            patch: { blob, model in
                DJIAudioDspBlobCodec.patchWind(blob, wind: wind, model: model)
            },
            recordRequest: { $0.windNoiseReduction = wind },
            clearRequest: { $0.windNoiseReduction = nil },
            isConfirmedByReadback: { session.controlState.windNoiseReduction == wind }
        )
    }

    /// Sets Directional Mic Pattern (`All` / `Front` / `Front+back`) via `0x02/0xA0` ->
    /// `DJIAudioDspBlobCodec` -> `0x02/0x9F`. Qualified Pocket bodies only. Pre-roll only.
    @discardableResult
    public func setDirectionalAudio(_ directional: DirectionalAudio) async -> DJICameraControlOutcome {
        let supported = capabilities.supportsDirectionalAudio || session.controlState.directionalAudio != nil
        return await patchAndWriteAudioDSP(
            name: "setDirectionalAudio",
            detail: directional.label,
            supported: supported,
            unsupportedReason: "\(session.camera.nickname) does not support directional microphone patterns.",
            patch: { blob, model in
                DJIAudioDspBlobCodec.patchDirectional(blob, directional: directional, model: model)
            },
            recordRequest: {
                $0.directionalAudio = directional
                $0.windNoiseReduction = .on
            },
            clearRequest: {
                $0.directionalAudio = nil
                $0.windNoiseReduction = nil
            },
            isConfirmedByReadback: {
                session.controlState.directionalAudio == directional
                    && session.controlState.windNoiseReduction == .on
            }
        )
    }

    // MARK: - Gimbal (Pocket 4 Pro / Pocket 3 only — live-safe)

    /// Recenters the gimbal (`0x04/0x4C FE 08`). Live-safe on Pocket bodies; blocked on Nano / Action 6.
    @discardableResult
    public func recenterGimbal() async -> DJICameraControlOutcome {
        await executeAckedAction(
            name: "gimbalRecenter",
            detail: "FE 08",
            supported: capabilities.supportsGimbal,
            unsupportedReason: "\(session.camera.nickname) does not have a gimbal.",
            safety: .liveSafe,
            frame: Commands.gimbalRecenter()
        ) {
            session.clearActiveShotPresetIfMatches()
            session.confirmCapability(.gimbalMoves)
        }
    }

    /// Flips the gimbal between front and selfie orientation (`0x04/0x4C FE 09`). Live-safe.
    @discardableResult
    public func flipGimbal() async -> DJICameraControlOutcome {
        await executeAckedAction(
            name: "gimbalFlip",
            detail: "FE 09",
            supported: capabilities.supportsGimbal,
            unsupportedReason: "\(session.camera.nickname) does not have a gimbal.",
            safety: .liveSafe,
            frame: Commands.gimbalFlip()
        ) {
            session.gimbalStickMapping.noteRotate180(fromBody: false)
            session.clearActiveShotPresetIfMatches()
            session.confirmCapability(.gimbalMoves)
        }
    }

    /// Sets gimbal follow mode (`Follow`, `Tilt locked`, `FPV`, `Direction Lock`) using OpenCine's
    /// `GimbalControl.setModeFrames` with sequential ACK verification. Live-safe.
    @discardableResult
    public func setGimbalMode(_ mode: GimbalMode) async -> DJICameraControlOutcome {
        guard capabilities.supportsGimbal else {
            return fail(.blockedUnsupported("\(session.camera.nickname) does not have a gimbal."))
        }
        if let blocked = checkPreconditions(safety: .liveSafe) {
            return fail(blocked)
        }

        let frames = GimbalControl.setModeFrames(mode)
        let startGen = session.currentGeneration
        let startedAt = session.controlNow()
        let familyRevBefore = session.readbackRevisions.gimbalModeFamily
        let paramsRevBefore = session.readbackRevisions.gimbalParams
        session.beginControlExecution(holdsRecordingLock: false)
        defer { session.endControlExecution(holdsRecordingLock: false) }

        for (idx, frame) in frames.enumerated() {
            guard session.currentGeneration == startGen, session.hasHealthyDatalinkForControls else {
                return fail(.notSent("Connection changed during gimbal mode update."), expectedGeneration: startGen)
            }
            let reply = await session.sendControlFrameAndAwaitReply(frame, expectedGeneration: startGen)
            switch reply {
            case .accepted:
                continue
            case .refused(let reason, _):
                session.appendControlLog(command: "setGimbalMode", stage: "refused", startedAt: startedAt, detail: "\(mode.label) step \(idx + 1): \(reason)")
                return fail(.refused("\(session.camera.nickname) refused gimbal mode \(mode.label) (\(reason))."), expectedGeneration: startGen)
            case .timedOut:
                session.appendControlLog(command: "setGimbalMode", stage: "timedOut", startedAt: startedAt, detail: "\(mode.label) step \(idx + 1)")
                return fail(.timedOut, expectedGeneration: startGen)
            case .notSent:
                return fail(.notSent("Unable to send gimbal mode frame."), expectedGeneration: startGen)
            }
        }

        guard session.currentGeneration == startGen else {
            return fail(.notSent("Connection changed during gimbal mode update."), expectedGeneration: startGen)
        }
        let sawRelevantReadback: Bool = switch mode {
        case .fpv, .directionLock:
            session.readbackRevisions.gimbalModeFamily != familyRevBefore
        case .follow, .tiltLocked:
            session.readbackRevisions.gimbalModeFamily != familyRevBefore
                && session.readbackRevisions.gimbalParams != paramsRevBefore
        }
        let confirmedByReadback = sawRelevantReadback && session.controlState.gimbalMode == mode
        session.updateRequestedControlState {
            $0.gimbalMode = confirmedByReadback ? nil : mode
        }
        session.confirmCapability(.gimbalMoves)
        session.clearControlError()
        session.appendControlLog(
            command: "setGimbalMode",
            stage: confirmedByReadback ? "confirmed" : "acceptedAwaitingReadback",
            startedAt: startedAt,
            detail: mode.label
        )
        return confirmedByReadback ? .confirmed : .acceptedAwaitingReadback
    }

    /// Sets gimbal follow speed (`0x04/0x50`: Slow / Default / Fast). Live-safe.
    @discardableResult
    public func setGimbalSpeed(_ speed: GimbalSpeed) async -> DJICameraControlOutcome {
        let outcome = await executeAckedWrite(
            name: "setGimbalSpeed",
            detail: speed.label,
            supported: capabilities.supportsGimbal,
            unsupportedReason: "\(session.camera.nickname) does not have a gimbal.",
            safety: .liveSafe,
            frame: Commands.setGimbalSpeed(speed),
            readbackRevision: { session.readbackRevisions.gimbalParams },
            recordRequest: { $0.gimbalSpeed = speed },
            clearRequest: { $0.gimbalSpeed = nil },
            isConfirmedByReadback: { session.controlState.gimbalSpeed == speed }
        )
        if outcome.isSuccess {
            session.confirmCapability(.gimbalMoves)
        }
        return outcome
    }

    /// Sends one bounded virtual pan/tilt stick nudge (`0x04/0x01`, notify-only) followed by a
    /// guaranteed rest frame `(1024, 1024)` so the gimbal never continues drifting. Live-safe.
    @discardableResult
    public func nudgeGimbal(
        direction: DJIGimbalNudgeDirection,
        magnitude: Double = 0.55
    ) async -> DJICameraControlOutcome {
        guard capabilities.supportsGimbal else {
            return fail(.blockedUnsupported("\(session.camera.nickname) does not have a gimbal."))
        }
        guard magnitude.isFinite, magnitude > 0 else {
            return fail(.invalidParameter("Gimbal nudge magnitude must be positive."))
        }
        if let blocked = checkPreconditions(safety: .liveSafe) {
            return fail(blocked)
        }

        let clamped = min(max(magnitude, 0.15), 1.0)
        let panInput: Double
        let tiltInput: Double
        switch direction {
        case .up: (panInput, tiltInput) = (0, clamped)
        case .down: (panInput, tiltInput) = (0, -clamped)
        case .left: (panInput, tiltInput) = (-clamped, 0)
        case .right: (panInput, tiltInput) = (clamped, 0)
        }

        // Use OpenCine's `GimbalStickMapping` so ordinary pan crossing ±90° preserves pan direction
        // while genuine 180° flips (body `0x04/0x27` or app `FE 09`) invert picture-relative pan.
        session.gimbalStickMapping.noteAppMotion()
        let invertPan = session.gimbalStickMapping.invertPan
            || (session.controlState.gimbalFace == .selfie && !session.gimbalStickMapping.holdFace && session.gimbalStickMapping.wireFace == nil)
        let (axis0, axis1) = GimbalStick.encode(x: panInput, y: tiltInput, invertPan: invertPan)
        let startGen = session.currentGeneration
        let startedAt = session.controlNow()

        session.beginControlExecution(holdsRecordingLock: false)
        defer { session.endControlExecution(holdsRecordingLock: false) }

        guard session.sendControlFrameNoAck(
            Commands.gimbalStick(axis0: axis0, axis1: axis1),
            expectedGeneration: startGen
        ) != nil else {
            return fail(.notSent("Unable to send gimbal nudge."), expectedGeneration: startGen)
        }
        session.hasActiveGimbalNudge = true

        var restAttempted = false
        defer {
            if !restAttempted {
                if session.currentGeneration == startGen, session.hasOpenDatalinkForControls {
                    _ = session.sendControlFrameNoAck(
                        Commands.gimbalStick(axis0: GimbalStick.center, axis1: GimbalStick.center),
                        expectedGeneration: startGen,
                        allowDuringMediaBrowse: true
                    )
                }
                session.hasActiveGimbalNudge = false
            }
        }

        try? await session.controlSleep(session.gimbalNudgeDuration)

        restAttempted = true
        session.hasActiveGimbalNudge = false
        let restSent: Bool
        if session.currentGeneration == startGen, session.hasOpenDatalinkForControls {
            restSent = session.sendControlFrameNoAck(
                Commands.gimbalStick(axis0: GimbalStick.center, axis1: GimbalStick.center),
                expectedGeneration: startGen,
                allowDuringMediaBrowse: true
            ) != nil
        } else {
            restSent = false
        }

        guard restSent else {
            session.appendControlLog(command: "gimbalNudge", stage: "restFailed", startedAt: startedAt, detail: direction.label)
            return fail(.notSent("Gimbal stop/rest frame could not be sent after \(direction.label.lowercased())."), expectedGeneration: startGen)
        }

        session.clearActiveShotPresetIfMatches()
        session.clearControlError()
        session.appendControlLog(command: "gimbalNudge", stage: "sentNoAck", startedAt: startedAt, detail: direction.label)
        return .sentNoAck
    }

    /// Sends a timed absolute pan/tilt move (`0x04/0x14`, notify-only) resolved against the live
    /// gimbal attitude, model-aware pan reach (`-62°…+218°` on Pocket 4 Pro; `-48°…+225°` on
    /// Pocket 3), Shot Recall's cross-stop guard (`< 180°` pan arc), and native-pitch convention.
    @discardableResult
    public func moveGimbalTimed(
        yawDeg: Double,
        nativePitchDeg: Double,
        durationSeconds: TimeInterval = 0.5
    ) async -> DJICameraControlOutcome {
        guard capabilities.supportsGimbal else {
            return fail(.blockedUnsupported("\(session.camera.nickname) does not have a gimbal."))
        }
        guard yawDeg.isFinite, nativePitchDeg.isFinite, durationSeconds.isFinite else {
            return fail(.invalidParameter("Gimbal target angle and duration must be finite."))
        }
        if let blocked = checkPreconditions(safety: .liveSafe) {
            return fail(blocked)
        }
        for mode in [session.controlState.gimbalMode, session.requestedControlState.gimbalMode].compactMap({ $0 }) {
            if mode != .follow && mode != .tiltLocked {
                return fail(.invalidParameter("Timed gimbal move is unavailable in \(mode.label) mode; switch to Follow or Tilt Locked."))
            }
        }
        guard let wire = session.lastGimbalNativePitchWire,
              let livePitch = session.lastGimbalNativePitchDeg,
              let rawLiveYaw = session.lastGimbalYawDeg,
              let attitudeAt = session.lastGimbalAttitudeAt
        else {
            return fail(.invalidParameter("Gimbal attitude not ready yet; wait for camera pose telemetry."))
        }
        let maxFeedbackAge = session.resolvedModel.motion?.feedbackMaxAge ?? .milliseconds(300)
        guard (session.controlNow() - attitudeAt) <= maxFeedbackAge else {
            return fail(.invalidParameter("Gimbal attitude is stale; wait for fresh camera pose telemetry."))
        }
        let model = session.resolvedModel
        let liveYawUnwrapped = DJIGimbalPanPolicy.unwrapYaw(rawLiveYaw, for: model)
        let clampedYaw = DJIGimbalPanPolicy.clampPan(yawDeg, for: model)
        guard ShotRecallGimbalFraming.canSafelyPan(
            fromLiveYaw: liveYawUnwrapped,
            toTargetYaw: clampedYaw,
            for: model
        ) else {
            let panRange = DJIGimbalPanPolicy.usablePanRange(for: model)
            if !panRange.contains(liveYawUnwrapped) {
                return fail(.invalidParameter("Gimbal is currently outside safe pan reach; recenter before moving."))
            }
            let panDelta = Int(abs(clampedYaw - liveYawUnwrapped).rounded())
            return fail(.invalidParameter("Gimbal target requires a \(panDelta)° pan across the mechanical stop; recenter or pan closer first."))
        }
        guard let continuousPitch = wire.target(nativePitchDeg, around: livePitch),
              let resolvedPitch = wire.wireDeg(continuousPitch, live: livePitch)
        else {
            return fail(.invalidParameter("Gimbal pitch target is outside safe reach from current attitude."))
        }
        let quantizedDuration = ((min(max(durationSeconds, 0.1), 25.5)) * 10).rounded() / 10
        guard let frame = DJIGimbalPanPolicy.makeTimedTargetFrame(
            yawDeg: clampedYaw,
            nativePitchDeg: resolvedPitch,
            duration: quantizedDuration,
            for: model,
            nativePitch: wire
        ) else {
            return fail(.invalidParameter("Gimbal target angle or duration out of range."))
        }

        let startGen = session.currentGeneration
        let startedAt = session.controlNow()
        session.beginControlExecution(holdsRecordingLock: false)
        defer { session.endControlExecution(holdsRecordingLock: false) }

        session.gimbalStickMapping.noteAppMotion()
        guard session.sendControlFrameNoAck(frame, expectedGeneration: startGen) != nil else {
            return fail(.notSent("Unable to send timed gimbal move."), expectedGeneration: startGen)
        }
        session.clearActiveShotPresetIfMatches()
        session.clearControlError()
        session.appendControlLog(
            command: "gimbalTimedMove",
            stage: "sentNoAck",
            startedAt: startedAt,
            detail: String(format: "yaw=%.1f pitch=%.1f dur=%.1fs", clampedYaw, resolvedPitch, quantizedDuration)
        )
        return .sentNoAck
    }

    /// Stops any active timed gimbal move (`0x04/0x14` relative zero over 100 ms). Live-safe.
    @discardableResult
    public func stopGimbalTimedMove() async -> DJICameraControlOutcome {
        guard capabilities.supportsGimbal else {
            return fail(.blockedUnsupported("\(session.camera.nickname) does not have a gimbal."))
        }
        if let blocked = checkPreconditions(safety: .liveSafe) {
            return fail(blocked)
        }
        let startGen = session.currentGeneration
        let startedAt = session.controlNow()
        session.beginControlExecution(holdsRecordingLock: false)
        defer { session.endControlExecution(holdsRecordingLock: false) }

        guard session.sendControlFrameNoAck(Commands.gimbalTimedStop(), expectedGeneration: startGen) != nil else {
            return fail(.notSent("Unable to send gimbal stop."))
        }
        session.clearControlError()
        session.appendControlLog(command: "gimbalTimedStop", stage: "sentNoAck", startedAt: startedAt)
        return .sentNoAck
    }

    // MARK: - Shared execution & guards

    private func checkPreconditions(safety: DJICameraControlSafetyClass) -> DJICameraControlOutcome? {
        guard session.linkStatus.isConnected, session.hasHealthyDatalinkForControls else {
            return .blockedDisconnected("\(session.camera.nickname) is not connected.")
        }
        guard !session.isCommandInFlight,
              !session.isTestingCapabilities,
              !session.isControlCommandInFlight,
              !session.isMediaBrowseHoldingCamera,
              !session.isInPlaybackMode,
              !session.isPlaybackExitUncertain,
              !(safety == .preRollOnly && session.isFormatPokeInFlight)
        else {
            if session.isMediaBrowseHoldingCamera || session.isInPlaybackMode || session.isPlaybackExitUncertain {
                return .blockedBusy("\(session.camera.nickname) is busy in playback mode.")
            }
            return .blockedBusy("\(session.camera.nickname) is busy with another command.")
        }
        if safety == .preRollOnly {
            switch session.telemetry.recording {
            case .stopped:
                break
            case .recording:
                return .blockedWhileRecording("Stop \(session.camera.nickname) before changing this pre-roll setting.")
            case .unknown:
                return .blockedRecordingStateUnknown("\(session.camera.nickname) recording state is unknown; wait for camera status before changing pre-roll settings.")
            }
        }
        return nil
    }

    private func executeAckedAction(
        name: String,
        detail: String,
        supported: Bool,
        unsupportedReason: String,
        safety: DJICameraControlSafetyClass,
        frame: Duml.Frame,
        onConfirmed: () -> Void
    ) async -> DJICameraControlOutcome {
        guard supported else {
            return fail(.blockedUnsupported(unsupportedReason))
        }
        if let blocked = checkPreconditions(safety: safety) {
            return fail(blocked)
        }

        let startGen = session.currentGeneration
        let startedAt = session.controlNow()
        let holdsRecordingLock = (safety == .preRollOnly)
        session.beginControlExecution(holdsRecordingLock: holdsRecordingLock)
        defer { session.endControlExecution(holdsRecordingLock: holdsRecordingLock) }

        let reply = await session.sendControlFrameAndAwaitReply(frame, expectedGeneration: startGen)
        switch reply {
        case .accepted:
            guard session.currentGeneration == startGen else {
                return fail(.notSent("Connection changed before \(name) completed."), expectedGeneration: startGen)
            }
            onConfirmed()
            session.syncControlStateFromRawStatus()
            session.clearControlError()
            session.appendControlLog(command: name, stage: "confirmed", startedAt: startedAt, detail: detail)
            return .confirmed
        case .refused(let reason, _):
            session.appendControlLog(command: name, stage: "refused", startedAt: startedAt, detail: "\(detail): \(reason)")
            return fail(.refused("\(session.camera.nickname) refused \(detail) (\(reason))."), expectedGeneration: startGen)
        case .timedOut:
            session.appendControlLog(command: name, stage: "timedOut", startedAt: startedAt, detail: detail)
            return fail(.timedOut, expectedGeneration: startGen)
        case .notSent:
            session.appendControlLog(command: name, stage: "notSent", startedAt: startedAt, detail: detail)
            return fail(.notSent("Unable to send \(name) to \(session.camera.nickname)."), expectedGeneration: startGen)
        }
    }

    private func executeAckedWrite(
        name: String,
        detail: String,
        supported: Bool,
        unsupportedReason: String,
        safety: DJICameraControlSafetyClass,
        frame: Duml.Frame,
        readbackRevision: () -> UInt64,
        recordRequest: (inout DJIRequestedControlState) -> Void,
        clearRequest: (inout DJIRequestedControlState) -> Void,
        isConfirmedByReadback: () -> Bool,
        refusalHint: ((UInt8?) -> String?)? = nil,
        readbackMismatchReason: (() -> String?)? = nil
    ) async -> DJICameraControlOutcome {
        guard supported else {
            return fail(.blockedUnsupported(unsupportedReason))
        }
        if let blocked = checkPreconditions(safety: safety) {
            return fail(blocked)
        }

        let startGen = session.currentGeneration
        let startedAt = session.controlNow()
        let readbackBefore = readbackRevision()
        let holdsRecordingLock = (safety == .preRollOnly)
        session.beginControlExecution(holdsRecordingLock: holdsRecordingLock)
        defer { session.endControlExecution(holdsRecordingLock: holdsRecordingLock) }

        let reply = await session.sendControlFrameAndAwaitReply(frame, expectedGeneration: startGen)
        switch reply {
        case .accepted:
            guard session.currentGeneration == startGen else {
                return fail(.notSent("Connection changed before \(name) completed."), expectedGeneration: startGen)
            }
            let sawFreshReadback = readbackRevision() != readbackBefore
            let confirmedByReadback = sawFreshReadback && isConfirmedByReadback()
            if sawFreshReadback && !confirmedByReadback, let mismatch = readbackMismatchReason?() {
                session.updateRequestedControlState { requested in
                    clearRequest(&requested)
                }
                session.appendControlLog(
                    command: name,
                    stage: "readbackMismatch",
                    startedAt: startedAt,
                    detail: "\(detail): \(mismatch)"
                )
                return fail(.refused(mismatch), expectedGeneration: startGen)
            }
            session.updateRequestedControlState { requested in
                if confirmedByReadback {
                    clearRequest(&requested)
                } else {
                    recordRequest(&requested)
                }
            }
            session.clearControlError()
            session.appendControlLog(
                command: name,
                stage: confirmedByReadback ? "confirmed" : "acceptedAwaitingReadback",
                startedAt: startedAt,
                detail: detail
            )
            return confirmedByReadback ? .confirmed : .acceptedAwaitingReadback
        case .refused(let reason, let statusCode):
            if let hint = refusalHint?(statusCode) {
                session.appendControlLog(command: name, stage: "refused", startedAt: startedAt, detail: "\(detail): \(reason) — \(hint)")
                return fail(.refused("\(session.camera.nickname) refused \(detail) (\(reason) — \(hint))."), expectedGeneration: startGen)
            }
            session.appendControlLog(command: name, stage: "refused", startedAt: startedAt, detail: "\(detail): \(reason)")
            return fail(.refused("\(session.camera.nickname) refused \(detail) (\(reason))."), expectedGeneration: startGen)
        case .timedOut:
            session.appendControlLog(command: name, stage: "timedOut", startedAt: startedAt, detail: detail)
            return fail(.timedOut, expectedGeneration: startGen)
        case .notSent:
            session.appendControlLog(command: name, stage: "notSent", startedAt: startedAt, detail: detail)
            return fail(.notSent("Unable to send \(name) to \(session.camera.nickname)."), expectedGeneration: startGen)
        }
    }

    private func patchAndWriteAudioDSP(
        name: String,
        detail: String,
        supported: Bool,
        unsupportedReason: String,
        patch: (DJIAudioDspBlob, CameraModel) -> DJIAudioDspBlobCodec.PatchResult,
        recordRequest: (inout DJIRequestedControlState) -> Void,
        clearRequest: (inout DJIRequestedControlState) -> Void,
        isConfirmedByReadback: () -> Bool
    ) async -> DJICameraControlOutcome {
        guard supported else {
            return fail(.blockedUnsupported(unsupportedReason))
        }
        if let blocked = checkPreconditions(safety: .preRollOnly) {
            return fail(blocked)
        }

        let model = session.resolvedModel
        guard DJIAudioDspBlobCodec.expectedBlobLength(for: model) != nil else {
            let reason = "\(model.name) is not qualified for 0x02/0x9F audio DSP mutation."
            session.appendControlLog(command: name, stage: "unqualified", startedAt: session.controlNow(), detail: reason)
            return fail(.refused(reason))
        }

        let startGen = session.currentGeneration
        let startedAt = session.controlNow()
        session.beginControlExecution(holdsRecordingLock: true)
        defer { session.endControlExecution(holdsRecordingLock: true) }

        // Always read a fresh length-preserving Audio DSP blob (`0x02/0xA0`) before patching `@2`
        // so 27-byte Pocket 3 / Pocket 4 Pro blobs preserve `@26` and on-camera edits are retained.
        let baseBlob: DJIAudioDspBlob
        let getReply = await session.sendControlFrameAndAwaitReply(
            Commands.audioDspGet(),
            expectedGeneration: startGen
        )
        switch getReply {
        case .accepted(let payload):
            guard let parsed = DJIAudioDspBlobCodec.decode(fromGetReply: payload) else {
                session.appendControlLog(command: "\(name)(get)", stage: "invalidBlob", startedAt: startedAt)
                return fail(.refused("\(session.camera.nickname) returned an unreadable audio DSP profile."), expectedGeneration: startGen)
            }
            baseBlob = parsed
            DJIAudioDspBlobCodec.apply(parsed, to: &session.rawCameraStatus)
            session.syncControlStateFromRawStatus()
        case .refused(let reason, _):
            session.appendControlLog(command: "\(name)(get)", stage: "refused", startedAt: startedAt, detail: reason)
            return fail(.refused("\(session.camera.nickname) refused audio DSP read (\(reason))."), expectedGeneration: startGen)
        case .timedOut:
            session.appendControlLog(command: "\(name)(get)", stage: "timedOut", startedAt: startedAt)
            return fail(.timedOut, expectedGeneration: startGen)
        case .notSent:
            return fail(.notSent("Unable to query audio DSP state."), expectedGeneration: startGen)
        }

        // Re-verify pre-roll and link guards before validating/sending the SET write.
        guard session.currentGeneration == startGen,
              session.hasHealthyDatalinkForControls,
              session.telemetry.recording == .stopped
        else {
            return fail(.notSent("Camera state changed before audio DSP write could be sent."), expectedGeneration: startGen)
        }

        let patchedBlob: DJIAudioDspBlob
        switch patch(baseBlob, model) {
        case .patched(let blob):
            patchedBlob = blob
        case .refused(let reason):
            session.appendControlLog(command: name, stage: "refused", startedAt: startedAt, detail: reason)
            return fail(.refused(reason), expectedGeneration: startGen)
        }

        guard let setFrame = DJIAudioDspBlobCodec.encodeSetFrame(patchedBlob, model: model) else {
            let reason = "\(model.name) Audio DSP blob failed qualification before 0x02/0x9F write."
            session.appendControlLog(command: name, stage: "refused", startedAt: startedAt, detail: reason)
            return fail(.refused(reason), expectedGeneration: startGen)
        }

        let readbackBeforeSet = session.readbackRevisions.audioDsp
        let setReply = await session.sendControlFrameAndAwaitReply(
            setFrame,
            expectedGeneration: startGen
        )
        switch setReply {
        case .accepted:
            guard session.currentGeneration == startGen else {
                return fail(.notSent("Connection changed during audio DSP write."), expectedGeneration: startGen)
            }
            let confirmedByReadback = session.readbackRevisions.audioDsp != readbackBeforeSet && isConfirmedByReadback()
            session.updateRequestedControlState { requested in
                if confirmedByReadback {
                    clearRequest(&requested)
                } else {
                    recordRequest(&requested)
                }
            }
            session.clearControlError()
            session.appendControlLog(
                command: name,
                stage: confirmedByReadback ? "confirmed" : "acceptedAwaitingReadback",
                startedAt: startedAt,
                detail: detail
            )
            return confirmedByReadback ? .confirmed : .acceptedAwaitingReadback
        case .refused(let reason, _):
            session.appendControlLog(command: name, stage: "refused", startedAt: startedAt, detail: "\(detail): \(reason)")
            return fail(.refused("\(session.camera.nickname) refused \(detail) (\(reason))."), expectedGeneration: startGen)
        case .timedOut:
            session.appendControlLog(command: name, stage: "timedOut", startedAt: startedAt, detail: detail)
            return fail(.timedOut, expectedGeneration: startGen)
        case .notSent:
            return fail(.notSent("Unable to send audio DSP update."), expectedGeneration: startGen)
        }
    }

    private func fail(
        _ outcome: DJICameraControlOutcome,
        expectedGeneration: Int? = nil
    ) -> DJICameraControlOutcome {
        if let expectedGeneration, session.currentGeneration != expectedGeneration {
            return outcome
        }
        session.recordControlError(outcome.userMessage)
        return outcome
    }
}
