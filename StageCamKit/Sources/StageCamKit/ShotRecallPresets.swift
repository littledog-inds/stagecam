import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

/// Gimbal pan/tilt framing target stored inside a `ShotRecallPreset`.
///
/// Angles use OpenCine's verified DJI `GimbalReach` coordinate space:
/// - `yawDeg`: unwrapped pan angle in `-48°...+225°` (`0°` = front center).
/// - `pitchDeg`: display look-up tilt in `-44°...+70°` (positive = tilt up, negative = tilt down).
/// - `nativePitchDeg`: optional raw `0x04/0x05` `@0` native absolute pitch (`-180°...+180°`)
///   captured directly from live camera pose so `0x04/0x14` recall reproduces the exact motor pose
///   across both wrapped (Pocket 4 / early Pocket 3) and continuous (current Pocket 3) firmware.
/// - `useRecenterCommand`: when `true`, recall executes hardware recenter (`0x04/0x4C FE 08`)
///   with DUML ACK confirmation instead of a timed `0x04/0x14` angle target.
public struct ShotRecallGimbalFraming: Codable, Equatable, Hashable, Sendable {
    public static let panMinDeg: Double = GimbalReach.panMinDeg
    public static let panMaxDeg: Double = GimbalReach.panMaxDeg
    /// Union of verified DJI Pocket mechanical pan bounds (`-62°` Pocket 4 Pro … `+225°` Pocket 3)
    /// used for model-agnostic preset storage before model-specific reach enforcement at recall time.
    public static let storagePanMinDeg: Double = min(DJIGimbalPanPolicy.pocket4ProPanMinDeg, GimbalReach.panMinDeg)
    public static let storagePanMaxDeg: Double = max(DJIGimbalPanPolicy.pocket4ProPanMaxDeg, GimbalReach.panMaxDeg)
    public static let tiltMinDeg: Double = GimbalReach.tiltMinDeg
    public static let tiltMaxDeg: Double = GimbalReach.tiltMaxDeg

    /// Returns the model-aware usable mechanical pan bounds (`-62°...+218°` on Pocket 4 Pro;
    /// `-48°...+225°` on Pocket 3 / default).
    public static func panRange(for model: CameraModel?) -> ClosedRange<Double> {
        DJIGimbalPanPolicy.usablePanRange(for: model)
    }

    public var yawDeg: Double
    public var pitchDeg: Double
    public var nativePitchDeg: Double?
    public var useRecenterCommand: Bool

    public init(
        yawDeg: Double = 0,
        pitchDeg: Double = 0,
        nativePitchDeg: Double? = nil,
        useRecenterCommand: Bool = false
    ) {
        self.yawDeg = Self.sanitizePan(yawDeg)
        self.pitchDeg = Self.sanitizeTilt(pitchDeg)
        self.nativePitchDeg = Self.sanitizeNativePitch(nativePitchDeg)
        self.useRecenterCommand = useRecenterCommand
    }

    /// Convenience framing representing hardware gimbal recenter (`0x04/0x4C FE 08`).
    public static let recenter = ShotRecallGimbalFraming(
        yawDeg: 0,
        pitchDeg: 0,
        nativePitchDeg: nil,
        useRecenterCommand: true
    )

    private enum CodingKeys: String, CodingKey {
        case yawDeg
        case pitchDeg
        case nativePitchDeg
        case useRecenterCommand
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawYaw = try c.decodeIfPresent(Double.self, forKey: .yawDeg) ?? 0
        let rawPitch = try c.decodeIfPresent(Double.self, forKey: .pitchDeg) ?? 0
        let rawNative = try c.decodeIfPresent(Double.self, forKey: .nativePitchDeg)
        let recenter = try c.decodeIfPresent(Bool.self, forKey: .useRecenterCommand) ?? false
        self.init(
            yawDeg: rawYaw,
            pitchDeg: rawPitch,
            nativePitchDeg: rawNative,
            useRecenterCommand: recenter
        )
    }

