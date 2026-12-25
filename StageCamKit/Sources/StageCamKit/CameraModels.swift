import Foundation

/// Camera driver families supported across the app (Chunk 2 implements `djiStation`).
public enum CameraFamily: String, Codable, Hashable, Sendable {
    case djiStation
    case insta360GPSRemote
    case insta360Luna
    case iPhoneCamera
    case djiBluetooth
    case insta360Bluetooth
    case zoomBTA1
}

/// Capabilities every driver reports from hardware test evidence, never from model names alone.
public enum CameraCapability: String, CaseIterable, Codable, Hashable, Sendable {
    case discover
    case pair
    case joinShowNetwork
    case startStopRecording
    case recordingState
    case battery
    case storage
    case livePreview
    case switchLensOrZoom
    case builtInTracking
    case gimbalMoves
    case readTimecode
    case setTimecode
}

/// Evidence state for one capability on a specific owned unit.
public enum CapabilitySupport: String, Codable, Hashable, Sendable {
    case confirmed
    case notWorking
    case unknown
}

/// Honest camera recording state. Unknown stays unknown and is never coerced to stopped.
public enum RecordingState: Equatable, Hashable, Sendable {
    case unknown
    case stopped
    case recording(elapsedSeconds: Int?)

    public var isConfirmedRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    public var isConfirmedStopped: Bool {
        self == .stopped
    }
}

/// Transport link status for a camera session.
public enum CameraLinkStatus: Equatable, Hashable, Sendable {
    case disconnected
    case connecting(phase: String)
    case connected(host: String)
    case reconnecting(attempt: Int, maxAttempts: Int)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var isAttemptingConnection: Bool {
        switch self {
        case .connecting, .reconnecting: true
        case .disconnected, .connected: false
        }
    }
}

/// Live Wi-Fi / datalink health tier for a camera.
public enum LinkHealth: String, Equatable, Hashable, Sendable {
    case offline
    case degraded
    case fair
    case good
}

/// Sampled 1 Hz Wi-Fi link health and throughput metrics for one camera.
public struct CameraLinkMetrics: Equatable, Hashable, Sendable {
    public var health: LinkHealth
    public var datagramsPerSecond: Int
    public var bytesPerSecond: Int
    public var lastCommandRTTMs: Int?
    public var receiveErrors: Int

    public static let offline = CameraLinkMetrics(
        health: .offline,
        datagramsPerSecond: 0,
        bytesPerSecond: 0,
        lastCommandRTTMs: nil,
        receiveErrors: 0
    )

    public init(
        health: LinkHealth,
        datagramsPerSecond: Int,
        bytesPerSecond: Int,
        lastCommandRTTMs: Int? = nil,
        receiveErrors: Int = 0
    ) {
        self.health = health
        self.datagramsPerSecond = datagramsPerSecond
        self.bytesPerSecond = bytesPerSecond
        self.lastCommandRTTMs = lastCommandRTTMs
        self.receiveErrors = receiveErrors
    }

    /// Compact speed readout (`KB/s` for control/telemetry, `Mbps` when video traffic flows).
    public var formattedRate: String {
        if bytesPerSecond >= 125_000 {
            let mbps = (Double(bytesPerSecond) * 8.0) / 1_000_000.0
            return String(format: "%.1f Mbps", mbps)
        }
        if bytesPerSecond > 0 {
            let kbps = Double(bytesPerSecond) / 1024.0
            return kbps >= 10 ? String(format: "%.0f KB/s", kbps) : String(format: "%.1f KB/s", kbps)
        }
        return datagramsPerSecond > 0 ? "\(datagramsPerSecond) pkt/s" : "0 KB/s"
    }
}

/// Live audio levels reported by a camera in dBFS (nil channels mean unreported, not silence).
/// Optional `leftPeakDBFS` / `rightPeakDBFS` carry broadcast PPM peak-hold markers when available.
public struct AudioChannelLevel: Codable, Equatable, Hashable, Sendable {
    public var leftDBFS: Double?
    public var rightDBFS: Double?
    public var leftPeakDBFS: Double?
    public var rightPeakDBFS: Double?

    public init(
        leftDBFS: Double? = nil,
        rightDBFS: Double? = nil,
        leftPeakDBFS: Double? = nil,
        rightPeakDBFS: Double? = nil
    ) {
        self.leftDBFS = leftDBFS
        self.rightDBFS = rightDBFS
        self.leftPeakDBFS = leftPeakDBFS
        self.rightPeakDBFS = rightPeakDBFS
    }
}

/// Severity tier for a camera's battery charge relative to the operator's preferences.
public enum BatteryAlertLevel: String, Equatable, Hashable, Comparable, Sendable {
    case normal
    case warning
    case critical

    private var rank: Int {
        switch self {
        case .normal: 0
        case .warning: 1
        case .critical: 2
        }
    }

