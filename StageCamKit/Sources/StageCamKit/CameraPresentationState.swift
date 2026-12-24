import Foundation
import Observation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Coarse recording phase separated from 1 Hz `elapsedSeconds` so ticking timers never invalidate
/// structural camera tiles, root views, or sibling cards.
public enum CameraRecordingPhase: Equatable, Hashable, Sendable {
    case unknown
    case stopped
    case recording

    public init(recordingState: RecordingState) {
        switch recordingState {
        case .unknown: self = .unknown
        case .stopped: self = .stopped
        case .recording: self = .recording
        }
    }

    public var isConfirmedRecording: Bool { self == .recording }
    public var isConfirmedStopped: Bool { self == .stopped }
    public var isUnknown: Bool { self == .unknown }

    /// Representative `RecordingState` with `elapsedSeconds: nil` for capability/safety checks that
    /// depend only on recording phase and never on elapsed seconds.
    public var representativeRecordingState: RecordingState {
        switch self {
        case .unknown: .unknown
        case .stopped: .stopped
        case .recording: .recording(elapsedSeconds: nil)
        }
    }
}

/// Equality-guarded coarse presentation status for one camera session.
/// Excludes high-frequency fields (`recordingElapsedSeconds`, `timecode`, `audioLevels`,
/// `linkMetrics`, `battery`, `storage`, and preview frames) so routine ticks never invalidate
/// roster-level or structural observers.
public struct CameraRosterStatus: Equatable, Hashable, Sendable {
    public var linkStatus: CameraLinkStatus
    public var recordingPhase: CameraRecordingPhase
    public var frameRate: Double?
    public var videoResolutionLabel: String?
    public var colorModeLabel: String?
    public var firmware: String?
    public var isDocked: Bool?
    public var isCommandInFlight: Bool
    public var isStopBlockedByCommandInFlight: Bool
    public var isTestingCapabilities: Bool
    public var hasUnresolvedFormatPoke: Bool
    public var isFormatPokeInFlight: Bool
    public var admissionRevision: UInt64
    public var isHardwareVerified: Bool
    public var allowMixedFrameRateOverride: Bool
    public var nickname: String
    public var role: String
    public var modelName: String
    public var lastKnownHost: String?
    public var lastKnownPort: UInt16?
    public var hasTimecode: Bool
    public var hasAudioLevels: Bool

    public init(
        linkStatus: CameraLinkStatus = .disconnected,
        recordingPhase: CameraRecordingPhase = .unknown,
        frameRate: Double? = nil,
        videoResolutionLabel: String? = nil,
        colorModeLabel: String? = nil,
        firmware: String? = nil,
        isDocked: Bool? = nil,
        isCommandInFlight: Bool = false,
        isStopBlockedByCommandInFlight: Bool = false,
        isTestingCapabilities: Bool = false,
        hasUnresolvedFormatPoke: Bool = false,
        isFormatPokeInFlight: Bool = false,
        admissionRevision: UInt64 = 0,
        isHardwareVerified: Bool = false,
        allowMixedFrameRateOverride: Bool = false,
        nickname: String = "",
        role: String = "",
        modelName: String = "",
        lastKnownHost: String? = nil,
        lastKnownPort: UInt16? = nil,
        hasTimecode: Bool = false,
        hasAudioLevels: Bool = false
    ) {
        self.linkStatus = linkStatus
        self.recordingPhase = recordingPhase
        self.frameRate = frameRate
        self.videoResolutionLabel = videoResolutionLabel
        self.colorModeLabel = colorModeLabel
        self.firmware = firmware
        self.isDocked = isDocked
        self.isCommandInFlight = isCommandInFlight
        self.isStopBlockedByCommandInFlight = isStopBlockedByCommandInFlight
        self.isTestingCapabilities = isTestingCapabilities
        self.hasUnresolvedFormatPoke = hasUnresolvedFormatPoke
        self.isFormatPokeInFlight = isFormatPokeInFlight
        self.admissionRevision = admissionRevision
        self.isHardwareVerified = isHardwareVerified
        self.allowMixedFrameRateOverride = allowMixedFrameRateOverride
        self.nickname = nickname
        self.role = role
        self.modelName = modelName
        self.lastKnownHost = lastKnownHost
        self.lastKnownPort = lastKnownPort
        self.hasTimecode = hasTimecode
        self.hasAudioLevels = hasAudioLevels
    }

