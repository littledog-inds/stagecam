import Foundation

public extension CameraFamily {
    /// Whether cameras in this family can stream live video frames for inline Controls preview.
    /// Audio-only recorders (Zoom BTA-1) and BLE-only controllers (Insta360 CE80 / DJI BLE-only)
    /// return `false` so preview toggles stay hidden until a verified live-video driver exists.
    var supportsInlineLivePreview: Bool {
        switch self {
        case .djiStation, .iPhoneCamera:
            true
        case .djiBluetooth, .insta360GPSRemote, .insta360Bluetooth, .insta360Luna, .zoomBTA1:
            false
        }
    }
}

/// Honest thermal badge surfaced on Controls camera cards and expanded single-camera previews
/// when A12 thermal guardrails throttle or pause inline preview decoding.
public enum InlinePreviewThermalBadge: String, Equatable, Hashable, Sendable {
    case none
    /// Reduced decode cadence (keyframe-only on periodic-GOP DJI or lower FPS on Phone Camera Nodes).
    case throttled
    /// Inline decode paused under `.critical` thermal load or when exceeding the `.serious` cap.
    case pausedForThermal

    public var shortLabel: String? {
        switch self {
        case .none: nil
        case .throttled: "Thermal · Low FPS"
        case .pausedForThermal: "Paused · Thermal"
        }
    }
}

/// Complete per-camera inline preview policy decision evaluated by `InlinePreviewPolicy`.
public struct InlinePreviewDecision: Equatable, Hashable, Sendable {
    public let isSupported: Bool
    public let isRequested: Bool
    public let panePolicy: PreviewPanePolicy
    public let thermalBadge: InlinePreviewThermalBadge
    public let statusReason: String?

    public init(
        isSupported: Bool,
        isRequested: Bool,
        panePolicy: PreviewPanePolicy,
        thermalBadge: InlinePreviewThermalBadge,
        statusReason: String? = nil
    ) {
        self.isSupported = isSupported
        self.isRequested = isRequested
        self.panePolicy = panePolicy
        self.thermalBadge = thermalBadge
        self.statusReason = statusReason
    }

    /// `true` only when the camera supports live preview, inline/expanded preview is requested,
    /// and the thermal guardrail allows presenting decoded video frames.
    public var isDecodingAllowed: Bool {
        isSupported && isRequested && panePolicy.canPresentVideo
    }
}

/// Pure, platform-neutral coordinator rules for per-camera inline live preview on the Controls
/// screen. Enforces default-off protection, A12 thermal caps via `PreviewThermalPolicy`, expanded
/// camera priority, and safe reconnect restoration without ever interrupting recording.
public enum InlinePreviewPolicy: Sendable {
    /// Maximum concurrent inline live previews decoded on Controls under normal thermal headroom.
    public static let nominalMaxConcurrentInlinePreviews = 4
    /// Reduced concurrent inline live previews under `.serious` thermal pressure (slot 0 full rate,
    /// slot 1 throttled via `PreviewThermalPolicy`, additional slots paused).
    public static let seriousMaxConcurrentInlinePreviews = 2

    public static func supportsInlinePreview(family: CameraFamily) -> Bool {
        family.supportsInlineLivePreview
    }

    public static func supportsInlinePreview(camera: KitCamera) -> Bool {
        supportsInlinePreview(family: camera.family)
    }

    /// Maximum simultaneous inline live preview streams permitted at `thermal`.
    public static func maxConcurrentInlinePreviews(for thermal: PreviewThermalLevel) -> Int {
        switch thermal {
        case .nominal, .fair:
            nominalMaxConcurrentInlinePreviews
        case .serious:
            seriousMaxConcurrentInlinePreviews
        case .critical:
            0
        }
    }

    /// Remembered per-camera inline previews only auto-restore on connect/reconnect when thermal
    /// headroom is healthy (`.nominal` or `.fair`), never auto-blasting streams under `.serious`
    /// or `.critical` thermal load.
    public static func canAutoRestoreRememberedPreview(thermal: PreviewThermalLevel) -> Bool {
        thermal < .serious
    }