    public static func < (lhs: BatteryAlertLevel, rhs: BatteryAlertLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

/// Comparison result between a camera's reported firmware and StageCam's known-latest table.
public enum FirmwareStatus: Equatable, Hashable, Sendable {
    case unknown
    /// Camera reported a firmware string, but the model isn't in the catalog or format is non-standard.
    case unlisted(reported: String)
    case current(reported: String)
    case downlevel(reported: String, latest: String)

    public var reportedVersion: String? {
        switch self {
        case .unknown: nil
        case .unlisted(let reported): reported
        case .current(let reported): reported
        case .downlevel(let reported, _): reported
        }
    }
}

/// Layout style for camera tiles on the Controls screen (distinct from the full-screen Woodstock video view).
public enum ControlsLayoutStyle: String, CaseIterable, Hashable, Sendable {
    case asymmetric
    case list

    public var label: String {
        switch self {
        case .asymmetric: "Asymmetric"
        case .list: "List"
        }
    }
}

/// Per-item visibility preferences for telemetry displayed inside camera cards and the slide-out
/// camera info overlay on the Controls screen.
public struct CameraCardTelemetryVisibility: Codable, Equatable, Hashable, Sendable {
    public var showRecordingBanner: Bool
    public var showFormatAndZoom: Bool
    public var showFirmwareBadge: Bool
    public var showWiFiPerformance: Bool
    public var showIPAddress: Bool
    public var showAudioLevels: Bool
    public var showBatteryAndStorage: Bool
    /// When `false` (default), connected camera cards start with live preview prominent and the
    /// info overlay tucked away until tapped or swiped open.
    public var defaultInfoExpanded: Bool

    public static let `default` = CameraCardTelemetryVisibility()

    /// Minimal preset: recording status and battery/storage only, info overlay collapsed.
    public static let minimal = CameraCardTelemetryVisibility(
        showRecordingBanner: true,
        showFormatAndZoom: false,
        showFirmwareBadge: false,
        showWiFiPerformance: false,
        showIPAddress: false,
        showAudioLevels: false,
        showBatteryAndStorage: true,
        defaultInfoExpanded: false
    )

    /// Full preset: every telemetry row enabled (info overlay still starts tucked unless toggled).
    public static let all = CameraCardTelemetryVisibility(
        showRecordingBanner: true,
        showFormatAndZoom: true,
        showFirmwareBadge: true,
        showWiFiPerformance: true,
        showIPAddress: true,
        showAudioLevels: true,
        showBatteryAndStorage: true,
        defaultInfoExpanded: false
    )

    public init(
        showRecordingBanner: Bool = true,
        showFormatAndZoom: Bool = true,
        showFirmwareBadge: Bool = true,
        showWiFiPerformance: Bool = true,
        showIPAddress: Bool = true,
        showAudioLevels: Bool = true,
        showBatteryAndStorage: Bool = true,
        defaultInfoExpanded: Bool = false
    ) {
        self.showRecordingBanner = showRecordingBanner
        self.showFormatAndZoom = showFormatAndZoom
        self.showFirmwareBadge = showFirmwareBadge
        self.showWiFiPerformance = showWiFiPerformance
        self.showIPAddress = showIPAddress
        self.showAudioLevels = showAudioLevels
        self.showBatteryAndStorage = showBatteryAndStorage
        self.defaultInfoExpanded = defaultInfoExpanded
    }

    public var hasAnyTelemetryEnabled: Bool {
        showRecordingBanner
            || showFormatAndZoom
            || showFirmwareBadge
            || showWiFiPerformance
            || showIPAddress
            || showAudioLevels
            || showBatteryAndStorage
    }

    private enum CodingKeys: String, CodingKey {
        case showRecordingBanner
        case showFormatAndZoom
        case showFirmwareBadge
        case showWiFiPerformance
        case showIPAddress
        case showAudioLevels
        case showBatteryAndStorage
        case defaultInfoExpanded
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            showRecordingBanner: try c.decodeIfPresent(Bool.self, forKey: .showRecordingBanner) ?? true,
            showFormatAndZoom: try c.decodeIfPresent(Bool.self, forKey: .showFormatAndZoom) ?? true,
            showFirmwareBadge: try c.decodeIfPresent(Bool.self, forKey: .showFirmwareBadge) ?? true,
            showWiFiPerformance: try c.decodeIfPresent(Bool.self, forKey: .showWiFiPerformance) ?? true,
            showIPAddress: try c.decodeIfPresent(Bool.self, forKey: .showIPAddress) ?? true,
            showAudioLevels: try c.decodeIfPresent(Bool.self, forKey: .showAudioLevels) ?? true,
            showBatteryAndStorage: try c.decodeIfPresent(Bool.self, forKey: .showBatteryAndStorage) ?? true,
            defaultInfoExpanded: try c.decodeIfPresent(Bool.self, forKey: .defaultInfoExpanded) ?? false
        )
    }
}

/// Operator preferences persisted inside `ShowKit` (no secrets).
public struct ControllerPreferences: Codable, Equatable, Hashable, Sendable {
    public var lowBatteryWarningPercent: Int
    public var lowBatteryCriticalPercent: Int
    public var lowBatteryHapticEnabled: Bool
    public var keepScreenAwake: Bool
    /// Underlying persisted boolean for Controls Layout (`true` = Asymmetric, `false` = List).
    /// Kept under the legacy key name for backward-compatible `show-kit.json` decoding.
    public var woodstockAsymmetricLayout: Bool
    public var showTitle: String
    /// Strictly opt-in (default `false`). When `false`, CoreLocation is never requested and zero
    /// GPS coordinates are written to sidecars or exported media.
    public var locationTaggingEnabled: Bool
    /// Explicit intentional override allowing mixed frame rates across connected cameras without
    /// amber mismatch warnings (default `false`). Recorded in `show-take.json` for Phase 2a sync.
    public var allowMixedFrameRates: Bool
    /// Optional low-luminance corner REC runtime indicator shown in Woodstock mode when the HUD
    /// auto-hides (default `false` so pure video stays chrome-free until enabled).
    public var woodstockCornerRecTimerEnabled: Bool
    /// Device role override (`auto` = iPad Controller / iPhone Camera Node).
    public var deviceRoleOverride: DeviceRoleOverride
    /// When enabled, reduces bright accent luminance and hides non-essential secondary badges in
    /// `ControllerView` while any camera is confirmed rolling (default `false`).
    public var auditoriumDimModeEnabled: Bool
    /// Automatically enables inline live preview when a preview-capable camera connects under
    /// healthy thermal headroom (`.nominal`/`.fair`, within `InlinePreviewPolicy` caps; default `true`).
    public var autoShowInlinePreviewOnConnect: Bool
    /// Optional opt-in setting (default `false`) to remember per-camera inline Controls preview
    /// toggles across reconnects/launches when thermal headroom is healthy (`.nominal`/`.fair`).
    public var rememberInlinePreviewPerCamera: Bool
    /// How long non-critical (`.info`) notifications remain visible on Controls and Woodstock
    /// before dismissing into the Activity Log (default `.off`, Log Only).
    public var notificationLifespan: NotificationLifespan
    /// Controls which telemetry items are displayed on Controls camera cards and in the slide-out
    /// camera info overlay, plus whether the overlay starts expanded.
    public var cardTelemetryVisibility: CameraCardTelemetryVisibility
    /// Grouped video & show metadata preferences (profiles, offload mode, sidecar exports, and
    /// strictly opt-in sensitive gates).
    public var videoMetadata: VideoMetadataPreferences
    /// Strictly opt-in (default `false`). When `false`, Tap-to-Aim, Vision Auto-Aim, and Stage Plot
    /// aiming refuse to move any camera whose recording state is not confirmed `.stopped`.
    public var allowAutoAimWhileRecording: Bool
    /// Strictly opt-in developer diagnostic toggle (default `false`). When `false`, protocol wire
    /// taps stay `nil` with zero per-frame overhead during live shows; when `true`, reveals the
    /// read-only `Live Wire` tab inside `WireLogSheet`.
    public var protocolInspectorEnabled: Bool

