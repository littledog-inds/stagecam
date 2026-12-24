import Foundation
import Observation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(Vision)
import Vision
#endif

// MARK: - CameraFeatureProfile Optics & Gimbal Eligibility Extensions

public extension CameraFeatureProfile {
    /// `true` strictly when this camera has a verified motorized gimbal (`gimbal == true` and
    /// active driver pan/tilt control is `.supported`). Excludes fixed cameras (Action 6, Osmo Nano,
    /// iPhone/Android Camera Nodes, Zoom BTA-1) and unverified drivers.
    var supportsMotorizedGimbalAim: Bool {
        gimbalAndFraming.panTiltRecenter.isInteractive
    }

    /// `true` when this camera supports motorized aiming AND live preview frames for Vision Auto-Aim.
    var supportsVisionAutoAim: Bool {
        supportsMotorizedGimbalAim && transportAndPreview.livePreview.isInteractive
    }

    /// Resolves the camera's base 1x 35 mm equivalent focal length (mm) from `CameraFeatureProfile`.
    /// Uses explicit optical lens focal-length metadata when reported (e.g. iPhone/Android Camera Nodes),
    /// falling back to verified optical specs per body model.
    var baseFocalLengthEquivalentMm: Double {
        if let oneX = lensAndZoom.opticalStops.first(where: { abs($0.zoomFactor - 1.0) <= OpticalLensProfile.zoomMatchTolerance }),
           let focalMm = oneX.focalLengthEquivalentMm,
           focalMm > 0
        {
            return Double(focalMm)
        }
        if let firstOptical = lensAndZoom.opticalStops.first,
           let focalMm = firstOptical.focalLengthEquivalentMm,
           focalMm > 0,
           firstOptical.zoomFactor > 0
        {
            return Double(focalMm) / firstOptical.zoomFactor
        }
        switch modelID.lowercased() {
        case "dji-osmo-pocket-4-pro", "dji-osmo-pocket-4", "dji-osmo-pocket-3":
            return 20.0
        case "dji-osmo-action-6":
            return 13.0
        case "dji-osmo-nano":
            return 14.0
        case "insta360-luna-ultra", "insta360-luna-pro":
            return 24.0
        case "insta360-go-3s", "insta360-x3", "insta360-x4", "insta360-x5", "insta360-x6":
            return 16.0
        default:
            switch family {
            case .iPhoneCamera:
                return 24.0
            case .djiStation:
                return gimbalAndFraming.panTiltRecenter.isPresentOnHardware ? 20.0 : 14.0
            case .insta360Luna:
                return 24.0
            case .insta360GPSRemote, .insta360Bluetooth:
                return 16.0
            case .djiBluetooth, .zoomBTA1:
                return 24.0
            }
        }
    }

    /// Resolves the effective 35 mm equivalent focal length (mm) for `zoomFactor`.
    /// Honors explicit per-stop optical focal lengths (e.g. iPhone Ultra Wide 13 mm, Wide 24 mm,
    /// Telephoto 120 mm) and scales continuously with digital/hybrid zoom.
    func effectiveFocalLengthEquivalentMm(zoomFactor: Double? = nil) -> Double {
        let rawZoom = zoomFactor ?? lensAndZoom.liveReportedZoomFactor ?? 1.0
        let activeZoom = (rawZoom.isFinite && rawZoom > 0) ? rawZoom : 1.0
        if let matched = lensAndZoom.matchingStop(forZoomFactor: activeZoom),
           let explicitMm = matched.focalLengthEquivalentMm,
           explicitMm > 0
        {
            return Double(explicitMm)
        }
        if let activeOptical = lensAndZoom.activeOpticalStop(forZoomFactor: activeZoom),
           let opticalMm = activeOptical.focalLengthEquivalentMm,
           opticalMm > 0,
           activeOptical.zoomFactor > 0
        {
            return Double(opticalMm) * (activeZoom / activeOptical.zoomFactor)
        }
        return baseFocalLengthEquivalentMm * activeZoom
    }
}

// MARK: - GimbalAimMath (Pure, Deterministic Optics & Gimbal Bounds Math)

/// Optical horizontal and vertical field of view in degrees.
public struct GimbalFieldOfView: Equatable, Hashable, Sendable {
    /// Standard 35 mm full-frame horizontal sensor width (mm) used for 35 mm equivalent focal lengths.
    public static let fullFrameSensorWidthMm: Double = 36.0
    public static let defaultAspectRatio: Double = 16.0 / 9.0

    public let horizontalDeg: Double
    public let verticalDeg: Double

    public init(horizontalDeg: Double, verticalDeg: Double) {
        self.horizontalDeg = Self.clampFOV(horizontalDeg)
        self.verticalDeg = Self.clampFOV(verticalDeg)
    }

    /// Computes horizontal and vertical FOV from a base 35 mm equivalent focal length (mm) and
    /// active `zoomFactor` (`f_eff = baseFocalLengthMm * zoomFactor`).
    public static func fromFocalLengthEquivalentMm(
        _ baseFocalLengthMm: Double,
        zoomFactor: Double = 1.0,
        aspectRatio: Double = defaultAspectRatio
    ) -> GimbalFieldOfView {
        let safeFocal = (baseFocalLengthMm.isFinite && baseFocalLengthMm > 0) ? baseFocalLengthMm : 24.0
        let safeZoom = (zoomFactor.isFinite && zoomFactor > 0) ? zoomFactor : 1.0
        let safeAspect = (aspectRatio.isFinite && aspectRatio > 0.2 && aspectRatio < 5.0)
            ? aspectRatio
            : defaultAspectRatio
        let effectiveFocalMm = max(safeFocal * safeZoom, 1.0)
        let halfWidth = fullFrameSensorWidthMm * 0.5
        let halfHeight = (fullFrameSensorWidthMm / safeAspect) * 0.5
        let hfov = 2.0 * atan(halfWidth / effectiveFocalMm) * 180.0 / .pi
        let vfov = 2.0 * atan(halfHeight / effectiveFocalMm) * 180.0 / .pi
        return GimbalFieldOfView(horizontalDeg: hfov, verticalDeg: vfov)
    }

    /// Computes horizontal and vertical FOV directly from a known horizontal field of view in degrees
    /// (for example iOS `AVCaptureDevice.Format.videoFieldOfView`).
    public static func fromHorizontalFOVDegrees(
        _ horizontalDeg: Double,
        aspectRatio: Double = defaultAspectRatio
    ) -> GimbalFieldOfView {
        let clampedH = clampFOV(horizontalDeg)
        let safeAspect = (aspectRatio.isFinite && aspectRatio > 0.2 && aspectRatio < 5.0)
            ? aspectRatio
            : defaultAspectRatio
        let halfHRad = (clampedH * .pi / 180.0) * 0.5
        let vfov = 2.0 * atan(tan(halfHRad) / safeAspect) * 180.0 / .pi
        return GimbalFieldOfView(horizontalDeg: clampedH, verticalDeg: vfov)
    }

    /// Resolves live optical FOV from `CameraFeatureProfile`, active `zoomFactor`, and optional
    /// phone `videoFieldOfView` override (degrees).
    public static func resolve(
        for profile: CameraFeatureProfile,
        zoomFactor: Double? = nil,
        phoneVideoFieldOfViewDeg: Double? = nil,
        aspectRatio: Double = defaultAspectRatio
    ) -> GimbalFieldOfView {
        if let explicitFOV = phoneVideoFieldOfViewDeg, explicitFOV.isFinite, explicitFOV > 1.0 {
            return fromHorizontalFOVDegrees(explicitFOV, aspectRatio: aspectRatio)
        }
        let effectiveMm = profile.effectiveFocalLengthEquivalentMm(zoomFactor: zoomFactor)
        return fromFocalLengthEquivalentMm(effectiveMm, zoomFactor: 1.0, aspectRatio: aspectRatio)
    }

    private static func clampFOV(_ deg: Double) -> Double {
        guard deg.isFinite else { return 65.0 }
        return min(max(deg, 1.5), 165.0)
    }
}

