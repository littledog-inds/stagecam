import Foundation

/// Unified handle for rendering and controlling both DJI station cameras and iPhone Camera Nodes
/// in the show roster and Woodstock mosaic.
@MainActor
public enum ManagedCameraSession: Identifiable {
    case dji(DJIStationSession)
    case phone(PhoneCameraSession)

    nonisolated public var id: UUID { cameraID }

    nonisolated public var cameraID: UUID {
        switch self {
        case .dji(let s): s.cameraID
        case .phone(let s): s.cameraID
        }
    }

    public var camera: KitCamera {
        switch self {
        case .dji(let s): s.camera
        case .phone(let s): s.camera
        }
    }

    public var presentation: CameraPresentationState {
        switch self {
        case .dji(let s): s.presentation
        case .phone(let s): s.presentation
        }
    }

    public var linkStatus: CameraLinkStatus {
        switch self {
        case .dji(let s): s.linkStatus
        case .phone(let s): s.linkStatus
        }
    }

    public var telemetry: CameraTelemetry {
        switch self {
        case .dji(let s): s.telemetry
        case .phone(let s): s.telemetry
        }
    }

    public var activeStorageMedium: CameraStorageMedium {
        switch self {
        case .dji(let s): s.activeStorageMedium
        case .phone(let s): s.activeStorageMedium
        }
    }

    public var linkMetrics: CameraLinkMetrics {
        switch self {
        case .dji(let s): s.linkMetrics
        case .phone(let s): s.linkMetrics
        }
    }

    public var timecode: String? {
        switch self {
        case .dji(let s): s.timecode
        case .phone(let s): s.timecode
        }
    }

    public var audioLevels: AudioChannelLevel? {
        switch self {
        case .dji(let s): s.audioLevels
        case .phone(let s): s.audioLevels
        }
    }

    public var commandLog: [CommandTimingEntry] {
        switch self {
        case .dji(let s): s.commandLog
        case .phone(let s): s.commandLog
        }
    }

    public var isCommandInFlight: Bool {
        switch self {
        case .dji(let s): s.isCommandInFlight
        case .phone(let s): s.isCommandInFlight
        }
    }

    public var isTestingCapabilities: Bool {
        switch self {
        case .dji(let s): s.isTestingCapabilities
        case .phone(let s): s.isTestingCapabilities
        }
    }

    public var connectionGeneration: UInt64 {
        switch self {
        case .dji(let s): s.connectionGeneration
        case .phone(let s): s.connectionGeneration
        }
    }

    public var recordingEpoch: UInt64 {
        switch self {
        case .dji(let s): s.recordingEpoch
        case .phone(let s): s.recordingEpoch
        }
    }

    public var confirmedStopCount: UInt64 {
        switch self {
        case .dji(let s): s.confirmedStopCount
        case .phone(let s): s.confirmedStopCount
        }
    }

    public var activeTakeID: UUID? {
        switch self {
        case .dji: nil
        case .phone(let s): s.activeTakeID
        }
    }

    public var sessionObjectID: ObjectIdentifier {
        switch self {
        case .dji(let s): ObjectIdentifier(s)
        case .phone(let s): ObjectIdentifier(s)
        }
    }

    public var asGroupSession: any GroupRecordableSession {
        switch self {
        case .dji(let s): s
        case .phone(let s): s
        }
    }

    public var shotRecallCapability: ShotRecallCapability {
        switch self {
        case .dji(let s): s.shotRecallCapability
        case .phone(let s): s.shotRecallCapability
        }
    }

    public var featureProfile: CameraFeatureProfile {
        switch self {
        case .dji(let s): s.featureProfile
        case .phone(let s): s.featureProfile
        }
    }

    public var activeShotPresetID: UUID? {
        switch self {
        case .dji(let s): s.activeShotPresetID
        case .phone(let s): s.activeShotPresetID
        }
    }

    public var pendingShotPresetID: UUID? {
        switch self {
        case .dji(let s): s.pendingShotPresetID
        case .phone(let s): s.pendingShotPresetID
        }
    }

    public var lastShotRecallResult: ShotRecallResult? {
        switch self {
        case .dji(let s): s.lastShotRecallResult
        case .phone(let s): s.lastShotRecallResult
        }
    }
}