    /// Typed Controls screen layout style backed by `woodstockAsymmetricLayout` for backward compatibility.
    public var controlsLayout: ControlsLayoutStyle {
        get { woodstockAsymmetricLayout ? .asymmetric : .list }
        set { woodstockAsymmetricLayout = (newValue == .asymmetric) }
    }

    public init(
        lowBatteryWarningPercent: Int = 25,
        lowBatteryCriticalPercent: Int = 15,
        lowBatteryHapticEnabled: Bool = true,
        keepScreenAwake: Bool = true,
        woodstockAsymmetricLayout: Bool = true,
        showTitle: String = "",
        locationTaggingEnabled: Bool = false,
        allowMixedFrameRates: Bool = false,
        woodstockCornerRecTimerEnabled: Bool = false,
        deviceRoleOverride: DeviceRoleOverride = .auto,
        auditoriumDimModeEnabled: Bool = false,
        autoShowInlinePreviewOnConnect: Bool = true,
        rememberInlinePreviewPerCamera: Bool = false,
        notificationLifespan: NotificationLifespan = .off,
        cardTelemetryVisibility: CameraCardTelemetryVisibility = .default,
        videoMetadata: VideoMetadataPreferences = VideoMetadataPreferences(),
        allowAutoAimWhileRecording: Bool = false,
        protocolInspectorEnabled: Bool = false
    ) {
        self.lowBatteryWarningPercent = lowBatteryWarningPercent
        self.lowBatteryCriticalPercent = lowBatteryCriticalPercent
        self.lowBatteryHapticEnabled = lowBatteryHapticEnabled
        self.keepScreenAwake = keepScreenAwake
        self.woodstockAsymmetricLayout = woodstockAsymmetricLayout
        self.showTitle = showTitle
        self.locationTaggingEnabled = locationTaggingEnabled
        self.allowMixedFrameRates = allowMixedFrameRates
        self.woodstockCornerRecTimerEnabled = woodstockCornerRecTimerEnabled
        self.deviceRoleOverride = deviceRoleOverride
        self.auditoriumDimModeEnabled = auditoriumDimModeEnabled
        self.autoShowInlinePreviewOnConnect = autoShowInlinePreviewOnConnect
        self.rememberInlinePreviewPerCamera = rememberInlinePreviewPerCamera
        self.notificationLifespan = notificationLifespan
        self.cardTelemetryVisibility = cardTelemetryVisibility
        self.videoMetadata = videoMetadata
        self.allowAutoAimWhileRecording = allowAutoAimWhileRecording
        self.protocolInspectorEnabled = protocolInspectorEnabled
        self.normalize()
    }

    /// Ensures thresholds stay within safe bounds and `critical < warning`.
    public mutating func normalize() {
        lowBatteryWarningPercent = min(max(lowBatteryWarningPercent, 10), 50)
        lowBatteryCriticalPercent = min(max(lowBatteryCriticalPercent, 5), lowBatteryWarningPercent - 5)
        showTitle = String(showTitle.trimmingCharacters(in: .newlines).prefix(120))
        videoMetadata.normalize()
    }

    public func normalized() -> ControllerPreferences {
        var copy = self
        copy.normalize()
        return copy
    }