/// Physical mechanical pan/tilt limits for one gimbal body, matching OpenCine `GimbalReach` and
/// `DJIGimbalPanPolicy` plus the `< 180°` single-move cross-stop safety arc limit.
public struct GimbalAimLimits: Equatable, Hashable, Sendable {
    public static let defaultMaxSingleMovePanArcDeg: Double = 179.0

    public let panRangeDeg: ClosedRange<Double>
    public let tiltRangeDeg: ClosedRange<Double>
    /// Strict maximum single-move pan delta (`< 180°`) preventing DJI firmware from taking the
    /// short way across the unreachable mechanical pan stop.
    public let maxSingleMovePanArcDeg: Double

    public static let defaultPocket = GimbalAimLimits(
        panRangeDeg: GimbalReach.panMinDeg...GimbalReach.panMaxDeg,
        tiltRangeDeg: ShotRecallGimbalFraming.tiltMinDeg...ShotRecallGimbalFraming.tiltMaxDeg
    )

    public static let pocket4Pro = GimbalAimLimits(
        panRangeDeg: DJIGimbalPanPolicy.pocket4ProUsablePanRangeDeg,
        tiltRangeDeg: ShotRecallGimbalFraming.tiltMinDeg...ShotRecallGimbalFraming.tiltMaxDeg
    )

    public init(
        panRangeDeg: ClosedRange<Double>,
        tiltRangeDeg: ClosedRange<Double>,
        maxSingleMovePanArcDeg: Double = GimbalAimLimits.defaultMaxSingleMovePanArcDeg
    ) {
        self.panRangeDeg = panRangeDeg
        self.tiltRangeDeg = tiltRangeDeg
        self.maxSingleMovePanArcDeg = min(max(maxSingleMovePanArcDeg, 1.0), 179.5)
    }

    public static func forModel(_ model: CameraModel?) -> GimbalAimLimits {
        GimbalAimLimits(
            panRangeDeg: DJIGimbalPanPolicy.usablePanRange(for: model),
            tiltRangeDeg: ShotRecallGimbalFraming.tiltMinDeg...ShotRecallGimbalFraming.tiltMaxDeg
        )
    }

    public static func forProfile(_ profile: CameraFeatureProfile) -> GimbalAimLimits {
        let pan = profile.gimbalAndFraming.panRangeDegrees
            ?? (GimbalReach.panMinDeg...GimbalReach.panMaxDeg)
        return GimbalAimLimits(
            panRangeDeg: pan,
            tiltRangeDeg: ShotRecallGimbalFraming.tiltMinDeg...ShotRecallGimbalFraming.tiltMaxDeg
        )
    }
}

/// Pure geometric aim solution converting a preview coordinate into bounded gimbal attitude targets.
public struct GimbalAimSolution: Equatable, Hashable, Sendable {
    public let deltaYawDeg: Double
    public let deltaPitchDeg: Double
    public let targetYawDeg: Double
    public let targetPitchDeg: Double
    public let wasClamped: Bool
    public let recommendedDurationSeconds: Double

    public init(
        deltaYawDeg: Double,
        deltaPitchDeg: Double,
        targetYawDeg: Double,
        targetPitchDeg: Double,
        wasClamped: Bool,
        recommendedDurationSeconds: Double
    ) {
        self.deltaYawDeg = deltaYawDeg
        self.deltaPitchDeg = deltaPitchDeg
        self.targetYawDeg = targetYawDeg
        self.targetPitchDeg = targetPitchDeg
        self.wasClamped = wasClamped
        self.recommendedDurationSeconds = recommendedDurationSeconds
    }
}

/// Pure, deterministic pinhole-projection gimbal aim math converting normalized preview tap
/// coordinates `(u, v)` + active optical HFOV/VFOV + current gimbal attitude `(yaw, pitch)`
/// into bounded `(targetYaw, targetPitch)` within each body's physical mechanical limits.
public enum GimbalAimMath {
    /// Converts a normalized preview point `(u, v)` (`u ∈ [0, 1]` left→right, `v ∈ [0, 1]` top→bottom)
    /// into bounded gimbal `(targetYawDeg, targetPitchDeg)` to bring that point toward
    /// `(desiredCenterX, desiredCenterY)` (default `(0.5, 0.5)`).
    ///
    /// Sign conventions match OpenCine / DJI `GimbalReach`:
    /// - Tapping right of center (`u > 0.5`) pans right (`+deltaYawDeg`).
    /// - Tapping above center (`v < 0.5`) tilts up (`+deltaPitchDeg`).
    public static func targetAttitude(
        normalizedTapX u: Double,
        normalizedTapY v: Double,
        fov: GimbalFieldOfView,
        currentYawDeg: Double,
        currentPitchDeg: Double,
        limits: GimbalAimLimits,
        damping: Double = 1.0,
        desiredCenterX: Double = 0.5,
        desiredCenterY: Double = 0.5
    ) -> GimbalAimSolution? {
        guard u.isFinite, v.isFinite,
              currentYawDeg.isFinite, currentPitchDeg.isFinite,
              damping.isFinite,
              desiredCenterX.isFinite, desiredCenterY.isFinite
        else { return nil }

        let clampedU = min(max(u, 0.0), 1.0)
        let clampedV = min(max(v, 0.0), 1.0)
        let clampedCenterX = min(max(desiredCenterX, 0.0), 1.0)
        let clampedCenterY = min(max(desiredCenterY, 0.0), 1.0)
        let gain = min(max(damping, 0.1), 1.0)

        let halfHRad = (fov.horizontalDeg * .pi / 180.0) * 0.5
        let halfVRad = (fov.verticalDeg * .pi / 180.0) * 0.5
        let tanHalfH = tan(halfHRad)
        let tanHalfV = tan(halfVRad)

        // Build 3D pinhole ray in the camera's local right-handed frame (+X right, +Y up, +Z forward)
        // and rotate through the current gimbal pitch orientation so tilted and corner taps project
        // accurately into spherical (yaw, pitch) coordinates.
        let tapX = (clampedU - 0.5) * 2.0 * tanHalfH
        let tapY = (0.5 - clampedV) * 2.0 * tanHalfV
        let tapZ = 1.0

        let currentPitchRad = currentPitchDeg * (.pi / 180.0)
        let cosP = cos(currentPitchRad)
        let sinP = sin(currentPitchRad)

        // Pitch-rotated ray relative to current yaw heading:
        let worldX = tapX
        let worldY = tapY * cosP + tapZ * sinP
        let worldZ = -tapY * sinP + tapZ * cosP

        // Guard against zenith/nadir pole crossover (`worldZ <= 0`, e.g. top-center tap at +65° pitch)
        // where `atan2(0, negative)` would flip yaw by 180° instead of preserving horizontal pan.
        let worldRayYawRad: Double
        let worldRayPitchRad: Double
        if worldZ > 1e-4 {
            worldRayYawRad = atan2(worldX, worldZ)
            worldRayPitchRad = atan2(worldY, hypot(worldX, worldZ))
        } else {
            worldRayYawRad = atan2(tapX, max(tapZ * cosP, 1e-4))
            worldRayPitchRad = worldY >= 0 ? (.pi * 0.5) : (-.pi * 0.5)
        }

        // Desired framing anchor offsets (zero when centering at (0.5, 0.5); non-zero for
        // rule-of-thirds headroom framing such as desiredCenterY = 0.44).
        let anchorX = (clampedCenterX - 0.5) * 2.0 * tanHalfH
        let anchorY = (0.5 - clampedCenterY) * 2.0 * tanHalfV
        let anchorYawOffsetRad = atan2(anchorX, 1.0)
        let anchorPitchOffsetRad = atan2(anchorY, hypot(anchorX, 1.0))

        let fullDeltaYaw = (worldRayYawRad - anchorYawOffsetRad) * (180.0 / .pi)
        let fullTargetPitch = (worldRayPitchRad - anchorPitchOffsetRad) * (180.0 / .pi)
        let fullDeltaPitch = fullTargetPitch - currentPitchDeg

        let rawDeltaYaw = fullDeltaYaw * gain
        let rawDeltaPitch = fullDeltaPitch * gain

        return boundedSolution(
            currentYawDeg: currentYawDeg,
            currentPitchDeg: currentPitchDeg,
            rawDeltaYawDeg: rawDeltaYaw,
            rawDeltaPitchDeg: rawDeltaPitch,
            limits: limits
        )
    }