    public var isConnected: Bool { linkStatus.isConnected }

    public var formattedFrameRate: String? {
        guard let frameRate, frameRate.isFinite, frameRate > 0 else { return nil }
        return FrameRateAudit.formatFPS(frameRate)
    }
}

/// Isolated battery presentation slice so battery updates invalidate only battery/alert observers.
public struct CameraBatteryPresentation: Equatable, Hashable, Sendable {
    public var percent: Int?
    public var isCharging: Bool?
    public var milliVolts: Int?
    public var estimatedMinutesRemaining: Int?

    public init(
        percent: Int? = nil,
        isCharging: Bool? = nil,
        milliVolts: Int? = nil,
        estimatedMinutesRemaining: Int? = nil
    ) {
        self.percent = percent
        self.isCharging = isCharging
        self.milliVolts = milliVolts
        self.estimatedMinutesRemaining = estimatedMinutesRemaining
    }

    public func alertLevel(preferences: ControllerPreferences) -> BatteryAlertLevel {
        guard isCharging != true, let pct = percent else { return .normal }
        let prefs = preferences.normalized()
        if pct <= prefs.lowBatteryCriticalPercent { return .critical }
        if pct <= prefs.lowBatteryWarningPercent { return .warning }
        return .normal
    }
}

/// Isolated storage presentation slice so storage updates invalidate only storage/alert observers.
public struct CameraStoragePresentation: Equatable, Hashable, Sendable {
    public var freeMB: Int?
    public var totalMB: Int?
    public var recordRemainingSeconds: Int?
    public var medium: CameraStorageMedium

    public init(
        freeMB: Int? = nil,
        totalMB: Int? = nil,
        recordRemainingSeconds: Int? = nil,
        medium: CameraStorageMedium = .unknown
    ) {
        self.freeMB = freeMB
        self.totalMB = totalMB
        self.recordRemainingSeconds = recordRemainingSeconds
        self.medium = medium
    }

    public var alertLevel: StorageAlertLevel {
        if let free = freeMB, free < 256 { return .full }
        if let remain = recordRemainingSeconds, remain <= 0 { return .full }
        if let free = freeMB, free < 1024 { return .critical }
        if let remain = recordRemainingSeconds, remain < 300 { return .critical }
        if let free = freeMB, free < 5120 { return .warning }
        if let remain = recordRemainingSeconds, remain < 900 { return .warning }
        return .normal
    }

    public var usedFraction: Double? {
        guard let free = freeMB, let total = totalMB, total > 0 else { return nil }
        let clampedFree = min(max(0, free), total)
        return Double(total - clampedFree) / Double(total)
    }

    public var formattedCompact: String? {
        let sizePart: String? = freeMB.map { free in
            free < 1024
                ? "\(max(0, free)) MB"
                : String(format: "%.1f GB", Double(free) / 1024.0)
        }
        let timePart: String? = recordRemainingSeconds.map { seconds in
            let s = max(0, seconds)
            if s < 60 { return "\(s)s" }
            let h = s / 3600
            let m = (s % 3600) / 60
            return h > 0 ? "\(h)h \(m)m" : "\(m)m"
        }
        switch (sizePart, timePart) {
        case let (size?, time?): return "\(size) · \(time)"
        case let (size?, nil): return size
        case let (nil, time?): return time
        case (nil, nil): return nil
        }
    }
}