    private enum CodingKeys: String, CodingKey {
        case lowBatteryWarningPercent
        case lowBatteryCriticalPercent
        case lowBatteryHapticEnabled
        case keepScreenAwake
        case woodstockAsymmetricLayout
        case showTitle
        case locationTaggingEnabled
        case allowMixedFrameRates
        case woodstockCornerRecTimerEnabled
        case deviceRoleOverride
        case auditoriumDimModeEnabled
        case autoShowInlinePreviewOnConnect
        case rememberInlinePreviewPerCamera
        case notificationLifespan
        case cardTelemetryVisibility
        case videoMetadata
        case allowAutoAimWhileRecording
        case protocolInspectorEnabled
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let warn = try c.decodeIfPresent(Int.self, forKey: .lowBatteryWarningPercent) ?? 25
        let crit = try c.decodeIfPresent(Int.self, forKey: .lowBatteryCriticalPercent) ?? 15
        let haptic = try c.decodeIfPresent(Bool.self, forKey: .lowBatteryHapticEnabled) ?? true
        let awake = try c.decodeIfPresent(Bool.self, forKey: .keepScreenAwake) ?? true
        let asymmetric = try c.decodeIfPresent(Bool.self, forKey: .woodstockAsymmetricLayout) ?? true
        let title = try c.decodeIfPresent(String.self, forKey: .showTitle) ?? ""
        let locTagging = try c.decodeIfPresent(Bool.self, forKey: .locationTaggingEnabled) ?? false
        let mixedFPS = try c.decodeIfPresent(Bool.self, forKey: .allowMixedFrameRates) ?? false
        let cornerRecTimer = try c.decodeIfPresent(Bool.self, forKey: .woodstockCornerRecTimerEnabled) ?? false
        let roleOverride = try c.decodeIfPresent(DeviceRoleOverride.self, forKey: .deviceRoleOverride) ?? .auto
        let dimMode = try c.decodeIfPresent(Bool.self, forKey: .auditoriumDimModeEnabled) ?? false
        let autoShowInline = try c.decodeIfPresent(Bool.self, forKey: .autoShowInlinePreviewOnConnect) ?? true
        let rememberInline = try c.decodeIfPresent(Bool.self, forKey: .rememberInlinePreviewPerCamera) ?? false
        let notificationLifespan = try c.decodeIfPresent(NotificationLifespan.self, forKey: .notificationLifespan) ?? .off
        let cardTelemetryVisibility = try c.decodeIfPresent(CameraCardTelemetryVisibility.self, forKey: .cardTelemetryVisibility) ?? .default
        let videoMetadata = try c.decodeIfPresent(VideoMetadataPreferences.self, forKey: .videoMetadata) ?? VideoMetadataPreferences()
        let allowAutoAimWhileRecording = try c.decodeIfPresent(Bool.self, forKey: .allowAutoAimWhileRecording) ?? false
        let protocolInspectorEnabled = try c.decodeIfPresent(Bool.self, forKey: .protocolInspectorEnabled) ?? false
        self.init(
            lowBatteryWarningPercent: warn,
            lowBatteryCriticalPercent: crit,
            lowBatteryHapticEnabled: haptic,
            keepScreenAwake: awake,
            woodstockAsymmetricLayout: asymmetric,
            showTitle: title,
            locationTaggingEnabled: locTagging,
            allowMixedFrameRates: mixedFPS,
            woodstockCornerRecTimerEnabled: cornerRecTimer,
            deviceRoleOverride: roleOverride,
            auditoriumDimModeEnabled: dimMode,
            autoShowInlinePreviewOnConnect: autoShowInline,
            rememberInlinePreviewPerCamera: rememberInline,
            notificationLifespan: notificationLifespan,
            cardTelemetryVisibility: cardTelemetryVisibility,
            videoMetadata: videoMetadata,
            allowAutoAimWhileRecording: allowAutoAimWhileRecording,
            protocolInspectorEnabled: protocolInspectorEnabled
        )
    }
}

/// Camera-reported telemetry snapshot. Unreported values remain `nil` or `.unknown`.
/// High-frequency `timecode` and `audioLevels` are isolated on the session so frame-rate updates
/// do not invalidate recording controls on the iPad mini 5 (A12).
public struct CameraTelemetry: Equatable, Hashable, Sendable {
    public var recording: RecordingState
    public var batteryPercent: Int?
    public var isCharging: Bool?
    public var isDocked: Bool?
    public var batteryMilliVolts: Int?
    public var batteryEstimatedMinutesRemaining: Int?
    public var storageFreeMB: Int?
    public var storageTotalMB: Int?
    public var recordRemainingSeconds: Int?
    public var firmware: String?
    /// Camera-reported recording frame rate (e.g., `24.0`, `29.97`, `30.0`, `60.0`), `nil` when unknown.
    public var frameRate: Double?
    /// Camera-reported recording resolution label (e.g., `"4K"`, `"1080p"`, `"2.7K"`), `nil` when unknown.
    public var videoResolutionLabel: String?
    /// Camera-reported color profile label (e.g., `"D-Log M"`, `"Normal"`, `"D-Log2"`), `nil` when unknown.
    public var colorModeLabel: String?

    public init(
        recording: RecordingState = .unknown,
        batteryPercent: Int? = nil,
        isCharging: Bool? = nil,
        isDocked: Bool? = nil,
        batteryMilliVolts: Int? = nil,
        batteryEstimatedMinutesRemaining: Int? = nil,
        storageFreeMB: Int? = nil,
        storageTotalMB: Int? = nil,
        recordRemainingSeconds: Int? = nil,
        firmware: String? = nil,
        frameRate: Double? = nil,
        videoResolutionLabel: String? = nil,
        colorModeLabel: String? = nil
    ) {
        self.recording = recording
        self.batteryPercent = batteryPercent
        self.isCharging = isCharging
        self.isDocked = isDocked
        self.batteryMilliVolts = batteryMilliVolts
        self.batteryEstimatedMinutesRemaining = batteryEstimatedMinutesRemaining
        self.storageFreeMB = storageFreeMB
        self.storageTotalMB = storageTotalMB
        self.recordRemainingSeconds = recordRemainingSeconds
        self.firmware = firmware
        self.frameRate = frameRate
        self.videoResolutionLabel = videoResolutionLabel
        self.colorModeLabel = colorModeLabel
    }

    public var formattedFrameRate: String? {
        guard let frameRate, frameRate.isFinite, frameRate > 0 else { return nil }
        return FrameRateAudit.formatFPS(frameRate)
    }

    /// Evaluates low-battery severity against `preferences`, suppressing alarms while charging.
    public func batteryAlertLevel(preferences: ControllerPreferences) -> BatteryAlertLevel {
        guard isCharging != true, let pct = batteryPercent else { return .normal }
        let prefs = preferences.normalized()
        if pct <= prefs.lowBatteryCriticalPercent { return .critical }
        if pct <= prefs.lowBatteryWarningPercent { return .warning }
        return .normal
    }

    /// Evaluates remaining camera card / internal storage severity from camera-reported MB and
    /// remaining record duration. Unreported values stay `.normal`.
    public var storageAlertLevel: StorageAlertLevel {
        if let free = storageFreeMB, free < 256 { return .full }
        if let remain = recordRemainingSeconds, remain <= 0 { return .full }
        if let free = storageFreeMB, free < 1024 { return .critical }
        if let remain = recordRemainingSeconds, remain < 300 { return .critical }
        if let free = storageFreeMB, free < 5120 { return .warning }
        if let remain = recordRemainingSeconds, remain < 900 { return .warning }
        return .normal
    }

    /// Fraction of camera storage currently used (`0...1`) when both total and free MB are reported.
    public var storageUsedFraction: Double? {
        guard let free = storageFreeMB, let total = storageTotalMB, total > 0 else { return nil }
        let clampedFree = min(max(0, free), total)
        return Double(total - clampedFree) / Double(total)
    }