    /// Unwraps raw `0x04/0x05` yaw (`-180°...+180°`) into the model's continuous pan domain WITHOUT
    /// clamping, preserving out-of-range measurements so `canSafelyMove` / `canSafelyPan` can
    /// reject live poses past the mechanical reach.
    public static func unwrapLiveYaw(_ rawDeg: Double, for model: CameraModel? = nil) -> Double {
        DJIGimbalPanPolicy.unwrapYaw(rawDeg, for: model)
    }

    /// Unwraps and clamps raw `0x04/0x05` yaw (`-180°...+180°`) into the model's usable pan bounds
    /// (`-62°...+218°` on Pocket 4 Pro; `-48°...+225°` on Pocket 3 / default).
    public static func unwrapYaw(_ rawDeg: Double, for model: CameraModel? = nil) -> Double {
        guard rawDeg.isFinite else { return 0 }
        let clamped = DJIGimbalPanPolicy.clampPan(unwrapLiveYaw(rawDeg, for: model), for: model)
        return (clamped * 10).rounded() / 10
    }

    /// Validates whether a single native `0x04/0x14` pan move from `liveYawDeg` to `targetYawDeg`
    /// stays inside `model`'s usable pan reach and avoids crossing the unreachable pan stop.
    ///
    /// Matches OpenCine's `GimbalMoveEngine.canSendNativeTarget`: any pan delta `>= 180°` could
    /// cause DJI firmware to rotate the short way straight into the mechanical stop.
    public static func canSafelyPan(
        fromLiveYaw liveYawDeg: Double,
        toTargetYaw targetYawDeg: Double,
        for model: CameraModel? = nil
    ) -> Bool {
        let panBounds = panRange(for: model)
        guard liveYawDeg.isFinite, targetYawDeg.isFinite,
              panBounds.contains(liveYawDeg),
              panBounds.contains(targetYawDeg)
        else { return false }
        let quantizedTargetYaw = (targetYawDeg * 10).rounded() / 10
        return abs(quantizedTargetYaw - liveYawDeg) < 180.0
    }

    /// Validates whether a single native `0x04/0x14` timed target from `(liveYawDeg, livePitchDeg)`
    /// to `target` stays inside `model`'s usable pan reach and `GimbalReach` tilt bounds while
    /// avoiding crossing the unreachable pan stop.
    public static func canSafelyMove(
        fromLiveYaw liveYawDeg: Double,
        livePitchDeg: Double,
        to target: ShotRecallGimbalFraming,
        for model: CameraModel? = nil
    ) -> Bool {
        guard canSafelyPan(fromLiveYaw: liveYawDeg, toTargetYaw: target.yawDeg, for: model),
              livePitchDeg.isFinite, target.pitchDeg.isFinite,
              (tiltMinDeg...tiltMaxDeg).contains(livePitchDeg),
              (tiltMinDeg...tiltMaxDeg).contains(target.pitchDeg)
        else { return false }
        return true
    }

    public func normalized() -> ShotRecallGimbalFraming {
        ShotRecallGimbalFraming(
            yawDeg: yawDeg,
            pitchDeg: pitchDeg,
            nativePitchDeg: nativePitchDeg,
            useRecenterCommand: useRecenterCommand
        )
    }

    /// Compact, locale-independent framing label for inspector rows and HUD badges.
    public var summaryLabel: String {
        if useRecenterCommand {
            return "Recenter"
        }
        let yawText = Self.formatSignedDegrees(yawDeg)
        let pitchText = Self.formatSignedDegrees(pitchDeg)
        return "Pan \(yawText) · Tilt \(pitchText)"
    }

    private static func sanitizePan(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        let clamped = min(max(value, storagePanMinDeg), storagePanMaxDeg)
        return (clamped * 10).rounded() / 10
    }

    private static func sanitizeTilt(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        let clamped = GimbalReach.clampTilt(value)
        return (clamped * 10).rounded() / 10
    }