/// Isolated link throughput & RTT presentation slice observed only by `CameraLinkStatusView`.
public struct CameraLinkPresentation: Equatable, Hashable, Sendable {
    public var linkStatus: CameraLinkStatus
    public var metrics: CameraLinkMetrics

    public init(
        linkStatus: CameraLinkStatus = .disconnected,
        metrics: CameraLinkMetrics = .offline
    ) {
        self.linkStatus = linkStatus
        self.metrics = metrics
    }
}

/// Per-session `@Observable` presentation state separating low-frequency structural status
/// (`rosterStatus`) from 1 Hz `recordingElapsedSeconds`, `battery`, `storage`, and 1 Hz `link`
/// throughput so SwiftUI leaves invalidate independently without re-evaluating parent tiles or
/// root views.
@MainActor
@Observable
public final class CameraPresentationState: Identifiable {
    nonisolated public let cameraID: UUID
    nonisolated public var id: UUID { cameraID }

    public private(set) var rosterStatus: CameraRosterStatus
    public private(set) var recordingElapsedSeconds: Int?
    public private(set) var battery: CameraBatteryPresentation
    public private(set) var storage: CameraStoragePresentation
    public private(set) var link: CameraLinkPresentation

    public init(
        cameraID: UUID,
        rosterStatus: CameraRosterStatus = CameraRosterStatus(),
        recordingElapsedSeconds: Int? = nil,
        battery: CameraBatteryPresentation = CameraBatteryPresentation(),
        storage: CameraStoragePresentation = CameraStoragePresentation(),
        link: CameraLinkPresentation = CameraLinkPresentation()
    ) {
        self.cameraID = cameraID
        self.rosterStatus = rosterStatus
        self.recordingElapsedSeconds = recordingElapsedSeconds
        self.battery = battery
        self.storage = storage
        self.link = link
    }

    public func updateRosterStatus(_ next: CameraRosterStatus) {
        if rosterStatus != next {
            rosterStatus = next
        }
    }

    public func updateRecordingElapsedSeconds(_ next: Int?) {
        if recordingElapsedSeconds != next {
            recordingElapsedSeconds = next
        }
    }

    public func updateBattery(_ next: CameraBatteryPresentation) {
        if battery != next {
            battery = next
        }
    }

    public func updateStorage(_ next: CameraStoragePresentation) {
        if storage != next {
            storage = next
        }
    }

    public func updateLink(status: CameraLinkStatus, metrics: CameraLinkMetrics) {
        let next = CameraLinkPresentation(linkStatus: status, metrics: metrics)
        if link != next {
            link = next
        }
    }

    /// Slices a telemetry update across `recordingElapsedSeconds`, `battery`, `storage`, and
    /// `rosterStatus`, mutating only slices whose values actually changed.
    public func applyTelemetry(
        _ normalizedTelemetry: CameraTelemetry,
        elapsedSeconds: Int?,
        storageMedium: CameraStorageMedium,
        rosterStatus nextRoster: CameraRosterStatus
    ) {
        updateRecordingElapsedSeconds(elapsedSeconds)
        updateBattery(
            CameraBatteryPresentation(
                percent: normalizedTelemetry.batteryPercent,
                isCharging: normalizedTelemetry.isCharging,
                milliVolts: normalizedTelemetry.batteryMilliVolts,
                estimatedMinutesRemaining: normalizedTelemetry.batteryEstimatedMinutesRemaining
            )
        )
        updateStorage(
            CameraStoragePresentation(
                freeMB: normalizedTelemetry.storageFreeMB,
                totalMB: normalizedTelemetry.storageTotalMB,
                recordRemainingSeconds: normalizedTelemetry.recordRemainingSeconds,
                medium: storageMedium
            )
        )
        updateRosterStatus(nextRoster)
    }