    /// Compact storage readout suitable for both Controls tiles and Woodstock pane overlays
    /// (e.g. `"14.2 GB · 28m"`, `"480 MB · 1m"`, `"0 MB"`, or `"28m"`).
    public var formattedStorageCompact: String? {
        let sizePart: String? = storageFreeMB.map { free in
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

/// Severity tier for remaining camera card / internal storage capacity.
public enum StorageAlertLevel: Int, Comparable, Equatable, Hashable, Sendable {
    case normal = 0
    case warning = 1
    case critical = 2
    case full = 3

    public static func < (lhs: StorageAlertLevel, rhs: StorageAlertLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Stage-level diagnostic entry for one command attempt (used to diagnose Pocket 3 readback timing).
public struct CommandTimingEntry: Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let command: String
    public let stage: String
    public let elapsedMilliseconds: Int
    public let detail: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        command: String,
        stage: String,
        elapsedMilliseconds: Int,
        detail: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.command = command
        self.stage = stage
        self.elapsedMilliseconds = elapsedMilliseconds
        self.detail = detail
    }
}

/// Result of an explicit start or stop recording command.
public enum CameraCommandOutcome: Equatable, Hashable, Sendable {
    case confirmed
    case acceptedUnconfirmed
    case refused(String)
    case timedOut
    case outcomeUnknown
    case notSent(String)
}

/// Minimal persisted record of one owned camera unit in the active show kit.
public struct KitCamera: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var nickname: String
    public var role: String
    public var family: CameraFamily
    public var modelName: String
    public var modelId: Int?
    public var bleIdentifier: UUID?
    /// Original BLE advertised name (used for Pocket 3 model resolution during AP restore).
    public var bleAdvertisedName: String?
    /// Camera `07/07` Wi-Fi identity payload captured during BLE commissioning for LAN verification.
    public var stationIdentity: Data?
    public var lastKnownHost: String?
    /// TCP port for LAN-controlled camera nodes (e.g. iPhone Camera Node over `_stagecam._tcp`).
    public var lastKnownPort: UInt16?
    /// Last advertised Bonjour service name for LAN camera nodes.
    public var bonjourServiceName: String?
    /// Durable node UUID reported by an iPhone Camera Node during handshake / Bonjour TXT.
    public var phoneNodeID: UUID?
    public var capabilities: [CameraCapability: CapabilitySupport]
    public var firmwareWhenTested: String?
    public var lastTestedAt: Date?
    /// Per-camera intentional frame-rate override (e.g. a 60 fps slow-mo B-cam alongside 30 fps mains).
    public var allowMixedFrameRateOverride: Bool
    /// Saved Shot Recall presets for motorized gimbal / multi-lens framing (max 5 per camera).
    public var shotPresets: [ShotRecallPreset]
    /// Explicit per-camera inline preview choice (`nil` = unset, falls back to
    /// `ControllerPreferences.autoShowInlinePreviewOnConnect`; `true`/`false` = explicit operator
    /// choice honored when `rememberInlinePreviewPerCamera` is enabled).
    public var inlinePreviewPreferenceOverride: Bool?

    /// Legacy/convenience boolean view over `inlinePreviewPreferenceOverride` (default `false`
    /// when unset). Setting this records an explicit per-camera override.
    public var inlinePreviewPreferred: Bool {
        get { inlinePreviewPreferenceOverride ?? false }
        set { inlinePreviewPreferenceOverride = newValue }
    }

    public init(
        id: UUID = UUID(),
        nickname: String,
        role: String = "",
        family: CameraFamily,
        modelName: String,
        modelId: Int? = nil,
        bleIdentifier: UUID? = nil,
        bleAdvertisedName: String? = nil,
        stationIdentity: Data? = nil,
        lastKnownHost: String? = nil,
        lastKnownPort: UInt16? = nil,
        bonjourServiceName: String? = nil,
        phoneNodeID: UUID? = nil,
        capabilities: [CameraCapability: CapabilitySupport] = [:],
        firmwareWhenTested: String? = nil,
        lastTestedAt: Date? = nil,
        allowMixedFrameRateOverride: Bool = false,
        shotPresets: [ShotRecallPreset] = [],
        inlinePreviewPreferred: Bool = false,
        inlinePreviewPreferenceOverride: Bool? = nil
    ) {
        self.id = id
        self.nickname = nickname
        self.role = role
        self.family = family
        self.modelName = modelName
        self.modelId = modelId
        self.bleIdentifier = bleIdentifier
        self.bleAdvertisedName = bleAdvertisedName
        self.stationIdentity = stationIdentity
        self.lastKnownHost = lastKnownHost
        self.lastKnownPort = lastKnownPort
        self.bonjourServiceName = bonjourServiceName
        self.phoneNodeID = phoneNodeID
        self.capabilities = capabilities
        self.firmwareWhenTested = firmwareWhenTested
        self.lastTestedAt = lastTestedAt
        self.allowMixedFrameRateOverride = allowMixedFrameRateOverride
        self.shotPresets = Array(shotPresets.prefix(ShotRecallPreset.maxPresetsPerCamera)).map { $0.normalized() }
        if let inlinePreviewPreferenceOverride {
            self.inlinePreviewPreferenceOverride = inlinePreviewPreferenceOverride
        } else if inlinePreviewPreferred {
            self.inlinePreviewPreferenceOverride = true
        } else {
            self.inlinePreviewPreferenceOverride = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, nickname, role, family, modelName, modelId
        case bleIdentifier, bleAdvertisedName, stationIdentity, lastKnownHost
        case lastKnownPort, bonjourServiceName, phoneNodeID
        case capabilities, firmwareWhenTested, lastTestedAt, allowMixedFrameRateOverride
        case shotPresets, inlinePreviewPreferred, inlinePreviewPreferenceOverride
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.nickname = try c.decode(String.self, forKey: .nickname)
        self.role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
        self.family = try c.decode(CameraFamily.self, forKey: .family)
        self.modelName = try c.decode(String.self, forKey: .modelName)
        self.modelId = try c.decodeIfPresent(Int.self, forKey: .modelId)
        self.bleIdentifier = try c.decodeIfPresent(UUID.self, forKey: .bleIdentifier)
        self.bleAdvertisedName = try c.decodeIfPresent(String.self, forKey: .bleAdvertisedName)
        self.stationIdentity = try c.decodeIfPresent(Data.self, forKey: .stationIdentity)
        self.lastKnownHost = try c.decodeIfPresent(String.self, forKey: .lastKnownHost)
        self.lastKnownPort = try c.decodeIfPresent(UInt16.self, forKey: .lastKnownPort)
        self.bonjourServiceName = try c.decodeIfPresent(String.self, forKey: .bonjourServiceName)
        self.phoneNodeID = try c.decodeIfPresent(UUID.self, forKey: .phoneNodeID)
        self.capabilities = try c.decodeIfPresent([CameraCapability: CapabilitySupport].self, forKey: .capabilities) ?? [:]
        self.firmwareWhenTested = try c.decodeIfPresent(String.self, forKey: .firmwareWhenTested)
        self.lastTestedAt = try c.decodeIfPresent(Date.self, forKey: .lastTestedAt)
        self.allowMixedFrameRateOverride = try c.decodeIfPresent(Bool.self, forKey: .allowMixedFrameRateOverride) ?? false
        let decodedShotPresets = try c.decodeIfPresent([ShotRecallPreset].self, forKey: .shotPresets) ?? []
        self.shotPresets = Array(decodedShotPresets.prefix(ShotRecallPreset.maxPresetsPerCamera)).map { $0.normalized() }
        if let explicit = try c.decodeIfPresent(Bool.self, forKey: .inlinePreviewPreferenceOverride) {
            self.inlinePreviewPreferenceOverride = explicit
        } else if let legacy = try c.decodeIfPresent(Bool.self, forKey: .inlinePreviewPreferred), legacy {
            self.inlinePreviewPreferenceOverride = true
        } else {
            self.inlinePreviewPreferenceOverride = nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(nickname, forKey: .nickname)
        try c.encode(role, forKey: .role)
        try c.encode(family, forKey: .family)
        try c.encode(modelName, forKey: .modelName)
        try c.encodeIfPresent(modelId, forKey: .modelId)
        try c.encodeIfPresent(bleIdentifier, forKey: .bleIdentifier)
        try c.encodeIfPresent(bleAdvertisedName, forKey: .bleAdvertisedName)
        try c.encodeIfPresent(stationIdentity, forKey: .stationIdentity)
        try c.encodeIfPresent(lastKnownHost, forKey: .lastKnownHost)
        try c.encodeIfPresent(lastKnownPort, forKey: .lastKnownPort)
        try c.encodeIfPresent(bonjourServiceName, forKey: .bonjourServiceName)
        try c.encodeIfPresent(phoneNodeID, forKey: .phoneNodeID)
        try c.encode(capabilities, forKey: .capabilities)
        try c.encodeIfPresent(firmwareWhenTested, forKey: .firmwareWhenTested)
        try c.encodeIfPresent(lastTestedAt, forKey: .lastTestedAt)
        try c.encode(allowMixedFrameRateOverride, forKey: .allowMixedFrameRateOverride)
        try c.encode(shotPresets, forKey: .shotPresets)
        try c.encode(inlinePreviewPreferred, forKey: .inlinePreviewPreferred)
        try c.encodeIfPresent(inlinePreviewPreferenceOverride, forKey: .inlinePreviewPreferenceOverride)
    }

    public func support(for capability: CameraCapability) -> CapabilitySupport {
        capabilities[capability] ?? .unknown
    }

    /// A unit is marked supported only after hardware test confirms start/stop and state readback.
    public var isHardwareVerified: Bool {
        support(for: .startStopRecording) == .confirmed
            && support(for: .recordingState) == .confirmed
    }
}

/// Live HEVC/AVC preview state for one camera tile.
public enum LivePreviewState: Equatable, Hashable, Sendable {
    case idle
    case waitingForKeyframe
    case streaming
    case stalled
    case pausedForThermal
}

/// Platform-neutral thermal tier mirroring `ProcessInfo.ThermalState` for A12 preview throttling.
public enum PreviewThermalLevel: Int, Equatable, Hashable, Sendable, Comparable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public static var current: Self {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .fair
        }
    }
}

/// Video resolution choices supported by StageCam pre-roll presets.
public enum PresetResolution: String, CaseIterable, Codable, Hashable, Sendable {
    case p1080 = "1080p"
    case p4K = "4K"

    public var label: String { rawValue }
}

/// Frame-rate choices supported by StageCam pre-roll presets.
public enum PresetFrameRate: Int, CaseIterable, Codable, Hashable, Sendable {
    case fps24 = 24
    case fps25 = 25
    case fps30 = 30
    case fps50 = 50
    case fps60 = 60

    public var label: String { "\(rawValue)p" }
}

/// Color profile choices supported by StageCam pre-roll presets.
public enum PresetColorMode: String, CaseIterable, Codable, Hashable, Sendable {
    case normal
    case normal10
    case dLogM
    case hdr

    public var label: String {
        switch self {
        case .normal: "Normal"
        case .normal10: "Normal 10-bit"
        case .dLogM: "D-Log M"
        case .hdr: "HDR"
        }
    }
}

/// Saved DJI pre-roll camera preset pushed when cameras are confirmed stopped.
public struct CameraPreset: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var resolution: PresetResolution
    public var frameRate: PresetFrameRate
    public var colorMode: PresetColorMode

    public init(
        id: UUID = UUID(),
        name: String,
        resolution: PresetResolution,
        frameRate: PresetFrameRate,
        colorMode: PresetColorMode
    ) {
        self.id = id
        self.name = name
        self.resolution = resolution
        self.frameRate = frameRate
        self.colorMode = colorMode
    }

    public var summary: String {
        "\(resolution.label) · \(frameRate.label) · \(colorMode.label)"
    }

    public static let defaults: [CameraPreset] = [
        CameraPreset(
            id: UUID(uuidString: "A1000000-0000-4000-8000-000000000001")!,
            name: "Show 4K30 Normal",
            resolution: .p4K,
            frameRate: .fps30,
            colorMode: .normal
        ),
        CameraPreset(
            id: UUID(uuidString: "A1000000-0000-4000-8000-000000000002")!,
            name: "Show 4K30 D-Log M",
            resolution: .p4K,
            frameRate: .fps30,
            colorMode: .dLogM
        ),
        CameraPreset(
            id: UUID(uuidString: "A1000000-0000-4000-8000-000000000003")!,
            name: "Action 4K60 Normal",
            resolution: .p4K,
            frameRate: .fps60,
            colorMode: .normal
        ),
        CameraPreset(
            id: UUID(uuidString: "A1000000-0000-4000-8000-000000000004")!,
            name: "Low-Light 1080p30",
            resolution: .p1080,
            frameRate: .fps30,
            colorMode: .normal
        ),
    ]
}

/// Summary of pushing a pre-roll preset or FPS alignment across connected cameras.
/// Distinguishes readback-confirmed cameras (`appliedCameraNames`) from cameras that returned
/// `0x00` ACK and are still awaiting fresh camera telemetry (`pendingReadbackCameraNames`).
public struct PresetBatchResult: Equatable, Sendable {
    public let presetName: String
    public let appliedCameraNames: [String]
    public let pendingReadbackCameraNames: [String]
    public let skippedReasons: [String]

