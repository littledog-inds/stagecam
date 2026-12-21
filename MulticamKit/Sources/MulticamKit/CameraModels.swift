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

/// Camera-reported telemetry snapshot. Unreported values remain `nil` or `.unknown`.
/// Contains only display values so high-frequency attitude/audio heartbeats do not trigger UI redraws.
public struct CameraTelemetry: Equatable, Hashable, Sendable {
    public var recording: RecordingState
    public var batteryPercent: Int?
    public var isCharging: Bool?
    public var storageFreeMB: Int?
    public var storageTotalMB: Int?
    public var timecode: String?
    public var firmware: String?

    public init(
        recording: RecordingState = .unknown,
        batteryPercent: Int? = nil,
        isCharging: Bool? = nil,
        storageFreeMB: Int? = nil,
        storageTotalMB: Int? = nil,
        timecode: String? = nil,
        firmware: String? = nil
    ) {
        self.recording = recording
        self.batteryPercent = batteryPercent
        self.isCharging = isCharging
        self.storageFreeMB = storageFreeMB
        self.storageTotalMB = storageTotalMB
        self.timecode = timecode
        self.firmware = firmware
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

    public init(showNetworkSSID: String = "SHOW", cameras: [KitCamera] = []) {
        self.showNetworkSSID = showNetworkSSID
        self.cameras = cameras
    }
}

/// Brand-neutral per-camera session interface consumed by controller UI and later group record.
@MainActor
public protocol CameraSessionController: AnyObject {
    var cameraID: UUID { get }
    var camera: KitCamera { get }
    var linkStatus: CameraLinkStatus { get }
    var telemetry: CameraTelemetry { get }
    var lastError: String? { get }
    var isCommandInFlight: Bool { get }

    func connect(explicitHost: String?) async
    func disconnect()
    @discardableResult func startRecording() async -> CameraCommandOutcome
    @discardableResult func stopRecording() async -> CameraCommandOutcome
    @discardableResult func runCapabilityTest() async -> Bool
}
