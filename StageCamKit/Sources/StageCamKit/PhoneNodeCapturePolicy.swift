import Foundation
#if canImport(CoreVideo)
import CoreVideo
#endif

/// Effective preview delivery settings resolved for an iPhone Camera Node (`C2`).
public struct PhoneNodePreviewDemandState: Equatable, Sendable {
    public let isConnectionEnabled: Bool
    public let effectiveMaxFPS: Int
    public let maxWidth: Int
    public let jpegQuality: Double

    public init(
        isConnectionEnabled: Bool,
        effectiveMaxFPS: Int,
        maxWidth: Int,
        jpegQuality: Double
    ) {
        self.isConnectionEnabled = isConnectionEnabled
        self.effectiveMaxFPS = effectiveMaxFPS
        self.maxWidth = maxWidth
        self.jpegQuality = jpegQuality
    }
}

/// Pure, testable preview demand-gating and pixel-format selection policy for iPhone Camera Node mode.
///
/// Hard safety guarantees:
/// - Enables the preview `AVCaptureVideoDataOutput` connection ONLY while at least one client
///   actively subscribes, the capture session is running and uninterrupted, and thermal state is
///   below `.critical`.
/// - Prefers hardware-native 420 YpCbCr bi-planar pixel formats over 32-bit BGRA so idle or
///   active preview never incurs unnecessary GPU/ISP color conversion.
public enum PhoneNodePreviewDemandPolicy {
    public static func evaluate(
        hasActivePreviewClients: Bool,
        requestedMaxFPS: Int,
        requestedMaxWidth: Int,
        requestedJPEGQuality: Double,
        thermalState: PhoneThermalState,
        isCaptureInterrupted: Bool,
        isSessionRunning: Bool
    ) -> PhoneNodePreviewDemandState {
        let enabled = hasActivePreviewClients
            && thermalState < .critical
            && !isCaptureInterrupted
            && isSessionRunning
        let clampedFPS = min(max(requestedMaxFPS, 1), 15)
        let effectiveFPS: Int
        if !enabled {
            effectiveFPS = 0
        } else if thermalState == .serious {
            effectiveFPS = min(clampedFPS, 2)
        } else {
            effectiveFPS = clampedFPS
        }
        return PhoneNodePreviewDemandState(
            isConnectionEnabled: enabled,
            effectiveMaxFPS: effectiveFPS,
            maxWidth: min(max(requestedMaxWidth, 240), 960),
            jpegQuality: min(max(requestedJPEGQuality, 0.2), 0.8)
        )
    }

    /// Computes a downscale factor (`<= 1.0`) bounding the **longest edge** (`max(width, height)`)
    /// to `maxDimension`. Prevents portrait iPhone buffers (e.g. 2160×3840) from scaling to
    /// 640×1138 (~3.2× the pixel budget of 640×360).
    public static func scaledPreviewScale(
        width: Double,
        height: Double,
        maxDimension: Double
    ) -> Double {
        let longestEdge = max(width, height)
        guard longestEdge > 0, maxDimension > 0 else { return 1.0 }
        return min(1.0, maxDimension / longestEdge)
    }

    /// Computes target preview pixel dimensions bounded on the longest edge without upscaling.
    public static func scaledPreviewDimensions(
        width: Double,
        height: Double,
        maxDimension: Double
    ) -> (width: Int, height: Int) {
        let scale = scaledPreviewScale(width: width, height: height, maxDimension: maxDimension)
        return (
            width: max(1, Int((width * scale).rounded())),
            height: max(1, Int((height * scale).rounded()))
        )
    }

    #if canImport(CoreVideo)
    /// Selects the lowest-overhead CoreVideo pixel format supported by `AVCaptureVideoDataOutput`
    /// that CoreImage directly converts to JPEG without 32-bit BGRA ISP conversion.
    public static func preferredPixelFormat(available: [OSType]) -> OSType {
        let set = Set(available)
        if set.isEmpty || set.contains(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
            return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        }
        if set.contains(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
            return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        return kCVPixelFormatType_32BGRA
    }
    #endif
}

/// Pure, testable cadence scheduler for expensive iPhone Camera Node telemetry (`C9`).
///
/// Decouples disk-space queries (`volumeAvailableCapacityForImportantUsageKey`) from the 1 Hz
/// elapsed/audio loop by sampling storage on a 20 s cadence (within 15–30 s) or when explicitly
/// triggered by startup, foreground resume, format changes, or recording finalization.
public struct PhoneNodeTelemetryScheduler: Equatable, Sendable {
    public static let defaultStorageSampleInterval: Duration = .seconds(20)

    public let storageSampleInterval: Duration
    public private(set) var lastStorageSampleAt: ContinuousClock.Instant?

    public init(storageSampleInterval: Duration = PhoneNodeTelemetryScheduler.defaultStorageSampleInterval) {
        self.storageSampleInterval = storageSampleInterval
    }

    public func shouldSampleStorage(at now: ContinuousClock.Instant, force: Bool = false) -> Bool {
        if force { return true }
        guard let last = lastStorageSampleAt else { return true }
        return (now - last) >= storageSampleInterval
    }

    public mutating func markStorageSampled(at now: ContinuousClock.Instant) {
        lastStorageSampleAt = now
    }

    public mutating func reset() {
        lastStorageSampleAt = nil
    }
}