    private static func sanitizeNativePitch(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        var wrapped = value.truncatingRemainder(dividingBy: 360)
        if wrapped > 180 { wrapped -= 360 }
        if wrapped < -180 { wrapped += 360 }
        return (wrapped * 10).rounded() / 10
    }

    private static func formatSignedDegrees(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        let normalizedZero = abs(rounded) < 0.05 ? 0.0 : rounded
        let sign = normalizedZero > 0 ? "+" : ""
        if abs(normalizedZero - normalizedZero.rounded()) < 0.05 {
            return "\(sign)\(Int(normalizedZero.rounded()))°"
        }
        return String(format: "%@%.1f°", locale: Locale(identifier: "en_US_POSIX"), sign, normalizedZero)
    }
}

/// Broadcast PTZ-style Shot Recall Preset combining optional motorized gimbal pan/tilt framing,
/// optional optical lens selection (`#30` `OpticalLensSelector`), and optional digital zoom stop.
///
/// Persisted per camera inside `KitCamera.shotPresets` in `show-kit.json`, bounded to at most
/// `ShotRecallPreset.maxPresetsPerCamera` (5) named presets per camera.
public struct ShotRecallPreset: Identifiable, Codable, Equatable, Hashable, Sendable {
    public static let maxPresetsPerCamera = 5
    public static let maxNameLength = 40
    public static let minTransitionDurationSeconds: Double = 0.1
    public static let maxTransitionDurationSeconds: Double = 5.0
    public static let defaultTransitionDurationSeconds: Double = 0.8

    public static let suggestedNames: [String] = [
        "Wide",
        "Lead Vocal",
        "Keys",
        "Audience",
        "Drums",
    ]

    public var id: UUID
    public var name: String
    public var gimbalFraming: ShotRecallGimbalFraming?
    public var opticalLensID: String?
    public var zoomFactor: Double?
    public var transitionDurationSeconds: Double

    public init(
        id: UUID = UUID(),
        name: String,
        gimbalFraming: ShotRecallGimbalFraming? = nil,
        opticalLensID: String? = nil,
        zoomFactor: Double? = nil,
        transitionDurationSeconds: Double = ShotRecallPreset.defaultTransitionDurationSeconds
    ) {
        self.id = id
        self.name = Self.sanitizeName(name)
        self.gimbalFraming = gimbalFraming?.normalized()
        self.opticalLensID = Self.sanitizeLensID(opticalLensID)
        self.zoomFactor = Self.sanitizeZoomFactor(zoomFactor)
        self.transitionDurationSeconds = Self.sanitizeTransitionDuration(transitionDurationSeconds)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case gimbalFraming
        case opticalLensID
        case zoomFactor
        case transitionDurationSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let decodedName = try c.decodeIfPresent(String.self, forKey: .name) ?? "Shot"
        let decodedFraming = try c.decodeIfPresent(ShotRecallGimbalFraming.self, forKey: .gimbalFraming)
        let decodedLensID = try c.decodeIfPresent(String.self, forKey: .opticalLensID)
        let decodedZoom = try c.decodeIfPresent(Double.self, forKey: .zoomFactor)
        let decodedDuration = try c.decodeIfPresent(Double.self, forKey: .transitionDurationSeconds)
            ?? Self.defaultTransitionDurationSeconds
        self.init(
            id: decodedID,
            name: decodedName,
            gimbalFraming: decodedFraming,
            opticalLensID: decodedLensID,
            zoomFactor: decodedZoom,
            transitionDurationSeconds: decodedDuration
        )
    }

    /// Returns a normalized copy with clamped angles, quantized 0.1 s transition duration,
    /// trimmed name, and validated optical lens / zoom values.
    public func normalized() -> ShotRecallPreset {
        ShotRecallPreset(
            id: id,
            name: name,
            gimbalFraming: gimbalFraming,
            opticalLensID: opticalLensID,
            zoomFactor: zoomFactor,
            transitionDurationSeconds: transitionDurationSeconds
        )
    }