    /// Computes a bounded gimbal solution for an explicit angular delta `(rawDeltaYawDeg, rawDeltaPitchDeg)`.
    public static func boundedSolution(
        currentYawDeg: Double,
        currentPitchDeg: Double,
        rawDeltaYawDeg: Double,
        rawDeltaPitchDeg: Double,
        limits: GimbalAimLimits
    ) -> GimbalAimSolution? {
        guard currentYawDeg.isFinite, currentPitchDeg.isFinite,
              rawDeltaYawDeg.isFinite, rawDeltaPitchDeg.isFinite
        else { return nil }

        let uncappedYaw = currentYawDeg + rawDeltaYawDeg
        let uncappedPitch = currentPitchDeg + rawDeltaPitchDeg

        var clampedYaw = min(max(uncappedYaw, limits.panRangeDeg.lowerBound), limits.panRangeDeg.upperBound)
        var wasClamped = abs(clampedYaw - uncappedYaw) > 1e-6

        // Enforce strict `< 180°` single-move pan arc guard relative to current yaw.
        let panDelta = clampedYaw - currentYawDeg
        if abs(panDelta) > limits.maxSingleMovePanArcDeg {
            clampedYaw = currentYawDeg + (panDelta > 0 ? limits.maxSingleMovePanArcDeg : -limits.maxSingleMovePanArcDeg)
            clampedYaw = min(max(clampedYaw, limits.panRangeDeg.lowerBound), limits.panRangeDeg.upperBound)
            wasClamped = true
        }

        let clampedPitch = min(max(uncappedPitch, limits.tiltRangeDeg.lowerBound), limits.tiltRangeDeg.upperBound)
        if abs(clampedPitch - uncappedPitch) > 1e-6 {
            wasClamped = true
        }

        let quantizedYaw = quantizeTenths(clampedYaw)
        let quantizedPitch = quantizeTenths(clampedPitch)
        let appliedDeltaYaw = quantizeTenths(quantizedYaw - currentYawDeg)
        let appliedDeltaPitch = quantizeTenths(quantizedPitch - currentPitchDeg)
        let angularMagnitude = hypot(appliedDeltaYaw, appliedDeltaPitch)

        return GimbalAimSolution(
            deltaYawDeg: appliedDeltaYaw,
            deltaPitchDeg: appliedDeltaPitch,
            targetYawDeg: quantizedYaw,
            targetPitchDeg: quantizedPitch,
            wasClamped: wasClamped,
            recommendedDurationSeconds: recommendedDuration(forAngularDistanceDeg: angularMagnitude)
        )
    }

    /// Smooth, quantized 0.1 s transition duration scaled to angular travel distance.
    public static func recommendedDuration(forAngularDistanceDeg distanceDeg: Double) -> Double {
        guard distanceDeg.isFinite, distanceDeg > 0 else { return 0.3 }
        let raw = 0.25 + (distanceDeg / 65.0)
        let clamped = min(max(raw, 0.3), 1.6)
        return (clamped * 10.0).rounded() / 10.0
    }

    private static func quantizeTenths(_ value: Double) -> Double {
        let q = (value * 10.0).rounded() / 10.0
        return abs(q) < 0.05 ? 0.0 : q
    }
}

// MARK: - Vision Auto-Aim Target Detection (Human Cluster + Bright-Stage Saliency Fallback)

/// Source of an automated Vision framing target.
public enum GimbalVisionTargetSource: Equatable, Hashable, Sendable {
    case humanCluster(count: Int)
    case attentionSaliency
    case brightStageLuminance

    public var summaryLabel: String {
        switch self {
        case .humanCluster(let count):
            count == 1 ? "1 performer detected" : "\(count) performers detected"
        case .attentionSaliency:
            "Stage saliency target"
        case .brightStageLuminance:
            "Bright stage luminance target"
        }
    }
}

/// Normalized top-down UI coordinate (`u ∈ [0, 1]` left→right, `v ∈ [0, 1]` top→bottom) returned
/// by on-device Vision or stage-luminance analysis.
public struct GimbalVisionTargetDetection: Equatable, Hashable, Sendable {
    public let normalizedX: Double
    public let normalizedY: Double
    public let source: GimbalVisionTargetSource
    public let confidence: Double

    public init(
        normalizedX: Double,
        normalizedY: Double,
        source: GimbalVisionTargetSource,
        confidence: Double
    ) {
        self.normalizedX = min(max(normalizedX, 0.0), 1.0)
        self.normalizedY = min(max(normalizedY, 0.0), 1.0)
        self.source = source
        self.confidence = min(max(confidence, 0.0), 1.0)
    }
}

/// Sendable box representation used for pure unit-testable cluster framing math.
public struct NormalizedVisionRect: Equatable, Hashable, Sendable {
    /// Bottom-left origin matching Apple Vision `CGRect` coordinates (`0...1`).
    public let minX: Double
    public let minY: Double
    public let width: Double
    public let height: Double
    public let confidence: Double

    public init(minX: Double, minY: Double, width: Double, height: Double, confidence: Double = 1.0) {
        self.minX = minX
        self.minY = minY
        self.width = width
        self.height = height
        self.confidence = confidence
    }

    public var area: Double { max(0.0, width) * max(0.0, height) }
}

/// Injectable Vision detector interface so unit tests can test both real Apple Vision + saliency
/// analysis and deterministic stub detections.
public protocol GimbalVisionDetecting: Sendable {
    #if canImport(CoreGraphics)
    func detectTarget(in image: CGImage) async -> GimbalVisionTargetDetection?
    #endif
}

/// On-device Apple `Vision` (`VNDetectHumanRectanglesRequest`) + bright-stage saliency fallback
/// detector. Zero network calls, zero external dependencies, runs off `@MainActor`.
public struct AppleVisionGimbalDetector: GimbalVisionDetecting, Sendable {
    public static let minimumHumanConfidence: Double = 0.35
    public static let minimumStageContrastDelta: Double = 24.0

    public init() {}

    /// Pure rule-of-thirds / area-weighted cluster framing centroid over Vision human rectangles
    /// (Vision bottom-left normalized coordinates → UI top-down `(u, v)`).
    /// Targets upper torso/head height (`minY + 0.62 * height` in Vision Y) to preserve headroom.
    public static func clusterTarget(from humanRects: [NormalizedVisionRect]) -> GimbalVisionTargetDetection? {
        let valid = humanRects.filter {
            $0.confidence >= minimumHumanConfidence && $0.area > 0.0004
        }
        guard !valid.isEmpty else { return nil }

        var sumW = 0.0
        var sumU = 0.0
        var sumV = 0.0
        var sumConf = 0.0

        for rect in valid {
            let weight = max(rect.area, 0.001) * rect.confidence
            let u = min(max(rect.minX + rect.width * 0.5, 0.0), 1.0)
            // Vision origin is bottom-left; 62% up from feet aims at chest/head for natural headroom.
            let visionTargetY = min(max(rect.minY + rect.height * 0.62, 0.0), 1.0)
            let v = 1.0 - visionTargetY
            sumW += weight
            sumU += u * weight
            sumV += v * weight
            sumConf += rect.confidence
        }
        guard sumW > 0 else { return nil }
        return GimbalVisionTargetDetection(
            normalizedX: sumU / sumW,
            normalizedY: sumV / sumW,
            source: .humanCluster(count: valid.count),
            confidence: sumConf / Double(valid.count)
        )
    }

    #if canImport(CoreGraphics)
    public func detectTarget(in image: CGImage) async -> GimbalVisionTargetDetection? {
        await Task.detached(priority: .userInitiated) {
            Self.detectSynchronously(in: image)
        }.value
    }