    public init(
        presetName: String,
        appliedCameraNames: [String],
        pendingReadbackCameraNames: [String] = [],
        skippedReasons: [String]
    ) {
        self.presetName = presetName
        self.appliedCameraNames = appliedCameraNames
        self.pendingReadbackCameraNames = pendingReadbackCameraNames
        self.skippedReasons = skippedReasons
    }

    public var summary: String {
        if appliedCameraNames.isEmpty && pendingReadbackCameraNames.isEmpty {
            return skippedReasons.first ?? "No idle connected cameras available for \(presetName)."
        }
        var parts: [String] = []
        if !appliedCameraNames.isEmpty {
            parts.append("Applied \(presetName) to \(appliedCameraNames.count) camera\(appliedCameraNames.count == 1 ? "" : "s")")
        }
        if !pendingReadbackCameraNames.isEmpty {
            let verb = appliedCameraNames.isEmpty ? "Requested \(presetName) on" : "awaiting readback on"
            parts.append("\(verb) \(pendingReadbackCameraNames.count) camera\(pendingReadbackCameraNames.count == 1 ? "" : "s")")
        }
        if !skippedReasons.isEmpty {
            parts.append("skipped \(skippedReasons.count)")
        }
        return parts.joined(separator: "; ") + "."
    }
}

/// Minimal single-kit persistence model for Phase 1a (expanded into full catalog/inventory in Chunk 9).
public struct ShowKit: Codable, Equatable, Hashable, Sendable {
    public var showNetworkSSID: String
    public var cameras: [KitCamera]
    public var preferences: ControllerPreferences
    public var presets: [CameraPreset]
    /// Saved pane order for Woodstock full-screen mosaic (index 0 is the 62% hero top-left box).
    /// Empty or missing in legacy `show-kit.json` files defaults to `cameras` order.
    public var woodstockPaneOrder: [UUID]
    /// Take IDs whose GPS opt-out sidecar cleanup failed on disk; persisted across restarts so
    /// unsanitized takes remain export-blocked until cleanup succeeds or the take is deleted.
    public var gpsCleanupBlockedTakeIDs: [UUID]
    /// Named venue audio presets storing verified DJI pre-roll DSP settings, per-camera manual
    /// gain guidance, and observed sound-check loudness metadata (no secrets, no audio recordings).
    public var venueAudioPresets: [VenueAudioPreset]
    /// Stable identifier grouping consecutive takes within the current show session.
    public var showID: UUID?
    /// Persistent monotonic take counter for the current show session (1-based).
    public var nextTakeNumber: Int
    /// Stable show-scoped camera aliases (`CAM-A`, `CAM-B`, ...) mapped by `KitCamera.id`.
    public var cameraAliases: [UUID: String]
    /// Saved top-down Stage Plot layout (venue bounds, named stage markers, and camera placements).
    public var stagePlot: StagePlotLayout