    /// Resolves deterministic priority order for active inline preview cameras: an expanded
    /// single-camera preview always takes slot 0, followed by remaining enabled cameras in roster
    /// order.
    public static func prioritizedCameraIDs(
        enabledIDs: Set<UUID>,
        expandedCameraID: UUID?,
        orderedCameraIDs: [UUID]
    ) -> [UUID] {
        var result: [UUID] = []
        result.reserveCapacity(enabledIDs.count + 1)
        if let expandedCameraID, orderedCameraIDs.contains(expandedCameraID) {
            result.append(expandedCameraID)
        }
        for id in orderedCameraIDs where enabledIDs.contains(id) && id != expandedCameraID {
            result.append(id)
        }
        return result
    }

    /// Computes the exact `PreviewPanePolicy` and honest UI thermal badge for one camera while
    /// Controls mode is active (Woodstock mosaic closed).
    ///
    /// Preserves hidden continuous warm decode (e.g., Osmo Pocket 3) when inline preview is OFF
    /// under `.nominal`/`.fair`/`.serious`, and pauses all decode under `.critical`.
    public static func decision(
        for cameraID: UUID,
        family: CameraFamily,
        enabledIDs: Set<UUID>,
        expandedCameraID: UUID?,
        orderedCameraIDs: [UUID],
        thermal: PreviewThermalLevel,
        continuousDecode: Bool = false
    ) -> InlinePreviewDecision {
        guard supportsInlinePreview(family: family) else {
            return InlinePreviewDecision(
                isSupported: false,
                isRequested: false,
                panePolicy: PreviewPanePolicy(decodeEnabled: false, keyframeOnly: true),
                thermalBadge: .none,
                statusReason: "Live preview unavailable for this camera type"
            )
        }

        let isRequested = enabledIDs.contains(cameraID) || (expandedCameraID == cameraID)
        guard isRequested else {
            // Preserve background warm-decode policy (Pocket 3) without surfacing an inline badge.
            let idlePolicy = PreviewThermalPolicy.policy(
                for: thermal,
                paneIndex: 0,
                continuousDecode: continuousDecode
            )
            return InlinePreviewDecision(
                isSupported: true,
                isRequested: false,
                panePolicy: idlePolicy,
                thermalBadge: .none,
                statusReason: nil
            )
        }

        let cap = maxConcurrentInlinePreviews(for: thermal)
        if thermal == .critical || cap == 0 {
            return InlinePreviewDecision(
                isSupported: true,
                isRequested: true,
                panePolicy: PreviewPanePolicy(decodeEnabled: false, keyframeOnly: true),
                thermalBadge: .pausedForThermal,
                statusReason: "Preview paused (critical thermal) — recording unaffected"
            )
        }

        let prioritized = prioritizedCameraIDs(
            enabledIDs: enabledIDs,
            expandedCameraID: expandedCameraID,
            orderedCameraIDs: orderedCameraIDs
        )
        let slot = prioritized.firstIndex(of: cameraID) ?? prioritized.count

        if slot >= cap {
            // For continuous-decode cameras (Osmo Pocket 3) below `.critical`, pause on-screen
            // presentation WITHOUT resetting the warm hardware decoder so its H.264 DPB reference
            // chain stays intact for instant resume even mid-recording.
            let cappedPolicy: PreviewPanePolicy = continuousDecode
                ? PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false, presentationPausedForThermal: true)
                : PreviewPanePolicy(decodeEnabled: false, keyframeOnly: true)
            return InlinePreviewDecision(
                isSupported: true,
                isRequested: true,
                panePolicy: cappedPolicy,
                thermalBadge: .pausedForThermal,
                statusReason: "Preview paused (thermal cap: max \(cap) active) — recording unaffected"
            )
        }

        let panePolicy = PreviewThermalPolicy.policy(
            for: thermal,
            paneIndex: slot,
            continuousDecode: continuousDecode
        )
        if !panePolicy.decodeEnabled {
            return InlinePreviewDecision(
                isSupported: true,
                isRequested: true,
                panePolicy: panePolicy,
                thermalBadge: .pausedForThermal,
                statusReason: "Preview paused (thermal) — recording unaffected"
            )
        }
        if panePolicy.keyframeOnly {
            return InlinePreviewDecision(
                isSupported: true,
                isRequested: true,
                panePolicy: panePolicy,
                thermalBadge: .throttled,
                statusReason: "Reduced frame rate (thermal) — recording unaffected"
            )
        }
        return InlinePreviewDecision(
            isSupported: true,
            isRequested: true,
            panePolicy: panePolicy,
            thermalBadge: .none,
            statusReason: nil
        )
    }
}