    /// Runs `VNDetectHumanRectanglesRequest` first, then falls back to bright-stage luminance
    /// saliency (and `VNGenerateAttentionBasedSaliencyImageRequest` if contrast is subtle).
    public static func detectSynchronously(in image: CGImage) -> GimbalVisionTargetDetection? {
        #if canImport(Vision)
        let humanRequest = VNDetectHumanRectanglesRequest()
        humanRequest.upperBodyOnly = true
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        if (try? handler.perform([humanRequest])) != nil,
           let observations = humanRequest.results,
           !observations.isEmpty
        {
            let rects = observations.map { obs in
                NormalizedVisionRect(
                    minX: Double(obs.boundingBox.minX),
                    minY: Double(obs.boundingBox.minY),
                    width: Double(obs.boundingBox.width),
                    height: Double(obs.boundingBox.height),
                    confidence: Double(obs.confidence)
                )
            }
            if let target = clusterTarget(from: rects) {
                return target
            }
        }
        #endif

        // Fallback 1: deterministic bright-stage luminance centroid (ideal for lit empty stage in dark auditorium).
        if let brightTarget = detectBrightStageLuminance(in: image) {
            return brightTarget
        }

        #if canImport(Vision)
        // Fallback 2: Apple Vision attention-based saliency for evenly lit stages.
        let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()
        let saliencyHandler = VNImageRequestHandler(cgImage: image, options: [:])
        if (try? saliencyHandler.perform([saliencyRequest])) != nil,
           let obs = saliencyRequest.results?.first,
           let salientBoxes = obs.salientObjects,
           !salientBoxes.isEmpty
        {
            var sumArea = 0.0
            var sumU = 0.0
            var sumV = 0.0
            for box in salientBoxes {
                let area = max(Double(box.boundingBox.width * box.boundingBox.height), 0.001)
                let u = Double(box.boundingBox.midX)
                let v = 1.0 - Double(box.boundingBox.midY)
                sumArea += area
                sumU += u * area
                sumV += v * area
            }
            if sumArea > 0 {
                return GimbalVisionTargetDetection(
                    normalizedX: sumU / sumArea,
                    normalizedY: sumV / sumArea,
                    source: .attentionSaliency,
                    confidence: 0.6
                )
            }
        }
        #endif

        return nil
    }

    /// Downsamples `image` to a 64×36 grayscale grid and locates the luminance-weighted centroid
    /// of the brightest stage region when contrast over the dark auditorium floor exceeds
    /// `minimumStageContrastDelta`. Runs in `< 1 ms` on Apple Silicon / A12.
    public static func detectBrightStageLuminance(in image: CGImage) -> GimbalVisionTargetDetection? {
        let width = 64
        let height = 36
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Compute mean and peak luminance to reject flat/completely dark frames.
        var sum = 0.0
        var maxVal: UInt8 = 0
        var minVal: UInt8 = 255
        for p in pixels {
            sum += Double(p)
            if p > maxVal { maxVal = p }
            if p < minVal { minVal = p }
        }
        let mean = sum / Double(pixels.count)
        let contrast = Double(maxVal) - mean
        guard contrast >= minimumStageContrastDelta, maxVal >= 45 else {
            return nil
        }

        // Threshold at 70% between mean and peak to isolate the illuminated stage pool.
        let threshold = mean + contrast * 0.55
        var weightSum = 0.0
        var xSum = 0.0
        var ySum = 0.0

        for y in 0..<height {
            for x in 0..<width {
                let lum = Double(pixels[y * width + x])
                guard lum >= threshold else { continue }
                let w = (lum - threshold) + 1.0
                weightSum += w
                xSum += (Double(x) + 0.5) / Double(width) * w
                ySum += (Double(y) + 0.5) / Double(height) * w
            }
        }
        guard weightSum > 0 else { return nil }
        let confidence = min(max(contrast / 128.0, 0.25), 0.95)
        return GimbalVisionTargetDetection(
            normalizedX: xSum / weightSum,
            normalizedY: ySum / weightSum,
            source: .brightStageLuminance,
            confidence: confidence
        )
    }
    #endif
}

// MARK: - GimbalAutoAimService Endpoints, Outcomes & Undo Snapshots

/// Pre-aim gimbal attitude snapshot retained for instant 1-tap Undo Aim.
public struct GimbalAimUndoSnapshot: Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let cameraNickname: String
    public let preAimFraming: ShotRecallGimbalFraming
    public let capturedAt: Date

    public init(
        cameraID: UUID,
        cameraNickname: String,
        preAimFraming: ShotRecallGimbalFraming,
        capturedAt: Date = Date()
    ) {
        self.cameraID = cameraID
        self.cameraNickname = cameraNickname
        self.preAimFraming = preAimFraming
        self.capturedAt = capturedAt
    }
}

/// Outcome of one per-camera gimbal aim or undo operation.
public enum GimbalAimOutcome: Equatable, Hashable, Sendable {
    case aimed(targetYawDeg: Double, targetPitchDeg: Double, detail: String)
    case restored(yawDeg: Double, pitchDeg: Double)
    case blockedUnsupported(String)
    case blockedWhileRecording(String)
    case blockedRecordingStateUnknown(String)
    case blockedDisconnected(String)
    case blockedNoAttitude(String)
    case blockedNoPreviewFrame(String)
    case blockedNoTargetDetected(String)
    case failed(String)

    public var isSuccess: Bool {
        switch self {
        case .aimed, .restored: true
        default: false
        }
    }

    public var message: String {
        switch self {
        case .aimed(let yaw, let pitch, let detail):
            let formatted = String(
                format: "Pan %.1f° · Tilt %.1f°",
                locale: Locale(identifier: "en_US_POSIX"),
                yaw,
                pitch
            )
            return detail.isEmpty ? formatted : "\(detail) (\(formatted))"
        case .restored(let yaw, let pitch):
            return String(
                format: "Restored Pan %.1f° · Tilt %.1f°",
                locale: Locale(identifier: "en_US_POSIX"),
                yaw,
                pitch
            )
        case .blockedUnsupported(let msg),
             .blockedWhileRecording(let msg),
             .blockedRecordingStateUnknown(let msg),
             .blockedDisconnected(let msg),
             .blockedNoAttitude(let msg),
             .blockedNoPreviewFrame(let msg),
             .blockedNoTargetDetected(let msg),
             .failed(let msg):
            return msg
        }
    }
}

/// Per-camera result entry returned by `GimbalAutoAimService`.
public struct GimbalAimCameraResult: Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let cameraNickname: String
    public let outcome: GimbalAimOutcome
    public let detection: GimbalVisionTargetDetection?

    public init(
        cameraID: UUID,
        cameraNickname: String,
        outcome: GimbalAimOutcome,
        detection: GimbalVisionTargetDetection? = nil
    ) {
        self.cameraID = cameraID
        self.cameraNickname = cameraNickname
        self.outcome = outcome
        self.detection = detection
    }

    public var isSuccess: Bool { outcome.isSuccess }
}

/// Aggregate result for batch operations (`aimAllWithVision`, Stage Plot look-at, Undo Aim).
public struct GimbalAimBatchResult: Equatable, Hashable, Sendable {
    public let title: String
    public let results: [GimbalAimCameraResult]

    public init(title: String, results: [GimbalAimCameraResult]) {
        self.title = title
        self.results = results
    }

    public var aimedCount: Int {
        results.filter(\.isSuccess).count
    }

    public var blockedRecordingCount: Int {
        results.filter {
            if case .blockedWhileRecording = $0.outcome { return true }
            return false
        }.count
    }

    public var clampedCount: Int {
        results.filter {
            if case .aimed(_, _, let detail) = $0.outcome {
                return detail.contains("clamped") || detail.contains("reach limit")
            }
            return false
        }.count
    }

    public var summary: String {
        let total = results.count
        let succeeded = aimedCount
        let clamped = clampedCount
        let clampSuffix = clamped > 0 ? " (\(clamped) clamped to reach limit)" : ""
        if total == 0 {
            return "No eligible gimbal cameras connected."
        }
        if succeeded == total {
            return "\(title): aimed \(succeeded) gimbal\(succeeded == 1 ? "" : "s")\(clampSuffix)."
        }
        if succeeded == 0 {
            if let first = results.first {
                return "\(first.cameraNickname): \(first.outcome.message)"
            }
            return "\(title): no cameras moved."
        }
        return "\(title): moved \(succeeded) of \(total) gimbal\(total == 1 ? "" : "s")\(clampSuffix)."
    }
}