    public init(
        showNetworkSSID: String = "",
        cameras: [KitCamera] = [],
        preferences: ControllerPreferences = ControllerPreferences(),
        presets: [CameraPreset] = CameraPreset.defaults,
        woodstockPaneOrder: [UUID] = [],
        gpsCleanupBlockedTakeIDs: [UUID] = [],
        venueAudioPresets: [VenueAudioPreset] = [],
        showID: UUID? = nil,
        nextTakeNumber: Int = 1,
        cameraAliases: [UUID: String] = [:],
        stagePlot: StagePlotLayout = StagePlotLayout()
    ) {
        self.showNetworkSSID = showNetworkSSID
        self.cameras = cameras
        self.preferences = preferences.normalized()
        self.presets = presets.isEmpty ? CameraPreset.defaults : presets
        self.woodstockPaneOrder = woodstockPaneOrder
        self.gpsCleanupBlockedTakeIDs = gpsCleanupBlockedTakeIDs
        self.venueAudioPresets = venueAudioPresets.map { $0.normalized() }
        self.showID = showID
        self.nextTakeNumber = max(1, nextTakeNumber)
        self.cameraAliases = cameraAliases
        self.stagePlot = stagePlot.normalized()
    }

    private enum CodingKeys: String, CodingKey {
        case showNetworkSSID
        case cameras
        case preferences
        case presets
        case woodstockPaneOrder
        case gpsCleanupBlockedTakeIDs
        case venueAudioPresets
        case showID
        case nextTakeNumber
        case cameraAliases
        case stagePlot
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.showNetworkSSID = try c.decodeIfPresent(String.self, forKey: .showNetworkSSID) ?? ""
        self.cameras = try c.decodeIfPresent([KitCamera].self, forKey: .cameras) ?? []
        self.preferences = (try c.decodeIfPresent(ControllerPreferences.self, forKey: .preferences) ?? ControllerPreferences()).normalized()
        let decodedPresets = try c.decodeIfPresent([CameraPreset].self, forKey: .presets) ?? CameraPreset.defaults
        self.presets = decodedPresets.isEmpty ? CameraPreset.defaults : decodedPresets
        self.woodstockPaneOrder = try c.decodeIfPresent([UUID].self, forKey: .woodstockPaneOrder) ?? []
        self.gpsCleanupBlockedTakeIDs = try c.decodeIfPresent([UUID].self, forKey: .gpsCleanupBlockedTakeIDs) ?? []
        let decodedVenuePresets = try c.decodeIfPresent([VenueAudioPreset].self, forKey: .venueAudioPresets) ?? []
        self.venueAudioPresets = decodedVenuePresets.map { $0.normalized() }
        self.showID = try c.decodeIfPresent(UUID.self, forKey: .showID)
        self.nextTakeNumber = max(1, try c.decodeIfPresent(Int.self, forKey: .nextTakeNumber) ?? 1)
        self.cameraAliases = try c.decodeIfPresent([UUID: String].self, forKey: .cameraAliases) ?? [:]
        self.stagePlot = (try c.decodeIfPresent(StagePlotLayout.self, forKey: .stagePlot) ?? StagePlotLayout()).normalized()
    }
}

/// Brand-neutral per-camera session interface consumed by controller UI and later group record.
@MainActor
public protocol CameraSessionController: AnyObject {
    var cameraID: UUID { get }
    var camera: KitCamera { get }
    var linkStatus: CameraLinkStatus { get }
    var telemetry: CameraTelemetry { get }
    var linkMetrics: CameraLinkMetrics { get }
    var lastError: String? { get }
    var isCommandInFlight: Bool { get }