    /// Strips any framing/lens/zoom fields unsupported by `capability`.
    public func sanitized(for capability: ShotRecallCapability) -> ShotRecallPreset {
        var copy = normalized()
        if !capability.supportsGimbalFraming {
            copy.gimbalFraming = nil
        }
        if !capability.supportsOpticalLens {
            copy.opticalLensID = nil
        }
        if !capability.supportsDigitalZoom {
            copy.zoomFactor = nil
        }
        return copy
    }

    /// True when this preset specifies at least one actionable recall target.
    public var hasActionableTarget: Bool {
        gimbalFraming != nil || opticalLensID != nil || zoomFactor != nil
    }

    /// Compact human-readable summary for Inspector lists and accessibility labels.
    public func summary(lensProfile: OpticalLensProfile? = nil) -> String {
        var parts: [String] = []
        if let framing = gimbalFraming {
            parts.append(framing.summaryLabel)
        }
        var lensLabel: String?
        if let opticalLensID {
            if let matched = lensProfile?.lenses.first(where: { $0.id == opticalLensID }) {
                lensLabel = matched.displayLabel
            } else {
                lensLabel = Self.fallbackLensLabel(for: opticalLensID)
            }
        }
        if let zoomFactor {
            let zoomLabel = OpticalLens.formatZoomLabel(zoomFactor)
            if let lensLabel, lensLabel != zoomLabel {
                parts.append("\(lensLabel) → \(zoomLabel)")
            } else {
                parts.append(zoomLabel)
            }
        } else if let lensLabel {
            parts.append(lensLabel)
        }
        if let framing = gimbalFraming, !framing.useRecenterCommand {
            parts.append(
                String(
                    format: "%.1fs",
                    locale: Locale(identifier: "en_US_POSIX"),
                    transitionDurationSeconds
                )
            )
        }
        return parts.isEmpty ? "No target configured" : parts.joined(separator: " · ")
    }

    public static func sanitizeName(_ raw: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(maxNameLength))
    }

    public static func sanitizeTransitionDuration(_ raw: Double) -> Double {
        guard raw.isFinite else { return defaultTransitionDurationSeconds }
        let clamped = min(max(raw, minTransitionDurationSeconds), maxTransitionDurationSeconds)
        return (clamped * 10).rounded() / 10
    }

    private static func sanitizeLensID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func sanitizeZoomFactor(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite, raw > 0 else { return nil }
        // Preserve full floating-point precision so physical lens handoff boundaries (such as
        // Pocket 4 Pro lens position 650 at ~2.99539x vs 651 at 3.0x) reproduce accurately.
        return raw
    }

    private static func fallbackLensLabel(for lensID: String) -> String {
        if let dash = lensID.lastIndex(of: "-") {
            let suffix = String(lensID[lensID.index(after: dash)...])
            if !suffix.isEmpty { return suffix }
        }
        return lensID
    }
}

/// Hardware-derived Shot Recall capability profile for one camera body.
///
/// Strictly gated on OpenCine's `CameraCaptureProfile`, `OpticalLensProfile`, and verified
/// transport capabilities so non-gimbal cameras never show fake motorized framing controls.
public struct ShotRecallCapability: Equatable, Hashable, Sendable {
    public let supportsGimbalFraming: Bool
    public let supportsOpticalLens: Bool
    public let supportsDigitalZoom: Bool
    /// `true` when lens switching requires the camera to be confirmed stopped (e.g. iPhone Camera Node).
    /// `false` on DJI Osmo Pocket bodies where gimbal moves and `0x02/0xB8` zoom are live-safe.
    public let requiresStoppedForLensSwitch: Bool
    public let summaryReason: String

    public init(
        supportsGimbalFraming: Bool,
        supportsOpticalLens: Bool,
        supportsDigitalZoom: Bool,
        requiresStoppedForLensSwitch: Bool = false,
        summaryReason: String
    ) {
        self.supportsGimbalFraming = supportsGimbalFraming
        self.supportsOpticalLens = supportsOpticalLens
        self.supportsDigitalZoom = supportsDigitalZoom
        self.requiresStoppedForLensSwitch = requiresStoppedForLensSwitch
        self.summaryReason = summaryReason
    }