/// Protocol seam allowing `GimbalAutoAimService` to drive real `DJIStationSession` instances and
/// deterministic unit-test fakes without vendor lock-in.
@MainActor
public protocol GimbalAimCameraEndpoint: AnyObject {
    var cameraID: UUID { get }
    var cameraNickname: String { get }
    var linkStatus: CameraLinkStatus { get }
    var connectionGeneration: UInt64 { get }
    var recordingState: RecordingState { get }
    var featureProfile: CameraFeatureProfile { get }
    /// Live zoom factor when confirmed (or `1.0` on fixed-lens bodies); `nil` on variable-zoom
    /// bodies until fresh zoom telemetry arrives after connect/reconnect.
    var activeZoomFactor: Double? { get }
    var currentGimbalFramingSnapshot: ShotRecallGimbalFraming? { get }
    var gimbalAimLimits: GimbalAimLimits { get }
    func moveGimbalToDisplayTarget(
        yawDeg: Double,
        pitchDeg: Double,
        durationSeconds: TimeInterval
    ) async -> DJICameraControlOutcome
    #if canImport(CoreGraphics)
    func capturePreviewCGImageForVision() async -> CGImage?
    #endif
}

extension DJIStationSession: GimbalAimCameraEndpoint {
    public var cameraNickname: String { camera.nickname }
    public var recordingState: RecordingState { telemetry.recording }
    public var activeZoomFactor: Double? {
        if hasReportedZoomFactor {
            return currentZoomFactor
        }
        // Never assume 1x on variable-zoom bodies before fresh zoom feedback arrives after reconnect.
        return featureProfile.lensAndZoom.hasSelectableStops ? nil : 1.0
    }
    public var gimbalAimLimits: GimbalAimLimits {
        GimbalAimLimits.forModel(resolvedModel)
    }

    #if canImport(CoreGraphics)
    public func capturePreviewCGImageForVision() async -> CGImage? {
        await liveVideo.captureLatestPreviewCGImage()
    }
    #endif
}

/// Coordinates Tap-to-Aim, One-Tap Vision **"Aim All Gimbals"**, Stage Plot Look-At aiming, and
/// instant 1-tap **Undo Aim** across all eligible gimbal cameras.
///
/// Hard Live-Show Safety Invariants:
/// 1. Strictly gates eligibility via `CameraFeatureProfile.supportsMotorizedGimbalAim` (`gimbal == true`).
/// 2. Strictly refuses to move cameras whose `recordingState != .stopped` by default unless the
///    operator explicitly unlocks `allowAutoAimWhileRecording` in Preferences.
/// 3. NEVER stops or interrupts an active recording under any circumstance.
@MainActor
@Observable
public final class GimbalAutoAimService {
    public private(set) var isAiming: Bool = false
    public private(set) var lastResultSummary: String?
    public private(set) var lastBatchResult: GimbalAimBatchResult?
    public private(set) var undoSnapshotsByCamera: [UUID: GimbalAimUndoSnapshot] = [:]
    public private(set) var lastBatchUndoSnapshots: [GimbalAimUndoSnapshot] = []

    @ObservationIgnored private let endpointsProvider: @MainActor () -> [any GimbalAimCameraEndpoint]
    @ObservationIgnored private let singleCameraEndpointProvider: (@MainActor (UUID) -> (any GimbalAimCameraEndpoint)?)?
    @ObservationIgnored private let allowWhileRecordingProvider: @MainActor () -> Bool
    @ObservationIgnored private let visionDetector: any GimbalVisionDetecting
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let logStore: SessionLogStore?
    /// Per-camera monotonic request epoch preventing stale async Vision runs from overriding newer
    /// tap, drag, Stage Plot, or undo commands.
    @ObservationIgnored private var aimEpochByCamera: [UUID: UInt64] = [:]

    private func bumpAimEpoch(for cameraID: UUID) -> UInt64 {
        let next = (aimEpochByCamera[cameraID] ?? 0) &+ 1
        aimEpochByCamera[cameraID] = next
        return next
    }

    private func resolveSingleEndpoint(for cameraID: UUID) -> (any GimbalAimCameraEndpoint)? {
        if let direct = singleCameraEndpointProvider?(cameraID) {
            return direct
        }
        return endpointsProvider().first(where: { $0.cameraID == cameraID })
    }