    /// Unified, brand-neutral hardware capability profile layering catalog, driver, and live runtime probes.
    var featureProfile: CameraFeatureProfile { get }
    /// Capability-derived physical optical lens profile (never model-name gated in UI).
    var opticalLensProfile: OpticalLensProfile { get }
    /// Current brand-neutral capture mode and resolution context for optical lens gating.
    var opticalCaptureContext: OpticalCaptureContext { get }
    /// Physical/selectable optical lenses declared by this camera (`count > 1` only on multi-lens hardware).
    var availableOpticalLenses: [OpticalLens] { get }
    /// Ordered optical lens pill options paired with their live availability in the active mode/resolution.
    var opticalLensOptions: [OpticalLensOption] { get }
    /// Currently engaged optical lens resolved from live zoom/lens telemetry, or `nil` when unavailable.
    var activeOpticalLens: OpticalLens? { get }
    /// Current reported zoom factor (`1.0` default before telemetry arrives).
    var currentZoomFactor: Double { get }
    /// `true` once live zoom/lens telemetry or an ACK-confirmed zoom/lens switch has established the active stop.
    var hasReportedZoomFactor: Bool { get }
    /// Identifier of an optical lens switch currently awaiting camera ACK, if any.
    var pendingOpticalLensID: String? { get }
    /// Identifier of an optical or digital zoom stop switch currently awaiting camera ACK, if any.
    var pendingZoomStopID: String? { get }

    func connect(explicitHost: String?) async
    func disconnect()
    @discardableResult func startRecording() async -> CameraCommandOutcome
    @discardableResult func stopRecording() async -> CameraCommandOutcome
    @discardableResult func stopRecording(expectedToken: TargetTakeToken?) async -> CameraCommandOutcome
    @discardableResult func runCapabilityTest() async -> Bool
    /// Switches to a specific optical lens stop, confirming via transport ACK and cleanly rejecting
    /// unsupported stops in the active mode/resolution without disrupting recording.
    @discardableResult func selectOpticalLens(_ lens: OpticalLens) async -> Bool
    /// Switches to a normalized optical or digital zoom stop derived from `featureProfile`,
    /// honoring mode, resolution, color, firmware, and recording-safety guards without disrupting recording.
    @discardableResult func selectZoomStop(_ stop: CameraZoomStopOption) async -> Bool
}

@MainActor
public extension CameraSessionController {
    var featureProfile: CameraFeatureProfile {
        CameraFeatureProfile.resolve(
            camera: camera,
            probe: CameraFeatureRuntimeProbe(
                telemetryFirmware: telemetry.firmware,
                captureContext: opticalCaptureContext,
                recordingState: telemetry.recording,
                linkStatus: linkStatus,
                reportedZoomFactor: hasReportedZoomFactor ? currentZoomFactor : nil
            )
        )
    }
    var opticalLensProfile: OpticalLensProfile { .none }
    var opticalCaptureContext: OpticalCaptureContext { OpticalCaptureContext() }
    var availableOpticalLenses: [OpticalLens] { opticalLensProfile.lenses }
    var hasMultipleOpticalLenses: Bool { availableOpticalLenses.count > 1 }
    var opticalLensOptions: [OpticalLensOption] {
        opticalLensProfile.options(in: opticalCaptureContext)
    }
    var activeOpticalLens: OpticalLens? {
        guard hasReportedZoomFactor else { return nil }
        return opticalLensProfile.activeLens(forZoomFactor: currentZoomFactor)
    }
    var currentZoomFactor: Double { 1.0 }
    var hasReportedZoomFactor: Bool { false }
    var pendingOpticalLensID: String? { nil }
    var pendingZoomStopID: String? { pendingOpticalLensID }

    @discardableResult
    func stopRecording(expectedToken: TargetTakeToken?) async -> CameraCommandOutcome {
        await stopRecording()
    }

    @discardableResult
    func selectOpticalLens(_ lens: OpticalLens) async -> Bool {
        false
    }

    @discardableResult
    func selectZoomStop(_ stop: CameraZoomStopOption) async -> Bool {
        if let opticalLens = stop.opticalLens {
            return await selectOpticalLens(opticalLens)
        }
        return false
    }
}