    /// True when the camera supports at least one Shot Recall dimension (gimbal, optical lens, or zoom).
    public var isSupported: Bool {
        supportsGimbalFraming || supportsOpticalLens || supportsDigitalZoom
    }

    /// True only for motorized gimbal cameras (DJI Osmo Pocket 3 / Pocket 4 / Pocket 4 Pro).
    public var isGimbalCapable: Bool {
        supportsGimbalFraming
    }

    public static func unsupported(reason: String) -> ShotRecallCapability {
        ShotRecallCapability(
            supportsGimbalFraming: false,
            supportsOpticalLens: false,
            supportsDigitalZoom: false,
            requiresStoppedForLensSwitch: false,
            summaryReason: reason
        )
    }

    /// Derives Shot Recall capability strictly from `KitCamera` family, OpenCine DJI capture profile,
    /// and brand-neutral `OpticalLensProfile` / zoom stops.
    public static func make(
        for camera: KitCamera,
        opticalLensProfile: OpticalLensProfile? = nil,
        supportedZoomStops: [Double]? = nil,
        phoneAvailableLenses: [PhoneLensDescriptor]? = nil
    ) -> ShotRecallCapability {
        switch camera.family {
        case .djiStation:
            let model = CameraModel.resolve(
                modelId: camera.modelId,
                name: camera.bleAdvertisedName ?? camera.modelName
            )
            return make(
                forDJIModel: model,
                opticalLensProfile: opticalLensProfile,
                supportedZoomStops: supportedZoomStops
            )

        case .iPhoneCamera:
            let hasMultiLens: Bool = {
                if let phoneAvailableLenses {
                    return phoneAvailableLenses.count > 1
                }
                if let opticalLensProfile {
                    return opticalLensProfile.isMultiLens
                }
                return camera.capabilities[.switchLensOrZoom] == .confirmed
            }()
            if hasMultiLens {
                return ShotRecallCapability(
                    supportsGimbalFraming: false,
                    supportsOpticalLens: true,
                    supportsDigitalZoom: false,
                    requiresStoppedForLensSwitch: true,
                    summaryReason: "Supports optical lens shot stops while stopped (no motorized gimbal)."
                )
            }
            return .unsupported(
                reason: "\(camera.modelName) has no motorized gimbal and has not reported multiple optical lenses."
            )

        case .zoomBTA1:
            return .unsupported(
                reason: "\(camera.modelName) (Zoom BTA-1 BLE) is an audio/transport recorder with no gimbal or lens control."
            )

        case .insta360Bluetooth, .insta360GPSRemote, .djiBluetooth:
            return .unsupported(
                reason: "\(camera.modelName) over Bluetooth does not expose motorized gimbal or lens shot recall."
            )

        case .insta360Luna:
            return .unsupported(
                reason: "\(camera.modelName) Shot Recall is not yet verified on this transport."
            )
        }
    }