    public init(
        endpointsProvider: @escaping @MainActor () -> [any GimbalAimCameraEndpoint],
        singleCameraEndpointProvider: (@MainActor (UUID) -> (any GimbalAimCameraEndpoint)?)? = nil,
        allowWhileRecordingProvider: @escaping @MainActor () -> Bool = { false },
        visionDetector: any GimbalVisionDetecting = AppleVisionGimbalDetector(),
        dateNow: @escaping @Sendable () -> Date = Date.init,
        // Named Sendable function default for Swift 6.2 cross-module compatibility.
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:),
        logStore: SessionLogStore? = nil
    ) {
        self.endpointsProvider = endpointsProvider
        self.singleCameraEndpointProvider = singleCameraEndpointProvider
        self.allowWhileRecordingProvider = allowWhileRecordingProvider
        self.visionDetector = visionDetector
        self.dateNow = dateNow
        self.sleep = sleep
        self.logStore = logStore
    }

    /// True when a 1-tap Undo Aim snapshot is available for `cameraID` (or any camera when `nil`).
    public func hasUndoSnapshot(for cameraID: UUID? = nil) -> Bool {
        if let cameraID {
            return undoSnapshotsByCamera[cameraID] != nil
        }
        return !lastBatchUndoSnapshots.isEmpty || !undoSnapshotsByCamera.isEmpty
    }

    /// Clears stored Undo snapshots (for example when disconnecting all cameras).
    public func clearUndoSnapshots() {
        undoSnapshotsByCamera.removeAll()
        lastBatchUndoSnapshots.removeAll()
    }

    /// Removes any retained Undo snapshot and epoch for a camera removed from the kit.
    public func clearUndoSnapshot(for cameraID: UUID) {
        undoSnapshotsByCamera.removeValue(forKey: cameraID)
        lastBatchUndoSnapshots.removeAll { $0.cameraID == cameraID }
        aimEpochByCamera.removeValue(forKey: cameraID)
    }

    /// Clears the last displayed result summary when an operator dismisses the status banner.
    public func clearLastResultSummary() {
        lastResultSummary = nil
    }

    /// Resets all in-memory aim history, status banners, undo snapshots, and request epochs
    /// during explicit full local data erasure (`StageCamDataEraser.eraseAllLocalData`).
    public func resetAfterDataErasure() {
        clearUndoSnapshots()
        aimEpochByCamera.removeAll()
        lastResultSummary = nil
        lastBatchResult = nil
    }

    /// Tap-to-Aim on one gimbal camera's live preview (`u ∈ [0, 1]` left→right, `v ∈ [0, 1]` top→bottom).
    @discardableResult
    public func tapToAim(
        cameraID: UUID,
        normalizedX u: Double,
        normalizedY v: Double,
        damping: Double = 1.0,
        desiredCenterX: Double = 0.5,
        desiredCenterY: Double = 0.5
    ) async -> GimbalAimCameraResult {
        guard let endpoint = resolveSingleEndpoint(for: cameraID) else {
            let result = GimbalAimCameraResult(
                cameraID: cameraID,
                cameraNickname: "Camera",
                outcome: .blockedDisconnected("Camera not found in active kit.")
            )
            lastResultSummary = result.outcome.message
            return result
        }

        if let blocked = safetyBlockOutcome(for: endpoint) {
            let result = GimbalAimCameraResult(
                cameraID: endpoint.cameraID,
                cameraNickname: endpoint.cameraNickname,
                outcome: blocked
            )
            lastResultSummary = "\(endpoint.cameraNickname): \(blocked.message)"
            return result
        }

        guard let liveAttitude = endpoint.currentGimbalFramingSnapshot else {
            let result = GimbalAimCameraResult(
                cameraID: endpoint.cameraID,
                cameraNickname: endpoint.cameraNickname,
                outcome: .blockedNoAttitude("Waiting for fresh gimbal attitude telemetry.")
            )
            lastResultSummary = "\(endpoint.cameraNickname): \(result.outcome.message)"
            return result
        }

        guard let activeZoom = endpoint.activeZoomFactor else {
            let result = GimbalAimCameraResult(
                cameraID: endpoint.cameraID,
                cameraNickname: endpoint.cameraNickname,
                outcome: .failed("Waiting for live zoom telemetry before aiming.")
            )
            lastResultSummary = "\(endpoint.cameraNickname): \(result.outcome.message)"
            return result
        }

        let fov = GimbalFieldOfView.resolve(
            for: endpoint.featureProfile,
            zoomFactor: activeZoom
        )
        guard let solution = GimbalAimMath.targetAttitude(
            normalizedTapX: u,
            normalizedTapY: v,
            fov: fov,
            currentYawDeg: liveAttitude.yawDeg,
            currentPitchDeg: liveAttitude.pitchDeg,
            limits: endpoint.gimbalAimLimits,
            damping: damping,
            desiredCenterX: desiredCenterX,
            desiredCenterY: desiredCenterY
        ) else {
            let result = GimbalAimCameraResult(
                cameraID: endpoint.cameraID,
                cameraNickname: endpoint.cameraNickname,
                outcome: .failed("Invalid tap coordinate or gimbal attitude.")
            )
            lastResultSummary = result.outcome.message
            return result
        }

        isAiming = true
        defer { isAiming = false }

        _ = bumpAimEpoch(for: endpoint.cameraID)
        let moveOutcome = await endpoint.moveGimbalToDisplayTarget(
            yawDeg: solution.targetYawDeg,
            pitchDeg: solution.targetPitchDeg,
            durationSeconds: solution.recommendedDurationSeconds
        )

        let result: GimbalAimCameraResult
        if moveOutcome.isSuccess {
            let snapshot = GimbalAimUndoSnapshot(
                cameraID: endpoint.cameraID,
                cameraNickname: endpoint.cameraNickname,
                preAimFraming: liveAttitude,
                capturedAt: dateNow()
            )
            undoSnapshotsByCamera[endpoint.cameraID] = snapshot
            lastBatchUndoSnapshots = [snapshot]
            let clampNote = solution.wasClamped ? " (clamped to reach)" : ""
            result = GimbalAimCameraResult(
                cameraID: endpoint.cameraID,
                cameraNickname: endpoint.cameraNickname,
                outcome: .aimed(
                    targetYawDeg: solution.targetYawDeg,
                    targetPitchDeg: solution.targetPitchDeg,
                    detail: "Tap-to-Aim\(clampNote)"
                )
            )
            logStore?.append("autoAim", "\(endpoint.cameraNickname) tap-to-aim → \(result.outcome.message)")
        } else {
            result = GimbalAimCameraResult(
                cameraID: endpoint.cameraID,
                cameraNickname: endpoint.cameraNickname,
                outcome: .failed(moveOutcome.userMessage ?? "Could not slew gimbal.")
            )
        }
        lastResultSummary = "\(endpoint.cameraNickname): \(result.outcome.message)"
        lastBatchResult = GimbalAimBatchResult(title: "Tap-to-Aim", results: [result])
        return result
    }

    /// Runs on-device Vision (`VNDetectHumanRectanglesRequest` + bright-stage saliency fallback) on
    /// one gimbal camera and slews it smoothly to frame detected performers / stage center.
    @discardableResult
    public func aimCameraWithVision(cameraID: UUID) async -> GimbalAimCameraResult {
        guard let endpoint = resolveSingleEndpoint(for: cameraID) else {
            let result = GimbalAimCameraResult(
                cameraID: cameraID,
                cameraNickname: "Camera",
                outcome: .blockedDisconnected("Camera not found in active kit.")
            )
            lastResultSummary = result.outcome.message
            return result
        }

        isAiming = true
        defer { isAiming = false }

        let (requestEpoch, result, snapshot) = await runVisionAimForEndpoint(endpoint)
        if let snapshot, aimEpochByCamera[endpoint.cameraID] == requestEpoch {
            undoSnapshotsByCamera[endpoint.cameraID] = snapshot
            lastBatchUndoSnapshots = [snapshot]
        }
        lastResultSummary = "\(endpoint.cameraNickname): \(result.outcome.message)"
        lastBatchResult = GimbalAimBatchResult(title: "Vision Auto-Aim", results: [result])
        return result
    }

    /// One-Tap **"Aim All Gimbals"**: runs on-device Apple Vision concurrently across every
    /// gimbal-capable camera (`CameraFeatureProfile.supportsMotorizedGimbalAim`), frames detected
    /// performers (or bright stage fallback), and records a single batch Undo Aim snapshot.
    @discardableResult
    public func aimAllWithVision() async -> GimbalAimBatchResult {
        let allEndpoints = endpointsProvider()
        let gimbalEndpoints = allEndpoints.filter { $0.featureProfile.supportsMotorizedGimbalAim }

        guard !gimbalEndpoints.isEmpty else {
            let batch = GimbalAimBatchResult(title: "Vision Auto-Aim", results: [])
            lastBatchResult = batch
            lastResultSummary = "No gimbal-capable cameras in active kit."
            return batch
        }

        isAiming = true
        defer { isAiming = false }

        // Evaluate all eligible gimbal cameras concurrently via structured concurrency.
        let gimbalIDs = gimbalEndpoints.map(\.cameraID)
        var results: [GimbalAimCameraResult] = []
        var newUndoSnapshots: [GimbalAimUndoSnapshot] = []

        await withTaskGroup(of: (Int, UInt64, GimbalAimCameraResult, GimbalAimUndoSnapshot?)?.self) { group in
            for (index, cameraID) in gimbalIDs.enumerated() {
                group.addTask {
                    await self.runVisionAimForCameraID(index: index, cameraID: cameraID)
                }
            }
            var indexed: [(Int, UInt64, GimbalAimCameraResult, GimbalAimUndoSnapshot?)] = []
            for await item in group {
                if let item { indexed.append(item) }
            }
            indexed.sort { $0.0 < $1.0 }
            for (_, reqEpoch, res, snap) in indexed {
                results.append(res)
                // Only store undo snapshots that were NOT superseded by a newer command while
                // another camera in this batch was still analyzing its frame.
                if let snap, aimEpochByCamera[snap.cameraID] == reqEpoch {
                    newUndoSnapshots.append(snap)
                    undoSnapshotsByCamera[snap.cameraID] = snap
                }
            }
        }

        if !newUndoSnapshots.isEmpty {
            lastBatchUndoSnapshots = newUndoSnapshots
        }

        let batch = GimbalAimBatchResult(title: "Vision Auto-Aim", results: results)
        lastBatchResult = batch
        lastResultSummary = batch.summary
        logStore?.append("autoAim", batch.summary)
        return batch
    }

    /// Slews one or more gimbal cameras to explicit display `(yawDeg, pitchDeg)` targets (used by
    /// Stage Plot tap-stage-to-aim and cone-drag slew), enforcing all recording and capability guards.
    /// Pass `overrideUndoFramings` when a multi-step gesture (like live cone dragging) wants the
    /// undo snapshot to capture the gesture's initial pose once the first move succeeds, and
    /// `clampedTargetCameraIDs` for targets already clamped against mechanical reach in Stage Plot.
    @discardableResult
    public func aimCameras(
        targets: [UUID: (yawDeg: Double, pitchDeg: Double, durationSeconds: Double)],
        title: String = "Stage Plot Aim",
        recordUndo: Bool = true,
        overrideUndoFramings: [UUID: ShotRecallGimbalFraming] = [:],
        clampedTargetCameraIDs: Set<UUID> = []
    ) async -> GimbalAimBatchResult {
        let endpointsByID = Dictionary(uniqueKeysWithValues: endpointsProvider().map { ($0.cameraID, $0) })
        guard !targets.isEmpty else {
            let batch = GimbalAimBatchResult(title: title, results: [])
            lastBatchResult = batch
            lastResultSummary = "No gimbal cameras targeted."
            return batch
        }

        isAiming = true
        defer { isAiming = false }

        var results: [GimbalAimCameraResult] = []
        var batchUndo: [GimbalAimUndoSnapshot] = []

        let orderedIDs = endpointsProvider().map(\.cameraID).filter { targets[$0] != nil }
        for id in orderedIDs {
            guard let endpoint = endpointsByID[id], let target = targets[id] else { continue }
            if let blocked = safetyBlockOutcome(for: endpoint) {
                results.append(
                    GimbalAimCameraResult(
                        cameraID: endpoint.cameraID,
                        cameraNickname: endpoint.cameraNickname,
                        outcome: blocked
                    )
                )
                continue
            }
            guard let liveAttitude = endpoint.currentGimbalFramingSnapshot else {
                results.append(
                    GimbalAimCameraResult(
                        cameraID: endpoint.cameraID,
                        cameraNickname: endpoint.cameraNickname,
                        outcome: .blockedNoAttitude("Waiting for fresh gimbal attitude telemetry.")
                    )
                )
                continue
            }

            let deltaYaw = target.yawDeg - liveAttitude.yawDeg
            let deltaPitch = target.pitchDeg - liveAttitude.pitchDeg
            guard let bounded = GimbalAimMath.boundedSolution(
                currentYawDeg: liveAttitude.yawDeg,
                currentPitchDeg: liveAttitude.pitchDeg,
                rawDeltaYawDeg: deltaYaw,
                rawDeltaPitchDeg: deltaPitch,
                limits: endpoint.gimbalAimLimits
            ) else {
                results.append(
                    GimbalAimCameraResult(
                        cameraID: endpoint.cameraID,
                        cameraNickname: endpoint.cameraNickname,
                        outcome: .failed("Invalid gimbal target angle.")
                    )
                )
                continue
            }

            let duration = ShotRecallPreset.sanitizeTransitionDuration(
                target.durationSeconds > 0 ? target.durationSeconds : bounded.recommendedDurationSeconds
            )
            _ = bumpAimEpoch(for: endpoint.cameraID)
            let moveOutcome = await endpoint.moveGimbalToDisplayTarget(
                yawDeg: bounded.targetYawDeg,
                pitchDeg: bounded.targetPitchDeg,
                durationSeconds: duration
            )

            if moveOutcome.isSuccess {
                if recordUndo {
                    let snap = GimbalAimUndoSnapshot(
                        cameraID: endpoint.cameraID,
                        cameraNickname: endpoint.cameraNickname,
                        preAimFraming: overrideUndoFramings[endpoint.cameraID] ?? liveAttitude,
                        capturedAt: dateNow()
                    )
                    undoSnapshotsByCamera[endpoint.cameraID] = snap
                    batchUndo.append(snap)
                }
                let isClamped = bounded.wasClamped || clampedTargetCameraIDs.contains(endpoint.cameraID)
                let clampNote = isClamped ? " (clamped to reach limit)" : ""
                results.append(
                    GimbalAimCameraResult(
                        cameraID: endpoint.cameraID,
                        cameraNickname: endpoint.cameraNickname,
                        outcome: .aimed(
                            targetYawDeg: bounded.targetYawDeg,
                            targetPitchDeg: bounded.targetPitchDeg,
                            detail: "\(title)\(clampNote)"
                        )
                    )
                )
            } else {
                results.append(
                    GimbalAimCameraResult(
                        cameraID: endpoint.cameraID,
                        cameraNickname: endpoint.cameraNickname,
                        outcome: .failed(moveOutcome.userMessage ?? "Could not slew gimbal.")
                    )
                )
            }
        }

        if recordUndo && !batchUndo.isEmpty {
            lastBatchUndoSnapshots = batchUndo
        }

        let batch = GimbalAimBatchResult(title: title, results: results)
        lastBatchResult = batch
        lastResultSummary = batch.summary
        logStore?.append("autoAim", batch.summary)
        return batch
    }

    /// Instant 1-tap **Undo Aim**: restores the pre-aim gimbal attitude for `cameraID` (or the
    /// entire previous batch when `cameraID == nil`), honoring all recording-safety invariants.
    @discardableResult
    public func undoLastAim(for cameraID: UUID? = nil) async -> GimbalAimBatchResult {
        let snapshots: [GimbalAimUndoSnapshot]
        if let cameraID {
            snapshots = undoSnapshotsByCamera[cameraID].map { [$0] } ?? []
        } else if !lastBatchUndoSnapshots.isEmpty {
            snapshots = lastBatchUndoSnapshots
        } else {
            snapshots = Array(undoSnapshotsByCamera.values)
        }

        guard !snapshots.isEmpty else {
            let batch = GimbalAimBatchResult(title: "Undo Aim", results: [])
            lastResultSummary = "No previous aim to undo."
            return batch
        }

        isAiming = true
        defer { isAiming = false }

        var results: [GimbalAimCameraResult] = []
        var restoredIDs: Set<UUID> = []

        for snap in snapshots {
            guard let endpoint = resolveSingleEndpoint(for: snap.cameraID) else {
                // Prune stale undo entries for cameras that are no longer present.
                restoredIDs.insert(snap.cameraID)
                results.append(
                    GimbalAimCameraResult(
                        cameraID: snap.cameraID,
                        cameraNickname: snap.cameraNickname,
                        outcome: .blockedDisconnected("\(snap.cameraNickname) is no longer available.")
                    )
                )
                continue
            }
            if let blocked = safetyBlockOutcome(for: endpoint) {
                results.append(
                    GimbalAimCameraResult(
                        cameraID: endpoint.cameraID,
                        cameraNickname: endpoint.cameraNickname,
                        outcome: blocked
                    )
                )
                continue
            }
            let framing = snap.preAimFraming
            let undoEpoch = bumpAimEpoch(for: endpoint.cameraID)
            let startConnectionGen = endpoint.connectionGeneration

            // If a multi-step cone drag spanned >= 180°, split the restore across a safe midpoint
            // hop so DJI firmware never rejects the >= 180° cross-stop arc.
            let moveOutcome: DJICameraControlOutcome
            if let current = endpoint.currentGimbalFramingSnapshot,
               abs(framing.yawDeg - current.yawDeg) >= endpoint.gimbalAimLimits.maxSingleMovePanArcDeg
            {
                let midYaw = ((current.yawDeg + framing.yawDeg) * 0.5 * 10.0).rounded() / 10.0
                let midPitch = ((current.pitchDeg + framing.pitchDeg) * 0.5 * 10.0).rounded() / 10.0
                let hop1 = await endpoint.moveGimbalToDisplayTarget(
                    yawDeg: midYaw,
                    pitchDeg: midPitch,
                    durationSeconds: 0.4
                )
                if hop1.isSuccess {
                    try? await sleep(.milliseconds(450))
                    if aimEpochByCamera[endpoint.cameraID] != undoEpoch
                        || endpoint.connectionGeneration != startConnectionGen
                    {
                        moveOutcome = .refused("Undo Aim interrupted by newer command or connection change.")
                    } else if let midBlock = safetyBlockOutcome(for: endpoint) {
                        results.append(
                            GimbalAimCameraResult(
                                cameraID: endpoint.cameraID,
                                cameraNickname: endpoint.cameraNickname,
                                outcome: midBlock
                            )
                        )
                        continue
                    } else {
                        moveOutcome = await endpoint.moveGimbalToDisplayTarget(
                            yawDeg: framing.yawDeg,
                            pitchDeg: framing.pitchDeg,
                            durationSeconds: 0.4
                        )
                    }
                } else {
                    moveOutcome = hop1
                }
            } else {
                moveOutcome = await endpoint.moveGimbalToDisplayTarget(
                    yawDeg: framing.yawDeg,
                    pitchDeg: framing.pitchDeg,
                    durationSeconds: 0.5
                )
            }
            if moveOutcome.isSuccess {
                restoredIDs.insert(snap.cameraID)
                results.append(
                    GimbalAimCameraResult(
                        cameraID: endpoint.cameraID,
                        cameraNickname: endpoint.cameraNickname,
                        outcome: .restored(yawDeg: framing.yawDeg, pitchDeg: framing.pitchDeg)
                    )
                )
            } else {
                results.append(
                    GimbalAimCameraResult(
                        cameraID: endpoint.cameraID,
                        cameraNickname: endpoint.cameraNickname,
                        outcome: .failed(moveOutcome.userMessage ?? "Could not restore gimbal attitude.")
                    )
                )
            }
        }

        for id in restoredIDs {
            undoSnapshotsByCamera.removeValue(forKey: id)
        }
        lastBatchUndoSnapshots.removeAll { restoredIDs.contains($0.cameraID) }

        let batch = GimbalAimBatchResult(title: "Undo Aim", results: results)
        lastBatchResult = batch
        lastResultSummary = batch.aimedCount > 0
            ? "Undo Aim: restored \(batch.aimedCount) gimbal\(batch.aimedCount == 1 ? "" : "s")."
            : batch.summary
        logStore?.append("autoAim", lastResultSummary ?? "Undo Aim")
        return batch
    }

    // MARK: - Internal Helpers

    private func safetyBlockOutcome(for endpoint: any GimbalAimCameraEndpoint) -> GimbalAimOutcome? {
        guard endpoint.featureProfile.supportsMotorizedGimbalAim else {
            return .blockedUnsupported("\(endpoint.cameraNickname) does not have a motorized gimbal.")
        }
        guard endpoint.linkStatus.isConnected else {
            return .blockedDisconnected("\(endpoint.cameraNickname) is offline.")
        }
        let allowRecording = allowWhileRecordingProvider()
        switch endpoint.recordingState {
        case .stopped:
            return nil
        case .recording:
            if !allowRecording {
                return .blockedWhileRecording(
                    "Auto-aim blocked while recording (unlock in Preferences to allow live aim)."
                )
            }
            return nil
        case .unknown:
            if !allowRecording {
                return .blockedRecordingStateUnknown(
                    "Recording state is unknown; waiting for confirmed stopped telemetry before aiming."
                )
            }
            return nil
        }
    }

    private func runVisionAimForCameraID(
        index: Int,
        cameraID: UUID
    ) async -> (Int, UInt64, GimbalAimCameraResult, GimbalAimUndoSnapshot?)? {
        guard let endpoint = endpointsProvider().first(where: { $0.cameraID == cameraID }) else {
            return nil
        }
        let (reqEpoch, res, snap) = await runVisionAimForEndpoint(endpoint)
        return (index, reqEpoch, res, snap)
    }

    private func runVisionAimForEndpoint(
        _ endpoint: any GimbalAimCameraEndpoint
    ) async -> (UInt64, GimbalAimCameraResult, GimbalAimUndoSnapshot?) {
        let requestEpoch = bumpAimEpoch(for: endpoint.cameraID)

        if let blocked = safetyBlockOutcome(for: endpoint) {
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: blocked
                ),
                nil
            )
        }
        guard endpoint.featureProfile.supportsVisionAutoAim else {
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: .blockedUnsupported("\(endpoint.cameraNickname) does not support live-preview Vision auto-aim.")
                ),
                nil
            )
        }
        guard let liveAttitude = endpoint.currentGimbalFramingSnapshot else {
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: .blockedNoAttitude("Waiting for fresh gimbal attitude telemetry.")
                ),
                nil
            )
        }
        guard let capturedZoomFactor = endpoint.activeZoomFactor else {
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: .failed("Waiting for live zoom telemetry before aiming.")
                ),
                nil
            )
        }

        #if canImport(CoreGraphics)
        let capturedConnectionGeneration = endpoint.connectionGeneration

        guard let frameImage = await endpoint.capturePreviewCGImageForVision() else {
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: .blockedNoPreviewFrame("Enable live preview to run Vision Auto-Aim.")
                ),
                nil
            )
        }
        guard let detection = await visionDetector.detectTarget(in: frameImage) else {
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: .blockedNoTargetDetected("No performers or lit stage detected in frame.")
                ),
                nil
            )
        }

        // Reject stale Vision results if another aim/undo command, disconnect/reconnect (checked
        // by connectionGeneration), zoom change, or significant gimbal movement occurred.
        guard aimEpochByCamera[endpoint.cameraID] == requestEpoch else {
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: .failed("Vision Auto-Aim superseded by a newer aim command.")
                ),
                nil
            )
        }
        guard endpoint.connectionGeneration == capturedConnectionGeneration,
              endpoint.linkStatus.isConnected
        else {
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: .blockedDisconnected("Camera connection changed during Vision analysis.")
                ),
                nil
            )
        }
        guard let currentZoom = endpoint.activeZoomFactor,
              abs(currentZoom - capturedZoomFactor) <= 0.05
        else {
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: .failed("Camera zoom changed during Vision analysis; retry Auto-Aim.")
                ),
                nil
            )
        }
        guard let freshAttitude = endpoint.currentGimbalFramingSnapshot,
              abs(freshAttitude.yawDeg - liveAttitude.yawDeg) <= 2.0,
              abs(freshAttitude.pitchDeg - liveAttitude.pitchDeg) <= 2.0
        else {
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: .failed("Gimbal moved during Vision analysis; retry Auto-Aim.")
                ),
                nil
            )
        }

        // Re-verify live-show safety after async Vision analysis in case recording started mid-analysis!
        if let postVisionBlock = safetyBlockOutcome(for: endpoint) {
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: postVisionBlock
                ),
                nil
            )
        }

        let fov = GimbalFieldOfView.resolve(
            for: endpoint.featureProfile,
            zoomFactor: currentZoom
        )
        // Rule-of-thirds vertical framing anchor (0.44 places heads slightly above vertical midline)
        // with gentle 0.88 damping to prevent visual-servo overshoot.
        guard let solution = GimbalAimMath.targetAttitude(
            normalizedTapX: detection.normalizedX,
            normalizedTapY: detection.normalizedY,
            fov: fov,
            currentYawDeg: freshAttitude.yawDeg,
            currentPitchDeg: freshAttitude.pitchDeg,
            limits: endpoint.gimbalAimLimits,
            damping: 0.88,
            desiredCenterX: 0.5,
            desiredCenterY: 0.44
        ) else {
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: .failed("Could not compute gimbal target from Vision detection.")
                ),
                nil
            )
        }

        let moveOutcome = await endpoint.moveGimbalToDisplayTarget(
            yawDeg: solution.targetYawDeg,
            pitchDeg: solution.targetPitchDeg,
            durationSeconds: solution.recommendedDurationSeconds
        )
        if moveOutcome.isSuccess {
            let snapshot = GimbalAimUndoSnapshot(
                cameraID: endpoint.cameraID,
                cameraNickname: endpoint.cameraNickname,
                preAimFraming: freshAttitude,
                capturedAt: dateNow()
            )
            return (
                requestEpoch,
                GimbalAimCameraResult(
                    cameraID: endpoint.cameraID,
                    cameraNickname: endpoint.cameraNickname,
                    outcome: .aimed(
                        targetYawDeg: solution.targetYawDeg,
                        targetPitchDeg: solution.targetPitchDeg,
                        detail: detection.source.summaryLabel
                    ),
                    detection: detection
                ),
                snapshot
            )
        }
        return (
            requestEpoch,
            GimbalAimCameraResult(
                cameraID: endpoint.cameraID,
                cameraNickname: endpoint.cameraNickname,
                outcome: .failed(moveOutcome.userMessage ?? "Could not slew gimbal."),
                detection: detection
            ),
            nil
        )
        #else
        return (
            requestEpoch,
            GimbalAimCameraResult(
                cameraID: endpoint.cameraID,
                cameraNickname: endpoint.cameraNickname,
                outcome: .blockedUnsupported("Vision frame analysis unavailable on this platform.")
            ),
            nil
        )
        #endif
    }
}
