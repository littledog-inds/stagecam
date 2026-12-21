import Foundation

/// Camera driver families supported across the app (Chunk 2 implements `djiStation`).
public enum CameraFamily: String, Codable, Hashable, Sendable {
    case djiStation
    case insta360GPSRemote
    case iPhoneCamera
    case djiBluetooth
    case insta360Bluetooth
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
public struct AudioChannelLevel: Equatable, Hashable, Sendable {
    public var leftDBFS: Double?
    public var rightDBFS: Double?

    public init(leftDBFS: Double? = nil, rightDBFS: Double? = nil) {
        self.leftDBFS = leftDBFS
        self.rightDBFS = rightDBFS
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

/// Operator preferences persisted inside `ShowKit` (no secrets).
public struct ControllerPreferences: Codable, Equatable, Hashable, Sendable {
    public var lowBatteryWarningPercent: Int
    public var lowBatteryCriticalPercent: Int
    public var lowBatteryHapticEnabled: Bool
    public var keepScreenAwake: Bool
    public var woodstockAsymmetricLayout: Bool

    public init(
        lowBatteryWarningPercent: Int = 25,
        lowBatteryCriticalPercent: Int = 15,
        lowBatteryHapticEnabled: Bool = true,
        keepScreenAwake: Bool = true,
        woodstockAsymmetricLayout: Bool = true
    ) {
        self.lowBatteryWarningPercent = lowBatteryWarningPercent
        self.lowBatteryCriticalPercent = lowBatteryCriticalPercent
        self.lowBatteryHapticEnabled = lowBatteryHapticEnabled
        self.keepScreenAwake = keepScreenAwake
        self.woodstockAsymmetricLayout = woodstockAsymmetricLayout
        self.normalize()
    }

    /// Ensures thresholds stay within safe bounds and `critical < warning`.
    public mutating func normalize() {
        lowBatteryWarningPercent = min(max(lowBatteryWarningPercent, 10), 50)
        lowBatteryCriticalPercent = min(max(lowBatteryCriticalPercent, 5), lowBatteryWarningPercent - 5)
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
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let warn = try c.decodeIfPresent(Int.self, forKey: .lowBatteryWarningPercent) ?? 25
        let crit = try c.decodeIfPresent(Int.self, forKey: .lowBatteryCriticalPercent) ?? 15
        let haptic = try c.decodeIfPresent(Bool.self, forKey: .lowBatteryHapticEnabled) ?? true
        let awake = try c.decodeIfPresent(Bool.self, forKey: .keepScreenAwake) ?? true
        let asymmetric = try c.decodeIfPresent(Bool.self, forKey: .woodstockAsymmetricLayout) ?? true
        self.init(
            lowBatteryWarningPercent: warn,
            lowBatteryCriticalPercent: crit,
            lowBatteryHapticEnabled: haptic,
            keepScreenAwake: awake,
            woodstockAsymmetricLayout: asymmetric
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
    public var batteryMilliVolts: Int?
    public var batteryEstimatedMinutesRemaining: Int?
    public var storageFreeMB: Int?
    public var storageTotalMB: Int?
    public var recordRemainingSeconds: Int?
    public var firmware: String?

    public init(
        recording: RecordingState = .unknown,
        batteryPercent: Int? = nil,
        isCharging: Bool? = nil,
        batteryMilliVolts: Int? = nil,
        batteryEstimatedMinutesRemaining: Int? = nil,
        storageFreeMB: Int? = nil,
        storageTotalMB: Int? = nil,
        recordRemainingSeconds: Int? = nil,
        firmware: String? = nil
    ) {
        self.recording = recording
        self.batteryPercent = batteryPercent
        self.isCharging = isCharging
        self.batteryMilliVolts = batteryMilliVolts
        self.batteryEstimatedMinutesRemaining = batteryEstimatedMinutesRemaining
        self.storageFreeMB = storageFreeMB
        self.storageTotalMB = storageTotalMB
        self.recordRemainingSeconds = recordRemainingSeconds
        self.firmware = firmware
    }

    /// Evaluates low-battery severity against `preferences`, suppressing alarms while charging.
    public func batteryAlertLevel(preferences: ControllerPreferences) -> BatteryAlertLevel {
        guard isCharging != true, let pct = batteryPercent else { return .normal }
        let prefs = preferences.normalized()
        if pct <= prefs.lowBatteryCriticalPercent { return .critical }
        if pct <= prefs.lowBatteryWarningPercent { return .warning }
        return .normal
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
    public var capabilities: [CameraCapability: CapabilitySupport]
    public var firmwareWhenTested: String?
    public var lastTestedAt: Date?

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
        capabilities: [CameraCapability: CapabilitySupport] = [:],
        firmwareWhenTested: String? = nil,
        lastTestedAt: Date? = nil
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
        self.capabilities = capabilities
        self.firmwareWhenTested = firmwareWhenTested
        self.lastTestedAt = lastTestedAt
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

/// Minimal single-kit persistence model for Phase 1a (expanded into full catalog/inventory in Chunk 9).
public struct ShowKit: Codable, Equatable, Hashable, Sendable {
    public var showNetworkSSID: String
    public var cameras: [KitCamera]
    public var preferences: ControllerPreferences

    public init(
        showNetworkSSID: String = "",
        cameras: [KitCamera] = [],
        preferences: ControllerPreferences = ControllerPreferences()
    ) {
        self.showNetworkSSID = showNetworkSSID
        self.cameras = cameras
        self.preferences = preferences.normalized()
    }

    private enum CodingKeys: String, CodingKey {
        case showNetworkSSID
        case cameras
        case preferences
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.showNetworkSSID = try c.decodeIfPresent(String.self, forKey: .showNetworkSSID) ?? ""
        self.cameras = try c.decodeIfPresent([KitCamera].self, forKey: .cameras) ?? []
        self.preferences = (try c.decodeIfPresent(ControllerPreferences.self, forKey: .preferences) ?? ControllerPreferences()).normalized()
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

    func connect(explicitHost: String?) async
    func disconnect()
    @discardableResult func startRecording() async -> CameraCommandOutcome
    @discardableResult func stopRecording() async -> CameraCommandOutcome
    @discardableResult func runCapabilityTest() async -> Bool
}