    /// Derives Shot Recall capability for a resolved DJI `CameraModel` from OpenCine's
    /// `CameraCaptureProfile` / `DJICaptureCapabilityProfile`.
    public static func make(
        forDJIModel model: CameraModel,
        opticalLensProfile: OpticalLensProfile? = nil,
        supportedZoomStops: [Double]? = nil
    ) -> ShotRecallCapability {
        let isOsmo = !model.isDrone
        guard isOsmo else {
            return .unsupported(reason: "\(model.name) is not a supported Osmo camera body.")
        }

        let captureProfile = model.captureProfile ?? DJICaptureCapabilityProfile.make(for: model)
        let hasGimbal = captureProfile.hasGimbal ?? model.hasGimbal
        let resolvedLensProfile = opticalLensProfile ?? OpticalLensProfile.from(djiModel: model)
        let hasOpticalMultiLens = resolvedLensProfile.isMultiLens

        let hasDigitalZoom: Bool
        if let supportedZoomStops {
            hasDigitalZoom = supportedZoomStops.count > 1
        } else if let opticalLensProfile {
            hasDigitalZoom = opticalLensProfile.zoomStops.count > 1
        } else {
            hasDigitalZoom = (captureProfile.supportsZoom ?? model.supportsZoom)
                && resolvedLensProfile.zoomStops.count > 1
        }

        let summary: String
        switch (hasGimbal, hasOpticalMultiLens, hasDigitalZoom) {
        case (true, true, true):
            summary = "Motorized gimbal framing, optical lens selection, and digital zoom stops."
        case (true, true, false):
            summary = "Motorized gimbal framing and optical lens selection."
        case (true, false, true):
            summary = "Motorized gimbal framing and digital zoom stops."
        case (true, false, false):
            summary = "Motorized gimbal framing."
        case (false, true, true):
            summary = "Optical lens and digital zoom shot stops (no motorized gimbal)."
        case (false, true, false):
            summary = "Optical lens shot stops (no motorized gimbal)."
        case (false, false, true):
            summary = "Digital zoom shot stops (no motorized gimbal)."
        case (false, false, false):
            summary = "\(model.name) has no motorized gimbal or remote optical/zoom shot recall."
        }

        return ShotRecallCapability(
            supportsGimbalFraming: hasGimbal,
            supportsOpticalLens: hasOpticalMultiLens,
            supportsDigitalZoom: hasDigitalZoom,
            requiresStoppedForLensSwitch: false,
            summaryReason: summary
        )
    }
}

/// Execution outcome for one stage (gimbal or lens/zoom) during `recallShotPreset(_:)`.
public enum ShotRecallStageStatus: Equatable, Hashable, Sendable {
    case skipped(reason: String)
    /// Notify-only DJI wire command (such as `0x04/0x14` timed gimbal move) sent with verified pose.
    case sentNoAck(detail: String)
    /// Camera returned `0x00` ACK for the stage without fresh confirming readback yet.
    case acceptedAwaitingReadback(detail: String)
    /// Camera confirmed the target via explicit action ACK or matching fresh readback telemetry.
    case confirmed(detail: String)
    case failed(reason: String)

    public var isSuccess: Bool {
        switch self {
        case .skipped, .sentNoAck, .acceptedAwaitingReadback, .confirmed: true
        case .failed: false
        }
    }

    public var detailText: String {
        switch self {
        case .skipped(let reason): reason
        case .sentNoAck(let detail): detail
        case .acceptedAwaitingReadback(let detail): detail
        case .confirmed(let detail): detail
        case .failed(let reason): reason
        }
    }
}

/// Overall outcome for a `recallShotPreset(_:)` operation.
public enum ShotRecallOutcome: Equatable, Hashable, Sendable {
    case succeeded
    case partialSuccess(String)
    case blockedUnsupported(String)
    case blockedDisconnected(String)
    case blockedBusy(String)
    case blockedInPlayback(String)
    case blockedWhileRecording(String)
    case failed(String)

    public var isSuccess: Bool {
        if case .succeeded = self { return true }
        return false
    }

    public var errorMessage: String? {
        switch self {
        case .succeeded:
            return nil
        case .partialSuccess(let msg),
             .blockedUnsupported(let msg),
             .blockedDisconnected(let msg),
             .blockedBusy(let msg),
             .blockedInPlayback(let msg),
             .blockedWhileRecording(let msg),
             .failed(let msg):
            return msg
        }
    }
}

/// Structured result returned from recalling a `ShotRecallPreset`.
public struct ShotRecallResult: Equatable, Hashable, Sendable {
    public let presetID: UUID
    public let presetName: String
    public let outcome: ShotRecallOutcome
    public let gimbalStage: ShotRecallStageStatus
    public let lensOrZoomStage: ShotRecallStageStatus
    public let summaryMessage: String