    /// Builds a `CameraTelemetry` snapshot containing ONLY `battery` and `storage` fields so
    /// alert formatters never register observation dependencies on `recordingElapsedSeconds`.
    public func alertTelemetrySnapshot() -> CameraTelemetry {
        let batt = battery
        let stor = storage
        return CameraTelemetry(
            recording: .unknown,
            batteryPercent: batt.percent,
            isCharging: batt.isCharging,
            batteryMilliVolts: batt.milliVolts,
            batteryEstimatedMinutesRemaining: batt.estimatedMinutesRemaining,
            storageFreeMB: stor.freeMB,
            storageTotalMB: stor.totalMB,
            recordRemainingSeconds: stor.recordRemainingSeconds
        )
    }
}

/// Isolated `@Observable` decoded picture state for Phone Camera Node previews so 5–15 fps
/// incoming JPEG frames invalidate only `PhonePreviewSurface` without touching controls or overlays.
@MainActor
@Observable
public final class PhonePreviewPictureState {
    public private(set) var frameRevision: UInt64 = 0
    #if canImport(CoreGraphics)
    public private(set) var cgImage: CGImage?
    #endif
    #if canImport(UIKit)
    public private(set) var uiImage: UIImage?
    #endif

    public init() {}

    public func update(with decoded: PhonePreviewDecodedImage) {
        #if canImport(CoreGraphics)
        cgImage = decoded.cgImage
        #endif
        #if canImport(UIKit)
        uiImage = decoded.uiImage
        #endif
        frameRevision &+= 1
    }

    public func clear() {
        var didClear = false
        #if canImport(CoreGraphics)
        if cgImage != nil {
            cgImage = nil
            didClear = true
        }
        #endif
        #if canImport(UIKit)
        if uiImage != nil {
            uiImage = nil
            didClear = true
        }
        #endif
        if didClear {
            frameRevision &+= 1
        }
    }
}

/// Structural camera roster separating kit membership, session identity, and Woodstock pane order
/// from mutable camera metadata, preferences, and live telemetry.
/// Rebuilds and notifies observers ONLY when kit membership, session identity, or pane order changes.
@MainActor
@Observable
public final class CameraRoster {
    public struct EntryIdentity: Equatable, Hashable, Sendable {
        public let cameraID: UUID
        public let sessionObjectID: ObjectIdentifier

        public init(cameraID: UUID, sessionObjectID: ObjectIdentifier) {
            self.cameraID = cameraID
            self.sessionObjectID = sessionObjectID
        }
    }

    public private(set) var controlsSessions: [ManagedCameraSession] = []
    public private(set) var woodstockSessions: [ManagedCameraSession] = []
    @ObservationIgnored public private(set) var rebuildCount: UInt64 = 0
    @ObservationIgnored private var controlsIdentities: [EntryIdentity] = []
    @ObservationIgnored private var woodstockIdentities: [EntryIdentity] = []

    public init() {}

    /// Reconciles ordered sessions against the current structural signature.
    /// Returns `true` (and updates observed arrays) ONLY when kit membership, session identity,
    /// or pane order actually changed.
    @discardableResult
    public func reconcile(
        controls: [ManagedCameraSession],
        woodstock: [ManagedCameraSession]
    ) -> Bool {
        let nextControlsIDs = controls.map {
            EntryIdentity(cameraID: $0.cameraID, sessionObjectID: $0.sessionObjectID)
        }
        let nextWoodstockIDs = woodstock.map {
            EntryIdentity(cameraID: $0.cameraID, sessionObjectID: $0.sessionObjectID)
        }
        var changed = false
        if nextControlsIDs != controlsIdentities {
            controlsIdentities = nextControlsIDs
            controlsSessions = controls
            changed = true
        }
        if nextWoodstockIDs != woodstockIdentities {
            woodstockIdentities = nextWoodstockIDs
            woodstockSessions = woodstock
            changed = true
        }
        if changed {
            rebuildCount &+= 1
        }
        return changed
    }
}