    public init(
        presetID: UUID,
        presetName: String,
        outcome: ShotRecallOutcome,
        gimbalStage: ShotRecallStageStatus,
        lensOrZoomStage: ShotRecallStageStatus,
        summaryMessage: String
    ) {
        self.presetID = presetID
        self.presetName = presetName
        self.outcome = outcome
        self.gimbalStage = gimbalStage
        self.lensOrZoomStage = lensOrZoomStage
        self.summaryMessage = summaryMessage
    }

    public var isSuccess: Bool { outcome.isSuccess }
}

public extension OpticalLensProfile {
    /// Validates whether `factor` is legal to write in `context`, honoring write-blocking modes
    /// (e.g. D-Log2), discrete `allowedZoomStops` restrictions (e.g. Pocket 4 Pro Slow-Mo `[1x, 3x]`),
    /// `allowedLensIDs`, and continuous resolution zoom ceilings.
    ///
    /// Returns `nil` when permitted, or an operator-facing rejection reason when blocked.
    func zoomFactorBlockReason(
        _ factor: Double,
        in context: OpticalCaptureContext,
        cameraName: String
    ) -> String? {
        guard factor.isFinite, factor >= CamFov.minFactor - 0.01 else {
            return "Zoom factor must be at least 1x."
        }
        if let blockReason = zoomWriteBlockReason(in: context) {
            return blockReason
        }

        let legalStops = legalZoomStops(in: context).filter { $0 >= 1.0 }
        guard let maxAllowed = legalStops.max(),
              maxAllowed > 1.0 || abs(factor - 1.0) <= Self.zoomMatchTolerance
        else {
            return "\(cameraName) does not allow remote zoom in its current mode."
        }

        let activeRestrictions: [OpticalLensRestriction] = [
            context.shootingMode.flatMap { modeRestrictions[$0] },
            context.resolution.flatMap { resolutionRestrictions[$0] },
            context.colorProfile.flatMap { colorRestrictions[$0] },
        ].compactMap { $0 }

        // If any active restriction specifies discrete allowed stops (e.g. Slow-Mo / Time-Lapse /
        // Low-Light `[1x, 3x]`), verify at DJI wire lens-position precision so intermediate values
        // like Pocket 4 Pro lens position 650 (~2.99539x, wide sensor) cannot slip past a 3x (651)
        // discrete stop check.
        if activeRestrictions.contains(where: { $0.allowedZoomStops != nil }) {
            let requestedPosition = CamFov.lensPosition(for: factor)
            let matchesDiscreteStop = legalStops.contains { stop in
                CamFov.lensPosition(for: stop) == requestedPosition
                    && abs(stop - factor) <= Self.zoomMatchTolerance
            }
            if !matchesDiscreteStop {
                let allowedList = legalStops.map(OpticalLens.formatZoomLabel).joined(separator: ", ")
                let modeLabel = context.shootingMode?.displayName ?? "current"
                return "\(OpticalLens.formatZoomLabel(factor)) is unavailable in \(modeLabel) mode (allowed: \(allowedList))."
            }
        }

        for restriction in activeRestrictions {
            if let allowedLensIDs = restriction.allowedLensIDs, !lenses.isEmpty {
                guard let active = activeLens(forZoomFactor: factor), allowedLensIDs.contains(active.id) else {
                    return restriction.reason ?? "\(OpticalLens.formatZoomLabel(factor)) is unavailable in the current mode."
                }
            }
            if let minFactor = restriction.minZoomFactor, factor < minFactor - 1e-6 {
                return restriction.reason ?? "\(cameraName) requires at least \(OpticalLens.formatZoomLabel(minFactor)) in its current mode."
            }
            if let maxFactor = restriction.maxZoomFactor, factor > maxFactor + 1e-6 {
                return restriction.reason ?? "\(cameraName) caps zoom at \(OpticalLens.formatZoomLabel(maxFactor)) in its current mode."
            }
        }

        if factor > maxAllowed + 1e-6 {
            return "\(cameraName) caps zoom at \(OpticalLens.formatZoomLabel(maxAllowed)) in its current mode."
        }

        return nil
    }
}
