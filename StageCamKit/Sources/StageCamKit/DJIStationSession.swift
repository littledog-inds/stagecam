import Foundation
import Observation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import OpenCineMedia
import OpenCineMulticam
#if os(iOS)
import OpenCineDJIApple
#endif

/// Explicit 2-bit DJI `0x02/0x80` recording state decoded from `(payload[0] >> 6) & 0x03`.
public enum DJIRecordingTransitionState: Equatable, Hashable, Sendable {
    case unknown
    /// `0b00` (e.g. `0x01`): confirmed stable idle/stopped.
    case idle
    /// `0b01` (e.g. `0x41`): starting recording (not stopped, not yet stably recording).
    case starting
    /// `0b10` (e.g. `0x81`): confirmed stable recording.
    case recording
    /// `0b11` (e.g. `0xC1`): stopping recording (flushing clip; not stopped, not stably recording).
    case stopping

    /// Decodes the 2-bit recording state from raw `0x02/0x80` payload byte 0.
    public static func fromStatus0280Payload(_ payload: [UInt8]) -> DJIRecordingTransitionState? {
        guard payload.count >= 13 else { return nil }
        switch (payload[0] >> 6) & 0x03 {
        case 0: return .idle
        case 1: return .starting
        case 2: return .recording
        case 3: return .stopping
        default: return .unknown
        }
    }
}

/// Platform-neutral DJI station session wrapping OpenCine's `DJICameraSessionAdapter` and
/// `DJIControlPort`.
///
/// Hard safety guarantees:
/// - Never sends `recordStop` on link loss, disconnect, reconnect, or close.
/// - Unknown recording state stays `.unknown` (never coerced to `.stopped`).
/// - Recording status (`0x02/0x80`) expires independently of gimbal heartbeats (`0x04/0x05`).
/// - Explicit `startRecording()` and `stopRecording()` commands (never toggle).
@MainActor
@Observable
public final class DJIStationSession: CameraSessionController, Identifiable {
    nonisolated public let cameraID: UUID
    nonisolated public var id: UUID { cameraID }
    public struct TimingPolicy: Equatable, Sendable {
        public var readbackTimeout: Duration
        public var wireTimeout: Duration
        public var retransmitDelay: Duration
        public var keepaliveInterval: Duration
        public var staleLinkTimeout: Duration
        public var reconnectDelays: [Duration]
        public var capabilityTestHold: Duration
        public var controlReplyTimeout: Duration
        public var gimbalNudgeDuration: Duration
        public var trackingAcquireTimeout: Duration
        public var trackingPollInterval: Duration
        public var firstPicturePokeSettleDuration: Duration
        public var warmPrimeBudgetResetWindow: Duration
        public var storageTelemetryStaleTimeout: Duration

        public init(
            readbackTimeout: Duration = .seconds(6),
            wireTimeout: Duration = .seconds(5),
            retransmitDelay: Duration = .milliseconds(1200),
            keepaliveInterval: Duration = .seconds(1),
            staleLinkTimeout: Duration = .seconds(10),
            reconnectDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8)],
            capabilityTestHold: Duration = .seconds(3),
            controlReplyTimeout: Duration = .seconds(2),
            gimbalNudgeDuration: Duration = .milliseconds(250),
            trackingAcquireTimeout: Duration = .milliseconds(1200),
            trackingPollInterval: Duration = .milliseconds(200),
            firstPicturePokeSettleDuration: Duration = .seconds(CameraSoftAP.firstPictureFormatPokeMinSettle),
            warmPrimeBudgetResetWindow: Duration = .seconds(30),
            storageTelemetryStaleTimeout: Duration = .seconds(60)
        ) {
            self.readbackTimeout = readbackTimeout
            self.wireTimeout = wireTimeout
            self.retransmitDelay = retransmitDelay
            self.keepaliveInterval = keepaliveInterval
            self.staleLinkTimeout = staleLinkTimeout
            self.reconnectDelays = reconnectDelays
            self.capabilityTestHold = capabilityTestHold
            self.controlReplyTimeout = controlReplyTimeout
            self.gimbalNudgeDuration = gimbalNudgeDuration
            self.trackingAcquireTimeout = trackingAcquireTimeout
            self.trackingPollInterval = trackingPollInterval
            self.firstPicturePokeSettleDuration = firstPicturePokeSettleDuration
            self.warmPrimeBudgetResetWindow = warmPrimeBudgetResetWindow
            self.storageTelemetryStaleTimeout = storageTelemetryStaleTimeout
        }
    }

    /// Tracks an in-progress or unconfirmed Pocket 3 first-picture format poke until fresh
    /// `cam_video_param_v2` telemetry confirms the camera has returned to `originalFormat`.
    public struct UnresolvedFormatPokeState: Equatable, Hashable, Sendable {
        public static let maxRestoreRetries = 3

        public enum Phase: Equatable, Hashable, Sendable {
            /// Kick format was accepted; waiting to send the restore command.
            case kickedAwaitingRestore
            /// Restore command was transmitted; awaiting fresh `cam_video_param_v2` confirming `originalFormat`.
            case restoringAwaitingTelemetry
            /// Kick timed out or restoration failed/was deferred (e.g. recording started); Start stays blocked.
            case restoreFailed
        }

        public let originalFormat: VideoFormat
        public let kickFormat: VideoFormat
        public let shootingMode: ShootingMode
        public var phase: Phase
        public var restoreCommandAcknowledged: Bool
        public var restoreRetryAttempts: Int
        public let stationIdentity: Data?
        public let hostAtKick: String?

        public init(
            originalFormat: VideoFormat,
            kickFormat: VideoFormat,
            shootingMode: ShootingMode,
            phase: Phase,
            restoreCommandAcknowledged: Bool = false,
            restoreRetryAttempts: Int = 0,
            stationIdentity: Data? = nil,
            hostAtKick: String? = nil
        ) {
            self.originalFormat = originalFormat
            self.kickFormat = kickFormat
            self.shootingMode = shootingMode
            self.phase = phase
            self.restoreCommandAcknowledged = restoreCommandAcknowledged
            self.restoreRetryAttempts = restoreRetryAttempts
            self.stationIdentity = stationIdentity
            self.hostAtKick = hostAtKick
        }
    }

    /// Outcome of a DJI preset or frame-rate setting write, distinguishing fresh camera readback
    /// confirmation from `0x00` ACK acceptance awaiting telemetry.
    public enum DJISettingWriteOutcome: Equatable, Hashable, Sendable {
        case confirmed
        case acceptedAwaitingReadback
        case rejected(String)

        public var wasAccepted: Bool {
            switch self {
            case .confirmed, .acceptedAwaitingReadback: true
            case .rejected: false
            }
        }
    }

    internal struct ControlReadbackRevisions: Equatable, Sendable {
        var expoMode: UInt64 = 0
        var shutter: UInt64 = 0
        var iso: UInt64 = 0
        var isoLimit: UInt64 = 0
        var evComp: UInt64 = 0
        var apertureStrategy: UInt64 = 0
        var whiteBalance: UInt64 = 0
        var focusMode: UInt64 = 0
        var focusTrack: UInt64 = 0
        var focusPoint: UInt64 = 0
        var fov: UInt64 = 0
        var audioChannel: UInt64 = 0
        var vocalBoost: UInt64 = 0
        var audioDsp: UInt64 = 0
        var gimbalModeFamily: UInt64 = 0
        var gimbalParams: UInt64 = 0
        var videoFormat: UInt64 = 0
        var colorMode: UInt64 = 0
    }

    /// Per-session isolated presentation state (`rosterStatus`, `recordingElapsedSeconds`,
    /// `battery`, `storage`, `link`) so 1 Hz REC timer ticks and throughput updates invalidate
    /// only their dedicated SwiftUI leaves without re-evaluating parent tiles or root views.
    public let presentation: CameraPresentationState

    public private(set) var camera: KitCamera {
        didSet {
            if camera.modelId != oldValue.modelId
                || camera.bleAdvertisedName != oldValue.bleAdvertisedName
                || camera.modelName != oldValue.modelName
            {
                refreshCachedModelAndProfiles()
            }
            if camera != oldValue {
                invalidateFeatureProfileCache()
                syncPresentationRosterStatus()
            }
        }
    }
    public private(set) var linkStatus: CameraLinkStatus = .disconnected {
        didSet {
            if linkStatus != oldValue {
                presentation.updateLink(status: linkStatus, metrics: linkMetrics)
                syncPresentationRosterStatus()
            }
            if linkStatus.isConnected != oldValue.isConnected {
                onAlertTelemetryChanged?()
            }
        }
    }
    /// Structural telemetry with `recording` normalized to `.recording(elapsedSeconds: nil)` so
    /// 1 Hz elapsed-seconds ticks never trigger SwiftUI observation on `telemetry`.
    private var structuralTelemetry: CameraTelemetry = CameraTelemetry() {
        didSet {
            if structuralTelemetry.batteryPercent != oldValue.batteryPercent
                || structuralTelemetry.isCharging != oldValue.isCharging
                || structuralTelemetry.storageFreeMB != oldValue.storageFreeMB
                || structuralTelemetry.recordRemainingSeconds != oldValue.recordRemainingSeconds
            {
                onAlertTelemetryChanged?()
            }
        }
    }
    @ObservationIgnored private var _latestElapsedSeconds: Int?
    /// Camera-reported telemetry snapshot (including live `elapsedSeconds` when recording) while
    /// observing ONLY structural fields so 1 Hz timer ticks notify only `presentation.recordingElapsedSeconds`.
    public var telemetry: CameraTelemetry {
        var value = structuralTelemetry
        if case .recording = value.recording {
            value.recording = .recording(elapsedSeconds: _latestElapsedSeconds)
        }
        return value
    }

    private func setTelemetry(_ next: CameraTelemetry) {
        let nextElapsed: Int? = if case .recording(let sec) = next.recording { sec } else { nil }
        var normalized = next
        if case .recording = normalized.recording {
            normalized.recording = .recording(elapsedSeconds: nil)
        }
        _latestElapsedSeconds = nextElapsed
        presentation.applyTelemetry(
            normalized,
            elapsedSeconds: nextElapsed,
            storageMedium: activeStorageMedium,
            rosterStatus: makeCurrentRosterStatus(from: normalized)
        )
        if normalized != structuralTelemetry {
            structuralTelemetry = normalized
        }
    }

    /// Active storage medium backing the camera's latest fresh storage readout, matching
    /// `computeFreshStorageTelemetry()`'s aggregate-first selection rule.
    public var activeStorageMedium: CameraStorageMedium {
        if lastAggregateStorageAt != nil {
            return .unknown
        }
        if lastSDStorageAt != nil {
            return .sdCard
        }
        if lastInternalStorageAt != nil {
            return .internalStorage
        }
        return .unknown
    }
    /// Isolated from `telemetry` so frame-rate updates do not re-render recording controls on A12.
    public private(set) var timecode: String? {
        didSet {
            if (oldValue == nil) != (timecode == nil) {
                syncPresentationRosterStatus()
            }
        }
    }
    /// Isolated from `telemetry` so 10-30 Hz audio pushes do not re-render cards without meters.
    public private(set) var audioLevels: AudioChannelLevel? {
        didSet {
            if (oldValue == nil) != (audioLevels == nil) {
                syncPresentationRosterStatus()
            }
        }
    }
    /// Sampled once per second: Wi-Fi link health tier, throughput, and last command ACK RTT.
    public private(set) var linkMetrics: CameraLinkMetrics = .offline {
        didSet {
            if linkMetrics != oldValue {
                presentation.updateLink(status: linkStatus, metrics: linkMetrics)
            }
        }
    }
    public private(set) var commandStatusMessage: String?
    public private(set) var lastError: String?
    public private(set) var lastStationError: DJIStationError?
    public private(set) var commandLog: [CommandTimingEntry] = []
    public private(set) var isCommandInFlight = false {
        didSet {
            if isCommandInFlight != oldValue {
                syncPresentationRosterStatus()
            }
        }
    }
    /// True ONLY while an explicit Start/Stop recording command is actively executing.
    /// Pre-roll setting/audio/preset/FPS writes never set this flag so Stop Recording and
    /// Stop All are never blocked behind a slow pre-roll reply.
    public private(set) var isRecordingCommandInFlight = false {
        didSet {
            if isRecordingCommandInFlight != oldValue {
                syncPresentationRosterStatus()
            }
        }
    }
    public var isStopBlockedByCommandInFlight: Bool { isRecordingCommandInFlight }
    private var preRollWriteInFlightCount = 0
    private var unresolvedFormatPokeRestoreAckedAt: MonotonicInstant?
    public private(set) var isControlCommandInFlight = false
    public private(set) var isTestingCapabilities = false {
        didSet {
            if isTestingCapabilities != oldValue {
                syncPresentationRosterStatus()
            }
        }
    }
    public private(set) var isWoodstockPreviewRequested = false
    public private(set) var isInlinePreviewEnabled = false
    /// True whenever either Woodstock mosaic or the main Controls card's inline/expanded preview is enabled.
    public var isLivePreviewRequested: Bool {
        isWoodstockPreviewRequested || isInlinePreviewEnabled
    }
    public private(set) var currentZoomFactor: Double = 1.0
    public private(set) var hasReportedZoomFactor = false
    /// Live zoom factor reported (or confirmed via `setZoom`) on the current connection; `nil`
    /// until fresh feedback arrives after connect/reconnect so UI never cycles from stale state.
    public private(set) var reportedZoomFactor: Double?
    /// Most recent acknowledged zoom request on the current connection, used to avoid getting stuck
    /// when older camera firmware clamps an accepted higher stop to a lower ceiling (e.g. 18x -> 12x).
    public private(set) var lastAcceptedZoomRequest: AcceptedZoomRequest?
    public private(set) var opticalCaptureContext: OpticalCaptureContext = OpticalCaptureContext()
    public private(set) var pendingOpticalLensID: String?
    /// Identifier of an optical or digital zoom stop currently awaiting camera ACK, if any.
    public private(set) var pendingZoomStopID: String?
    /// Separate serialization flag for live zoom (`0x02/0xB8`) so concurrent zoom taps across
    /// pill/overflow/Woodstock controls never race while never blocking recording commands.
    public private(set) var isZoomCommandInFlight = false
    public private(set) var lastAppliedPresetName: String?
    /// Currently active recalled Shot Recall preset ID, cleared on disconnect or manual gimbal/lens move.
    public private(set) var activeShotPresetID: UUID?
    /// Identifier of a Shot Recall preset currently executing, if any.
    public private(set) var pendingShotPresetID: UUID?
    /// Structured result of the most recent Shot Recall attempt on this session.
    public private(set) var lastShotRecallResult: ShotRecallResult?
    /// Isolated camera-reported control snapshot for `CameraInspectorView` (never observed by main tiles).
    public private(set) var controlState = DJICameraControlState()
    /// Most recent ACK-accepted operator requests awaiting fresh camera readback; kept strictly
    /// separate from camera-reported `controlState` and `telemetry`.
    public private(set) var requestedControlState = DJIRequestedControlState()
    /// Non-nil from a Pocket 3 first-picture format kick until fresh `cam_video_param_v2` telemetry
    /// confirms restoration back to `originalFormat` (or link teardown). Blocks StageCam Start while set.
    public private(set) var unresolvedFormatPoke: UnresolvedFormatPokeState? {
        didSet {
            if (oldValue == nil) != (unresolvedFormatPoke == nil) {
                syncPresentationRosterStatus()
            }
        }
    }
    public var hasUnresolvedFormatPoke: Bool { unresolvedFormatPoke != nil }
    /// Separate in-flight flag for Pocket 3 preview format recovery so it blocks Start/presets/pre-roll
    /// controls without ever blocking `stopRecording()` or `Stop All`.
    public private(set) var isFormatPokeInFlight = false {
        didSet {
            if isFormatPokeInFlight != oldValue {
                syncPresentationRosterStatus()
            }
        }
    }
    /// Isolated ACK-verified stealth state (tally LED & system beep mute) for `CameraInspectorView`.
    public private(set) var stealthState = DJIStealthState()
    /// Isolated readback-verified Action 6 (`0x0018`) Voice Control state (`0x02/0x8E` PID `0x000A`).
    /// Remains `nil` until confirmed by a valid GET readback, and resets to `nil` on disconnect.
    public private(set) var voiceControlState: DJIVoiceControlState?
    /// Inspector-scoped control error message, cleared on successful control writes or disconnect.
    public private(set) var controlError: String?
    public let liveVideo: LiveVideoStreamController
    /// Monotonic token bumped on each connection lifecycle change; used to bind Stop dialogs.
    public private(set) var connectionGeneration: UInt64 = 0
    /// Monotonic token bumped each time the camera enters a new recording take.
    public private(set) var recordingEpoch: UInt64 = 0
    /// Explicit 2-bit `0x02/0x80` recording transition state (`idle`/`starting`/`recording`/`stopping`/`unknown`).
    public private(set) var recordingTransitionState: DJIRecordingTransitionState = .unknown
    /// Tracks whether the camera's live-view stream (`0x09/0xA8`) has already been enabled on the
    /// active datalink, decoupled from UI presentation attachment so view/inline/Woodstock toggles
    /// never resend redundant `09/A8` packets and reset the encoder GOP.
    public private(set) var isCameraLiveStreamEnabled = false
    /// Monotonic counter bumped whenever telemetry confirms a transition into `.stopped`.
    /// Does not increment across temporary `.unknown` telemetry gaps, allowing take sidecars and
    /// the corner REC timer to distinguish genuine stops from brief Wi-Fi hiccups.
    public private(set) var confirmedStopCount: UInt64 = 0
    /// Monotonic token bumped whenever admission-relevant state (mode/recording/link/capabilities) changes.
    public private(set) var admissionRevision: UInt64 = 0 {
        didSet {
            if admissionRevision != oldValue {
                syncPresentationRosterStatus()
            }
        }
    }
    /// Observed revision bumped whenever `supportedZoomStops` changes due to mode/resolution updates.
    private var zoomStopsRevision: UInt64 = 0

    // Cached model, capability profile, optical lens profile, and zoom stops (refreshed on change only).
    private struct ZoomStopsCacheKey: Equatable {
        let model: CameraModel
        let captureContext: OpticalCaptureContext
        let effectiveFirmware: String?
        let hasLensOverride: Bool
    }

    private struct FeatureProfileCacheKey: Equatable {
        let camera: KitCamera
        let model: CameraModel
        let telemetryFirmware: String?
        let inventoryFirmware: String?
        let captureContext: OpticalCaptureContext
        let recordingPhase: CameraRecordingPhase
        let linkStatus: CameraLinkStatus
        let isInPlayback: Bool
        let reportedZoomFactor: Double?
        let lastAcceptedZoomRequest: AcceptedZoomRequest?
    }

    @ObservationIgnored private var cachedResolvedModel: CameraModel
    @ObservationIgnored private var cachedCaptureProfile: CameraCaptureProfile
    @ObservationIgnored private var cachedOpticalLensProfile: OpticalLensProfile
    @ObservationIgnored private var cachedZoomStopsKey: ZoomStopsCacheKey?
    @ObservationIgnored private var cachedZoomStops: [Double] = []
    @ObservationIgnored private var cachedFeatureProfileKey: FeatureProfileCacheKey?
    @ObservationIgnored private var cachedFeatureProfile: CameraFeatureProfile?

    // Performance instrumentation counters (used by observation-isolation & fast-path tests).
    @ObservationIgnored internal private(set) var audioFastPathCount: UInt64 = 0
    @ObservationIgnored internal private(set) var controlStateSyncCount: UInt64 = 0
    @ObservationIgnored internal private(set) var zoomStopsComputeCount: UInt64 = 0
    @ObservationIgnored internal private(set) var fullTelemetrySyncCount: UInt64 = 0

    @ObservationIgnored private let transport: any DJIStationTransport
    @ObservationIgnored private let bluetoothGate: BluetoothSerialGate
    @ObservationIgnored private let claimedHosts: @MainActor () -> Set<String>
    @ObservationIgnored private let showNetworkCredentials: @MainActor () throws -> (ssid: String, password: String)?
    @ObservationIgnored private let onCameraUpdated: @MainActor (KitCamera) -> Void
    @ObservationIgnored private let onFirmwareObserved: (@MainActor (UUID, String) -> Void)?
    @ObservationIgnored public var onAlertTelemetryChanged: (@MainActor () -> Void)?
    @ObservationIgnored private let timing: TimingPolicy
    @ObservationIgnored private let now: @Sendable () -> MonotonicInstant
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let logStore: SessionLogStore?
    @ObservationIgnored private let opticalLensProfileOverride: OpticalLensProfile?
    /// Optional closure reading Gear Inventory's `lastSeenFirmware` for this camera so live
    /// zoom controls, Shot Recall, and Gear Inventory share one consistent firmware priority.
    @ObservationIgnored public var lastSeenInventoryFirmwareProvider: (@MainActor () -> String?)?
    @ObservationIgnored private let stealthWireProfileOverride: DJIStealthWireProfile?

    @ObservationIgnored private var datalink: (any DJIDatalinkHandle)?
    @ObservationIgnored private var controlPort: PortBridge!
    @ObservationIgnored public private(set) var adapter: DJICameraSessionAdapter!
    @ObservationIgnored private var activeConnectTask: Task<Void, Never>?
    @ObservationIgnored private var keepaliveTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var retransmitTask: Task<Void, Never>?
    @ObservationIgnored private var intentionallyDisconnected = false
    @ObservationIgnored private var lastFrameReceivedAt: MonotonicInstant?
    @ObservationIgnored private var lastRecordingStatusAt: MonotonicInstant?
    @ObservationIgnored private var activeRecordAttempt: ActiveRecordAttempt?
    @ObservationIgnored private var lastRecordRefusalReason: String?
    @ObservationIgnored private var lastConfirmedStartTakeEpoch: UInt64?
    @ObservationIgnored private var capabilityTestToken: UInt64 = 0
    @ObservationIgnored private var capabilityTestLastEvidenceAt: MonotonicInstant?
    @ObservationIgnored private var capabilityTestTelemetryGapDetected = false
    @ObservationIgnored private var isPreparingStartCommand = false
    @ObservationIgnored private var needsDiscontinuityResetAfterPlayback = false
    @ObservationIgnored private var generation = 0

    // 1 Hz throughput & latency sampling state (not observed directly).
    @ObservationIgnored private var lastMetricDatagrams = 0
    @ObservationIgnored private var lastMetricErrors = 0
    @ObservationIgnored private var lastSampleInstant: MonotonicInstant?
    @ObservationIgnored private var receivedBytesSinceLastTick = 0
    @ObservationIgnored private var lastCommandRTTMs: Int?
    @ObservationIgnored private var batteryDrainEstimator = BatteryDrainEstimator()
    @ObservationIgnored private var audioMeterDecoder = DJIAudioMeterDecoder.StreamDecoder()
    @ObservationIgnored private var audioPocketV2Scale: DJIAudioMeterDecoder.PocketV2Scale?
    @ObservationIgnored private var audioMeterBallistics = AudioMeterBallisticsFilter()
    @ObservationIgnored private var lastFallbackAudioMeters: AudioMeterLevels?
    @ObservationIgnored private var lastAudioLevelAt: MonotonicInstant?
    @ObservationIgnored private var audioDiagLoggedFrames = 0
    @ObservationIgnored private var lastAudioDiagPayload: [UInt8]?
    @ObservationIgnored private var lastAudioDiagLoggedAt: MonotonicInstant?

    internal static let audioMeterDecayHoldDuration: Duration = .milliseconds(1500)
    internal static let audioMeterStaleTimeout: Duration = .seconds(4)
    internal static let audioDiagInitialBurstLimit = 5
    internal static let audioDiagMaxPerConnection = 20
    internal static let audioDiagChangeThrottleInterval: Duration = .seconds(2)
    internal static let audioDiagMaxHexBytes = 128
    @ObservationIgnored private var lastBatteryFrameAt: MonotonicInstant?
    @ObservationIgnored private var observedNanoDockState: Bool?
    @ObservationIgnored private var lastAggregateStorageAt: MonotonicInstant?
    @ObservationIgnored private var lastSDStorageAt: MonotonicInstant?
    @ObservationIgnored private var lastInternalStorageAt: MonotonicInstant?
    @ObservationIgnored private var lastRecordRemainingTimeAt: MonotonicInstant?
    @ObservationIgnored private var lastObservedAdmissionFingerprint: AdmissionFingerprint?
    @ObservationIgnored private var lastObservedZoomStops: [Double] = []
    @ObservationIgnored private var zoomFeedbackSequence: UInt64 = 0
    @ObservationIgnored private var lastLiveViewEnableAt: MonotonicInstant?
    @ObservationIgnored private var lastLiveViewPresentationAttachedAt: MonotonicInstant?
    @ObservationIgnored private var lastManualLiveViewRefreshAt: MonotonicInstant?
    @ObservationIgnored private var liveViewRecoveryAttempts = 0
    @ObservationIgnored private var loggedFirstLiveAU = false
    @ObservationIgnored private var loggedLatchedParams = false
    @ObservationIgnored private var loggedNoPictureDiagnostic = false
    @ObservationIgnored private var didFirstPictureFormatPoke = false
    @ObservationIgnored private var warmNeedsPrime = false
    @ObservationIgnored private var warmPrimeAttempts = 0
    @ObservationIgnored private var warmHealthyOutputStartedAt: MonotonicInstant?
    @ObservationIgnored private var lastWarmHealthyOutputAt: MonotonicInstant?

    /// Last monotonic instant when fresh storage capacity (`0x02/0x80` or `0x02/0xDC`) arrived.
    public var storageCapacityObservedAt: MonotonicInstant? {
        [lastAggregateStorageAt, lastSDStorageAt, lastInternalStorageAt].compactMap { $0 }.max()
    }
    /// Last monotonic instant when fresh remaining-record-time (`0x02/0x80 @17`) arrived.
    public var recordRemainingTimeObservedAt: MonotonicInstant? { lastRecordRemainingTimeAt }
    internal var currentWarmPrimeAttempts: Int { warmPrimeAttempts }
    internal var currentLiveViewRecoveryAttempts: Int { liveViewRecoveryAttempts }
    @ObservationIgnored private var awaitingSettingKeys: Set<PendingSettingKey> = []
    @ObservationIgnored private var receivedSettingReplies: [PendingSettingKey: PendingSettingReply] = [:]
    @ObservationIgnored private var awaitingMediaReplyKeys: Set<PendingMediaReplyKey> = []
    @ObservationIgnored private var receivedMediaReplies: [PendingMediaReplyKey: Duml.Frame] = [:]
    @ObservationIgnored private var zoomTelemetryRevision: UInt64 = 0
    @ObservationIgnored private var zoomCommandToken: UInt64 = 0
    @ObservationIgnored internal private(set) var readbackRevisions = ControlReadbackRevisions()
    @ObservationIgnored private var hasPendingZoomCapabilityConfirmation = false
    @ObservationIgnored private var pendingPresetConfirmation: PendingPresetConfirmation?
    @ObservationIgnored private var pendingActiveShotPreset: PendingActiveShotPreset?
    @ObservationIgnored private var pendingPocket3TintCheck: PendingPocket3TintCheck?
    @ObservationIgnored private var activeFormatPokeSleepTask: Task<Void, Never>?

    private struct PendingPocket3TintCheck {
        let target: WhiteBalance
        let isTintOnlyChange: Bool
        let deadline: MonotonicInstant
        var observedMismatchedPushes: Int = 0
    }

    internal func armPendingPocket3TintCheck(target: WhiteBalance, isTintOnlyChange: Bool) {
        pendingPocket3TintCheck = PendingPocket3TintCheck(
            target: target,
            isTintOnlyChange: isTintOnlyChange,
            deadline: now() + timing.controlReplyTimeout
        )
    }

    internal func clearPendingPocket3TintCheck() {
        pendingPocket3TintCheck = nil
    }

    private struct PendingPresetConfirmation {
        let name: String
        let format: VideoFormat
        let color: ColorMode
        var sawFormatReadback: Bool
        var sawColorReadback: Bool
    }

    private struct PendingActiveShotPreset {
        let presetID: UUID
        let targetFactor: Double
        let targetLens: OpticalLens?
    }
    /// Async hook invoked before an explicit start-recording command locks `isCommandInFlight`
    /// so wireless clip offload cancels and exits playback mode cleanly before Start Record sends.
    @ObservationIgnored public var onRecordingWillStart: (@MainActor () async -> Void)?
    /// Hook invoked whenever recording state transitions between stopped, recording, and unknown,
    /// or when a camera first connects in `.unknown` state.
    @ObservationIgnored public var onRecordingStateChanged: (@MainActor (RecordingState) -> Void)?
    /// Invoked whenever live recording telemetry reports an elapsed duration so take trackers can
    /// record the high-water mark before any unexpected disconnect or telemetry gap.
    @ObservationIgnored public var onRecordingElapsedObserved: (@MainActor (Int) -> Void)?
    /// Hook invoked when an unexpected link drop tears down the datalink and starts reconnect.
    @ObservationIgnored public var onLinkDropped: (@MainActor () -> Void)?
    /// Hook invoked after an authenticated datalink connects or reconnects.
    @ObservationIgnored public var onLinkConnected: (@MainActor () -> Void)?
    /// Hook invoked when bounded automatic reconnection exhausts all attempts and returns to `.disconnected`.
    @ObservationIgnored public var onReconnectExhausted: (@MainActor () -> Void)?
    /// Hook invoked on `0x00/0x27` DUML media manifest chunks while media browse is active (macOS fallback).
    @ObservationIgnored public var onMediaChunkFrame: (@MainActor (Duml.Frame) -> Void)?
    @ObservationIgnored private var trackingBoxSequence: UInt16 = 1
    @ObservationIgnored private var lastObservedGimbalModeFamily: GimbalModeFamily?
    @ObservationIgnored private var lastTrackingPushAt: Date?
    @ObservationIgnored private var trackingClearedAt: Date?
    @ObservationIgnored private var trackingRequestedBox: TrackingBox?
    @ObservationIgnored private var trackingRequestedAt: Date?
    @ObservationIgnored private var activeTrackingPollDeadlines: [UInt16: MonotonicInstant] = [:]
    @ObservationIgnored internal var gimbalStickMapping = GimbalStickMapping()
    @ObservationIgnored internal var hasActiveGimbalNudge = false
    @ObservationIgnored internal var lastGimbalYawDeg: Double?
    @ObservationIgnored internal var lastGimbalDisplayPitchDeg: Double?
    @ObservationIgnored internal var lastGimbalNativePitchDeg: Double?
    @ObservationIgnored internal var lastGimbalNativePitchWire: GimbalNativePitchWire?
    @ObservationIgnored internal var lastGimbalAttitudeAt: MonotonicInstant?
    @ObservationIgnored private var shotRecallToken: UInt64 = 0

    private struct PendingSettingKey: Hashable {
        let cmdSet: UInt8
        let cmdId: UInt8
        let seq: UInt16
    }

    private struct PendingSettingReply {
        let reply: CameraReply
        let payload: [UInt8]
        let frame: Duml.Frame
    }

    private struct PendingMediaReplyKey: Hashable {
        let cmdSet: UInt8
        let cmdId: UInt8
        let seq: UInt16
    }

    /// Capability-gated DJI camera controls facade for this session.
    public var controls: DJICameraControls {
        DJICameraControls(session: self)
    }

    /// Model-gated DJI control capabilities derived from OpenCine's `CameraCaptureProfile`.
    public var controlCapabilities: DJICameraControlCapabilities {
        DJICameraControlCapabilities.make(for: resolvedModel)
    }

    /// Model-gated Auditorium Stealth capabilities derived strictly from verified DUML wire bindings.
    public var stealthCapability: DJIStealthCapability {
        DJIStealthCapability.make(
            for: resolvedModel,
            verifiedProfileOverride: stealthWireProfileOverride
        )
    }

    /// Model-gated Action 6 (`0x0018`) Voice Control pre-show safety capability (`0x02/0x8E` PID `0x000A`).
    /// Strictly gated to Osmo Action 6 (`0x0018`) only; separate from LED/beep stealth.
    public var voiceControlCapability: DJIVoiceControlCapability {
        DJIVoiceControlCapability.make(for: resolvedModel, modelId: camera.modelId)
    }

    /// Connected station LAN IPv4 host when `linkStatus` is `.connected`, otherwise `nil`.
    public var connectedHost: String? {
        if case .connected(let host) = linkStatus { return host }
        return nil
    }

    /// True when the camera currently reports playback mode (`0x4000_0000` flag in status).
    /// Stored as an observable property so lens/zoom views refresh immediately on playback transitions.
    public private(set) var isInPlaybackMode = false

    /// True after entering playback (or if playback exit failed to confirm) until a fresh
    /// post-exit `0x02/0x80` telemetry frame confirms `inPlayback == false`.
    public private(set) var isPlaybackExitUncertain = false

    /// Monotonic counter incremented on every decoded `0x02/0x80` status frame (`recordingReported`).
    public private(set) var status0280ObservationCount: UInt64 = 0

    @ObservationIgnored private var awaitingPostExitTelemetry = false
    @ObservationIgnored private var playbackExitBaseline0280Count: UInt64?
    @ObservationIgnored private var lastArmedExitBaseline0280Count: UInt64?
    @ObservationIgnored private var lastNonPlayback0280At: MonotonicInstant?
    @ObservationIgnored private var pendingExitPlaybackReplyKey: PendingMediaReplyKey?
    @ObservationIgnored private var pendingPlaybackExitGeneration: UInt64?
    @ObservationIgnored private var pendingPlaybackExitTask: Task<Void, Never>?

    private struct MediaBrowseOwnership: Equatable {
        let generation: UInt64
        let ownerID: UUID
    }

    @ObservationIgnored private var mediaBrowseOwnership: MediaBrowseOwnership?
    @ObservationIgnored private var mediaWireOwnership: MediaBrowseOwnership?
    @ObservationIgnored private var mediaChunkHandlerToken: UUID?
    #if os(iOS)
    @ObservationIgnored private var mediaFrameHandlerToken: UUID?
    #endif

    /// True while a media browse or playback wire hold owns the camera on the active link
    /// generation. Blocks background inspector GETs, tracking polls, preview recovery, and
    /// Pocket 3 format pokes until playback cleanup completes or the link generation changes.
    public var isMediaBrowseHoldingCamera: Bool {
        guard hasOpenDatalink else { return false }
        return mediaBrowseOwnership?.generation == connectionGeneration
            || mediaWireOwnership?.generation == connectionGeneration
    }

    private func syncMediaBrowsingGate() {
        datalink?.setMediaBrowsing(isMediaBrowseHoldingCamera)
    }

    /// Updates generation-bound media browse ownership (active from browse start through playback exit).
    public func setMediaBrowseActive(
        _ active: Bool,
        ownerID: UUID? = nil,
        expectedGeneration: UInt64? = nil
    ) {
        let targetGen = expectedGeneration ?? connectionGeneration
        guard targetGen == connectionGeneration else { return }
        if active {
            mediaBrowseOwnership = MediaBrowseOwnership(
                generation: targetGen,
                ownerID: ownerID ?? UUID()
            )
        } else if let current = mediaBrowseOwnership,
                  current.generation == targetGen,
                  (ownerID == nil || current.ownerID == ownerID)
        {
            mediaBrowseOwnership = nil
        }
        syncMediaBrowsingGate()
    }

    /// Updates generation-bound media wire ownership while playback/manifest queries hold the wire.
    public func setMediaWireHeld(
        _ held: Bool,
        ownerID: UUID? = nil,
        expectedGeneration: UInt64? = nil
    ) {
        let targetGen = expectedGeneration ?? connectionGeneration
        guard targetGen == connectionGeneration else { return }
        if held {
            mediaWireOwnership = MediaBrowseOwnership(
                generation: targetGen,
                ownerID: ownerID ?? UUID()
            )
        } else if let current = mediaWireOwnership,
                  current.generation == targetGen,
                  (ownerID == nil || current.ownerID == ownerID)
        {
            mediaWireOwnership = nil
        }
        syncMediaBrowsingGate()
    }

    /// Result of transmitting a `0x02/0x0C` exit-playback command.
    public struct MediaExitPlaybackResult: Equatable, Sendable {
        public let transmitted: Bool
        public let replyAccepted: Bool
        public let baseline0280: UInt64?
        public let confirmedByTelemetry: Bool
    }

    /// Marks playback entry so Start Recording stays blocked until playback exit is actually
    /// transmitted AND a strictly newer post-exit `0x02/0x80` confirms `inPlayback == false`.
    public func noteMediaPlaybackEntered() {
        isPlaybackExitUncertain = true
        awaitingPostExitTelemetry = false
        playbackExitBaseline0280Count = nil
        lastArmedExitBaseline0280Count = nil
        pendingPlaybackExitGeneration = connectionGeneration
    }

    /// Arms post-exit `0x02/0x80` verification at the current observation count (used for direct
    /// test hooks and timeout fallback after transmission).
    @discardableResult
    public func noteMediaPlaybackExitRequested() -> UInt64 {
        let baseline = status0280ObservationCount
        isPlaybackExitUncertain = true
        awaitingPostExitTelemetry = true
        playbackExitBaseline0280Count = baseline
        lastArmedExitBaseline0280Count = baseline
        pendingPlaybackExitGeneration = nil
        return baseline
    }

    /// True only when a `0x02/0x80` observation strictly newer than `baseline` has confirmed
    /// `inPlayback == false` and cleared playback-exit uncertainty.
    public func hasConfirmedPlaybackExited(since baseline: UInt64) -> Bool {
        status0280ObservationCount > baseline && !isInPlaybackMode && !isPlaybackExitUncertain
    }

    public func setPlaybackExitUncertain(_ uncertain: Bool) {
        isPlaybackExitUncertain = uncertain
        if uncertain {
            awaitingPostExitTelemetry = true
            playbackExitBaseline0280Count = status0280ObservationCount
            lastArmedExitBaseline0280Count = status0280ObservationCount
        } else {
            awaitingPostExitTelemetry = false
            playbackExitBaseline0280Count = nil
            pendingPlaybackExitGeneration = nil
        }
    }

    /// Sends `Commands.exitPlayback(seq: 0)` and fences post-exit `0x02/0x80` verification strictly
    /// after transmission + FIFO reply delivery (preventing queued pre-exit `statusHops` packets
    /// from falsely clearing uncertainty). Permits exit during `runCapabilityTest()` browse drain.
    public func requestMediaExitPlayback(
        timeout: Duration = .milliseconds(900)
    ) async -> MediaExitPlaybackResult {
        let startGen = generation
        guard hasHealthyDatalink,
              telemetry.recording.isConfirmedStopped,
              !isCommandInFlight
        else {
            return MediaExitPlaybackResult(
                transmitted: false,
                replyAccepted: false,
                baseline0280: nil,
                confirmedByTelemetry: false
            )
        }
        let baselineAtSend = status0280ObservationCount
        let sentAt = now()
        let frame = Commands.exitPlayback(seq: 0)
        guard let seq = datalink?.send(frame) else {
            return MediaExitPlaybackResult(
                transmitted: false,
                replyAccepted: false,
                baseline0280: nil,
                confirmedByTelemetry: false
            )
        }
        pendingPlaybackExitGeneration = nil

        let key = PendingMediaReplyKey(cmdSet: frame.cmdSet, cmdId: frame.cmdId, seq: seq)
        awaitingMediaReplyKeys.insert(key)
        pendingExitPlaybackReplyKey = key
        defer {
            awaitingMediaReplyKeys.remove(key)
            receivedMediaReplies.removeValue(forKey: key)
            if pendingExitPlaybackReplyKey == key {
                pendingExitPlaybackReplyKey = nil
            }
        }

        let deadline = sentAt + timeout
        while !Task.isCancelled {
            guard generation == startGen, hasOpenDatalink, telemetry.recording.isConfirmedStopped else {
                return MediaExitPlaybackResult(
                    transmitted: true,
                    replyAccepted: false,
                    baseline0280: lastArmedExitBaseline0280Count,
                    confirmedByTelemetry: false
                )
            }
            if let reply = receivedMediaReplies.removeValue(forKey: key) {
                let accepted = CameraReply.parse(reply.payload).isSuccess
                let baseline = lastArmedExitBaseline0280Count ?? baselineAtSend
                let confirmed = hasConfirmedPlaybackExited(since: baseline)
                return MediaExitPlaybackResult(
                    transmitted: true,
                    replyAccepted: accepted,
                    baseline0280: baseline,
                    confirmedByTelemetry: confirmed
                )
            }
            if now() >= deadline {
                // ACK was lost on UDP: check if a fresh non-playback 0x02/0x80 arrived well after
                // pre-exit statusHops drain, otherwise arm baseline now for the next 0x02/0x80.
                if !isInPlaybackMode,
                   status0280ObservationCount > baselineAtSend,
                   let lastNonPlayback = lastNonPlayback0280At,
                   (lastNonPlayback - sentAt) >= .milliseconds(100)
                {
                    isPlaybackExitUncertain = false
                    awaitingPostExitTelemetry = false
                    playbackExitBaseline0280Count = nil
                    return MediaExitPlaybackResult(
                        transmitted: true,
                        replyAccepted: false,
                        baseline0280: baselineAtSend,
                        confirmedByTelemetry: true
                    )
                }
                if isPlaybackExitUncertain && !awaitingPostExitTelemetry {
                    awaitingPostExitTelemetry = true
                    playbackExitBaseline0280Count = status0280ObservationCount
                    lastArmedExitBaseline0280Count = status0280ObservationCount
                }
                let baseline = lastArmedExitBaseline0280Count ?? status0280ObservationCount
                return MediaExitPlaybackResult(
                    transmitted: true,
                    replyAccepted: false,
                    baseline0280: baseline,
                    confirmedByTelemetry: hasConfirmedPlaybackExited(since: baseline)
                )
            }
            do {
                try await sleep(.milliseconds(10))
            } catch {
                break
            }
        }
        return MediaExitPlaybackResult(
            transmitted: true,
            replyAccepted: false,
            baseline0280: lastArmedExitBaseline0280Count,
            confirmedByTelemetry: false
        )
    }

    private func schedulePendingPlaybackExitRecoveryIfNeeded() {
        guard isPlaybackExitUncertain,
              pendingPlaybackExitGeneration == connectionGeneration,
              !isMediaBrowseHoldingCamera,
              hasHealthyDatalink,
              telemetry.recording.isConfirmedStopped,
              !isCommandInFlight,
              !isTestingCapabilities,
              !isControlCommandInFlight,
              !hasActiveGimbalNudge,
              pendingPlaybackExitTask == nil
        else { return }
        let expectedConnGen = connectionGeneration
        pendingPlaybackExitTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pendingPlaybackExitTask = nil }
            guard self.connectionGeneration == expectedConnGen,
                  self.isPlaybackExitUncertain,
                  !self.isMediaBrowseHoldingCamera
            else { return }
            _ = await self.requestMediaExitPlayback(timeout: .milliseconds(900))
        }
    }

    /// Installs a token-guarded `0x00/0x27` media chunk handler so a retiring browse cannot
    /// clear a newer browse's handler.
    public func installMediaChunkFrameHandler(
        ownerID: UUID,
        _ handler: @escaping @MainActor (Duml.Frame) -> Void
    ) {
        mediaChunkHandlerToken = ownerID
        onMediaChunkFrame = handler
    }

    /// Clears `onMediaChunkFrame` only when `ownerID` still owns the active handler.
    public func clearMediaChunkFrameHandler(ownerID: UUID) {
        guard mediaChunkHandlerToken == ownerID else { return }
        mediaChunkHandlerToken = nil
        onMediaChunkFrame = nil
    }

    /// Whether this body only exposes a single microSD mount (`storage=0`, e.g., Osmo Pocket 3).
    public var isSingleSDStorage: Bool {
        let policy = DJIMediaSourcePolicy(
            model: resolvedModel,
            inPlayback: controlPort.rawStatus.inPlayback,
            internalTotalMB: controlPort.rawStatus.internalTotalMb
        )
        return policy.singleSDStorage ?? resolvedModel.isPocket3
    }

    /// Sends a DUML media query frame (`0x00/0x26` / `0x02/0x0C`) ONLY while the camera is
    /// connected, healthy, idle, and confirmed stopped. Never transmits while recording or unknown.
    @discardableResult
    public func sendMediaQueryFrame(_ frame: Duml.Frame) -> UInt16? {
        guard hasHealthyDatalink,
              telemetry.recording.isConfirmedStopped,
              !isCommandInFlight,
              !isControlCommandInFlight,
              !hasActiveGimbalNudge,
              !isTestingCapabilities
        else { return nil }
        return datalink?.send(frame)
    }

    /// Sends a playback mode frame (`0x02/0x0C`) and awaits its DUML command reply.
    /// Strictly blocked whenever the camera is recording, unknown, or running an active control/nudge.
    public func requestMediaPlaybackFrame(
        _ frame: Duml.Frame,
        timeout: Duration = .milliseconds(900)
    ) async throws -> Duml.Frame {
        let startGen = generation
        guard hasHealthyDatalink,
              telemetry.recording.isConfirmedStopped,
              !isCommandInFlight,
              !isControlCommandInFlight,
              !hasActiveGimbalNudge,
              !isTestingCapabilities,
              let seq = datalink?.send(frame)
        else {
            throw MediaServiceError.unavailable
        }
        let key = PendingMediaReplyKey(cmdSet: frame.cmdSet, cmdId: frame.cmdId, seq: seq)
        awaitingMediaReplyKeys.insert(key)
        defer {
            awaitingMediaReplyKeys.remove(key)
            receivedMediaReplies.removeValue(forKey: key)
        }
        let deadline = now() + timeout
        while !Task.isCancelled {
            guard generation == startGen, hasOpenDatalink, telemetry.recording.isConfirmedStopped else {
                throw MediaServiceError.retired
            }
            if let reply = receivedMediaReplies.removeValue(forKey: key) {
                return reply
            }
            if now() >= deadline {
                throw MediaServiceError.unavailable
            }
            try await sleep(.milliseconds(10))
        }
        throw CancellationError()
    }

    /// True whenever any recording, start-preparation, control, zoom, shot-recall, setting,
    /// media-playback, or capability-test operation is currently in flight on this session.
    public var hasAnyCommandInFlight: Bool {
        isCommandInFlight
            || isPreparingStartCommand
            || activeRecordAttempt != nil
            || isControlCommandInFlight
            || isZoomCommandInFlight
            || pendingShotPresetID != nil
            || !awaitingSettingKeys.isEmpty
            || !awaitingMediaReplyKeys.isEmpty
            || isTestingCapabilities
    }

    private var hasFreshRecordingTelemetry: Bool {
        guard let lastRec = lastRecordingStatusAt else { return false }
        return (now() - lastRec) < timing.staleLinkTimeout
    }

    /// Unified safety gate for camera-side live-view commands (`0x09/0xA8`, warm prime, or stall
    /// recovery). Pass `allowDuringMediaBrowseHold: true` only for `restoreLiveViewAfterMediaBrowse()`,
    /// which runs inside media-browse exit cleanup while browse ownership is still draining.
    private func canSendLiveViewCommand(allowDuringMediaBrowseHold: Bool = false) -> Bool {
        telemetry.recording.isConfirmedStopped
            && recordingTransitionState == .idle
            && hasFreshRecordingTelemetry
            && !isInPlaybackMode
            && !isPlaybackExitUncertain
            && (allowDuringMediaBrowseHold || !isMediaBrowseHoldingCamera)
            && !hasAnyCommandInFlight
    }

    /// Evaluates whether this session has fresh, confirmed-stopped recording evidence and zero
    /// in-flight commands/tests, making it safe to disconnect and run BLE AP restoration.
    public func accessPointRestoreBlockReason() -> String? {
        if hasAnyCommandInFlight || isFormatPokeInFlight || isMediaBrowseHoldingCamera {
            return "Wait for the current command on \(camera.nickname) to finish before restoring its Wi-Fi AP."
        }
        if telemetry.recording.isConfirmedRecording {
            return "Stop \(camera.nickname) before restoring its Wi-Fi AP."
        }
        guard linkStatus.isConnected,
              recordingTransitionState == .idle,
              telemetry.recording.isConfirmedStopped,
              hasFreshRecordingTelemetry
        else {
            return "\(camera.nickname) recording state is unknown; wait for confirmed stopped telemetry before restoring its Wi-Fi AP."
        }
        return nil
    }

    /// True when the operator can safely tap "Refresh Preview" to re-prime a stalled live preview
    /// without interrupting recording, playback, or any in-flight command/format-poke.
    public var canRefreshLivePreview: Bool {
        hasHealthyDatalink
            && isLivePreviewRequested
            && liveVideo.policy.canPresentVideo
            && canSendLiveViewCommand()
            && !isFormatPokeInFlight
            && !hasUnresolvedFormatPoke
    }

    /// Operator-initiated live preview refresh while confirmed stopped.
    /// Never transmits any camera command while recording, unknown, transitioning, in playback,
    /// thermally paused, or while any command/format-poke is in flight, and never drops the Wi-Fi
    /// control link. Resets recovery counters, resets warm decode state, and immediately triggers
    /// a fresh `09/A8` (or model-appropriate stall recovery) re-prime.
    @discardableResult
    public func refreshLivePreviewIfSafe() -> Bool {
        guard canRefreshLivePreview,
              let handle = datalink,
              !handle.isClosed
        else {
            log("livePreview manual refresh suppressed (rec=\(telemetry.recording) connected=\(hasHealthyDatalink) inFlight=\(hasAnyCommandInFlight))")
            return false
        }
        let currentNow = now()
        if let lastManual = lastManualLiveViewRefreshAt, (currentNow - lastManual) < .seconds(2) {
            return false
        }
        lastManualLiveViewRefreshAt = currentNow
        liveViewRecoveryAttempts = 1
        didFirstPictureFormatPoke = false
        warmNeedsPrime = false
        warmHealthyOutputStartedAt = nil
        lastWarmHealthyOutputAt = nil
        lastLiveViewEnableAt = currentNow
        lastLiveViewPresentationAttachedAt = nil
        liveVideo.prepareForStallRecovery(resetToWaitingAt: currentNow)
        if usesContinuousWarmPreview {
            handle.startLiveView(model: resolvedModel)
            log("livePreview manual refresh sent receiver=0x41 (warmVT reset)")
        } else {
            isCameraLiveStreamEnabled = true
            handle.recoverStalledLiveView(model: resolvedModel)
            log("livePreview manual refresh sent receiver=0x\(String(resolvedModel.liveViewEnableReceiver, radix: 16))")
        }
        return true
    }

    /// Re-enables live preview after exiting playback mode if live preview was requested,
    /// thermally permitted to decode/present, and the camera is still connected and confirmed stopped.
    @discardableResult
    public func restoreLiveViewAfterMediaBrowse() -> Bool {
        guard isLivePreviewRequested,
              liveVideo.policy.canPresentVideo,
              let handle = datalink,
              !handle.isClosed,
              canSendLiveViewCommand(allowDuringMediaBrowseHold: true)
        else { return false }
        let currentNow = now()
        // If the first post-playback `0x02/0x80` idle frame just enabled the stream moments ago,
        // reuse that activation instead of sending an immediate duplicate `09/A8`, while keeping
        // bounded media-return retries available once >= 2 s have elapsed without a picture.
        if !usesContinuousWarmPreview,
           isCameraLiveStreamEnabled,
           let lastEnable = lastLiveViewEnableAt,
           (currentNow - lastEnable) < .seconds(2)
        {
            return true
        }
        liveVideo.noteDiscontinuity()
        isCameraLiveStreamEnabled = true
        lastLiveViewEnableAt = currentNow
        lastLiveViewPresentationAttachedAt = currentNow
        handle.startLiveView(model: resolvedModel)
        return true
    }

    #if os(iOS)
    /// Underlying OpenCine `DjiAppleMediaIngressSlot` bound to the active datalink receive queue.
    public var mediaIngressSlot: DjiAppleMediaIngressSlot? {
        datalink?.mediaIngressSlot
    }

    /// Installs or clears the queue-admitted `0x00/0x27` media frame handler on the active datalink.
    public func setMediaFrameHandler(_ handler: (@MainActor (Duml.Frame, DjiAppleMediaIngress?) -> Void)?) {
        mediaFrameHandlerToken = handler == nil ? nil : UUID()
        datalink?.setMediaFrameHandler(handler)
    }

    /// Installs a token-guarded `0x00/0x27` media frame handler on the active datalink so an
    /// older retiring browse cannot clear a newer browse's handler.
    public func installMediaFrameHandler(
        ownerID: UUID,
        _ handler: @escaping @MainActor (Duml.Frame, DjiAppleMediaIngress?) -> Void
    ) {
        mediaFrameHandlerToken = ownerID
        datalink?.setMediaFrameHandler(handler)
    }

    /// Clears the datalink media frame handler only when `ownerID` still matches the active installer.
    public func clearMediaFrameHandler(ownerID: UUID) {
        guard mediaFrameHandlerToken == ownerID else { return }
        mediaFrameHandlerToken = nil
        datalink?.setMediaFrameHandler(nil)
    }
    #endif

    /// Capability-derived physical optical lens profile (cached per resolved model unless overridden).
    public var opticalLensProfile: OpticalLensProfile {
        cachedOpticalLensProfile
    }

    /// Unified, brand-neutral hardware capability profile layering catalog defaults, OpenCine DJI
    /// driver capability profiles, and live runtime capture/firmware probes.
    /// Cached by capture/firmware/recording-phase key and never observes 1 Hz `elapsedSeconds`,
    /// `timecode`, or `audioLevels` so A12 tile rendering stays isolated.
    public var featureProfile: CameraFeatureProfile {
        _ = zoomStopsRevision
        let roster = presentation.rosterStatus
        let invFW = lastSeenInventoryFirmwareProvider?()
        let playback = isInPlaybackMode || isPlaybackExitUncertain || isMediaBrowseHoldingCamera
        let key = FeatureProfileCacheKey(
            camera: camera,
            model: cachedResolvedModel,
            telemetryFirmware: roster.firmware,
            inventoryFirmware: invFW,
            captureContext: opticalCaptureContext,
            recordingPhase: roster.recordingPhase,
            linkStatus: roster.linkStatus,
            isInPlayback: playback,
            reportedZoomFactor: reportedZoomFactor,
            lastAcceptedZoomRequest: lastAcceptedZoomRequest
        )
        if key == cachedFeatureProfileKey, let cached = cachedFeatureProfile {
            return cached
        }
        let resolved = CameraFeatureProfile.resolve(
            camera: camera,
            driver: .dji(
                model: cachedResolvedModel,
                modelId: camera.modelId,
                captureProfile: cachedResolvedModel.captureProfile,
                controlCapabilities: controlCapabilities,
                stealthCapability: stealthCapability,
                voiceControlCapability: voiceControlCapability,
                shotRecallCapability: shotRecallCapability,
                opticalLensProfileOverride: opticalLensProfileOverride
            ),
            probe: CameraFeatureRuntimeProbe(
                telemetryFirmware: roster.firmware,
                lastSeenInventoryFirmware: invFW,
                captureContext: opticalCaptureContext,
                recordingState: roster.recordingPhase.representativeRecordingState,
                linkStatus: roster.linkStatus,
                isInPlaybackMode: playback,
                reportedZoomFactor: reportedZoomFactor,
                lastAcceptedZoomRequest: lastAcceptedZoomRequest
            )
        )
        cachedFeatureProfileKey = key
        cachedFeatureProfile = resolved
        return resolved
    }

    private func refreshCachedModelAndProfiles() {
        let nextModel = CameraModel.resolve(
            modelId: camera.modelId,
            name: camera.bleAdvertisedName ?? camera.modelName
        )
        cachedResolvedModel = nextModel
        cachedCaptureProfile = nextModel.captureProfile ?? DJICaptureCapabilityProfile.make(for: nextModel)
        cachedOpticalLensProfile = opticalLensProfileOverride ?? OpticalLensProfile.from(djiModel: nextModel)
        cachedZoomStopsKey = nil
        cachedFeatureProfileKey = nil
        cachedFeatureProfile = nil
    }

    private func invalidateFeatureProfileCache() {
        cachedFeatureProfileKey = nil
        cachedFeatureProfile = nil
    }

    private func makeCurrentRosterStatus(from normalizedTelemetry: CameraTelemetry? = nil) -> CameraRosterStatus {
        let t = normalizedTelemetry ?? structuralTelemetry
        return CameraRosterStatus(
            linkStatus: linkStatus,
            recordingPhase: CameraRecordingPhase(recordingState: t.recording),
            frameRate: t.frameRate,
            videoResolutionLabel: t.videoResolutionLabel,
            colorModeLabel: t.colorModeLabel,
            firmware: t.firmware,
            isDocked: t.isDocked,
            isCommandInFlight: isCommandInFlight,
            isStopBlockedByCommandInFlight: isRecordingCommandInFlight,
            isTestingCapabilities: isTestingCapabilities,
            hasUnresolvedFormatPoke: unresolvedFormatPoke != nil,
            isFormatPokeInFlight: isFormatPokeInFlight,
            admissionRevision: admissionRevision,
            isHardwareVerified: camera.isHardwareVerified,
            allowMixedFrameRateOverride: camera.allowMixedFrameRateOverride,
            nickname: camera.nickname,
            role: camera.role,
            modelName: camera.modelName,
            lastKnownHost: camera.lastKnownHost,
            lastKnownPort: camera.lastKnownPort,
            hasTimecode: timecode != nil,
            hasAudioLevels: audioLevels != nil
        )
    }

    private func syncPresentationRosterStatus() {
        presentation.updateRosterStatus(makeCurrentRosterStatus())
    }

    /// Model-aware usable mechanical gimbal pan range (`-62°…+218°` on Pocket 4 Pro;
    /// `-48°…+225°` on Pocket 3 / default).
    public var gimbalPanRange: ClosedRange<Double> {
        DJIGimbalPanPolicy.usablePanRange(for: resolvedModel)
    }

    /// Hardware-derived Shot Recall capability profile for this DJI camera body.
    public var shotRecallCapability: ShotRecallCapability {
        ShotRecallCapability.make(
            forDJIModel: resolvedModel,
            opticalLensProfile: opticalLensProfileOverride ?? opticalLensProfile,
            supportedZoomStops: nil
        )
    }

    /// True when fresh `0x04/0x05` gimbal attitude telemetry has been received within the model's
    /// feedback window (`300 ms` on DJI Pocket bodies).
    public var hasLiveGimbalAttitude: Bool {
        guard linkStatus.isConnected,
              lastGimbalYawDeg != nil,
              lastGimbalDisplayPitchDeg != nil,
              lastGimbalNativePitchDeg != nil,
              lastGimbalNativePitchWire != nil,
              let attitudeAt = lastGimbalAttitudeAt
        else { return false }
        let maxFeedbackAge = resolvedModel.motion?.feedbackMaxAge ?? .milliseconds(300)
        return (now() - attitudeAt) <= maxFeedbackAge
    }

    /// On-demand unwrapped live gimbal yaw in degrees read directly from `@ObservationIgnored`
    /// `0x04/0x05` telemetry (zero 50 Hz SwiftUI invalidation on A12). Returns `nil` when offline
    /// or before attitude telemetry arrives.
    public var liveGimbalYawDeg: Double? {
        guard linkStatus.isConnected, let rawYaw = lastGimbalYawDeg else { return nil }
        let unwrapped = ShotRecallGimbalFraming.unwrapLiveYaw(rawYaw, for: resolvedModel)
        return unwrapped.isFinite ? unwrapped : nil
    }

    /// On-demand live gimbal display pitch in degrees (`+` up, `-` down) read directly from
    /// `@ObservationIgnored` telemetry (zero SwiftUI invalidation).
    public var liveGimbalDisplayPitchDeg: Double? {
        guard linkStatus.isConnected, let pitch = lastGimbalDisplayPitchDeg, pitch.isFinite else { return nil }
        return pitch
    }

    /// Slews the gimbal to a bounded display `(yawDeg, pitchDeg)` target (`0x04/0x14` timed move),
    /// resolving native pitch dynamically from the live camera pose and enforcing model-aware
    /// mechanical reach and `< 180°` cross-stop pan safety. Never interrupts recording.
    @discardableResult
    public func moveGimbalToDisplayTarget(
        yawDeg: Double,
        pitchDeg: Double,
        durationSeconds: TimeInterval = 0.5
    ) async -> DJICameraControlOutcome {
        guard controlCapabilities.supportsGimbal else {
            return .blockedUnsupported("\(camera.nickname) does not have a motorized gimbal.")
        }
        guard yawDeg.isFinite, pitchDeg.isFinite, durationSeconds.isFinite else {
            return .invalidParameter("Gimbal target angle and duration must be finite.")
        }
        guard let liveNative = lastGimbalNativePitchDeg,
              let liveDisplayPitch = lastGimbalDisplayPitchDeg
        else {
            return .invalidParameter("Gimbal attitude not ready yet; wait for camera pose telemetry.")
        }
        let clampedPitch = GimbalReach.clampTilt(pitchDeg)
        var targetNativeInput = liveNative - (clampedPitch - liveDisplayPitch)
        while targetNativeInput > 180.0 { targetNativeInput -= 360.0 }
        while targetNativeInput < -180.0 { targetNativeInput += 360.0 }
        return await controls.moveGimbalTimed(
            yawDeg: yawDeg,
            nativePitchDeg: targetNativeInput,
            durationSeconds: durationSeconds
        )
    }

    /// Current live gimbal pan/tilt framing snapshot read on demand from fresh `@ObservationIgnored`
    /// `0x04/0x05` telemetry (zero 50 Hz SwiftUI invalidation on A12). Returns `nil` when attitude
    /// is missing or stale so callers never invent fabricated coordinates.
    public var currentGimbalFramingSnapshot: ShotRecallGimbalFraming? {
        guard shotRecallCapability.supportsGimbalFraming,
              hasLiveGimbalAttitude,
              let rawYaw = lastGimbalYawDeg,
              let displayPitch = lastGimbalDisplayPitchDeg
        else { return nil }
        let liveYaw = ShotRecallGimbalFraming.unwrapLiveYaw(rawYaw, for: resolvedModel)
        let panRange = DJIGimbalPanPolicy.usablePanRange(for: resolvedModel)
        guard panRange.contains(liveYaw),
              (ShotRecallGimbalFraming.tiltMinDeg...ShotRecallGimbalFraming.tiltMaxDeg).contains(displayPitch)
        else { return nil }
        return ShotRecallGimbalFraming(
            yawDeg: liveYaw,
            pitchDeg: displayPitch,
            nativePitchDeg: lastGimbalNativePitchDeg,
            useRecenterCommand: false
        )
    }

    /// Captures the camera's live gimbal framing, optical lens, and zoom factor as a new
    /// `ShotRecallPreset` draft. Returns `nil` if fresh required telemetry is unavailable so
    /// Save Current never invents a centered 1x position that does not match the camera.
    public func captureCurrentShotPreset(
        name: String,
        transitionDurationSeconds: Double = ShotRecallPreset.defaultTransitionDurationSeconds
    ) -> ShotRecallPreset? {
        guard linkStatus.isConnected else { return nil }
        let cap = shotRecallCapability
        guard cap.isSupported else { return nil }

        let framing: ShotRecallGimbalFraming?
        if cap.supportsGimbalFraming {
            guard let liveFraming = currentGimbalFramingSnapshot else { return nil }
            framing = liveFraming
        } else {
            framing = nil
        }

        let lensID: String? = (cap.supportsOpticalLens && hasReportedZoomFactor)
            ? activeOpticalLens?.id
            : nil
        let zoom: Double? = (cap.supportsDigitalZoom && hasReportedZoomFactor)
            ? currentZoomFactor
            : nil

        let draft = ShotRecallPreset(
            name: name,
            gimbalFraming: framing,
            opticalLensID: lensID,
            zoomFactor: zoom,
            transitionDurationSeconds: transitionDurationSeconds
        )
        return draft.hasActionableTarget ? draft : nil
    }

    /// Clears `activeShotPresetID` when a manual gimbal/lens adjustment or preset deletion
    /// invalidates the active highlight.
    public func clearActiveShotPresetIfMatches(_ presetID: UUID? = nil) {
        if let presetID {
            if activeShotPresetID == presetID {
                activeShotPresetID = nil
            }
            if pendingActiveShotPreset?.presetID == presetID {
                pendingActiveShotPreset = nil
            }
        } else {
            if activeShotPresetID != nil {
                activeShotPresetID = nil
            }
            pendingActiveShotPreset = nil
        }
    }

    /// Recalls a saved `ShotRecallPreset` serially through the session's live-safe control gate.
    ///
    /// Hard safety guarantees:
    /// - Strictly capability-gated per camera model (never sends gimbal frames to non-gimbal bodies).
    /// - Never collides with in-flight recording commands (`isCommandInFlight`) and never blocks or
    ///   triggers `stopRecording`.
    /// - Permits live-safe gimbal + optical lens/zoom recall while recording on DJI Pocket bodies,
    ///   while honoring `OpticalLensProfile.zoomWriteBlockReason` (e.g. D-Log2) and mode/resolution
    ///   zoom ceilings.
    /// - Verifies camera DUML ACKs (`0x00`) for recenter and optical lens/zoom stages and returns a
    ///   structured `ShotRecallResult`.
    @discardableResult
    public func recallShotPreset(_ preset: ShotRecallPreset) async -> ShotRecallResult {
        let normalized = preset.normalized()
        let startGen = generation
        let startedAt = now()
        let cap = shotRecallCapability

        func finish(
            outcome: ShotRecallOutcome,
            gimbalStage: ShotRecallStageStatus,
            lensOrZoomStage: ShotRecallStageStatus,
            summary: String,
            logStage: String,
            recordErrors: Bool = true
        ) -> ShotRecallResult {
            let result = ShotRecallResult(
                presetID: normalized.id,
                presetName: normalized.name,
                outcome: outcome,
                gimbalStage: gimbalStage,
                lensOrZoomStage: lensOrZoomStage,
                summaryMessage: summary
            )
            if generation == startGen {
                lastShotRecallResult = result
                let awaitingLensReadback: Bool = {
                    if case .acceptedAwaitingReadback = lensOrZoomStage { return true }
                    return false
                }()
                if outcome.isSuccess {
                    if awaitingLensReadback {
                        // Do NOT highlight `activeShotPresetID` until fresh zoom/lens telemetry confirms.
                        activeShotPresetID = nil
                    } else {
                        pendingActiveShotPreset = nil
                        activeShotPresetID = normalized.id
                    }
                    lastError = nil
                    controlError = nil
                } else if recordErrors {
                    pendingActiveShotPreset = nil
                    activeShotPresetID = nil
                    if let msg = outcome.errorMessage {
                        lastError = msg
                        controlError = msg
                    }
                }
                appendLog(
                    command: "recallShotPreset",
                    stage: logStage,
                    startedAt: startedAt,
                    detail: "\(normalized.name): \(summary)"
                )
            }
            return result
        }

        guard cap.isSupported else {
            return finish(
                outcome: .blockedUnsupported(cap.summaryReason),
                gimbalStage: .skipped(reason: "Unsupported"),
                lensOrZoomStage: .skipped(reason: "Unsupported"),
                summary: cap.summaryReason,
                logStage: "unsupported"
            )
        }

        let wantsGimbal = normalized.gimbalFraming != nil && cap.supportsGimbalFraming
        let unsupportedGimbalOnly = normalized.gimbalFraming != nil && !cap.supportsGimbalFraming
        let wantsLensOrZoom = (normalized.opticalLensID != nil && cap.supportsOpticalLens)
            || (normalized.zoomFactor != nil && cap.supportsDigitalZoom)

        if !wantsGimbal && !wantsLensOrZoom {
            let reason = unsupportedGimbalOnly
                ? "\(camera.nickname) does not have a motorized gimbal."
                : "\(camera.nickname) has no supported shot target in \(normalized.name)."
            return finish(
                outcome: .blockedUnsupported(reason),
                gimbalStage: .skipped(reason: reason),
                lensOrZoomStage: .skipped(reason: "None requested"),
                summary: reason,
                logStage: "unsupported"
            )
        }

        guard linkStatus.isConnected, hasHealthyDatalink else {
            let reason = "\(camera.nickname) is not connected."
            return finish(
                outcome: .blockedDisconnected(reason),
                gimbalStage: .skipped(reason: "Disconnected"),
                lensOrZoomStage: .skipped(reason: "Disconnected"),
                summary: reason,
                logStage: "notSent"
            )
        }

        guard !isInPlaybackMode, !isPlaybackExitUncertain, !isMediaBrowseHoldingCamera else {
            let reason = "\(camera.nickname) cannot recall shots while in playback mode."
            return finish(
                outcome: .blockedInPlayback(reason),
                gimbalStage: .skipped(reason: "In playback"),
                lensOrZoomStage: .skipped(reason: "In playback"),
                summary: reason,
                logStage: "rejected"
            )
        }

        guard !isCommandInFlight,
              !isTestingCapabilities,
              !isControlCommandInFlight,
              !isZoomCommandInFlight,
              pendingShotPresetID == nil
        else {
            let reason = "\(camera.nickname) is busy with another command."
            return finish(
                outcome: .blockedBusy(reason),
                gimbalStage: .skipped(reason: "Busy"),
                lensOrZoomStage: .skipped(reason: "Busy"),
                summary: reason,
                logStage: "busy"
            )
        }

        // Pre-flight stage planning before transmitting any wire frames.
        enum GimbalPlan {
            case none(reason: String)
            case recenter
            case timedMove(frame: Duml.Frame, detail: String)
        }

        let gimbalPlan: GimbalPlan
        if wantsGimbal, let framing = normalized.gimbalFraming {
            if framing.useRecenterCommand {
                gimbalPlan = .recenter
            } else {
                // OpenCine `HeadTrackStop.drivenModes` / OpenPocketCine#638: absolute `0x04/0x14`
                // targets can jump 73–124° in FPV and are unverified in Direction Lock.
                for activeGimbalMode in [controlState.gimbalMode, requestedControlState.gimbalMode].compactMap({ $0 }) {
                    if activeGimbalMode != .follow && activeGimbalMode != .tiltLocked {
                        let reason = "Timed gimbal recall is unavailable in \(activeGimbalMode.label) mode; switch to Follow or Tilt Locked."
                        return finish(
                            outcome: .failed(reason),
                            gimbalStage: .failed(reason: reason),
                            lensOrZoomStage: .skipped(reason: "Aborted before lens/zoom"),
                            summary: reason,
                            logStage: "unsafeMode"
                        )
                    }
                }

                guard let wire = lastGimbalNativePitchWire,
                      let liveNative = lastGimbalNativePitchDeg,
                      let rawLiveYaw = lastGimbalYawDeg,
                      let liveDisplayPitch = lastGimbalDisplayPitchDeg,
                      let attitudeAt = lastGimbalAttitudeAt
                else {
                    let reason = "Gimbal attitude not ready yet; wait for camera pose telemetry."
                    return finish(
                        outcome: .failed(reason),
                        gimbalStage: .failed(reason: reason),
                        lensOrZoomStage: .skipped(reason: "Aborted before lens/zoom"),
                        summary: reason,
                        logStage: "invalidPose"
                    )
                }
                let maxFeedbackAge = resolvedModel.motion?.feedbackMaxAge ?? .milliseconds(300)
                guard (now() - attitudeAt) <= maxFeedbackAge else {
                    let reason = "Gimbal attitude is stale; wait for fresh camera pose telemetry."
                    return finish(
                        outcome: .failed(reason),
                        gimbalStage: .failed(reason: reason),
                        lensOrZoomStage: .skipped(reason: "Aborted before lens/zoom"),
                        summary: reason,
                        logStage: "stalePose"
                    )
                }

                // Preserve unclamped measured yaw so out-of-range live poses fail closed against
                // the model's exact usable mechanical pan bounds (`-62°…+218°` on Pocket 4 Pro).
                let panRange = DJIGimbalPanPolicy.usablePanRange(for: resolvedModel)
                let liveYawUnwrapped = ShotRecallGimbalFraming.unwrapLiveYaw(rawLiveYaw, for: resolvedModel)
                guard ShotRecallGimbalFraming.canSafelyMove(
                    fromLiveYaw: liveYawUnwrapped,
                    livePitchDeg: liveDisplayPitch,
                    to: framing,
                    for: resolvedModel
                ) else {
                    let liveOutOfReach = !panRange.contains(liveYawUnwrapped)
                        || !(ShotRecallGimbalFraming.tiltMinDeg...ShotRecallGimbalFraming.tiltMaxDeg).contains(liveDisplayPitch)
                    let targetOutOfReach = !panRange.contains(framing.yawDeg)
                        || !(ShotRecallGimbalFraming.tiltMinDeg...ShotRecallGimbalFraming.tiltMaxDeg).contains(framing.pitchDeg)
                    let reason: String
                    if liveOutOfReach {
                        reason = "Gimbal is currently outside safe pan/tilt reach; recenter before recalling \(normalized.name)."
                    } else if targetOutOfReach {
                        reason = "Shot \(normalized.name) pan/tilt target is outside \(resolvedModel.name)'s usable reach (\(Int(panRange.lowerBound))°…+\(Int(panRange.upperBound))°)."
                    } else {
                        let panDelta = Int(abs(framing.yawDeg - liveYawUnwrapped).rounded())
                        reason = "Shot \(normalized.name) requires a \(panDelta)° pan across the gimbal stop; recenter or pan closer before recalling."
                    }
                    return finish(
                        outcome: .failed(reason),
                        gimbalStage: .failed(reason: reason),
                        lensOrZoomStage: .skipped(reason: "Aborted before lens/zoom"),
                        summary: reason,
                        logStage: "unsafeArc"
                    )
                }

                // Always recalculate target native pitch from the live camera pose (OpenCine
                // `GimbalMoveEngine.planFromLive`) so handle tilt changes after saving never shift framing.
                var targetNativeInput = liveNative - (framing.pitchDeg - liveDisplayPitch)
                while targetNativeInput > 180 { targetNativeInput -= 360 }
                while targetNativeInput < -180 { targetNativeInput += 360 }

                guard let continuousPitch = wire.target(targetNativeInput, around: liveNative),
                      let resolvedPitch = wire.wireDeg(continuousPitch, live: liveNative)
                else {
                    let reason = "Gimbal pitch target is outside safe reach from current attitude."
                    return finish(
                        outcome: .failed(reason),
                        gimbalStage: .failed(reason: reason),
                        lensOrZoomStage: .skipped(reason: "Aborted before lens/zoom"),
                        summary: reason,
                        logStage: "outOfReach"
                    )
                }

                let clampedYaw = DJIGimbalPanPolicy.clampPan(framing.yawDeg, for: resolvedModel)
                let duration = ShotRecallPreset.sanitizeTransitionDuration(normalized.transitionDurationSeconds)
                guard let frame = DJIGimbalPanPolicy.makeTimedTargetFrame(
                    yawDeg: clampedYaw,
                    nativePitchDeg: resolvedPitch,
                    duration: duration,
                    for: resolvedModel,
                    nativePitch: wire
                ) else {
                    let reason = "Gimbal target angle or transition duration is out of range."
                    return finish(
                        outcome: .failed(reason),
                        gimbalStage: .failed(reason: reason),
                        lensOrZoomStage: .skipped(reason: "Aborted before lens/zoom"),
                        summary: reason,
                        logStage: "invalidParameter"
                    )
                }
                let detail = String(
                    format: "Pan %.1f° · Tilt %.1f° (%.1fs)",
                    locale: Locale(identifier: "en_US_POSIX"),
                    clampedYaw,
                    framing.pitchDeg,
                    duration
                )
                gimbalPlan = .timedMove(frame: frame, detail: detail)
            }
        } else if unsupportedGimbalOnly {
            gimbalPlan = .none(reason: "Camera has no motorized gimbal")
        } else {
            gimbalPlan = .none(reason: "Not configured in preset")
        }

        enum LensZoomPlan {
            case none(reason: String)
            case blocked(reason: String)
            case setZoom(factor: Double, lens: OpticalLens?)
        }

        func evaluateLensZoomPlan() -> LensZoomPlan {
            guard wantsLensOrZoom else {
                return .none(reason: "Not configured in preset")
            }
            let profile = opticalLensProfile
            let context = opticalCaptureContext
            let featureZoom = featureProfile.lensAndZoom
            if let blockReason = profile.zoomWriteBlockReason(in: context) {
                return .blocked(reason: blockReason)
            }
            func firmwareCeilingBlockReason(for factor: Double) -> String? {
                if let matched = featureZoom.matchingStop(forZoomFactor: factor), !matched.isAvailable {
                    return matched.unavailableReason ?? "\(matched.displayLabel) is unavailable on current firmware."
                }
                if let maxLegal = featureZoom.legalZoomFactors.max(), factor > maxLegal + 1e-6 {
                    if let fwBlocked = featureZoom.stops.first(where: {
                        !$0.isAvailable && $0.firmwareRequirement != nil && factor >= $0.zoomFactor - OpticalLensProfile.zoomMatchTolerance
                    }), let reason = fwBlocked.unavailableReason {
                        return reason
                    }
                    return "\(camera.nickname) caps zoom at \(OpticalLens.formatZoomLabel(maxLegal)) on current firmware."
                }
                return nil
            }
            if let requestedLensID = normalized.opticalLensID, cap.supportsOpticalLens {
                guard let matchedLens = profile.lenses.first(where: { $0.id == requestedLensID }) else {
                    return .blocked(reason: "\(camera.nickname) does not have optical lens \(requestedLensID).")
                }
                if case .unavailable(let reason) = profile.availability(of: matchedLens, in: context) {
                    return .blocked(reason: reason)
                }
                if let requestedZoom = normalized.zoomFactor, cap.supportsDigitalZoom {
                    let targetFactor = max(matchedLens.zoomFactor, requestedZoom)
                    if let reason = profile.zoomFactorBlockReason(
                        targetFactor,
                        in: context,
                        cameraName: camera.nickname
                    ) {
                        return .blocked(reason: reason)
                    }
                    if let fwReason = firmwareCeilingBlockReason(for: targetFactor) {
                        return .blocked(reason: fwReason)
                    }
                    let effectiveLens = profile.activeLens(forZoomFactor: targetFactor) ?? matchedLens
                    return .setZoom(factor: targetFactor, lens: effectiveLens)
                }
                if let reason = profile.zoomFactorBlockReason(
                    matchedLens.zoomFactor,
                    in: context,
                    cameraName: camera.nickname
                ) {
                    return .blocked(reason: reason)
                }
                if let fwReason = firmwareCeilingBlockReason(for: matchedLens.zoomFactor) {
                    return .blocked(reason: fwReason)
                }
                return .setZoom(factor: matchedLens.zoomFactor, lens: matchedLens)
            }
            if let requestedZoom = normalized.zoomFactor, cap.supportsDigitalZoom {
                if let reason = profile.zoomFactorBlockReason(
                    requestedZoom,
                    in: context,
                    cameraName: camera.nickname
                ) {
                    return .blocked(reason: reason)
                }
                if let fwReason = firmwareCeilingBlockReason(for: requestedZoom) {
                    return .blocked(reason: fwReason)
                }
                let effectiveLens = profile.isMultiLens ? profile.activeLens(forZoomFactor: requestedZoom) : nil
                return .setZoom(factor: requestedZoom, lens: effectiveLens)
            }
            return .none(reason: "Not configured in preset")
        }

        let initialLensZoomPlan = evaluateLensZoomPlan()

        // If this is a lens/zoom-only preset and preflight blocked it, fail cleanly with zero wire traffic.
        if case .none = gimbalPlan, case .blocked(let reason) = initialLensZoomPlan {
            return finish(
                outcome: .failed(reason),
                gimbalStage: .skipped(reason: unsupportedGimbalOnly ? "Camera has no motorized gimbal" : "Not configured"),
                lensOrZoomStage: .failed(reason: reason),
                summary: reason,
                logStage: "rejected"
            )
        }

        // Reserve live-safe serial shot recall gate (never holds `isCommandInFlight` so recording
        // start/stop commands remain unblocked and top-priority).
        shotRecallToken &+= 1
        let myRecallToken = shotRecallToken
        pendingShotPresetID = normalized.id
        isControlCommandInFlight = true
        defer {
            if shotRecallToken == myRecallToken {
                pendingShotPresetID = nil
            }
            isControlCommandInFlight = false
        }

        // Stage 1: Gimbal positioning (`0x04/0x4C FE 08` recenter ACK or `0x04/0x14` timed target).
        let gimbalStage: ShotRecallStageStatus
        switch gimbalPlan {
        case .none(let reason):
            gimbalStage = .skipped(reason: reason)

        case .recenter:
            let reply = await sendSettingAndAwaitReply(
                Commands.gimbalRecenter(),
                expectedGeneration: startGen,
                timeout: timing.controlReplyTimeout
            )
            guard generation == startGen, shotRecallToken == myRecallToken else {
                return finish(
                    outcome: .failed("Connection changed during shot recall."),
                    gimbalStage: .failed(reason: "Connection changed"),
                    lensOrZoomStage: .skipped(reason: "Aborted"),
                    summary: "Connection changed during shot recall.",
                    logStage: "aborted",
                    recordErrors: false
                )
            }
            switch reply {
            case .accepted:
                confirmCapability(.gimbalMoves)
                gimbalStage = .confirmed(detail: "Recentered")
            case .refused(let reason, _):
                let msg = "\(camera.nickname) refused gimbal recenter (\(reason))."
                return finish(
                    outcome: .failed(msg),
                    gimbalStage: .failed(reason: msg),
                    lensOrZoomStage: .skipped(reason: "Skipped after gimbal failure"),
                    summary: msg,
                    logStage: "refused"
                )
            case .timedOut:
                let msg = "\(camera.nickname) timed out waiting for gimbal recenter ACK."
                return finish(
                    outcome: .failed(msg),
                    gimbalStage: .failed(reason: msg),
                    lensOrZoomStage: .skipped(reason: "Skipped after gimbal timeout"),
                    summary: msg,
                    logStage: "timedOut"
                )
            case .notSent:
                let msg = "Unable to send gimbal recenter to \(camera.nickname)."
                return finish(
                    outcome: .failed(msg),
                    gimbalStage: .failed(reason: msg),
                    lensOrZoomStage: .skipped(reason: "Skipped after gimbal failure"),
                    summary: msg,
                    logStage: "notSent"
                )
            }

        case .timedMove(let frame, let detail):
            gimbalStickMapping.noteAppMotion()
            guard sendControlFrameNoAck(frame, expectedGeneration: startGen) != nil else {
                let msg = "Unable to send timed gimbal move to \(camera.nickname)."
                return finish(
                    outcome: .failed(msg),
                    gimbalStage: .failed(reason: msg),
                    lensOrZoomStage: .skipped(reason: "Skipped after gimbal failure"),
                    summary: msg,
                    logStage: "notSent"
                )
            }
            gimbalStage = .sentNoAck(detail: detail)
        }

        // Stage 2: Optical lens / digital zoom (`0x02/0xB8` with DUML ACK verification).
        // Re-evaluate against the live capture context AFTER Stage 1 so color/mode/resolution
        // changes received during a recenter ACK wait are never bypassed.
        let stage2LensZoomPlan = evaluateLensZoomPlan()
        let lensOrZoomStage: ShotRecallStageStatus
        switch stage2LensZoomPlan {
        case .none(let reason):
            lensOrZoomStage = .skipped(reason: reason)

        case .blocked(let reason):
            lensOrZoomStage = .failed(reason: reason)

        case .setZoom(let targetFactor, let targetLens):
            // Re-verify link and recording command priority before sending Stage 2.
            guard generation == startGen, shotRecallToken == myRecallToken, hasHealthyDatalink else {
                return finish(
                    outcome: .failed("Connection changed during shot recall."),
                    gimbalStage: gimbalStage,
                    lensOrZoomStage: .failed(reason: "Connection changed"),
                    summary: "Connection changed during shot recall.",
                    logStage: "aborted",
                    recordErrors: false
                )
            }
            if isCommandInFlight || isTestingCapabilities {
                lensOrZoomStage = .failed(reason: "Yielded lens/zoom stage to active recording command.")
            } else if isInPlaybackMode || isPlaybackExitUncertain {
                lensOrZoomStage = .failed(reason: "Camera entered playback mode before lens/zoom switch.")
            } else if isZoomCommandInFlight {
                lensOrZoomStage = .failed(reason: "Another lens/zoom command is already in flight.")
            } else {
                zoomCommandToken &+= 1
                let myZoomToken = zoomCommandToken
                isZoomCommandInFlight = true
                pendingOpticalLensID = targetLens?.id
                pendingZoomStopID = featureProfile.lensAndZoom.matchingStop(forZoomFactor: targetFactor)?.id
                    ?? CameraZoomStopOption.digitalID(forZoomFactor: targetFactor)
                defer {
                    if zoomCommandToken == myZoomToken {
                        isZoomCommandInFlight = false
                        pendingOpticalLensID = nil
                        pendingZoomStopID = nil
                    }
                }

                let priorZoomRevision = zoomTelemetryRevision
                let zoomFrame = Commands.setZoom(factor: targetFactor)
                let zoomReply = await sendSettingAndAwaitReply(
                    zoomFrame,
                    expectedGeneration: startGen,
                    timeout: settingReplyTimeout
                )
                guard generation == startGen, zoomCommandToken == myZoomToken, shotRecallToken == myRecallToken else {
                    return finish(
                        outcome: .failed("Connection changed during lens/zoom recall."),
                        gimbalStage: gimbalStage,
                        lensOrZoomStage: .failed(reason: "Connection changed"),
                        summary: "Connection changed during lens/zoom recall.",
                        logStage: "aborted",
                        recordErrors: false
                    )
                }

                switch zoomReply {
                case .accepted:
                    let reportedDuringWait: Double? = (zoomTelemetryRevision != priorZoomRevision)
                        ? controlPort.rawStatus.zoomFactor
                        : nil
                    if let reported = reportedDuringWait {
                        currentZoomFactor = reported
                        hasReportedZoomFactor = true
                        confirmCapability(.switchLensOrZoom)
                        updateRequestedControlState {
                            $0.zoomFactor = nil
                            $0.opticalLensID = nil
                        }
                    } else {
                        // Do NOT overwrite camera-reported zoom/lens telemetry solely on 0x00 ACK.
                        hasPendingZoomCapabilityConfirmation = true
                        updateRequestedControlState {
                            $0.zoomFactor = targetFactor
                            $0.opticalLensID = targetLens?.id
                        }
                    }

                    if let reported = reportedDuringWait,
                       !doesReportedZoom(reported, matchTargetFactor: targetFactor, targetLens: targetLens)
                    {
                        pendingActiveShotPreset = nil
                        lensOrZoomStage = .failed(
                            reason: "\(camera.nickname) clamped zoom to \(OpticalLens.formatZoomLabel(reported)) (requested \(OpticalLens.formatZoomLabel(targetFactor)))."
                        )
                    } else if let reported = reportedDuringWait {
                        pendingActiveShotPreset = nil
                        let label = targetLens.map {
                            abs(reported - $0.zoomFactor) < 0.05
                                ? $0.displayLabel
                                : "\($0.displayLabel) / \(OpticalLens.formatZoomLabel(reported))"
                        } ?? OpticalLens.formatZoomLabel(reported)
                        lensOrZoomStage = .confirmed(detail: label)
                    } else {
                        pendingActiveShotPreset = PendingActiveShotPreset(
                            presetID: normalized.id,
                            targetFactor: targetFactor,
                            targetLens: targetLens
                        )
                        let label = targetLens.map {
                            abs(targetFactor - $0.zoomFactor) < 0.05
                                ? $0.displayLabel
                                : "\($0.displayLabel) / \(OpticalLens.formatZoomLabel(targetFactor))"
                        } ?? OpticalLens.formatZoomLabel(targetFactor)
                        lensOrZoomStage = .acceptedAwaitingReadback(detail: label)
                    }

                case .refused(let reason, _):
                    lensOrZoomStage = .failed(
                        reason: "\(camera.nickname) refused zoom \(OpticalLens.formatZoomLabel(targetFactor)) (\(reason))."
                    )
                case .timedOut:
                    lensOrZoomStage = .failed(
                        reason: "\(camera.nickname) timed out waiting for lens/zoom ACK."
                    )
                case .notSent:
                    lensOrZoomStage = .failed(
                        reason: "Unable to send lens/zoom command to \(camera.nickname)."
                    )
                }
            }
        }

        // Compose structured outcome.
        if gimbalStage.isSuccess && lensOrZoomStage.isSuccess {
            var completedParts: [String] = []
            switch gimbalStage {
            case .confirmed(let detail), .acceptedAwaitingReadback(let detail), .sentNoAck(let detail):
                completedParts.append(detail)
            case .skipped, .failed:
                break
            }
            switch lensOrZoomStage {
            case .confirmed(let detail), .acceptedAwaitingReadback(let detail), .sentNoAck(let detail):
                completedParts.append(detail)
            case .skipped, .failed:
                break
            }
            let detailSuffix = completedParts.isEmpty ? "" : " (\(completedParts.joined(separator: " · ")))"
            let summary = "Recalled \(normalized.name)\(detailSuffix)"
            let stageTag: String = {
                if case .acceptedAwaitingReadback = lensOrZoomStage { return "acceptedAwaitingReadback" }
                if case .confirmed = lensOrZoomStage { return "confirmed" }
                if case .confirmed = gimbalStage { return "confirmed" }
                return "sentNoAck"
            }()
            return finish(
                outcome: .succeeded,
                gimbalStage: gimbalStage,
                lensOrZoomStage: lensOrZoomStage,
                summary: summary,
                logStage: stageTag
            )
        }

        let gimbalRan: Bool = switch gimbalStage {
        case .confirmed, .acceptedAwaitingReadback, .sentNoAck: true
        case .skipped, .failed: false
        }
        if gimbalRan && !lensOrZoomStage.isSuccess {
            let reason = "Gimbal moved for \(normalized.name), but lens/zoom failed: \(lensOrZoomStage.detailText)"
            return finish(
                outcome: .partialSuccess(reason),
                gimbalStage: gimbalStage,
                lensOrZoomStage: lensOrZoomStage,
                summary: reason,
                logStage: "partialSuccess"
            )
        }

        let failureReason = !lensOrZoomStage.isSuccess ? lensOrZoomStage.detailText : gimbalStage.detailText
        return finish(
            outcome: .failed(failureReason),
            gimbalStage: gimbalStage,
            lensOrZoomStage: lensOrZoomStage,
            summary: failureReason,
            logStage: "failed"
        )
    }

    private func doesReportedZoom(
        _ reported: Double,
        matchTargetFactor targetFactor: Double,
        targetLens: OpticalLens?
    ) -> Bool {
        guard reported.isFinite, reported > 0 else { return false }
        let factorMatches = abs(reported - targetFactor) <= OpticalLensProfile.zoomMatchTolerance
        if let targetLens, opticalLensProfile.isMultiLens {
            guard opticalLensProfile.activeLens(forZoomFactor: reported)?.id == targetLens.id else {
                return false
            }
        }
        return factorMatches
    }

    /// Clears `activeShotPresetID` if live zoom telemetry disagrees with the recalled preset's lens
    /// or zoom stop (e.g. older firmware clamping 18x -> 12x or physical lens dial changes on body).
    private func clearActiveShotPresetIfZoomDisagrees(_ reportedZoom: Double) {
        guard let activeID = activeShotPresetID,
              let activePreset = camera.shotPresets.first(where: { $0.id == activeID })
        else { return }
        let profile = opticalLensProfile
        let expectedLens = activePreset.opticalLensID.flatMap { id in
            profile.lenses.first(where: { $0.id == id })
        }
        let expectedFactor: Double? = {
            switch (expectedLens?.zoomFactor, activePreset.zoomFactor) {
            case let (l?, z?): return max(l, z)
            case let (l?, nil): return l
            case let (nil, z?): return z
            case (nil, nil): return nil
            }
        }()
        if let expectedFactor,
           !doesReportedZoom(reportedZoom, matchTargetFactor: expectedFactor, targetLens: expectedLens)
        {
            activeShotPresetID = nil
        }
    }

    /// Optical/digital zoom stops supported by this camera model in its current resolution and
    /// shooting mode (uses OpenCine's `DJICaptureCapabilityProfile` mode and resolution ceilings;
    /// empty on non-zoom bodies like Nano/Action 6 or restricted shooting modes).
    public var supportedZoomStops: [Double] {
        _ = zoomStopsRevision
        return computeSupportedZoomStops()
    }

    private func computeSupportedZoomStops() -> [Double] {
        let resolvedFW = CameraFeatureProfile.resolveEffectiveFirmware(
            liveTelemetryFirmware: presentation.rosterStatus.firmware,
            lastSeenInventoryFirmware: lastSeenInventoryFirmwareProvider?(),
            recordedFirmwareWhenTested: camera.firmwareWhenTested
        ).version
        let key = ZoomStopsCacheKey(
            model: cachedResolvedModel,
            captureContext: opticalCaptureContext,
            effectiveFirmware: resolvedFW,
            hasLensOverride: opticalLensProfileOverride != nil
        )
        if key == cachedZoomStopsKey {
            return cachedZoomStops
        }
        zoomStopsComputeCount &+= 1
        let computed: [Double]
        if opticalLensProfileOverride == nil, !cachedResolvedModel.supportsZoom {
            computed = []
        } else if cachedOpticalLensProfile.zoomWriteBlockReason(in: opticalCaptureContext) != nil {
            computed = []
        } else {
            let stopFWReqs: [Double: FeatureFirmwareRequirement] = cachedResolvedModel.isPocket4Pro
                ? [18.0: CameraFeatureProfile.pocket4Pro18xFirmwareRequirement]
                : [:]
            let stops = cachedOpticalLensProfile
                .legalZoomStops(in: opticalCaptureContext)
                .filter { factor in
                    guard factor >= 1.0 else { return false }
                    for (gatedFactor, req) in stopFWReqs
                        where abs(gatedFactor - factor) <= OpticalLensProfile.zoomMatchTolerance
                    {
                        if !req.evaluate(effectiveFirmware: resolvedFW).isAllowed {
                            return false
                        }
                    }
                    return true
                }
            computed = stops.count > 1 ? stops : []
        }
        cachedZoomStopsKey = key
        cachedZoomStops = computed
        return computed
    }

    private func refreshZoomStopsObservation() {
        let next = computeSupportedZoomStops()
        if next != lastObservedZoomStops {
            lastObservedZoomStops = next
            if lastAcceptedZoomRequest != nil {
                lastAcceptedZoomRequest = nil
            }
            // Invalidate cached zoom feedback if the new format/mode lowers or removes the
            // zoom ceiling (e.g., Pocket 3 switching from 1080p at 4x to 4K [1, 2]), clearing
            // raw status fields so unrelated telemetry frames cannot restore the stale reading.
            let maxStop = next.max()
            if maxStop == nil || (reportedZoomFactor.map { $0 > maxStop! + 0.05 } ?? false) {
                controlPort.rawStatus.zoomFactorRaw = 0
                controlPort.rawStatus.zoomLens = nil
                controlPort.rawStatus.zoomFactorOverride = nil
                if reportedZoomFactor != nil {
                    reportedZoomFactor = nil
                }
            }
            zoomStopsRevision &+= 1
        }
    }

    private struct ActiveRecordAttempt {
        let id: UUID
        let targetRecording: Bool
        let cmdId: UInt8
        let originalRecordingEpoch: UInt64
        let originalConfirmedStopCount: UInt64
        var sawInterveningStopOrAbort = false
        var activeSequences: Set<UInt16>
        let frame: Duml.Frame
        let admission: DJICommandAdmission?
        let startedAt: MonotonicInstant
        var acknowledged = false
        let onStage: (@MainActor (ControlWireEvent) -> Void)?
    }

    public init(
        camera: KitCamera,
        transport: any DJIStationTransport,
        bluetoothGate: BluetoothSerialGate = BluetoothSerialGate(),
        claimedHosts: @escaping @MainActor () -> Set<String> = { [] },
        showNetworkCredentials: @escaping @MainActor () throws -> (ssid: String, password: String)? = { nil },
        onCameraUpdated: @escaping @MainActor (KitCamera) -> Void = { _ in },
        onFirmwareObserved: (@MainActor (UUID, String) -> Void)? = nil,
        timing: TimingPolicy = TimingPolicy(),
        now: @escaping @Sendable () -> MonotonicInstant = MonotonicInstant.now,
        dateNow: @escaping @Sendable () -> Date = Date.init,
        // Use OpenCineCore's named `hostSleep(for:)` instead of a closure-literal default to avoid
        // Swift 6.2 cross-module async context size mismatch (swiftlang/swift#92017).
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:),
        logStore: SessionLogStore? = SessionLogStore.shared,
        opticalLensProfileOverride: OpticalLensProfile? = nil,
        stealthWireProfileOverride: DJIStealthWireProfile? = nil,
        warmDecoderFactory: (@MainActor () -> any WarmVideoDecoding)? = nil
    ) {
        let initialModel = CameraModel.resolve(
            modelId: camera.modelId,
            name: camera.bleAdvertisedName ?? camera.modelName
        )
        self.cameraID = camera.id
        self.presentation = CameraPresentationState(
            cameraID: camera.id,
            rosterStatus: CameraRosterStatus(
                linkStatus: .disconnected,
                recordingPhase: .unknown,
                isHardwareVerified: camera.isHardwareVerified,
                allowMixedFrameRateOverride: camera.allowMixedFrameRateOverride,
                nickname: camera.nickname,
                role: camera.role,
                modelName: camera.modelName,
                lastKnownHost: camera.lastKnownHost,
                lastKnownPort: camera.lastKnownPort
            )
        )
        self.cachedResolvedModel = initialModel
        self.cachedCaptureProfile = initialModel.captureProfile ?? DJICaptureCapabilityProfile.make(for: initialModel)
        self.cachedOpticalLensProfile = opticalLensProfileOverride ?? OpticalLensProfile.from(djiModel: initialModel)
        self.camera = camera
        self.transport = transport
        self.bluetoothGate = bluetoothGate
        self.claimedHosts = claimedHosts
        self.showNetworkCredentials = showNetworkCredentials
        self.onCameraUpdated = onCameraUpdated
        self.onFirmwareObserved = onFirmwareObserved
        self.timing = timing
        self.now = now
        self.dateNow = dateNow
        self.sleep = sleep
        self.logStore = logStore
        self.opticalLensProfileOverride = opticalLensProfileOverride
        self.stealthWireProfileOverride = stealthWireProfileOverride
        self.liveVideo = LiveVideoStreamController(
            now: { now() },
            warmDecoderFactory: warmDecoderFactory
        )

        let bridge = PortBridge(session: self)
        self.controlPort = bridge
        let sessionAdapter = DJICameraSessionAdapter(session: bridge, now: now)
        sessionAdapter.readbackTimeout = timing.readbackTimeout
        sessionAdapter.wireTimeout = timing.wireTimeout
        self.adapter = sessionAdapter
        self.controlState = DJICameraControlState.from(
            status: bridge.rawStatus,
            model: initialModel,
            previous: DJICameraControlState()
        )
        self.lastObservedZoomStops = computeSupportedZoomStops()
    }

    /// Updates editable metadata (nickname, role, host) in place without resetting an active link.
    public func applyMetadataUpdate(_ updated: KitCamera) {
        let previousModel = resolvedModel
        let previousEffectiveAudioScale = effectiveAudioPocketV2Scale
        let verifiedChanged = camera.isHardwareVerified != updated.isHardwareVerified
        let reassignedHostWithoutIdentity = camera.stationIdentity == nil
            && updated.stationIdentity == nil
            && camera.lastKnownHost != updated.lastKnownHost
        camera = updated
        if resolvedModel != previousModel {
            audioPocketV2Scale = nil
            if effectiveAudioPocketV2Scale != previousEffectiveAudioScale {
                audioMeterBallistics.reset()
                lastAudioLevelAt = nil
                if audioLevels != nil {
                    audioLevels = nil
                }
            }
        }
        if reassignedHostWithoutIdentity && unresolvedFormatPoke != nil {
            // Manual-IP host changed without identity verification: never auto-send the previous
            // camera's format restoration command to an unverified replacement host.
            unresolvedFormatPoke = nil
            unresolvedFormatPokeRestoreAckedAt = nil
            admissionRevision &+= 1
        }
        if verifiedChanged {
            admissionRevision &+= 1
        }
        syncControlStateFromRawStatus()
        refreshZoomStopsObservation()
    }

    /// Resolved DJI `CameraModel` for OpenCine wire framing/decoding (cached per camera model/name).
    public var resolvedModel: CameraModel {
        cachedResolvedModel
    }

    /// Connects to the camera over the configured show Wi-Fi network, trying `explicitHost` /
    /// `lastKnownHost` (and verified subnet discovery when `stationIdentity` is known) first.
    /// If the iPad is on Wi-Fi and the camera is unreachable on LAN (e.g. after a camera power
    /// cycle reverts DJI cameras to AP mode) and a saved `bleIdentifier` + show Wi-Fi SSID are
    /// available, automatically shifts it back onto the show Wi-Fi over Bluetooth.
    public func connect(explicitHost: String? = nil) async {
        await connect(explicitHost: explicitHost, allowBLEFallback: true)
    }

    /// Connects with explicit control over whether a LAN failure may fall back to Bluetooth
    /// station commissioning (disabled immediately after initial BLE commissioning).
    public func connect(explicitHost: String?, allowBLEFallback: Bool) async {
        activeConnectTask?.cancel()
        activeConnectTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        intentionallyDisconnected = false
        lastError = nil
        lastStationError = nil
        commandStatusMessage = nil
        generation += 1
        connectionGeneration &+= 1
        let myGen = generation

        teardownDatalink(resetRecordingToUnknown: true)
        linkStatus = .connecting(phase: "Looking for camera on show Wi-Fi…")
        controlPort.link = .connecting(.negotiating)
        adapter.linkDidChange()
        log("connect start preferred=\(explicitHost ?? camera.lastKnownHost ?? "none") hasIdentity=\(camera.stationIdentity != nil) hasBLE=\(camera.bleIdentifier != nil) allowBLE=\(allowBLEFallback)")

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runConnect(
                explicitHost: explicitHost,
                allowBLEFallback: allowBLEFallback,
                generation: myGen
            )
            if self.generation == myGen {
                self.activeConnectTask = nil
            }
        }
        activeConnectTask = task
        await task.value
    }

    private func runConnect(
        explicitHost: String?,
        allowBLEFallback: Bool,
        generation myGen: Int
    ) async {
        do {
            let (host, handle): (String, any DJIDatalinkHandle)
            do {
                (host, handle) = try await openVerifiedDatalink(
                    preferred: explicitHost ?? camera.lastKnownHost,
                    generation: myGen
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let lanError {
                if let stationError = lanError as? DJIStationError, stationError.isPermanentLANFailure {
                    throw stationError
                }
                guard allowBLEFallback,
                    generation == myGen,
                    !intentionallyDisconnected,
                    let bleID = camera.bleIdentifier
                else {
                    throw lanError
                }

                // Do not reconfigure a camera over Bluetooth if the iPad itself has no Wi-Fi LAN.
                guard transport.localStationAddress() != nil else {
                    throw DJIStationError.noLocalStationNetwork
                }

                // Propagate Keychain read failures instead of silently sending an empty password.
                guard let creds = try showNetworkCredentials(), !creds.ssid.isEmpty else {
                    throw lanError
                }

                // Camera is likely back in AP mode after a power cycle; shift it onto show Wi-Fi via BLE.
                // Serialize all BLE commissioning globally so tapping multiple cameras never collides on CoreBluetooth.
                let discovered = DJIDiscoveredCamera(
                    id: bleID,
                    name: camera.bleAdvertisedName ?? camera.modelName,
                    modelName: camera.modelName,
                    modelId: camera.modelId
                )
                var didWaitForBluetooth = false
                var recoveredViaLAN: (String, any DJIDatalinkHandle)?
                let result: DJICommissionResult? = try await bluetoothGate.withExclusiveAccess(
                    onWaiting: { [weak self] in
                        didWaitForBluetooth = true
                        guard let self, self.generation == myGen else { return }
                        self.linkStatus = .connecting(phase: "Waiting for Bluetooth…")
                        self.log("waiting for Bluetooth commissioning slot")
                    },
                    operation: {
                        guard !Task.isCancelled, self.generation == myGen, !self.intentionallyDisconnected else {
                            throw CancellationError()
                        }
                        // Re-check Wi-Fi and re-read credentials after waiting in the BLE queue.
                        guard self.transport.localStationAddress() != nil else {
                            throw DJIStationError.noLocalStationNetwork
                        }
                        // If we waited behind another camera (or user switched Wi-Fi while queued),
                        // retry LAN first so an already-reachable camera skips unnecessary BLE join.
                        if didWaitForBluetooth {
                            do {
                                let lanRetry = try await self.openVerifiedDatalink(
                                    preferred: explicitHost ?? self.camera.lastKnownHost,
                                    generation: myGen
                                )
                                guard !Task.isCancelled,
                                      self.generation == myGen,
                                      !self.intentionallyDisconnected
                                else {
                                    lanRetry.1.close()
                                    throw CancellationError()
                                }
                                recoveredViaLAN = lanRetry
                                return nil
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch let error as DJIStationError where error.isPermanentLANFailure {
                                throw error
                            } catch {
                                // Transient LAN miss while queued; re-check lifecycle below
                                // before proceeding to BLE commissioning.
                            }
                            guard !Task.isCancelled,
                                  self.generation == myGen,
                                  !self.intentionallyDisconnected
                            else {
                                throw CancellationError()
                            }
                            guard self.transport.localStationAddress() != nil else {
                                throw DJIStationError.noLocalStationNetwork
                            }
                        }
                        guard let freshCreds = try self.showNetworkCredentials(), !freshCreds.ssid.isEmpty else {
                            throw lanError
                        }
                        self.log("LAN connect failed (\(lanError.localizedDescription)); shifting camera onto \(freshCreds.ssid) via Bluetooth")
                        self.linkStatus = .connecting(phase: "Connecting over Bluetooth to join \(freshCreds.ssid) — tap Accept on camera if prompted…")
                        return try await self.transport.commissionToStation(
                            camera: discovered,
                            ssid: freshCreds.ssid,
                            password: freshCreds.password,
                            excludingHosts: self.claimedHosts(),
                            progress: { [weak self] step in
                                guard let self, self.generation == myGen else { return }
                                self.linkStatus = .connecting(phase: step)
                            }
                        )
                    }
                )
                guard !Task.isCancelled, generation == myGen, !intentionallyDisconnected else {
                    recoveredViaLAN?.1.close()
                    throw CancellationError()
                }
                if let recoveredViaLAN {
                    (host, handle) = recoveredViaLAN
                } else if let result {
                    if !result.stationIdentity.isEmpty {
                        camera.stationIdentity = result.stationIdentity
                    }
                    if let verifiedHost = result.verifiedHost {
                        camera.lastKnownHost = verifiedHost
                    }
                    onCameraUpdated(camera)
                    if let postJoinError = result.postJoinLANError {
                        throw postJoinError
                    }
                    (host, handle) = try await openVerifiedDatalink(
                        preferred: result.verifiedHost ?? camera.lastKnownHost,
                        generation: myGen
                    )
                } else {
                    throw lanError
                }
            }
            guard !Task.isCancelled, generation == myGen, !intentionallyDisconnected else {
                handle.close()
                return
            }

            adoptDatalink(handle, host: host, generation: myGen)
        } catch is CancellationError {
            if generation == myGen {
                teardownDatalink(resetRecordingToUnknown: true)
                linkStatus = .disconnected
                controlPort.link = .notLinked
                adapter.linkDidChange()
            }
            return
        } catch {
            guard generation == myGen else { return }
            teardownDatalink(resetRecordingToUnknown: true)
            lastError = error.localizedDescription
            lastStationError = error as? DJIStationError
            linkStatus = .disconnected
            controlPort.link = .notLinked
            adapter.linkDidChange()
            log("connect failed: \(error.localizedDescription)")
        }
    }

    /// Cancels an in-flight `connect(...)` task without disconnecting an already-established link.
    public func cancelPendingConnect() {
        activeConnectTask?.cancel()
    }

    /// Disconnects the local datalink (or cancels an active connect/reconnect) without ever sending stop.
    public func disconnect() {
        intentionallyDisconnected = true
        generation += 1
        connectionGeneration &+= 1
        activeConnectTask?.cancel()
        activeConnectTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        isInlinePreviewEnabled = false
        teardownDatalink(resetRecordingToUnknown: true)
        linkStatus = .disconnected
        controlPort.link = .notLinked
        adapter.linkDidChange()
        onLinkDropped?()
        log("disconnect (local only; no stop sent)")
    }

    /// Explicitly starts recording via OpenCine's `DJICameraSessionAdapter` (never toggles).
    @discardableResult
    public func startRecording() async -> CameraCommandOutcome {
        await submitRecordingCommand(start: true)
    }

    /// Explicitly stops recording via OpenCine's `DJICameraSessionAdapter` (never toggles).
    @discardableResult
    public func stopRecording() async -> CameraCommandOutcome {
        await submitRecordingCommand(start: false, expectedToken: nil)
    }

    /// Explicitly stops recording bound to an approved `(connectionGeneration, recordingEpoch)`
    /// take token, re-validated immediately before dispatch so a stale Stop confirmation can never
    /// halt a newer recording.
    @discardableResult
    public func stopRecording(expectedToken: TargetTakeToken?) async -> CameraCommandOutcome {
        await submitRecordingCommand(start: false, expectedToken: expectedToken)
    }

    /// Runs a short add-a-camera verification test (start → hold → stop) and updates
    /// evidence-based capabilities on `camera`. Bound to the starting connection generation,
    /// confirmed `recordingEpoch`, and test ownership token so a mid-test drop/reconnect or
    /// manual replacement take on the same link never issues a surprise Stop on a newer take.
    @discardableResult
    public func runCapabilityTest() async -> Bool {
        guard linkStatus.isConnected else {
            lastError = "Connect the camera before running the 3 s test."
            return false
        }
        guard recordingTransitionState == .idle, telemetry.recording == .stopped else {
            lastError = "Test 3 s requires the camera to be confirmed stopped."
            return false
        }
        guard !hasUnresolvedFormatPoke, !isFormatPokeInFlight else {
            lastError = "\(camera.nickname) preview format recovery is awaiting telemetry confirmation; wait before testing."
            return false
        }
        guard !isCommandInFlight, !isTestingCapabilities else {
            lastError = "Wait for the current command to finish before testing."
            return false
        }

        let testGeneration = generation
        let stopCountBeforeStart = confirmedStopCount
        capabilityTestToken &+= 1
        let testToken = capabilityTestToken
        capabilityTestLastEvidenceAt = nil
        capabilityTestTelemetryGapDetected = false
        isTestingCapabilities = true
        admissionRevision &+= 1
        defer {
            if capabilityTestToken == testToken {
                isTestingCapabilities = false
                capabilityTestLastEvidenceAt = nil
                capabilityTestTelemetryGapDetected = false
                admissionRevision &+= 1
            }
        }

        let startOutcome = await startRecording()
        let startedTakeEpoch = lastConfirmedStartTakeEpoch
        let hasOwnedTake = generation == testGeneration
            && capabilityTestToken == testToken
            && recordingTransitionState == .recording
            && telemetry.recording.isConfirmedRecording
            && confirmedStopCount == stopCountBeforeStart
            && startedTakeEpoch != nil
            && startedTakeEpoch == recordingEpoch
        if startOutcome == .confirmed && !hasOwnedTake {
            // Start confirmed on the wire, but ownership was lost (e.g. un-ACKed manual start,
            // intervening stop, or link change). Treat as inconclusive without downgrading
            // verified capability evidence or sending Stop to an unowned take.
            lastError = "Recording take ownership could not be verified during 3 s test; check camera body."
            return false
        }
        let startConfirmed = startOutcome == .confirmed && hasOwnedTake

        if startConfirmed, let pinnedTakeEpoch = startedTakeEpoch {
            capabilityTestLastEvidenceAt = lastRecordingStatusAt ?? now()
            capabilityTestTelemetryGapDetected = false
            do {
                try await sleep(timing.capabilityTestHold)
            } catch {
                lastError = "3 s test cancelled; check camera recording state."
                return false
            }
            // Generation + take-epoch + stable recording + continuous 02/80 freshness + ownership
            // guard: never send Stop if the link changed, if take A was replaced by take B on the
            // same link, or if 0x02/0x80 telemetry had a gap >= 2 s at any point during the hold.
            let maxRecordingEvidenceAge = min(timing.staleLinkTimeout, Duration.seconds(2))
            let hasFreshRecordingEvidence: Bool
            if let lastRec = lastRecordingStatusAt {
                hasFreshRecordingEvidence = !capabilityTestTelemetryGapDetected
                    && (now() - lastRec) < maxRecordingEvidenceAge
            } else {
                hasFreshRecordingEvidence = false
            }
            guard !Task.isCancelled,
                  generation == testGeneration,
                  capabilityTestToken == testToken,
                  isTestingCapabilities,
                  linkStatus.isConnected,
                  recordingEpoch == pinnedTakeEpoch,
                  confirmedStopCount == stopCountBeforeStart,
                  recordingTransitionState == .recording,
                  telemetry.recording.isConfirmedRecording,
                  hasFreshRecordingEvidence
            else {
                lastError = "Connection, recording take, or telemetry freshness changed during 3 s test; check camera body."
                return false
            }
        }

        let stopOutcome: CameraCommandOutcome
        if startConfirmed, let pinnedTakeEpoch = startedTakeEpoch {
            stopOutcome = await stopRecording(
                expectedToken: TargetTakeToken(
                    connectionGeneration: connectionGeneration,
                    recordingEpoch: pinnedTakeEpoch
                )
            )
        } else {
            stopOutcome = .notSent("start not confirmed")
        }
        let stopConfirmed = stopOutcome == .confirmed
            && generation == testGeneration
            && recordingTransitionState == .idle
            && telemetry.recording.isConfirmedStopped

        camera.capabilities[.joinShowNetwork] = .confirmed
        if startConfirmed && stopConfirmed {
            camera.capabilities[.startStopRecording] = .confirmed
            camera.capabilities[.recordingState] = .confirmed
        } else if Self.isUncertainOutcome(startOutcome) || (startConfirmed && Self.isUncertainOutcome(stopOutcome)) {
            camera.capabilities[.startStopRecording] = .unknown
            camera.capabilities[.recordingState] = telemetry.recording == .unknown ? .unknown : .confirmed
            lastError = "3 s test inconclusive (timeout or link interruption); check the camera body."
        } else {
            camera.capabilities[.startStopRecording] = .notWorking
            camera.capabilities[.recordingState] = telemetry.recording == .unknown ? .notWorking : .confirmed
        }

        camera.capabilities[.battery] = telemetry.batteryPercent != nil ? .confirmed : .unknown
        camera.capabilities[.storage] = telemetry.storageFreeMB != nil ? .confirmed : .unknown
        camera.capabilities[.readTimecode] = timecode != nil ? .confirmed : .unknown
        // Only update the tested-firmware baseline after a passing capability test so a failed
        // retest after a firmware upgrade never masks firmware drift.
        if startConfirmed && stopConfirmed {
            if let fw = telemetry.firmware, !fw.isEmpty {
                camera.firmwareWhenTested = fw
            }
            camera.lastTestedAt = dateNow()
        }
        admissionRevision &+= 1
        onCameraUpdated(camera)
        return camera.isHardwareVerified
    }

    /// Triggers bounded automatic reconnection after an unexpected link drop.
    public func scheduleReconnect(reason: String) {
        guard !intentionallyDisconnected else { return }
        guard reconnectTask == nil else { return }

        let wasRecording = telemetry.recording.isConfirmedRecording
        lastError = reason
        isInlinePreviewEnabled = false
        teardownDatalink(resetRecordingToUnknown: true)
        onLinkDropped?()
        controlPort.link = .recovering
        adapter.linkDidChange()
        if wasRecording {
            log("disconnected while recording: scheduleReconnect reason=\(reason)", severity: .critical)
        } else {
            log("scheduleReconnect reason=\(reason)", severity: .warning)
        }

        let delays = timing.reconnectDelays
        var expectedGen = generation
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == expectedGen {
                    self.reconnectTask = nil
                }
            }

            for (index, delay) in delays.enumerated() {
                guard !Task.isCancelled, !self.intentionallyDisconnected, self.generation == expectedGen else {
                    return
                }
                let attempt = index + 1
                self.linkStatus = .reconnecting(attempt: attempt, maxAttempts: delays.count)
                do {
                    try await self.sleep(delay)
                } catch {
                    return
                }
                guard !Task.isCancelled, !self.intentionallyDisconnected, self.generation == expectedGen else {
                    return
                }
                self.generation += 1
                expectedGen = self.generation
                do {
                    let (host, handle) = try await self.openVerifiedDatalink(
                        preferred: self.camera.lastKnownHost,
                        generation: expectedGen
                    )
                    guard !Task.isCancelled, !self.intentionallyDisconnected, self.generation == expectedGen else {
                        handle.close()
                        return
                    }
                    self.adoptDatalink(handle, host: host, generation: expectedGen)
                    return
                } catch is CancellationError {
                    return
                } catch {
                    self.lastError = error.localizedDescription
                    self.log("reconnect attempt \(attempt)/\(delays.count) failed: \(error.localizedDescription)")
                }
            }

            guard !self.intentionallyDisconnected, self.generation == expectedGen else { return }
            self.linkStatus = .disconnected
            self.controlPort.link = .notLinked
            self.adapter.linkDidChange()
            self.log("reconnect exhausted -> disconnected")
            self.onReconnectExhausted?()
        }
    }

    // MARK: - Private helpers

    /// Whether this camera model lacks periodic GOPs and therefore keeps a persistent hardware
    /// `VTDecompressionSession` warm from connect until disconnect (Osmo Pocket 3).
    public var usesContinuousWarmPreview: Bool {
        resolvedModel.isPocket3
    }

    private func adoptDatalink(_ handle: any DJIDatalinkHandle, host: String, generation myGen: Int) {
        datalink = handle
        connectionGeneration &+= 1
        let currentNow = now()
        lastFrameReceivedAt = currentNow
        lastRecordingStatusAt = nil
        let initialMetrics = handle.metricsSnapshot()
        lastMetricDatagrams = initialMetrics.receivedDatagrams
        lastMetricErrors = initialMetrics.receiveErrors
        lastSampleInstant = currentNow
        receivedBytesSinceLastTick = 0
        batteryDrainEstimator.reset()
        audioMeterDecoder.reset()
        audioPocketV2Scale = nil
        audioMeterBallistics.reset()
        lastFallbackAudioMeters = nil
        lastAudioLevelAt = nil
        audioDiagLoggedFrames = 0
        lastAudioDiagPayload = nil
        lastAudioDiagLoggedAt = nil
        lastError = nil
        commandStatusMessage = nil
        linkStatus = .connected(host: host)
        linkMetrics = CameraLinkMetrics(
            health: .good,
            datagramsPerSecond: 0,
            bytesPerSecond: 0,
            lastCommandRTTMs: lastCommandRTTMs,
            receiveErrors: 0
        )
        controlPort.link = .ready
        controlPort.connectedCameraID = camera.id.uuidString
        controlPort.connectedModel = resolvedModel
        syncControlStateFromRawStatus()
        adapter.sessionDidChange()
        adapter.linkDidChange()
        refreshAdmissionRevision()
        // Notify offload safety guards immediately on connect (recording starts `.unknown` until
        // fresh 0x02/0x80 arrives, so any active offload on sibling cameras pauses right away).
        onRecordingStateChanged?(telemetry.recording)
        log("connected host=\(host)")

        // Query DJI DUML GetVersion (0x00/0x00) so `CameraStatusDecoder` populates `telemetry.firmware`.
        let getVersionFrame = Duml.Frame(
            sender: Duml.senderApp,
            receiver: Duml.rxCamera,
            seq: 0,
            flags: Duml.flagRequest,
            cmdSet: 0x00,
            cmdId: 0x00,
            payload: []
        )
        _ = handle.send(getVersionFrame)

        if camera.lastKnownHost != host || camera.capabilities[.joinShowNetwork] != .confirmed {
            camera.lastKnownHost = host
            camera.capabilities[.joinShowNetwork] = .confirmed
            onCameraUpdated(camera)
        }

        // Replay any complete initial AUs captured during handshake / 07/07 verification before
        // attaching live callbacks. For no-periodic-GOP cameras (Osmo Pocket 3), start a warm
        // hardware VideoToolbox decoder immediately so the opening IDR and P-frame reference chain
        // stay intact before Woodstock opens and across Woodstock close/reopen while recording.
        loggedLatchedParams = false
        let initialAUs = handle.consumeInitialAccessUnits()
        if usesContinuousWarmPreview {
            warmNeedsPrime = true
            warmPrimeAttempts = 0
            warmHealthyOutputStartedAt = nil
            lastWarmHealthyOutputAt = nil
            liveVideo.onWarmDecoderFirstOutput = { [weak self] usingHardware in
                guard let self, self.generation == myGen else { return }
                let tickNow = self.now()
                self.warmNeedsPrime = false
                self.recordWarmHealthyOutputTick(at: tickNow)
                self.log("livePreview warmVT firstOutput hw=\(usingHardware) codec=\(self.liveVideo.codecLabel ?? "unknown")")
            }
            liveVideo.onWarmDecoderOutput = { [weak self] in
                guard let self, self.generation == myGen else { return }
                let tickNow = self.now()
                self.warmNeedsPrime = false
                self.recordWarmHealthyOutputTick(at: tickNow)
                self.maybeResetWarmPrimeBudgetIfSustained(at: tickNow)
            }
            liveVideo.onWarmDecoderFailure = { [weak self] status in
                guard let self, self.generation == myGen else { return }
                self.warmHealthyOutputStartedAt = nil
                self.lastWarmHealthyOutputAt = nil
                self.log("livePreview warmVT decodeError status=\(status) codec=\(self.liveVideo.codecLabel ?? "unknown")")
            }
            liveVideo.onWarmDecoderReset = { [weak self] in
                guard let self, self.generation == myGen else { return }
                self.warmNeedsPrime = true
                self.warmHealthyOutputStartedAt = nil
                self.lastWarmHealthyOutputAt = nil
            }
            liveVideo.startWarmDecoding()
            for au in initialAUs {
                _ = liveVideo.ingestAccessUnit(au, at: currentNow)
            }
            if liveVideo.hasLatchedParameterSets {
                loggedLatchedParams = true
                log("livePreview warmVT seeded handshakeAUs=\(initialAUs.count) enqueued=\(liveVideo.enqueuedFrames) codec=\(liveVideo.codecLabel ?? "unknown")")
            }
        } else {
            for au in initialAUs {
                _ = liveVideo.latchParameterSetsOnly(au)
            }
            if liveVideo.hasLatchedParameterSets {
                loggedLatchedParams = true
                log("livePreview latched handshake parameter sets codec=\(liveVideo.codecLabel ?? "unknown")")
            }
        }
        attachVideoCallbacks(on: handle, generation: myGen)

        if isLivePreviewRequested {
            wireLivePreview(on: handle, generation: myGen)
        }

        startKeepaliveLoop(generation: myGen)
        onLinkConnected?()
    }

    /// Enables or pauses live HEVC/AVC preview decoding for Woodstock mosaic without affecting
    /// recording, control datalinks, or an independent inline Controls card preview toggle.
    public func setLivePreviewActive(_ active: Bool) {
        let wasRequested = isLivePreviewRequested
        isWoodstockPreviewRequested = active
        syncLivePreviewState(wasRequested: wasRequested)
    }

    /// Toggles inline/expanded live HEVC/AVC preview directly on the Controls screen without
    /// entering Woodstock mosaic, never dropping warm Pocket 3 decode or disrupting recording.
    public func setInlinePreviewEnabled(_ enabled: Bool) {
        let wasRequested = isLivePreviewRequested
        isInlinePreviewEnabled = enabled
        syncLivePreviewState(wasRequested: wasRequested)
    }

    private func syncLivePreviewState(wasRequested: Bool) {
        let active = isLivePreviewRequested
        guard let handle = datalink, !handle.isClosed else {
            // Keep offline cameras in `.idle` so Woodstock and Controls show "Offline" rather than a spinner.
            liveVideo.onFirstPictureRendered = nil
            liveVideo.onStreamRecoveredFromStall = nil
            if usesContinuousWarmPreview {
                liveVideo.stopWarmDecoding()
            } else {
                liveVideo.deactivate(preserveParameterSets: false)
            }
            return
        }
        if active {
            // Avoid double-starting decoders or sending redundant startLiveView packets across
            // Controls <-> Woodstock handoffs when live preview is already actively wired.
            if wasRequested && (liveVideo.isPresentationActive || liveVideo.state != .idle) {
                return
            }
            wireLivePreview(on: handle, generation: generation)
        } else {
            guard wasRequested || liveVideo.isPresentationActive || liveVideo.state != .idle else {
                return
            }
            lastLiveViewPresentationAttachedAt = nil
            lastManualLiveViewRefreshAt = nil
            liveViewRecoveryAttempts = 0
            loggedFirstLiveAU = false
            loggedNoPictureDiagnostic = false
            didFirstPictureFormatPoke = false
            liveVideo.onFirstPictureRendered = nil
            liveVideo.onStreamRecoveredFromStall = nil
            if usesContinuousWarmPreview {
                // Presentation-only detach: keep Pocket 3's warm VT decoder and DPB reference
                // chain intact across Woodstock/inline toggles with ZERO commands sent to the camera.
                liveVideo.setPresentationActive(false)
                log("livePreview presentation detached (warmVT active)")
            } else {
                // Presentation-only detach: keep `isCameraLiveStreamEnabled` intact so toggling
                // views / inline preview / Woodstock never transmits wire stop commands or resends
                // redundant `09/A8` (which resets the encoder GOP).
                // Keep latched VPS/SPS/PPS for the active datalink so reopening preview mid-take
                // decodes immediately on the next keyframe without requiring parameter-set repeat.
                liveVideo.deactivate(preserveParameterSets: true)
                log("livePreview presentation detached (streamEnabled=\(isCameraLiveStreamEnabled))")
            }
        }
    }

    /// Updates A12 thermal decode policy for this camera's live preview without touching control.
    public func applyPreviewPolicy(_ policy: PreviewPanePolicy) {
        let wasDisabled = !liveVideo.policy.decodeEnabled
        liveVideo.applyPolicy(policy)
        if wasDisabled, policy.canPresentVideo, isLivePreviewRequested,
           let handle = datalink, !handle.isClosed
        {
            wireLivePreview(on: handle, generation: generation)
        }
    }

    private func attachVideoCallbacks(on handle: any DJIDatalinkHandle, generation myGen: Int) {
        handle.setVideoCallbacks(
            onAccessUnit: { [weak self] annexB in
                guard let self, self.generation == myGen else { return }
                let nowInstant = self.now()
                self.receivedBytesSinceLastTick += annexB.count
                if self.usesContinuousWarmPreview {
                    self.liveVideo.ingestAccessUnitOffMain(annexB, at: nowInstant) { [weak self] accepted in
                        guard let self, self.generation == myGen else { return }
                        if !self.loggedLatchedParams && self.liveVideo.hasLatchedParameterSets {
                            self.loggedLatchedParams = true
                            self.log("livePreview warmVT latched codec=\(self.liveVideo.codecLabel ?? "unknown") accepted=\(accepted)")
                        }
                        if self.isLivePreviewRequested {
                            if !self.loggedFirstLiveAU {
                                self.loggedFirstLiveAU = true
                                let nals = LiveVideoFrameParser.diagnosticNALSummary(annexB, knownCodec: self.liveVideo.detectedCodec)
                                self.log("livePreview firstAU bytes=\(annexB.count) accepted=\(accepted) warmOut=\(self.liveVideo.hasWarmDecodedOutput) codec=\(self.liveVideo.codecLabel ?? "detecting") hasParams=\(self.liveVideo.hasLatchedParameterSets) nals=\(nals)")
                            } else if !self.liveVideo.hasRenderedPicture,
                                      !self.loggedNoPictureDiagnostic,
                                      let started = self.lastLiveViewEnableAt,
                                      (nowInstant - started) >= .seconds(3)
                            {
                                self.loggedNoPictureDiagnostic = true
                                let nals = LiveVideoFrameParser.diagnosticNALSummary(annexB, knownCodec: self.liveVideo.detectedCodec)
                                self.log("livePreview diagnostic 3s noPicture bytes=\(annexB.count) warmOut=\(self.liveVideo.hasWarmDecodedOutput) codec=\(self.liveVideo.codecLabel ?? "detecting") hasParams=\(self.liveVideo.hasLatchedParameterSets) enqueued=\(self.liveVideo.enqueuedFrames) dropped=\(self.liveVideo.droppedFrames) nals=\(nals)")
                            }
                        }
                    }
                } else if self.isLivePreviewRequested {
                    self.liveVideo.ingestAccessUnitOffMain(annexB, at: nowInstant) { [weak self] accepted in
                        guard let self, self.generation == myGen else { return }
                        if !self.loggedFirstLiveAU {
                            self.loggedFirstLiveAU = true
                            let nals = LiveVideoFrameParser.diagnosticNALSummary(annexB, knownCodec: self.liveVideo.detectedCodec)
                            self.log("livePreview firstAU bytes=\(annexB.count) accepted=\(accepted) codec=\(self.liveVideo.codecLabel ?? "detecting") hasParams=\(self.liveVideo.hasLatchedParameterSets) nals=\(nals)")
                        } else if !self.liveVideo.hasRenderedPicture,
                                  !self.loggedNoPictureDiagnostic,
                                  let started = self.lastLiveViewEnableAt,
                                  (nowInstant - started) >= .seconds(3)
                        {
                            self.loggedNoPictureDiagnostic = true
                            let nals = LiveVideoFrameParser.diagnosticNALSummary(annexB, knownCodec: self.liveVideo.detectedCodec)
                            self.log("livePreview diagnostic 3s noPicture bytes=\(annexB.count) codec=\(self.liveVideo.codecLabel ?? "detecting") hasParams=\(self.liveVideo.hasLatchedParameterSets) enqueued=\(self.liveVideo.enqueuedFrames) dropped=\(self.liveVideo.droppedFrames) nals=\(nals)")
                        }
                    }
                } else {
                    self.liveVideo.latchParameterSetsOffMain(annexB) { [weak self] changed in
                        guard let self, self.generation == myGen else { return }
                        if changed,
                           self.liveVideo.hasLatchedParameterSets,
                           !self.loggedLatchedParams
                        {
                            self.loggedLatchedParams = true
                            self.log("livePreview latched parameter sets passively codec=\(self.liveVideo.codecLabel ?? "unknown")")
                        }
                    }
                }
            },
            onDiscontinuity: { [weak self] in
                guard let self, self.generation == myGen else { return }
                if self.usesContinuousWarmPreview || self.isLivePreviewRequested {
                    self.liveVideo.noteDiscontinuity()
                }
            }
        )
    }

    private func wireLivePreview(on handle: any DJIDatalinkHandle, generation myGen: Int) {
        lastLiveViewPresentationAttachedAt = now()
        liveViewRecoveryAttempts = 0
        loggedFirstLiveAU = false
        loggedNoPictureDiagnostic = false
        liveVideo.onFirstPictureRendered = { [weak self] in
            guard let self, self.generation == myGen else { return }
            self.liveViewRecoveryAttempts = 0
            self.log("livePreview firstPicture rendered codec=\(self.liveVideo.codecLabel ?? "unknown")")
            if self.camera.capabilities[.livePreview] != .confirmed {
                self.camera.capabilities[.livePreview] = .confirmed
                self.onCameraUpdated(self.camera)
            }
        }
        liveVideo.onStreamRecoveredFromStall = { [weak self] in
            guard let self, self.generation == myGen else { return }
            self.liveViewRecoveryAttempts = 0
            self.log("livePreview recovered from stall codec=\(self.liveVideo.codecLabel ?? "unknown")")
        }
        if usesContinuousWarmPreview {
            if !liveVideo.isWarmDecodingActive {
                liveVideo.startWarmDecoding()
            }
            liveVideo.setPresentationActive(true)
            attachVideoCallbacks(on: handle, generation: myGen)
            if liveVideo.policy.canPresentVideo {
                let currentNow = now()
                // Never send preview commands to Pocket 3 while recording, while recording state
                // is unknown, while a command/test is in flight, when its warm hardware decoder
                // is already outputting decoded frames, or faster than the shared 8 s / 3-attempt
                // priming rate limit.
                let withinCooldown = lastLiveViewEnableAt.map { (currentNow - $0) < .seconds(8) } ?? false
                let canColdStart = canSendLiveViewCommand()
                    && !liveVideo.hasWarmDecodedOutput
                    && warmPrimeAttempts < 3
                    && !withinCooldown
                if canColdStart {
                    warmPrimeAttempts += 1
                    lastLiveViewEnableAt = currentNow
                    handle.startLiveView(model: resolvedModel)
                    log("livePreview started \(warmPrimeAttempts)/3 receiver=0x41 (warmVT cold)")
                } else {
                    log("livePreview presentation attached (warmVT warmOut=\(liveVideo.hasWarmDecodedOutput) rec=\(telemetry.recording))")
                }
            }
            return
        }

        liveVideo.activate()
        attachVideoCallbacks(on: handle, generation: myGen)
        maybeStartNonWarmLiveView(on: handle, reason: "wireLivePreview")
    }

    private func maybeStartNonWarmLiveView(on handle: any DJIDatalinkHandle, reason: String) {
        guard !usesContinuousWarmPreview,
              isLivePreviewRequested,
              liveVideo.policy.canPresentVideo,
              !handle.isClosed
        else { return }

        // Apply the same recording/in-flight/playback safety gate used on Pocket 3 so `09/A8` is
        // NEVER fired while recording, while recording state is unknown/transitional, in playback,
        // during media browse hold, or while any command/test is in flight, AND never resend `09/A8`
        // once the camera live stream is already enabled on this datalink (preventing redundant GOP
        // resets across UI toggles).
        let canStartCameraStream = !isCameraLiveStreamEnabled && canSendLiveViewCommand()
        if canStartCameraStream {
            isCameraLiveStreamEnabled = true
            lastLiveViewEnableAt = now()
            handle.startLiveView(model: resolvedModel)
            log("livePreview started receiver=0x\(String(resolvedModel.liveViewEnableReceiver, radix: 16)) (\(reason))")
        } else {
            log("livePreview presentation attached (\(reason) streamEnabled=\(isCameraLiveStreamEnabled) rec=\(telemetry.recording))")
        }
    }

    /// Validates `targetFormat` against camera-advertised `camcap_video_format` pairs.
    /// - When `requireAdvertisedTable` is `true` (preset `0x02/0x18` writes), requires a non-empty
    ///   advertised `camcap_video_format` table containing `targetFormat` so bodies without a static
    ///   fallback table (such as Pocket 4 Pro) never receive unverified format bursts.
    /// - When `requireAdvertisedTable` is `false` (FPS alignment), falls back to OpenCine's
    ///   `videoFormatFallbacks` when `camcap_video_format` has not yet arrived.
    private func videoFormatRejectionReason(
        for targetFormat: VideoFormat,
        mode: ShootingMode,
        actionDescription: String,
        requireAdvertisedTable: Bool
    ) -> String? {
        let profile = resolvedModel.captureProfile ?? DJICaptureCapabilityProfile.make(for: resolvedModel)
        let advertisedFormats = controlPort.rawStatus.availableVideoFormats
        if !advertisedFormats.isEmpty {
            guard advertisedFormats.contains(targetFormat) else {
                return "\(camera.nickname) does not support \(targetFormat.resolution.label) \(targetFormat.frameRate.fps)p in its current mode."
            }
            return nil
        }
        if requireAdvertisedTable {
            return "\(camera.nickname) has not advertised supported video formats (camcap_video_format) yet; wait before \(actionDescription)."
        }
        if let fallbackFormats = profile.videoFormatFallbacks[mode] {
            guard fallbackFormats.contains(targetFormat) else {
                return "\(camera.nickname) does not support \(targetFormat.resolution.label) \(targetFormat.frameRate.fps)p in its current mode."
            }
            return nil
        }
        if mode == .slowMo || mode == .timeLapse {
            return "Switch \(camera.nickname) to Video mode before \(actionDescription)."
        }
        return nil
    }

    /// Pushes a saved resolution/FPS/color preset to an idle connected camera after validating the
    /// format against advertised `camcap_video_format` and waits for camera ACK replies (`0x00`) on
    /// both `0x02/0x18` and `0x02/0x42`. Keeps requested values separate from camera-reported
    /// `telemetry` and `lastAppliedPresetName` until fresh `cam_video_param_v2` + `cam_image_effect`
    /// readback confirms.
    @discardableResult
    public func applyPreset(_ preset: CameraPreset) async -> Bool {
        await applyPresetOutcome(preset).wasAccepted
    }

    /// Applies a saved preset and distinguishes fresh readback confirmation (`.confirmed`) from
    /// `0x00` ACK acceptance awaiting telemetry (`.acceptedAwaitingReadback`).
    @discardableResult
    public func applyPresetOutcome(_ preset: CameraPreset) async -> DJISettingWriteOutcome {
        let startGen = generation
        guard hasHealthyDatalink else {
            let reason = "\(camera.nickname) is not connected."
            lastError = reason
            return .rejected(reason)
        }
        guard !isCommandInFlight, !isControlCommandInFlight, !isTestingCapabilities,
              !isMediaBrowseHoldingCamera, !isInPlaybackMode, !isPlaybackExitUncertain,
              !isFormatPokeInFlight, !hasUnresolvedFormatPoke
        else {
            let reason: String
            if hasUnresolvedFormatPoke || isFormatPokeInFlight {
                reason = "\(camera.nickname) preview format recovery is unresolved; wait for format confirmation."
            } else if isMediaBrowseHoldingCamera || isInPlaybackMode || isPlaybackExitUncertain {
                reason = "\(camera.nickname) cannot change preset while in playback mode."
            } else {
                reason = "\(camera.nickname) is busy with another command."
            }
            lastError = reason
            return .rejected(reason)
        }
        guard telemetry.recording.isConfirmedStopped else {
            let reason = "Stop \(camera.nickname) before changing resolution, frame rate, or color profile."
            lastError = reason
            return .rejected(reason)
        }

        let resolution: VideoResolution = switch preset.resolution {
        case .p1080: .p1080
        case .p4K: .p4K
        }
        guard let fps = VideoFrameRate.fromFps(preset.frameRate.rawValue) else {
            let reason = "Unsupported target frame rate \(preset.frameRate.label)."
            lastError = reason
            appendLog(command: "applyPreset", stage: "unsupported-format", startedAt: now(), detail: preset.summary)
            return .rejected(reason)
        }
        let color: ColorMode = switch preset.colorMode {
        case .normal: .normal
        case .normal10: .normal10
        case .dLogM: .dLogM
        case .hdr: .hdr
        }

        let profile = resolvedModel.captureProfile ?? DJICaptureCapabilityProfile.make(for: resolvedModel)
        let supportedColors = CamCapColorMode.wheel(
            available: controlPort.rawStatus.availableColorModes,
            order: profile.labels.colorModes ?? []
        )
        if !supportedColors.isEmpty && !supportedColors.contains(color) {
            let reason = "\(camera.nickname) (\(resolvedModel.name)) does not support \(preset.colorMode.label)."
            lastError = reason
            appendLog(command: "applyPreset", stage: "unsupported-color", startedAt: now(), detail: preset.summary)
            return .rejected(reason)
        }

        let mode = controlPort.currentShootingMode ?? .video
        let targetFormat = VideoFormat(resolution: resolution, frameRate: fps)
        if let formatRejection = videoFormatRejectionReason(
            for: targetFormat,
            mode: mode,
            actionDescription: "applying \(preset.name)",
            requireAdvertisedTable: true
        ) {
            lastError = formatRejection
            appendLog(command: "applyPreset", stage: "unsupported-format", startedAt: now(), detail: preset.summary)
            return .rejected(formatRejection)
        }

        // Reserve pre-roll write ownership across both format and color writes so Start All,
        // concurrent presets, and preview recovery cannot interleave, WITHOUT blocking Stop Recording.
        beginPreRollWrite()
        defer { endPreRollWrite() }

        let startedAt = now()
        let formatRevBefore = readbackRevisions.videoFormat

        let formatFrame = Commands.setVideoFormat(
            resolution: resolution,
            frameRate: fps,
            shootingMode: mode
        )
        let formatOutcome = await sendSettingAndAwaitReply(
            formatFrame,
            expectedGeneration: startGen
        )
        guard case .accepted = formatOutcome else {
            let reason = formatOutcome.description
            appendLog(command: "applyPreset(format)", stage: reason, startedAt: startedAt, detail: preset.name)
            let msg = "\(camera.nickname) rejected format change (\(reason))."
            lastError = msg
            return .rejected(msg)
        }

        // Re-check recording/playback/generation guards before sending the second frame.
        guard generation == startGen,
              !isTestingCapabilities,
              !isMediaBrowseHoldingCamera,
              !isInPlaybackMode,
              !isPlaybackExitUncertain,
              telemetry.recording.isConfirmedStopped,
              hasOpenDatalink
        else {
            let msg = "\(camera.nickname) state changed after format change; color profile skipped."
            lastError = msg
            return .rejected(msg)
        }

        // Capture color readback baseline IMMEDIATELY before transmitting 0x02/0x42 so an earlier
        // color push during the format wait cannot falsely confirm the color write.
        let colorRevBefore = readbackRevisions.colorMode
        let colorFrame = Commands.setColorMode(color, model: resolvedModel)
        let colorOutcome = await sendSettingAndAwaitReply(
            colorFrame,
            expectedGeneration: startGen
        )
        guard case .accepted = colorOutcome else {
            let reason = colorOutcome.description
            appendLog(command: "applyPreset(color)", stage: reason, startedAt: startedAt, detail: preset.name)
            let msg = "\(camera.nickname) applied format, but color profile failed (\(reason))."
            lastError = msg
            return .rejected(msg)
        }

        let sawFreshFormat = readbackRevisions.videoFormat != formatRevBefore
            && controlPort.rawStatus.videoFormat == targetFormat
        let sawFreshColor = readbackRevisions.colorMode != colorRevBefore
            && controlPort.rawStatus.colorMode == color
        lastError = nil
        if sawFreshFormat && sawFreshColor {
            pendingPresetConfirmation = nil
            lastAppliedPresetName = preset.name
            updateRequestedControlState {
                $0.presetName = nil
                $0.videoFormat = nil
                $0.colorMode = nil
            }
            appendLog(command: "applyPreset", stage: "confirmed", startedAt: startedAt, detail: preset.summary)
            return .confirmed
        } else {
            // Do NOT overwrite camera-reported telemetry or claim preset confirmation on 0x00 ACK alone.
            pendingPresetConfirmation = PendingPresetConfirmation(
                name: preset.name,
                format: targetFormat,
                color: color,
                sawFormatReadback: sawFreshFormat,
                sawColorReadback: sawFreshColor
            )
            updateRequestedControlState {
                $0.presetName = preset.name
                $0.videoFormat = sawFreshFormat ? nil : targetFormat
                $0.colorMode = sawFreshColor ? nil : color
            }
            appendLog(command: "applyPreset", stage: "acceptedAwaitingReadback", startedAt: startedAt, detail: preset.summary)
            return .acceptedAwaitingReadback
        }
    }

    /// Changes ONLY the recording frame rate (`0x02/0x18`) while preserving the camera's current
    /// reported resolution and leaving color profile (`0x02/0x42`) untouched. Strictly blocked
    /// unless confirmed stopped and current resolution is known.
    @discardableResult
    public func setFrameRate(_ targetFPS: PresetFrameRate) async -> Bool {
        await setFrameRateOutcome(targetFPS).wasAccepted
    }

    /// Changes recording frame rate and distinguishes fresh readback confirmation (`.confirmed`),
    /// ACK awaiting readback (`.acceptedAwaitingReadback`), and rejection/contradiction (`.rejected`).
    @discardableResult
    public func setFrameRateOutcome(_ targetFPS: PresetFrameRate) async -> DJISettingWriteOutcome {
        let startGen = generation
        guard hasHealthyDatalink else {
            let reason = "\(camera.nickname) is not connected."
            lastError = reason
            return .rejected(reason)
        }
        guard !isCommandInFlight, !isControlCommandInFlight, !isTestingCapabilities,
              !isMediaBrowseHoldingCamera, !isInPlaybackMode, !isPlaybackExitUncertain,
              !isFormatPokeInFlight, !hasUnresolvedFormatPoke
        else {
            let reason: String
            if hasUnresolvedFormatPoke || isFormatPokeInFlight {
                reason = "\(camera.nickname) preview format recovery is unresolved; wait for format confirmation."
            } else if isMediaBrowseHoldingCamera || isInPlaybackMode || isPlaybackExitUncertain {
                reason = "\(camera.nickname) cannot change preset while in playback mode."
            } else {
                reason = "\(camera.nickname) is busy with another command."
            }
            lastError = reason
            return .rejected(reason)
        }
        guard telemetry.recording.isConfirmedStopped else {
            let reason = "Stop \(camera.nickname) before changing frame rate."
            lastError = reason
            return .rejected(reason)
        }
        guard let currentResolution = controlPort.rawStatus.videoFormat?.resolution
                ?? controlPort.rawStatus.videoResolution
        else {
            let reason = "\(camera.nickname) current resolution is unknown; cannot change FPS safely."
            lastError = reason
            return .rejected(reason)
        }
        guard let wireFPS = VideoFrameRate.fromFps(targetFPS.rawValue) else {
            let reason = "Unsupported target frame rate \(targetFPS.label)."
            lastError = reason
            return .rejected(reason)
        }
        let mode = controlPort.currentShootingMode ?? .video
        let targetFormat = VideoFormat(resolution: currentResolution, frameRate: wireFPS)
        if let rejection = videoFormatRejectionReason(
            for: targetFormat,
            mode: mode,
            actionDescription: "aligning to \(targetFPS.label)",
            requireAdvertisedTable: false
        ) {
            lastError = rejection
            return .rejected(rejection)
        }

        beginPreRollWrite()
        defer { endPreRollWrite() }

        let startedAt = now()
        let formatRevBefore = readbackRevisions.videoFormat
        let formatFrame = Commands.setVideoFormat(
            resolution: currentResolution,
            frameRate: wireFPS,
            shootingMode: mode
        )
        let outcome = await sendSettingAndAwaitReply(formatFrame, expectedGeneration: startGen)
        guard case .accepted = outcome else {
            let reason = outcome.description
            appendLog(command: "setFrameRate", stage: reason, startedAt: startedAt, detail: targetFPS.label)
            let msg = "\(camera.nickname) rejected \(targetFPS.label) change (\(reason))."
            lastError = msg
            return .rejected(msg)
        }

        let sawFreshFormatReadback = readbackRevisions.videoFormat != formatRevBefore
        if sawFreshFormatReadback {
            if controlPort.rawStatus.videoFormat == targetFormat {
                lastError = nil
                updateRequestedControlState {
                    $0.frameRate = nil
                    $0.videoFormat = nil
                }
                appendLog(
                    command: "setFrameRate",
                    stage: "confirmed",
                    startedAt: startedAt,
                    detail: "\(currentResolution.label) \(targetFPS.label)"
                )
                return .confirmed
            } else {
                // Fresh contradictory readback arrived (e.g. camera stayed on 25p): preserve camera
                // truth in telemetry/rawStatus and surface the mismatch honestly.
                updateRequestedControlState {
                    $0.frameRate = nil
                    $0.videoFormat = nil
                }
                let reportedDesc = controlPort.rawStatus.videoFormat?.chipLabel
                    ?? telemetry.frameRate.map { "\(Int($0.rounded()))p" }
                    ?? "unknown format"
                let msg = "\(camera.nickname) reported \(reportedDesc) instead of requested \(targetFPS.label)."
                lastError = msg
                appendLog(command: "setFrameRate", stage: "readbackMismatch", startedAt: startedAt, detail: msg)
                return .rejected(msg)
            }
        }

        lastError = nil
        updateRequestedControlState {
            $0.frameRate = targetFPS
            $0.videoFormat = targetFormat
        }
        // No fresh `cam_video_param_v2` arrived yet: clear stale pre-alignment FPS (in both
        // rawStatus and telemetry) so Start All never logs the stale pre-alignment rate and
        // unrelated battery frames cannot resurrect it before fresh readback arrives.
        if let currentFPS = telemetry.frameRate,
           abs(currentFPS - Double(targetFPS.rawValue)) > FrameRateAudit.matchTolerance
        {
            controlPort.rawStatus.videoFormat = nil
            controlPort.rawStatus.fps = 0
            controlPort.rawStatus.videoResolution = currentResolution
            var cleared = telemetry
            cleared.frameRate = nil
            setTelemetry(cleared)
        }
        appendLog(
            command: "setFrameRate",
            stage: "acceptedAwaitingReadback",
            startedAt: startedAt,
            detail: "\(currentResolution.label) \(targetFPS.label)"
        )
        return .acceptedAwaitingReadback
    }

    /// Switches to a specific physical optical lens stop (`0x02/0xB8`), validating capability
    /// availability for the active shooting mode and resolution and awaiting camera ACK (`0x00`).
    /// Never disrupts or blocks active recording; rejects unsupported stops without wire traffic.
    @discardableResult
    public func selectOpticalLens(_ lens: OpticalLens) async -> Bool {
        let startGen = generation
        let startedAt = now()
        let profile = opticalLensProfile

        guard profile.isMultiLens else {
            let reason = "\(camera.nickname) has a single fixed optical lens."
            lastError = reason
            appendLog(command: "selectOpticalLens", stage: "rejected", startedAt: startedAt, detail: reason)
            return false
        }
        guard let canonicalLens = profile.matchingLens(for: lens) else {
            let reason = "\(camera.nickname) does not have a \(lens.displayLabel) optical lens."
            lastError = reason
            appendLog(command: "selectOpticalLens", stage: "rejected", startedAt: startedAt, detail: lens.displayLabel)
            return false
        }
        if case .unavailable(let reason) = profile.availability(of: canonicalLens, in: opticalCaptureContext) {
            lastError = "\(camera.nickname): \(reason)"
            appendLog(
                command: "selectOpticalLens",
                stage: "rejected",
                startedAt: startedAt,
                detail: "\(canonicalLens.displayLabel) (\(reason))"
            )
            return false
        }
        if let blockReason = profile.zoomWriteBlockReason(in: opticalCaptureContext) {
            lastError = "\(camera.nickname): \(blockReason)"
            appendLog(
                command: "selectOpticalLens",
                stage: "rejected",
                startedAt: startedAt,
                detail: "\(canonicalLens.displayLabel) (\(blockReason))"
            )
            return false
        }
        guard !isZoomCommandInFlight, pendingShotPresetID == nil else {
            lastError = "\(camera.nickname) is already switching zoom, lens, or recalling a shot."
            appendLog(command: "selectOpticalLens", stage: "notSent", startedAt: startedAt, detail: "zoom/recall command in flight")
            return false
        }
        guard hasHealthyDatalink else {
            lastError = "\(camera.nickname) is not connected."
            appendLog(command: "selectOpticalLens", stage: "notSent", startedAt: startedAt, detail: "not connected")
            return false
        }
        guard !isInPlaybackMode, !isPlaybackExitUncertain, !isMediaBrowseHoldingCamera else {
            lastError = "\(camera.nickname) cannot switch lenses while in playback mode."
            appendLog(command: "selectOpticalLens", stage: "rejected", startedAt: startedAt, detail: "in playback")
            return false
        }
        guard canonicalLens.zoomFactor.isFinite, canonicalLens.zoomFactor >= CamFov.minFactor else {
            let reason = "\(camera.nickname) cannot address \(canonicalLens.displayLabel) over DJI zoom control."
            lastError = reason
            appendLog(command: "selectOpticalLens", stage: "rejected", startedAt: startedAt, detail: canonicalLens.displayLabel)
            return false
        }

        zoomCommandToken &+= 1
        let myZoomToken = zoomCommandToken
        isZoomCommandInFlight = true
        pendingOpticalLensID = canonicalLens.id
        pendingZoomStopID = canonicalLens.id
        defer {
            if zoomCommandToken == myZoomToken {
                isZoomCommandInFlight = false
                pendingOpticalLensID = nil
                pendingZoomStopID = nil
            }
        }

        let priorZoomRevision = zoomTelemetryRevision
        let frame = Commands.setZoom(factor: canonicalLens.zoomFactor)
        let outcome = await sendSettingAndAwaitReply(
            frame,
            expectedGeneration: startGen,
            timeout: settingReplyTimeout
        )
        // Ignore retired connections so a drop/reconnect error set by `scheduleReconnect` is never overwritten.
        guard generation == startGen, zoomCommandToken == myZoomToken else {
            return false
        }
        guard case .accepted = outcome else {
            let reason = outcome.description
            appendLog(command: "selectOpticalLens", stage: reason, startedAt: startedAt, detail: canonicalLens.displayLabel)
            lastError = "\(camera.nickname) lens switch to \(canonicalLens.displayLabel) failed (\(reason))."
            return false
        }

        if zoomTelemetryRevision != priorZoomRevision, let reported = controlPort.rawStatus.zoomFactor {
            currentZoomFactor = reported
            hasReportedZoomFactor = true
            updateRequestedControlState {
                $0.opticalLensID = nil
                $0.zoomFactor = nil
            }
            let matchedTarget = doesReportedZoom(
                reported,
                matchTargetFactor: canonicalLens.zoomFactor,
                targetLens: canonicalLens
            )
            if matchedTarget {
                if camera.capabilities[.switchLensOrZoom] != .confirmed {
                    camera.capabilities[.switchLensOrZoom] = .confirmed
                    onCameraUpdated(camera)
                }
                appendLog(command: "selectOpticalLens", stage: "confirmed", startedAt: startedAt, detail: canonicalLens.displayLabel)
            } else {
                appendLog(
                    command: "selectOpticalLens",
                    stage: "readbackMismatch",
                    startedAt: startedAt,
                    detail: String(format: "%@ (reported %.1fx)", canonicalLens.displayLabel, reported)
                )
            }
        } else {
            // Keep requested lens separate from camera-reported zoom/lens telemetry until fresh
            // `cam_lens_state` / `cam_fov` readback arrives.
            hasPendingZoomCapabilityConfirmation = true
            updateRequestedControlState {
                $0.opticalLensID = canonicalLens.id
                $0.zoomFactor = canonicalLens.zoomFactor
            }
            appendLog(command: "selectOpticalLens", stage: "acceptedAwaitingReadback", startedAt: startedAt, detail: canonicalLens.displayLabel)
        }
        pendingActiveShotPreset = nil
        activeShotPresetID = nil
        lastError = nil
        return true
    }

    /// Selects any optical or digital zoom stop derived from `featureProfile`, validating
    /// availability (mode, resolution, color, firmware, and playback/recording safety) without
    /// disrupting active recording.
    @discardableResult
    public func selectZoomStop(_ stop: CameraZoomStopOption) async -> Bool {
        let zoomCaps = featureProfile.lensAndZoom
        guard zoomCaps.zoomWriteSupport.isInteractive else {
            let reason = zoomCaps.zoomWriteSupport.detailText
                ?? "\(camera.nickname) does not support remote zoom writes."
            lastError = "\(camera.nickname): \(reason)"
            return false
        }
        if let blockReason = zoomCaps.writeBlockReason {
            lastError = "\(camera.nickname): \(blockReason)"
            return false
        }
        guard let matchedStop = zoomCaps.stops.first(where: { $0.id == stop.id })
            ?? zoomCaps.matchingStop(forZoomFactor: stop.zoomFactor)
        else {
            lastError = "\(camera.nickname) does not offer \(stop.displayLabel)."
            return false
        }
        guard matchedStop.isAvailable else {
            let reason = matchedStop.unavailableReason ?? "\(matchedStop.displayLabel) is currently unavailable."
            lastError = "\(camera.nickname): \(reason)"
            return false
        }
        if matchedStop.isOpticalNative, opticalLensProfile.isMultiLens, let opticalLens = matchedStop.opticalLens {
            return await selectOpticalLens(opticalLens)
        }
        return await setZoom(factor: matchedStop.zoomFactor)
    }

    /// Sends a live zoom factor (`0x02/0xB8`) on zoom-capable bodies and confirms the camera reply
    /// before marking zoom supported or updating the displayed stop. Safe while recording or stopped.
    @discardableResult
    public func setZoom(factor: Double) async -> Bool {
        let startGen = generation
        if let blockReason = opticalLensProfile.zoomWriteBlockReason(in: opticalCaptureContext) {
            lastError = "\(camera.nickname): \(blockReason)"
            return false
        }
        let allowedStops = supportedZoomStops
        guard let maxAllowed = allowedStops.max(), maxAllowed > 1.0 else {
            lastError = "\(camera.nickname) does not allow remote zoom in its current mode."
            return false
        }
        guard !isZoomCommandInFlight, pendingShotPresetID == nil else {
            lastError = "\(camera.nickname) is already switching zoom, lens, or recalling a shot."
            return false
        }
        guard hasHealthyDatalink else {
            lastError = "\(camera.nickname) is not connected."
            return false
        }
        guard !isInPlaybackMode, !isPlaybackExitUncertain, !isMediaBrowseHoldingCamera else {
            lastError = "\(camera.nickname) cannot zoom while in playback mode."
            return false
        }
        guard factor.isFinite else { return false }
        let clamped = min(maxAllowed, max(1.0, factor))
        let baselineZoom = reportedZoomFactor
        let feedbackSeqBeforeSend = zoomFeedbackSequence
        let startedAt = now()

        zoomCommandToken &+= 1
        let myZoomToken = zoomCommandToken
        isZoomCommandInFlight = true
        let pendingStop = featureProfile.lensAndZoom.matchingStop(forZoomFactor: clamped)
        pendingZoomStopID = pendingStop?.id ?? CameraZoomStopOption.digitalID(forZoomFactor: clamped)
        defer {
            if zoomCommandToken == myZoomToken {
                isZoomCommandInFlight = false
                pendingZoomStopID = nil
            }
        }

        let priorZoomRevision = zoomTelemetryRevision
        let frame = Commands.setZoom(factor: clamped)
        let outcome = await sendSettingAndAwaitReply(
            frame,
            expectedGeneration: startGen,
            timeout: settingReplyTimeout
        )
        // Ignore retired connections so a drop/reconnect error set by `scheduleReconnect` is never overwritten.
        guard generation == startGen, zoomCommandToken == myZoomToken else {
            return false
        }
        guard case .accepted = outcome else {
            let reason = outcome.description
            appendLog(command: "setZoom", stage: reason, startedAt: startedAt, detail: String(format: "%.1fx", clamped))
            lastError = "\(camera.nickname) zoom failed (\(reason))."
            return false
        }
        // Keep `currentZoomFactor`, `reportedZoomFactor`, and `hasReportedZoomFactor` strictly
        // tied to live camera feedback (`cam_fov`/`cam_lens_state`) so a `0x00` ACK alone never
        // overwrites observed lens/zoom telemetry before fresh readback arrives.
        let currentMaxAllowed = supportedZoomStops.max()
        let zoomLogStage: String
        let zoomLogDetail: String
        let requestedLens = opticalLensProfile.isMultiLens
            ? opticalLensProfile.activeLens(forZoomFactor: clamped)
            : nil
        if zoomTelemetryRevision != priorZoomRevision,
           let reported = controlPort.rawStatus.zoomFactor,
           let currentMaxAllowed,
           reported <= currentMaxAllowed + 0.05
        {
            currentZoomFactor = reported
            reportedZoomFactor = reported
            hasReportedZoomFactor = true
            updateRequestedControlState {
                $0.zoomFactor = nil
                $0.opticalLensID = nil
            }
            let matchedTarget = doesReportedZoom(
                reported,
                matchTargetFactor: clamped,
                targetLens: requestedLens
            )
            if matchedTarget {
                if camera.capabilities[.switchLensOrZoom] != .confirmed {
                    camera.capabilities[.switchLensOrZoom] = .confirmed
                    onCameraUpdated(camera)
                }
                zoomLogStage = "confirmed"
                zoomLogDetail = String(format: "%.1fx", reported)
            } else {
                zoomLogStage = "readbackMismatch"
                zoomLogDetail = String(format: "requested %.1fx, reported %.1fx", clamped, reported)
            }
        } else {
            hasPendingZoomCapabilityConfirmation = true
            updateRequestedControlState {
                $0.zoomFactor = clamped
                $0.opticalLensID = requestedLens?.id
            }
            zoomLogStage = "acceptedAwaitingReadback"
            zoomLogDetail = String(format: "%.1fx", clamped)
        }
        pendingActiveShotPreset = nil
        activeShotPresetID = nil
        if let baselineZoom, generation == startGen {
            let sawFreshFeedback = zoomFeedbackSequence > feedbackSeqBeforeSend
            if sawFreshFeedback, let live = reportedZoomFactor, abs(live - baselineZoom) >= 0.25 {
                lastAcceptedZoomRequest = nil
            } else {
                lastAcceptedZoomRequest = AcceptedZoomRequest(
                    baselineFactor: baselineZoom,
                    requestedFactor: clamped,
                    observedFeedbackAfterAck: sawFreshFeedback
                )
            }
        }
        lastError = nil
        appendLog(
            command: "setZoom",
            stage: zoomLogStage,
            startedAt: startedAt,
            detail: zoomLogDetail
        )
        return true
    }

    private var settingReplyTimeout: Duration {
        timing.wireTimeout > .zero ? min(.seconds(2), timing.wireTimeout) : .seconds(2)
    }

    private var hasOpenDatalink: Bool {
        guard let handle = datalink else { return false }
        return !handle.isClosed
    }

    private var hasHealthyDatalink: Bool {
        guard let handle = datalink else { return false }
        return !handle.isClosed && handle.isFlowHealthy
    }

    internal enum SettingReplyOutcome {
        case accepted(payload: [UInt8])
        case refused(String, statusCode: UInt8? = nil)
        case timedOut
        case notSent

        var description: String {
            switch self {
            case .accepted: "accepted"
            case .refused(let msg, _): "refused: \(msg)"
            case .timedOut: "timed out"
            case .notSent: "not sent"
            }
        }
    }

    internal var currentGeneration: Int { generation }
    internal var hasOpenDatalinkForControls: Bool { hasOpenDatalink }
    internal var hasHealthyDatalinkForControls: Bool { hasHealthyDatalink }
    internal var controlReplyTimeout: Duration { timing.controlReplyTimeout }
    internal var gimbalNudgeDuration: Duration { timing.gimbalNudgeDuration }
    internal var trackingAcquireTimeout: Duration { timing.trackingAcquireTimeout }
    internal var trackingPollInterval: Duration { timing.trackingPollInterval }

    internal var rawCameraStatus: CameraStatus {
        get { controlPort.rawStatus }
        set { controlPort.rawStatus = newValue }
    }

    internal func setControlCommandInFlight(_ inFlight: Bool) {
        isControlCommandInFlight = inFlight
    }

    private func syncCommandInFlightFlag() {
        isCommandInFlight = isRecordingCommandInFlight || preRollWriteInFlightCount > 0
    }

    private func beginPreRollWrite() {
        preRollWriteInFlightCount += 1
        syncCommandInFlightFlag()
    }

    private func endPreRollWrite() {
        preRollWriteInFlightCount = max(0, preRollWriteInFlightCount - 1)
        syncCommandInFlightFlag()
    }

    internal func beginControlExecution(holdsRecordingLock: Bool) {
        isControlCommandInFlight = true
        if holdsRecordingLock {
            beginPreRollWrite()
        }
    }

    internal func endControlExecution(holdsRecordingLock: Bool) {
        isControlCommandInFlight = false
        if holdsRecordingLock {
            endPreRollWrite()
        }
    }

    internal func recordControlError(_ message: String?) {
        controlError = message
    }

    internal func clearControlError() {
        controlError = nil
    }

    internal func nextTrackingBoxID() -> UInt16 {
        let id = trackingBoxSequence
        trackingBoxSequence = trackingBoxSequence == UInt16.max ? 1 : trackingBoxSequence + 1
        return id
    }

    internal func setConfirmedTracking(active: Bool, box: TrackingBox?) {
        var next = controlState
        next.trackingActive = active
        next.trackingSearching = false
        next.trackingBox = active ? box : nil
        if next != controlState {
            controlState = next
        }
    }

    internal func beginTrackingSearch(requestedBox: TrackingBox) {
        activeTrackingPollDeadlines.removeAll()
        trackingClearedAt = nil
        lastTrackingPushAt = nil
        trackingRequestedBox = requestedBox
        trackingRequestedAt = dateNow()
        var next = controlState
        next.trackingSearching = true
        next.trackingActive = false
        next.trackingBox = nil
        if next != controlState {
            controlState = next
        }
    }

    internal func markTrackingLockedFromPoll(box: TrackingBox?) {
        let nowDate = dateNow()
        guard TrackingClearPolicy.shouldApplyLivePush(operatorClearedAt: trackingClearedAt, now: nowDate) else {
            return
        }
        if let box, let requested = trackingRequestedBox {
            let elapsed = trackingRequestedAt.map { nowDate.timeIntervalSince($0) }
            guard TrackingStartPolicy.accepts(box, requested: requested, secondsSinceRequest: elapsed) else {
                return
            }
        }
        let resolvedBox = box ?? trackingRequestedBox ?? controlState.trackingBox
        // Keep `lastTrackingPushAt` reserved strictly for live `0x02/0x89` pushes so poll-only
        // locks are not falsely dropped by `TrackingClearPolicy.pushSilence` between keepalives.
        // Keep `trackingRequestedBox` / `trackingRequestedAt` active until `TrackingStartPolicy.settle`.
        trackingClearedAt = nil
        setConfirmedTracking(active: true, box: resolvedBox)
        confirmCapability(.builtInTracking)
    }

    internal func markTrackingClearedByOperator() {
        activeTrackingPollDeadlines.removeAll()
        trackingClearedAt = dateNow()
        lastTrackingPushAt = nil
        trackingRequestedBox = nil
        trackingRequestedAt = nil
        setConfirmedTracking(active: false, box: nil)
    }

    internal func markTrackingIdle() {
        activeTrackingPollDeadlines.removeAll()
        lastTrackingPushAt = nil
        trackingRequestedBox = nil
        trackingRequestedAt = nil
        setConfirmedTracking(active: false, box: nil)
    }

    /// Drops an active tracking lock if `0x02/0x89` pushes have gone silent past
    /// `TrackingClearPolicy.pushSilence`.
    internal func expireStaleTrackingIfNeeded() {
        guard controlState.trackingActive,
              TrackingClearPolicy.shouldDropForSilence(lastPush: lastTrackingPushAt, now: dateNow())
        else { return }
        markTrackingIdle()
    }

    internal func setConfirmedFOV(_ fov: FovSetting) {
        var next = controlState
        next.fov = fov
        if next != controlState {
            controlState = next
        }
    }

    internal func setConfirmedGimbalMode(_ mode: GimbalMode) {
        switch mode {
        case .follow:
            controlPort.rawStatus.gimbalModeFamily = .follow
            controlPort.rawStatus.gimbalParams = GimbalParamState(
                tiltLock: .unlocked,
                speed: controlPort.rawStatus.gimbalParams?.speed ?? controlState.gimbalSpeed
            )
        case .tiltLocked:
            controlPort.rawStatus.gimbalModeFamily = .follow
            controlPort.rawStatus.gimbalParams = GimbalParamState(
                tiltLock: .locked,
                speed: controlPort.rawStatus.gimbalParams?.speed ?? controlState.gimbalSpeed
            )
        case .fpv:
            controlPort.rawStatus.gimbalModeFamily = .fpv
        case .directionLock:
            controlPort.rawStatus.gimbalModeFamily = .directionLock
        }
        lastObservedGimbalModeFamily = controlPort.rawStatus.gimbalModeFamily
        var next = controlState
        next.gimbalMode = mode
        if next != controlState {
            controlState = next
        }
    }

    internal func setConfirmedGimbalSpeed(_ speed: GimbalSpeed) {
        let tilt = controlPort.rawStatus.gimbalParams?.tiltLock
            ?? (controlState.gimbalMode == .tiltLocked ? .locked : .unlocked)
        controlPort.rawStatus.gimbalParams = GimbalParamState(tiltLock: tilt, speed: speed)
        var next = controlState
        next.gimbalSpeed = speed
        if next != controlState {
            controlState = next
        }
    }

    internal func confirmCapability(_ capability: CameraCapability) {
        if camera.capabilities[capability] != .confirmed {
            camera.capabilities[capability] = .confirmed
            onCameraUpdated(camera)
        }
    }

    internal func updateRequestedControlState(_ mutate: (inout DJIRequestedControlState) -> Void) {
        var next = requestedControlState
        mutate(&next)
        if next != requestedControlState {
            requestedControlState = next
        }
    }

    internal func syncControlStateFromRawStatus() {
        controlStateSyncCount &+= 1
        let next = DJICameraControlState.from(
            status: controlPort.rawStatus,
            model: cachedResolvedModel,
            previous: controlState
        )
        if next != controlState {
            controlState = next
        }
    }

    internal func sendControlFrameNoAck(
        _ frame: Duml.Frame,
        expectedGeneration: Int,
        allowDuringMediaBrowse: Bool = false
    ) -> UInt16? {
        guard generation == expectedGeneration,
              allowDuringMediaBrowse || !isMediaBrowseHoldingCamera
        else { return nil }
        return datalink?.send(frame)
    }

    internal func sendControlFrameAndAwaitReply(
        _ frame: Duml.Frame,
        expectedGeneration: Int,
        timeout: Duration? = nil
    ) async -> SettingReplyOutcome {
        await sendSettingAndAwaitReply(
            frame,
            expectedGeneration: expectedGeneration,
            timeout: timeout ?? timing.controlReplyTimeout
        )
    }

    internal func appendControlLog(
        command: String,
        stage: String,
        startedAt: MonotonicInstant,
        detail: String? = nil
    ) {
        appendLog(command: command, stage: stage, startedAt: startedAt, detail: detail)
    }

    internal func controlNow() -> MonotonicInstant { now() }

    internal func controlSleep(_ duration: Duration) async throws {
        try await sleep(duration)
    }

    // MARK: - Auditorium Stealth Mode (Tally LED & System Beep Mute — pre-roll only)

    /// Sets camera-body Tally LED state (`Off` / `On`) over verified DJI DUML bytes.
    /// Strictly pre-roll only (`telemetry.recording == .stopped`); never emits unverified bytes.
    @discardableResult
    public func setTallyLED(_ state: DJITallyLEDState) async -> DJIStealthOutcome {
        await applyStealthSetting(.tallyLED(state))
    }

    /// Sets camera-body system beep / prompt volume over verified DJI DUML bytes.
    /// Strictly pre-roll only (`telemetry.recording == .stopped`); never emits unverified bytes.
    @discardableResult
    public func setBeepVolume(_ state: DJIBeepVolumeState) async -> DJIStealthOutcome {
        await applyStealthSetting(.beepVolume(state))
    }

    /// Applies one stealth setting with strict capability gating, pre-roll safety, command
    /// serialization, and positive `0x00` ACK verification before confirming `stealthState`.
    @discardableResult
    public func applyStealthSetting(_ setting: DJIStealthSetting) async -> DJIStealthOutcome {
        let capability = stealthCapability
        guard capability.isSupportedBody,
              let command = capability.wireProfile.setCommand(for: setting)
        else {
            let reason = capability.statusExplanation
            recordControlError(reason)
            return .unsupported(reason)
        }
        if let blocked = checkStealthPreconditions() {
            recordControlError(blocked.userMessage)
            return blocked
        }

        let startGen = generation
        beginControlExecution(holdsRecordingLock: true)
        defer { endControlExecution(holdsRecordingLock: true) }

        return await executeVerifiedStealthCommand(
            setting: setting,
            command: command,
            expectedGeneration: startGen
        )
    }

    /// Applies Auditorium Stealth Mode (Tally LED Off + System Beeps Muted) to this camera if
    /// connected, idle, confirmed stopped, and backed by verified DUML wire bytes.
    /// Never stops recording, never interferes with active capture, and reports partial/unsupported
    /// outcomes honestly.
    @discardableResult
    public func applyAuditoriumStealthMode() async -> DJIStealthCameraResult {
        let capability = stealthCapability
        guard capability.isSupportedBody, capability.supportsAuditoriumStealth else {
            return DJIStealthCameraResult(
                cameraID: cameraID,
                nickname: camera.nickname,
                modelName: camera.modelName,
                status: .unsupported(capability.statusExplanation)
            )
        }

        if let blocked = checkStealthPreconditions() {
            let status: DJIStealthCameraResult.Status
            switch blocked {
            case .skippedRecording:
                status = .skippedRecording
            case .skippedRecordingStateUnknown:
                status = .skippedRecordingStateUnknown
            case .skippedDisconnected:
                status = .skippedDisconnected
            case .skippedBusy:
                status = .skippedBusy
            default:
                status = .failed(blocked.userMessage ?? "Unavailable")
            }
            return DJIStealthCameraResult(
                cameraID: cameraID,
                nickname: camera.nickname,
                modelName: camera.modelName,
                status: status
            )
        }

        var targets: [(setting: DJIStealthSetting, command: DJIStealthWireCommand)] = []
        if let ledCmd = capability.wireProfile.setCommand(for: .tallyLED(.off)) {
            targets.append((.tallyLED(.off), ledCmd))
        }
        if let beepCmd = capability.wireProfile.setCommand(for: .beepVolume(.muted)) {
            targets.append((.beepVolume(.muted), beepCmd))
        }
        guard !targets.isEmpty else {
            return DJIStealthCameraResult(
                cameraID: cameraID,
                nickname: camera.nickname,
                modelName: camera.modelName,
                status: .unsupported(capability.statusExplanation)
            )
        }

        let startGen = generation
        beginControlExecution(holdsRecordingLock: true)
        defer { endControlExecution(holdsRecordingLock: true) }

        var applied: [DJIStealthSetting] = []
        var unsupportedReasons: [String] = []
        var failureReason: String?

        for (index, item) in targets.enumerated() {
            if index > 0 {
                // Re-verify link generation and pre-roll stopped state before the second write
                // in case the operator pressed the physical REC button between packets.
                guard generation == startGen, hasHealthyDatalinkForControls else {
                    failureReason = "Connection changed during Auditorium Stealth."
                    break
                }
                guard telemetry.recording.isConfirmedStopped else {
                    failureReason = telemetry.recording.isConfirmedRecording
                        ? "Recording started before all stealth settings completed."
                        : "Recording state became unknown before all stealth settings completed."
                    break
                }
            }

            let outcome = await executeVerifiedStealthCommand(
                setting: item.setting,
                command: item.command,
                expectedGeneration: startGen
            )
            switch outcome {
            case .confirmed(let confirmedSetting):
                applied.append(confirmedSetting)
            case .unsupported(let reason):
                unsupportedReasons.append(reason)
            default:
                failureReason = outcome.userMessage ?? "Command failed."
            }
            if failureReason != nil {
                break
            }
        }

        let status: DJIStealthCameraResult.Status
        let ledConfirmed = applied.contains(.tallyLED(.off))
        let beepConfirmed = applied.contains(.beepVolume(.muted))
        let sameGeneration = (generation == startGen)
        if applied.count == targets.count {
            if ledConfirmed && beepConfirmed {
                status = .applied(tallyLEDConfirmed: true, beepMutedConfirmed: true)
                if sameGeneration { clearControlError() }
            } else {
                // Single-setting profile: report explicitly which half remains unverified.
                let unverifiedHalf = ledConfirmed ? "system beep mute" : "tally LED"
                let note = "Applied \(applied.map(\.label).joined(separator: ", ")); \(unverifiedHalf) is unverified on \(camera.modelName)."
                status = .applied(tallyLEDConfirmed: ledConfirmed, beepMutedConfirmed: beepConfirmed)
                if sameGeneration { recordControlError(note) }
            }
        } else if !applied.isEmpty {
            let reason = failureReason ?? unsupportedReasons.first ?? "Incomplete"
            let done = applied.map(\.label).joined(separator: ", ")
            status = .partial(applied: applied, failedReason: reason)
            if sameGeneration { recordControlError("Partial stealth (\(done)); \(reason)") }
        } else if !unsupportedReasons.isEmpty && failureReason == nil {
            let reason = unsupportedReasons.joined(separator: " ")
            status = .unsupported(reason)
            if sameGeneration { recordControlError(reason) }
        } else {
            let reason = failureReason ?? "Stealth command failed."
            status = .failed(reason)
            if sameGeneration { recordControlError(reason) }
        }

        return DJIStealthCameraResult(
            cameraID: cameraID,
            nickname: camera.nickname,
            modelName: camera.modelName,
            status: status
        )
    }

    private func checkStealthPreconditions() -> DJIStealthOutcome? {
        guard linkStatus.isConnected, hasHealthyDatalinkForControls else {
            return .skippedDisconnected("\(camera.nickname) is not connected.")
        }
        guard !isCommandInFlight, !isControlCommandInFlight, !isTestingCapabilities, !isMediaBrowseHoldingCamera else {
            return .skippedBusy("\(camera.nickname) is busy with another command.")
        }
        switch telemetry.recording {
        case .stopped:
            return nil
        case .recording:
            return .skippedRecording("Stop \(camera.nickname) before changing tally LED or beep settings.")
        case .unknown:
            return .skippedRecordingStateUnknown("\(camera.nickname) recording state is unknown; wait for camera status before changing stealth settings.")
        }
    }

    private func executeVerifiedStealthCommand(
        setting: DJIStealthSetting,
        command: DJIStealthWireCommand,
        expectedGeneration startGen: Int
    ) async -> DJIStealthOutcome {
        guard let frame = command.makeSetFrame() else {
            let msg = "Malformed stealth wire specification for \(setting.label)."
            recordControlError(msg)
            return .notSent(msg)
        }
        let startedAt = now()
        guard generation == startGen,
              let seq = datalink?.send(frame)
        else {
            let msg = "Unable to send \(setting.commandName) to \(camera.nickname)."
            if generation == startGen { recordControlError(msg) }
            appendLog(command: setting.commandName, stage: "notSent", startedAt: startedAt, detail: setting.detail)
            return .notSent(msg)
        }

        let key = PendingSettingKey(cmdSet: frame.cmdSet, cmdId: frame.cmdId, seq: seq)
        awaitingSettingKeys.insert(key)
        defer {
            awaitingSettingKeys.remove(key)
            receivedSettingReplies.removeValue(forKey: key)
        }

        let deadline = now() + timing.controlReplyTimeout
        var matchedReplyFrame: Duml.Frame?

        while !Task.isCancelled {
            guard generation == startGen, datalink != nil else {
                appendLog(command: setting.commandName, stage: "notSent", startedAt: startedAt, detail: "connection changed")
                return .notSent("Connection changed before \(setting.label) completed.")
            }
            if let entry = receivedSettingReplies.removeValue(forKey: key) {
                matchedReplyFrame = entry.frame
                break
            }
            if now() >= deadline {
                clearConfirmedStealthField(for: setting)
                appendLog(command: setting.commandName, stage: "timedOut", startedAt: startedAt, detail: setting.detail)
                if generation == startGen {
                    recordControlError(DJIStealthOutcome.timedOut.userMessage)
                }
                return .timedOut
            }
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                clearConfirmedStealthField(for: setting)
                appendLog(command: setting.commandName, stage: "timedOut", startedAt: startedAt, detail: "cancelled")
                return .timedOut
            }
        }

        guard let replyFrame = matchedReplyFrame else {
            clearConfirmedStealthField(for: setting)
            appendLog(command: setting.commandName, stage: "timedOut", startedAt: startedAt, detail: setting.detail)
            if generation == startGen {
                recordControlError(DJIStealthOutcome.timedOut.userMessage)
            }
            return .timedOut
        }
        guard generation == startGen else {
            return .notSent("Connection changed before \(setting.label) completed.")
        }

        let decoded = DJIStealthWireCodec.decodeAckReply(
            replyFrame,
            expectedCommand: command,
            expectedSeq: seq
        )
        switch decoded {
        case .accepted:
            var next = stealthState
            switch setting {
            case .tallyLED(let state): next.tallyLED = state
            case .beepVolume(let state): next.beepVolume = state
            }
            if next != stealthState {
                stealthState = next
            }
            clearControlError()
            appendLog(command: setting.commandName, stage: "confirmed", startedAt: startedAt, detail: setting.detail)
            return .confirmed(setting)
        case .unsupportedByFirmware:
            clearConfirmedStealthField(for: setting)
            let msg = "\(camera.nickname) firmware does not support remote \(setting.label.lowercased()) (0xE0)."
            recordControlError(msg)
            appendLog(command: setting.commandName, stage: "unsupported", startedAt: startedAt, detail: "\(setting.detail): 0xE0")
            return .unsupported(msg)
        case .rejected(let code, let reason):
            let msg = "\(camera.nickname) refused \(setting.label) (\(reason))."
            recordControlError(msg)
            appendLog(
                command: setting.commandName,
                stage: "refused",
                startedAt: startedAt,
                detail: String(format: "%@: 0x%02X (%@)", setting.detail, code, reason)
            )
            return .refused(msg)
        case .malformed(let reason):
            clearConfirmedStealthField(for: setting)
            let msg = "\(camera.nickname) returned a malformed ACK for \(setting.label): \(reason)"
            recordControlError(msg)
            appendLog(command: setting.commandName, stage: "malformedReply", startedAt: startedAt, detail: reason)
            return .malformedReply(msg)
        case .unmatched:
            clearConfirmedStealthField(for: setting)
            let msg = "\(camera.nickname) returned an unmatched reply for \(setting.label)."
            recordControlError(msg)
            appendLog(command: setting.commandName, stage: "malformedReply", startedAt: startedAt, detail: "unmatched")
            return .malformedReply(msg)
        }
    }

    private func clearConfirmedStealthField(for setting: DJIStealthSetting) {
        var next = stealthState
        switch setting {
        case .tallyLED: next.tallyLED = nil
        case .beepVolume: next.beepVolume = nil
        }
        if next != stealthState {
            stealthState = next
        }
    }

    // MARK: - Action 6 Voice Control Pre-Show Safety (0x02/0x8E PID 0x000A)

    /// Queries Action 6 (`0x0018`) Voice Control state (`00 01 0A 00`) while strictly stopped.
    /// Never transmits to non-Action-6 bodies or when recording state is `.recording` or `.unknown`.
    @discardableResult
    public func queryVoiceControlState() async -> DJIVoiceControlOutcome {
        let capability = voiceControlCapability
        guard capability.isSupported else {
            recordControlError(capability.statusExplanation)
            return .unsupported(capability.statusExplanation)
        }
        if let blocked = checkVoiceControlPreconditions() {
            recordControlError(blocked.userMessage)
            return blocked
        }

        let startGen = generation
        let startedAt = now()
        beginControlExecution(holdsRecordingLock: false)
        defer { endControlExecution(holdsRecordingLock: false) }

        let outcome = await executeVoiceControlGet(
            expectedGeneration: startGen,
            commandName: "getVoiceControl",
            startedAt: startedAt
        )
        if generation == startGen {
            switch outcome {
            case .readState(let reported):
                if voiceControlState != reported {
                    voiceControlState = reported
                }
                clearControlError()
            case .confirmedOff:
                clearControlError()
            case .unsupported, .refused, .malformedReply, .timedOut,
                 .notSent, .readbackFailed, .readbackMismatch:
                // Never retain a stale `.off` when a fresh check fails or is refused.
                if voiceControlState != nil {
                    voiceControlState = nil
                }
                recordControlError(outcome.userMessage)
            case .skippedRecording, .skippedRecordingStateUnknown,
                 .skippedDisconnected, .skippedBusy:
                recordControlError(outcome.userMessage)
            }
        }
        return outcome
    }

    /// Disables Action 6 (`0x0018`) Voice Control (`01 01 0A 00 01 00`) with strict single-byte
    /// `0x00` ACK verification followed by a mandatory GET readback (`00 01 0A 00` -> `00`).
    ///
    /// Hard safety guarantees:
    /// - Strictly gated to Osmo Action 6 (`0x0018`) only.
    /// - Strictly pre-roll only (`telemetry.recording == .stopped` + connected + healthy datalink).
    /// - Never sends when `.recording` or `.unknown`.
    /// - Holds the session command lock across both SET and GET readback.
    /// - Confirms `voiceControlState = .off` ONLY after both strict `[0x00]` SET ACK and GET `00` readback.
    @discardableResult
    public func disableVoiceControl() async -> DJIVoiceControlOutcome {
        let capability = voiceControlCapability
        guard capability.isSupported else {
            recordControlError(capability.statusExplanation)
            return .unsupported(capability.statusExplanation)
        }
        if let blocked = checkVoiceControlPreconditions() {
            recordControlError(blocked.userMessage)
            return blocked
        }

        let startGen = generation
        let startedAt = now()
        beginControlExecution(holdsRecordingLock: true)
        defer { endControlExecution(holdsRecordingLock: true) }

        // Step 1: Transmit SET PID 0x000A = 00 (`01 01 0A 00 01 00`) and verify strict 1-byte `[0x00]` ACK.
        let setFrame = DJIVoiceControlWireCodec.encodeDisableFrame()
        let setReply = await sendVoiceControlFrameAndAwaitReply(
            setFrame,
            expectedGeneration: startGen
        )
        switch setReply {
        case .notSent(let reason):
            if generation == startGen {
                voiceControlState = nil
                recordControlError(reason)
            }
            appendLog(command: "disableVoiceControl", stage: "notSent", startedAt: startedAt, detail: reason)
            return .notSent(reason)
        case .timedOut:
            if generation == startGen {
                voiceControlState = nil
                recordControlError(DJIVoiceControlOutcome.timedOut.userMessage)
            }
            appendLog(command: "disableVoiceControl", stage: "timedOut", startedAt: startedAt, detail: "SET PID 0x000A")
            return .timedOut
        case .replied(let replyFrame, let seq):
            guard generation == startGen else {
                return .notSent("Connection changed before Voice Control disable completed.")
            }
            let ack = DJIVoiceControlWireCodec.decodeSetAckReply(replyFrame, expectedSeq: seq)
            switch ack {
            case .accepted:
                break
            case .unsupportedByFirmware:
                voiceControlState = nil
                let msg = "\(camera.nickname) firmware does not support remote Voice Control disable (0xE0)."
                recordControlError(msg)
                appendLog(command: "disableVoiceControl", stage: "unsupported", startedAt: startedAt, detail: "0xE0")
                return .unsupported(msg)
            case .rejected(let code, let reason):
                voiceControlState = nil
                let outcome = DJIVoiceControlOutcome.refused(code: code, reason: reason)
                recordControlError(outcome.userMessage)
                appendLog(
                    command: "disableVoiceControl",
                    stage: "refused",
                    startedAt: startedAt,
                    detail: String(format: "0x%02X (%@)", code, reason)
                )
                return outcome
            case .malformed(let reason):
                voiceControlState = nil
                let msg = "\(camera.nickname) returned a malformed Voice Control SET ACK: \(reason)"
                recordControlError(msg)
                appendLog(command: "disableVoiceControl", stage: "malformedReply", startedAt: startedAt, detail: reason)
                return .malformedReply(msg)
            case .unmatched:
                voiceControlState = nil
                let msg = "\(camera.nickname) returned an unmatched Voice Control SET reply."
                recordControlError(msg)
                appendLog(command: "disableVoiceControl", stage: "malformedReply", startedAt: startedAt, detail: "unmatched")
                return .malformedReply(msg)
            }
        }

        // Step 2: Re-verify link health and `.stopped` recording state before transmitting GET readback.
        guard generation == startGen, hasHealthyDatalinkForControls else {
            if generation == startGen {
                voiceControlState = nil
                recordControlError("Connection changed before Voice Control readback completed.")
            }
            appendLog(command: "disableVoiceControl", stage: "readbackFailed", startedAt: startedAt, detail: "link changed")
            return .readbackFailed("Connection changed before Voice Control readback completed.")
        }
        guard telemetry.recording.isConfirmedStopped else {
            voiceControlState = nil
            let reason = telemetry.recording.isConfirmedRecording
                ? "Recording started before Voice Control readback could verify Off."
                : "Recording state became unknown before Voice Control readback could verify Off."
            recordControlError(reason)
            appendLog(command: "disableVoiceControl", stage: "readbackFailed", startedAt: startedAt, detail: reason)
            return .readbackFailed(reason)
        }

        // Step 3: Mandatory GET PID 0x000A (`00 01 0A 00`) readback verification.
        let readback = await executeVoiceControlGet(
            expectedGeneration: startGen,
            commandName: "disableVoiceControl.readback",
            startedAt: startedAt
        )
        guard generation == startGen else {
            return .readbackFailed("Connection changed before Voice Control readback completed.")
        }
        switch readback {
        case .readState(.off):
            if voiceControlState != .off {
                voiceControlState = .off
            }
            clearControlError()
            appendLog(command: "disableVoiceControl", stage: "confirmed", startedAt: startedAt, detail: "PID 0x000A verified 00 (Off)")
            return .confirmedOff
        case .readState(.on):
            if voiceControlState != .on {
                voiceControlState = .on
            }
            let outcome = DJIVoiceControlOutcome.readbackMismatch(reported: .on)
            recordControlError(outcome.userMessage)
            appendLog(command: "disableVoiceControl", stage: "readbackMismatch", startedAt: startedAt, detail: "readback reported 01 (On)")
            return outcome
        case .unsupported(let reason):
            voiceControlState = nil
            let msg = "Voice Control readback unsupported: \(reason)"
            recordControlError(msg)
            return .readbackFailed(msg)
        case .refused(let code, let reason):
            voiceControlState = nil
            let msg = String(format: "Voice Control readback refused (0x%02X: %@).", code, reason)
            recordControlError(msg)
            return .readbackFailed(msg)
        case .malformedReply(let reason):
            voiceControlState = nil
            let msg = "Voice Control readback malformed: \(reason)"
            recordControlError(msg)
            return .readbackFailed(msg)
        case .timedOut:
            voiceControlState = nil
            let msg = "Voice Control SET was acknowledged, but GET readback timed out."
            recordControlError(msg)
            return .readbackFailed(msg)
        case .notSent(let reason), .readbackFailed(let reason):
            voiceControlState = nil
            recordControlError(reason)
            return .readbackFailed(reason)
        case .confirmedOff, .readbackMismatch, .skippedRecording,
             .skippedRecordingStateUnknown, .skippedDisconnected, .skippedBusy:
            voiceControlState = nil
            let msg = readback.userMessage ?? "Voice Control readback failed."
            recordControlError(msg)
            return .readbackFailed(msg)
        }
    }

    private enum VoiceControlFrameWaitResult {
        case replied(frame: Duml.Frame, seq: UInt16)
        case timedOut
        case notSent(String)
    }

    private func checkVoiceControlPreconditions() -> DJIVoiceControlOutcome? {
        guard linkStatus.isConnected, hasHealthyDatalinkForControls else {
            return .skippedDisconnected("\(camera.nickname) is not connected.")
        }
        guard !isCommandInFlight, !isControlCommandInFlight, !isTestingCapabilities else {
            return .skippedBusy("\(camera.nickname) is busy with another command.")
        }
        switch telemetry.recording {
        case .stopped:
            return nil
        case .recording:
            return .skippedRecording("Stop \(camera.nickname) before accessing Action 6 Voice Control.")
        case .unknown:
            return .skippedRecordingStateUnknown("\(camera.nickname) recording state is unknown; wait for camera status before accessing Action 6 Voice Control.")
        }
    }

    private func executeVoiceControlGet(
        expectedGeneration startGen: Int,
        commandName: String,
        startedAt: MonotonicInstant
    ) async -> DJIVoiceControlOutcome {
        let getFrame = DJIVoiceControlWireCodec.encodeGetFrame()
        let waitResult = await sendVoiceControlFrameAndAwaitReply(
            getFrame,
            expectedGeneration: startGen
        )
        switch waitResult {
        case .notSent(let reason):
            appendLog(command: commandName, stage: "notSent", startedAt: startedAt, detail: reason)
            return .notSent(reason)
        case .timedOut:
            appendLog(command: commandName, stage: "timedOut", startedAt: startedAt, detail: "GET PID 0x000A")
            return .timedOut
        case .replied(let replyFrame, let seq):
            guard generation == startGen else {
                return .notSent("Connection changed before Voice Control query completed.")
            }
            let decoded = DJIVoiceControlWireCodec.decodeGetReply(replyFrame, expectedSeq: seq)
            switch decoded {
            case .state(let state):
                appendLog(command: commandName, stage: "confirmed", startedAt: startedAt, detail: state.label)
                return .readState(state)
            case .unsupportedByFirmware:
                let msg = "\(camera.nickname) firmware does not support Voice Control query (0xE0)."
                appendLog(command: commandName, stage: "unsupported", startedAt: startedAt, detail: "0xE0")
                return .unsupported(msg)
            case .rejected(let code, let reason):
                appendLog(
                    command: commandName,
                    stage: "refused",
                    startedAt: startedAt,
                    detail: String(format: "0x%02X (%@)", code, reason)
                )
                return .refused(code: code, reason: reason)
            case .malformed(let reason):
                let msg = "\(camera.nickname) returned a malformed Voice Control GET reply: \(reason)"
                appendLog(command: commandName, stage: "malformedReply", startedAt: startedAt, detail: reason)
                return .malformedReply(msg)
            case .unmatched:
                let msg = "\(camera.nickname) returned an unmatched Voice Control GET reply."
                appendLog(command: commandName, stage: "malformedReply", startedAt: startedAt, detail: "unmatched")
                return .malformedReply(msg)
            }
        }
    }

    private func sendVoiceControlFrameAndAwaitReply(
        _ frame: Duml.Frame,
        expectedGeneration startGen: Int
    ) async -> VoiceControlFrameWaitResult {
        guard generation == startGen,
              let seq = datalink?.send(frame)
        else {
            return .notSent("Unable to send Voice Control frame to \(camera.nickname).")
        }

        let key = PendingSettingKey(cmdSet: frame.cmdSet, cmdId: frame.cmdId, seq: seq)
        awaitingSettingKeys.insert(key)
        defer {
            awaitingSettingKeys.remove(key)
            receivedSettingReplies.removeValue(forKey: key)
        }

        let deadline = now() + timing.controlReplyTimeout
        while !Task.isCancelled {
            guard generation == startGen, datalink != nil else {
                return .notSent("Connection changed before Voice Control reply arrived.")
            }
            if let entry = receivedSettingReplies.removeValue(forKey: key) {
                return .replied(frame: entry.frame, seq: seq)
            }
            if now() >= deadline {
                return .timedOut
            }
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                return .timedOut
            }
        }
        return .timedOut
    }

    private func sendSettingAndAwaitReply(
        _ frame: Duml.Frame,
        expectedGeneration: Int,
        timeout: Duration? = nil
    ) async -> SettingReplyOutcome {
        await sendSettingAndAwaitReplyTrackingTransmit(
            frame,
            expectedGeneration: expectedGeneration,
            timeout: timeout
        ).outcome
    }

    private func sendSettingAndAwaitReplyTrackingTransmit(
        _ frame: Duml.Frame,
        expectedGeneration: Int,
        timeout: Duration? = nil
    ) async -> (outcome: SettingReplyOutcome, transmitted: Bool) {
        let resolvedTimeout = timeout ?? timing.controlReplyTimeout
        guard generation == expectedGeneration,
              !isMediaBrowseHoldingCamera,
              let seq = datalink?.send(frame)
        else { return (.notSent, false) }

        let isTrackingPoll = (frame.cmdSet == 0x02 && frame.cmdId == 0xA5)
        let deadline = now() + resolvedTimeout
        if isTrackingPoll {
            activeTrackingPollDeadlines[seq] = deadline
        }
        let key = PendingSettingKey(cmdSet: frame.cmdSet, cmdId: frame.cmdId, seq: seq)
        awaitingSettingKeys.insert(key)
        var result: SettingReplyOutcome = .timedOut
        while !Task.isCancelled {
            guard generation == expectedGeneration, datalink != nil else {
                result = .notSent
                break
            }
            if let entry = receivedSettingReplies.removeValue(forKey: key) {
                result = entry.reply.isSuccess
                    ? .accepted(payload: entry.payload)
                    : .refused(entry.reply.message, statusCode: entry.payload.first)
                break
            }
            if now() >= deadline {
                result = .timedOut
                break
            }
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                result = .timedOut
                break
            }
        }
        awaitingSettingKeys.remove(key)
        receivedSettingReplies.removeValue(forKey: key)
        if isTrackingPoll {
            activeTrackingPollDeadlines.removeValue(forKey: seq)
        }
        return (result, true)
    }

    /// Selects a verified alternative video format strictly from camera-advertised
    /// `camcap_video_format` pairs, disabling unverified hardcoded fallback formats.
    /// Requires both `original` and a distinct alternative format to appear in `advertised`.
    public static func selectVerifiedFirstPictureKickFormat(
        from original: VideoFormat,
        advertised: [VideoFormat]
    ) -> VideoFormat? {
        guard !advertised.isEmpty, advertised.contains(original) else { return nil }
        let candidate = VideoFormat.firstPictureEncoderKick(from: original, available: advertised)
        guard candidate != original, advertised.contains(candidate) else { return nil }
        return candidate
    }

    /// Verifies that recording status is confirmed `.stopped` AND has not expired past
    /// `timing.staleLinkTimeout` (protecting against staleness occurring while keepalive awaits a poke).
    private func verifyFreshStoppedRecordingTelemetry() -> Bool {
        guard telemetry.recording.isConfirmedStopped, recordingTransitionState == .idle else { return false }
        guard let lastRec = lastRecordingStatusAt else { return false }
        if (now() - lastRec) >= timing.staleLinkTimeout {
            controlPort.rawStatus.recordingReported = false
            recordingTransitionState = .unknown
            var updated = telemetry
            updated.recording = .unknown
            setTelemetry(updated)
            commandStatusMessage = "Recording status stale — check camera"
            adapter.sessionDidChange()
            refreshAdmissionRevision()
            onRecordingStateChanged?(.unknown)
            log("0x02/0x80 recording telemetry expired before format write -> UNKNOWN")
            return false
        }
        return true
    }

    private func sleepForFormatPoke(_ duration: Duration) async {
        activeFormatPokeSleepTask?.cancel()
        let task = Task<Void, Never> { [sleep] in
            _ = try? await sleep(duration)
        }
        activeFormatPokeSleepTask = task
        await task.value
        if activeFormatPokeSleepTask == task {
            activeFormatPokeSleepTask = nil
        }
    }

    /// Pocket 3 first-picture recovery: temporarily switches to a **verified advertised** alternate
    /// format from `camcap_video_format` and restores the camera's known recording format when no
    /// rendered picture has arrived yet.
    ///
    /// Hard safety guarantees:
    /// - Never uses unverified hardcoded fallback formats when `camcap_video_format` is absent or
    ///   lacks a verified alternative.
    /// - Uses `isFormatPokeInFlight` instead of `isCommandInFlight` so `stopRecording()` / `Stop All`
    ///   are NEVER blocked if physical recording starts mid-poke.
    /// - Tracks `unresolvedFormatPoke` across reconnects until fresh `cam_video_param_v2` confirms
    ///   `original` after restoration (never cleared solely on `0x00` ACK).
    /// - Re-verifies fresh non-expired `.stopped` recording telemetry and healthy datalink before
    ///   EVERY format write; NEVER attempts restoration during active recording or unknown state.
    internal func runPocket3FirstPicturePokeIfSafe(
        generation myGen: Int,
        allowAfterRenderedPicture: Bool = false
    ) async {
        guard resolvedModel.needsFirstPictureFormatPoke,
              !didFirstPictureFormatPoke,
              unresolvedFormatPoke == nil,
              !isFormatPokeInFlight,
              (allowAfterRenderedPicture ? liveVideo.state == .stalled : !liveVideo.hasRenderedPicture),
              !isCommandInFlight,
              !isControlCommandInFlight,
              !isTestingCapabilities,
              !isMediaBrowseHoldingCamera,
              !isInPlaybackMode,
              !isPlaybackExitUncertain,
              generation == myGen,
              hasHealthyDatalink,
              verifyFreshStoppedRecordingTelemetry()
        else { return }

        let status = controlPort.rawStatus
        // Reject recovery if latest explicit `videoFormat` carried an invalid/unknown FPS index
        // (or telemetry cleared frameRate to nil): NEVER fabricate a format from older `status.fps`.
        guard telemetry.frameRate != nil else {
            log("livePreview Pocket 3 first-picture poke skipped (latest frame rate unknown)")
            return
        }
        guard let original: VideoFormat = {
            if let vf = status.videoFormat {
                return vf.frameRate.fps > 0 ? vf : nil
            }
            if let res = status.videoResolution, let fps = VideoFrameRate.fromFps(status.fps), fps.fps > 0 {
                return VideoFormat(resolution: res, frameRate: fps)
            }
            return nil
        }() else {
            log("livePreview Pocket 3 first-picture poke skipped (recording format unknown)")
            return
        }

        // Disable unverified hardcoded fallbacks: require verified advertised `camcap_video_format`.
        guard let kick = Self.selectVerifiedFirstPictureKickFormat(
            from: original,
            advertised: status.availableVideoFormats
        ) else {
            log("livePreview Pocket 3 first-picture poke skipped (no verified advertised alternative format)")
            return
        }

        didFirstPictureFormatPoke = true
        isFormatPokeInFlight = true
        let mode = controlPort.currentShootingMode ?? .video
        // Record unresolved recovery state BEFORE putting the temporary kick format on UDP so a
        // disconnect before the ACK arrives still preserves the Start-blocking guard across reconnect.
        unresolvedFormatPoke = UnresolvedFormatPokeState(
            originalFormat: original,
            kickFormat: kick,
            shootingMode: mode,
            phase: .kickedAwaitingRestore,
            restoreCommandAcknowledged: false,
            restoreRetryAttempts: 0,
            stationIdentity: camera.stationIdentity,
            hostAtKick: datalink?.host ?? camera.lastKnownHost
        )
        unresolvedFormatPokeRestoreAckedAt = nil
        admissionRevision &+= 1
        defer {
            if isFormatPokeInFlight {
                isFormatPokeInFlight = false
                admissionRevision &+= 1
            }
        }

        let (kickOutcome, kickTransmitted) = await sendSettingAndAwaitReplyTrackingTransmit(
            Commands.setVideoFormat(kick, shootingMode: mode),
            expectedGeneration: myGen
        )
        switch kickOutcome {
        case .accepted:
            guard generation == myGen else { return }
            log("livePreview Pocket 3 first-picture format poke accepted (\(kick.chipLabel))")
        case .timedOut:
            // Kick packet went over UDP and may have been applied despite a dropped ACK:
            // keep unresolved so StageCam blocks Start until fresh telemetry confirms `original`.
            if generation == myGen, var pending = unresolvedFormatPoke {
                pending.phase = .restoreFailed
                pending.restoreCommandAcknowledged = false
                unresolvedFormatPoke = pending
                admissionRevision &+= 1
                let msg = "\(camera.nickname) preview recovery kick to \(kick.chipLabel) timed out; waiting for format confirmation of \(original.chipLabel)."
                lastError = msg
                log("livePreview Pocket 3 first-picture poke timed out: \(msg)")
            }
            return
        case .notSent where kickTransmitted:
            // Link dropped after the UDP kick packet was transmitted: `teardownDatalink` preserved
            // `unresolvedFormatPoke` in `.restoreFailed` so reconnect never allows Start at `kick`.
            if var pending = unresolvedFormatPoke, pending.phase != .restoreFailed {
                pending.phase = .restoreFailed
                pending.restoreCommandAcknowledged = false
                unresolvedFormatPoke = pending
                admissionRevision &+= 1
            }
            log("livePreview Pocket 3 first-picture poke disconnected after transmit; preserving format recovery guard")
            return
        case .refused, .notSent:
            // Definite camera refusal or definite pre-transmit failure: camera format never changed.
            if generation == myGen {
                unresolvedFormatPoke = nil
                unresolvedFormatPokeRestoreAckedAt = nil
                admissionRevision &+= 1
            }
            log("livePreview Pocket 3 first-picture poke rejected (\(kickOutcome.description))")
            return
        }

        let settleDuration = timing.firstPicturePokeSettleDuration
        await sleepForFormatPoke(settleDuration)

        // HARD SAFETY RULE: NEVER attempt format restoration during active recording, expired/unknown
        // recording telemetry, playback, shooting-mode change, unadvertised original format, or unhealthy link.
        guard generation == myGen,
              hasHealthyDatalink,
              verifyFreshStoppedRecordingTelemetry(),
              !isTestingCapabilities,
              !isCommandInFlight,
              !isMediaBrowseHoldingCamera,
              !isInPlaybackMode,
              !isPlaybackExitUncertain,
              controlPort.currentShootingMode == mode,
              controlPort.rawStatus.availableVideoFormats.contains(original)
        else {
            if generation == myGen, var pending = unresolvedFormatPoke {
                pending.phase = .restoreFailed
                pending.restoreCommandAcknowledged = false
                unresolvedFormatPoke = pending
                unresolvedFormatPokeRestoreAckedAt = nil
                admissionRevision &+= 1
                if telemetry.recording.isConfirmedRecording {
                    lastError = "\(camera.nickname) started recording before preview format recovery could restore \(original.chipLabel)."
                    log("livePreview Pocket 3 format restore suppressed during active recording")
                } else {
                    log("livePreview Pocket 3 format restore deferred (recording=\(telemetry.recording), mode=\(String(describing: controlPort.currentShootingMode)))")
                }
            }
            return
        }

        if var pending = unresolvedFormatPoke {
            pending.phase = .restoringAwaitingTelemetry
            unresolvedFormatPoke = pending
        }

        let restoreOutcome = await sendSettingAndAwaitReply(
            Commands.setVideoFormat(original, shootingMode: mode),
            expectedGeneration: myGen
        )
        guard case .accepted = restoreOutcome else {
            if generation == myGen {
                if var pending = unresolvedFormatPoke {
                    pending.phase = .restoreFailed
                    pending.restoreCommandAcknowledged = false
                    pending.restoreRetryAttempts += 1
                    unresolvedFormatPoke = pending
                    unresolvedFormatPokeRestoreAckedAt = nil
                    admissionRevision &+= 1
                }
                let msg = "\(camera.nickname) preview recovery changed format to \(kick.chipLabel) and failed to restore \(original.chipLabel) (\(restoreOutcome.description))."
                lastError = msg
                log("livePreview Pocket 3 format restore FAILED: \(msg)")
            }
            return
        }

        if generation == myGen, var pending = unresolvedFormatPoke {
            // Keep `unresolvedFormatPoke` active until fresh `cam_video_param_v2` confirms `original`.
            pending.restoreCommandAcknowledged = true
            unresolvedFormatPoke = pending
            unresolvedFormatPokeRestoreAckedAt = now()
            admissionRevision &+= 1
        }

        await sleepForFormatPoke(settleDuration)
        guard generation == myGen,
              canSendLiveViewCommand(),
              let liveHandle = datalink,
              !liveHandle.isClosed,
              !isMediaBrowseHoldingCamera,
              !isInPlaybackMode,
              !isPlaybackExitUncertain,
              verifyFreshStoppedRecordingTelemetry()
        else { return }
        lastLiveViewEnableAt = now()
        liveHandle.startLiveView(model: resolvedModel)
        log("livePreview Pocket 3 format restore ACKed (\(original.chipLabel)) + liveView re-enabled (resolved=\(unresolvedFormatPoke == nil))")
    }

    /// Retries a deferred/failed Pocket 3 format-poke restoration ONLY while the camera is
    /// connected, healthy, idle, in the same shooting mode with `originalFormat` advertised,
    /// within the bounded retry ceiling, and with fresh confirmed `.stopped` telemetry.
    internal func retryPendingFormatPokeRestoreIfSafe() async {
        let startGen = generation
        guard let pending = unresolvedFormatPoke,
              pending.phase == .restoreFailed,
              pending.restoreRetryAttempts < UnresolvedFormatPokeState.maxRestoreRetries,
              !isFormatPokeInFlight,
              hasHealthyDatalink,
              !isCommandInFlight,
              !isControlCommandInFlight,
              !isTestingCapabilities,
              !isMediaBrowseHoldingCamera,
              !isInPlaybackMode,
              !isPlaybackExitUncertain,
              verifyFreshStoppedRecordingTelemetry(),
              controlPort.currentShootingMode == pending.shootingMode,
              controlPort.rawStatus.availableVideoFormats.contains(pending.originalFormat)
        else { return }

        let identityMatches: Bool = {
            if let expectedIdentity = pending.stationIdentity {
                return camera.stationIdentity == expectedIdentity
            }
            if let expectedHost = pending.hostAtKick {
                return datalink?.host == expectedHost
            }
            return false
        }()
        guard identityMatches else { return }

        isFormatPokeInFlight = true
        admissionRevision &+= 1
        defer {
            if isFormatPokeInFlight {
                isFormatPokeInFlight = false
                admissionRevision &+= 1
            }
        }

        var updating = pending
        updating.phase = .restoringAwaitingTelemetry
        unresolvedFormatPoke = updating
        unresolvedFormatPokeRestoreAckedAt = nil

        let outcome = await sendSettingAndAwaitReply(
            Commands.setVideoFormat(pending.originalFormat, shootingMode: pending.shootingMode),
            expectedGeneration: startGen
        )
        guard generation == startGen else { return }
        if case .accepted = outcome {
            if var stillPending = unresolvedFormatPoke {
                stillPending.restoreCommandAcknowledged = true
                unresolvedFormatPoke = stillPending
                unresolvedFormatPokeRestoreAckedAt = now()
                admissionRevision &+= 1
            }
            log("livePreview Pocket 3 format restore retry ACKed (\(pending.originalFormat.chipLabel)); awaiting cam_video_param_v2")
        } else {
            if var stillPending = unresolvedFormatPoke {
                stillPending.phase = .restoreFailed
                stillPending.restoreCommandAcknowledged = false
                stillPending.restoreRetryAttempts += 1
                unresolvedFormatPoke = stillPending
                unresolvedFormatPokeRestoreAckedAt = nil
                admissionRevision &+= 1
            }
            log("livePreview Pocket 3 format restore retry failed (\(outcome.description))")
        }
    }

    /// Resolves and opens a verified datalink. Tries `preferred` directly first. Only falls back to
    /// subnet discovery when `camera.stationIdentity` is known so an identity-free manual-IP camera
    /// can never accidentally hijack another DJI body on the subnet.
    private func openVerifiedDatalink(
        preferred: String?,
        generation myGen: Int
    ) async throws -> (String, any DJIDatalinkHandle) {
        let excluded = claimedHosts()
        var preferredError: Error?
        var subnetError: Error?
        var triedPreferred: String?

        if let preferred, !preferred.isEmpty, !excluded.contains(preferred) {
            let probeOutcome = await transport.probeHostOutcome(preferred)
            if probeOutcome == .waitingLocalNetworkDenied {
                log("preferred \(preferred) probe blocked: Local Network access denied")
                throw DJIStationError.localNetworkDenied
            }
            if probeOutcome == .ready {
                triedPreferred = preferred
                try Task.checkCancellation()
                guard generation == myGen, !intentionallyDisconnected else {
                    throw CancellationError()
                }
                linkStatus = .connecting(phase: "Opening datalink to \(preferred)")
                do {
                    let handle = try await transport.openDatalink(
                        host: preferred,
                        model: resolvedModel,
                        expectedIdentity: camera.stationIdentity
                    ) { [weak self] frame in
                        self?.handleInboundFrame(frame, generation: myGen)
                    }
                    return (preferred, handle)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as DJIStationError where error.isPermanentLANFailure {
                    log("preferred \(preferred) permanent LAN error: \(error.localizedDescription)")
                    throw error
                } catch {
                    preferredError = error
                    log("preferred \(preferred) datalink open failed: \(error.localizedDescription)")
                }
            } else {
                log("preferred \(preferred) probe outcome=\(probeOutcome.rawValue)")
            }
        }

        // Codex P1: without a verified 07/07 stationIdentity, never guess another host on the LAN.
        guard let identity = camera.stationIdentity, !identity.isEmpty else {
            if let preferredError {
                throw preferredError
            }
            if transport.localStationAddress() == nil {
                throw DJIStationError.noLocalStationNetwork
            }
            throw DJIStationError.cameraNotFoundOnNetwork
        }

        var discoveryExcluded = excluded
        if let triedPreferred {
            discoveryExcluded.insert(triedPreferred)
        }
        // Apply ONE unified monotonic budget across subnet discovery AND all subsequent candidate
        // datalink opens / 07/07 identity checks so a busy LAN with many port-7001 responders
        // cannot stall connect or reconnect loops for minutes.
        let connectBudget = DJILANDiscoveryBudget(startingAt: now(), duration: .seconds(24))
        let discoveryBudget = DJILANDiscoveryBudget.discoverySubBudget(
            from: connectBudget,
            reserveForIdentity: .seconds(8),
            maxDiscoveryDuration: .seconds(16),
            at: now()
        )
        let discovered = try await transport.discoverCandidateHosts(
            excluding: discoveryExcluded,
            budget: discoveryBudget
        )
        for host in discovered {
            try Task.checkCancellation()
            guard generation == myGen, !intentionallyDisconnected else {
                throw CancellationError()
            }
            if connectBudget.isExpired(at: now()) {
                log("subnet candidate verification budget exhausted before trying \(host)")
                break
            }
            linkStatus = .connecting(phase: "Opening datalink to \(host)")
            do {
                let handle = try await transport.openDatalink(
                    host: host,
                    model: resolvedModel,
                    expectedIdentity: identity,
                    budget: connectBudget
                ) { [weak self] frame in
                    self?.handleInboundFrame(frame, generation: myGen)
                }
                return (host, handle)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as DJIStationError where error.isPermanentLANFailure {
                log("subnet \(host) permanent LAN error: \(error.localizedDescription)")
                throw error
            } catch {
                subnetError = error
                log("subnet candidate \(host) datalink open failed: \(error.localizedDescription)")
            }
        }

        if let preferredError, let subnetError {
            log("connect exhausted: preferred=(\(preferredError.localizedDescription)) subnet=(\(subnetError.localizedDescription))")
        }
        throw subnetError ?? preferredError ?? DJIStationError.cameraNotFoundOnNetwork
    }

    private func startKeepaliveLoop(generation myGen: Int) {
        keepaliveTask?.cancel()
        keepaliveTask = nil
        guard timing.keepaliveInterval > .zero else { return }
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == myGen else { return }
                do {
                    try await self.sleep(self.timing.keepaliveInterval)
                } catch {
                    return
                }
                await Task.yield()
                guard self.generation == myGen, !self.intentionallyDisconnected else { return }
                guard let handle = self.datalink else { return }
                if handle.isClosed {
                    self.scheduleReconnect(reason: "Datalink unhealthy")
                    return
                }
                // Mirror OpenCine PR #575: keep sampling metrics and sending keepalives rather
                // than replacing the link while a start/stop command awaits telemetry confirmation.
                let hasPendingRecordConfirmation = self.activeRecordAttempt != nil
                if !handle.isFlowHealthy, !hasPendingRecordConfirmation {
                    self.scheduleReconnect(reason: "Datalink unhealthy")
                    return
                }
                let currentNow = self.now()
                if let last = self.lastFrameReceivedAt,
                    (currentNow - last) >= self.timing.staleLinkTimeout,
                    !hasPendingRecordConfirmation
                {
                    self.scheduleReconnect(reason: "Camera status timed out")
                    return
                }
                // Codex P1: expire 0x02/0x80 recording state independently of gimbal heartbeats.
                if let lastRec = self.lastRecordingStatusAt,
                    (currentNow - lastRec) >= self.timing.staleLinkTimeout,
                    (self.telemetry.recording != .unknown || self.recordingTransitionState != .unknown)
                {
                    self.recordingTransitionState = .unknown
                    self.controlPort.rawStatus.recordingReported = false
                    var updated = self.telemetry
                    updated.recording = .unknown
                    self.setTelemetry(updated)
                    self.commandStatusMessage = "Recording status stale — check camera"
                    self.adapter.sessionDidChange()
                    self.refreshAdmissionRevision()
                    self.onRecordingStateChanged?(.unknown)
                    self.log("0x02/0x80 recording telemetry stale -> UNKNOWN (no stop sent)")
                }
                self.expireStaleTrackingIfNeeded()
                self.pruneExpiredTrackingPolls(at: currentNow)
                if self.controlState.trackingActive || self.controlState.trackingSearching,
                   self.hasHealthyDatalink,
                   !self.isMediaBrowseHoldingCamera
                {
                    if let seq = handle.send(Commands.pollTracking()) {
                        let pollTTL = min(self.timing.controlReplyTimeout, .seconds(2))
                        self.activeTrackingPollDeadlines[seq] = currentNow + pollTTL
                    }
                }
                self.sampleLinkMetrics(handle: handle)
                self.expireStaleStorageTelemetryIfNeeded(at: currentNow)
                self.tickAudioMeterDecay(now: currentNow)
                self.expirePendingPocket3TintCheckIfNeeded(at: currentNow)
                // Detect silent stalls of a hidden (or presentation-paused) warm decoder so
                // Pocket 3 re-primes safely before recording starts.
                if self.usesContinuousWarmPreview,
                   (!self.isLivePreviewRequested || self.liveVideo.policy.presentationPausedForThermal),
                   self.liveVideo.markStalledIfNeeded(now: currentNow)
                {
                    self.warmNeedsPrime = true
                    self.warmHealthyOutputStartedAt = nil
                    self.lastWarmHealthyOutputAt = nil
                    self.log("livePreview warmVT stalled while hidden -> re-arming prime")
                }
                // Prime Pocket 3's warm decoder while confirmed stopped and idle if the handshake
                // produced no opening IDR or after a thermal/discontinuity/stall reset. Keep
                // `warmNeedsPrime` armed until real decoded output arrives (bounded to 3 attempts
                // spaced >= 8 s apart; budget resets after sustained healthy output).
                if self.usesContinuousWarmPreview,
                   self.warmNeedsPrime,
                   !self.liveVideo.hasWarmDecodedOutput,
                   self.liveVideo.policy.decodeEnabled,
                   self.warmPrimeAttempts < 3,
                   self.canSendLiveViewCommand()
                {
                    let canPrime = self.lastLiveViewEnableAt.map { (currentNow - $0) >= .seconds(8) } ?? true
                    if canPrime {
                        self.warmPrimeAttempts += 1
                        self.lastLiveViewEnableAt = currentNow
                        handle.startLiveView(model: self.resolvedModel)
                        self.log("livePreview warmVT primed \(self.warmPrimeAttempts)/3 receiver=0x41 (idle stopped)")
                    }
                }
                // Always detect frozen/stalled previews honestly even while recording or unknown;
                // hard safety rule restricts recovery commands strictly to confirmed-stopped idle
                // outside playback mode, with a full 8 s grace window after both enable and attach.
                let previewStalled = self.isLivePreviewRequested
                    && self.liveVideo.policy.canPresentVideo
                    && self.liveVideo.markStalledIfNeeded(now: currentNow)
                if self.liveVideo.state == .stalled {
                    self.warmHealthyOutputStartedAt = nil
                    self.lastWarmHealthyOutputAt = nil
                }
                self.maybeResetWarmPrimeBudgetIfSustained(at: currentNow)
                if previewStalled,
                   self.canSendLiveViewCommand(),
                   !self.isFormatPokeInFlight,
                   self.liveViewRecoveryAttempts < 2
                {
                    let canRecoverAfterEnable = self.lastLiveViewEnableAt.map { (currentNow - $0) >= .seconds(8) } ?? true
                    let canRecoverAfterAttach = self.lastLiveViewPresentationAttachedAt.map { (currentNow - $0) >= .seconds(8) } ?? true
                    if canRecoverAfterEnable && canRecoverAfterAttach {
                        self.liveViewRecoveryAttempts += 1
                        self.lastLiveViewEnableAt = currentNow
                        if self.usesContinuousWarmPreview {
                            // Pocket 3 mid-session stall recovery while confirmed stopped:
                            // reset/re-arm warm decode and send the verified 09/A8 (receiver=0x41)
                            // re-prime. If attempt 1 does not restore frames, attempt 2 escalates
                            // to the safe idle format poke even after a prior picture was rendered.
                            self.warmNeedsPrime = false
                            self.liveVideo.prepareForStallRecovery()
                            handle.startLiveView(model: self.resolvedModel)
                            self.log("livePreview stall recovery attempt \(self.liveViewRecoveryAttempts)/2 sent receiver=0x41 (warmVT reset)")
                            let allowMidSessionPoke = self.liveViewRecoveryAttempts >= 2 && self.liveVideo.state == .stalled
                            if self.resolvedModel.needsFirstPictureFormatPoke
                                && (!self.liveVideo.hasRenderedPicture || allowMidSessionPoke)
                            {
                                await self.runPocket3FirstPicturePokeIfSafe(
                                    generation: myGen,
                                    allowAfterRenderedPicture: allowMidSessionPoke
                                )
                            }
                        } else {
                            self.isCameraLiveStreamEnabled = true
                            handle.recoverStalledLiveView(model: self.resolvedModel)
                            self.log("livePreview stall recovery attempt \(self.liveViewRecoveryAttempts)/2 sent")
                            if self.resolvedModel.needsFirstPictureFormatPoke && !self.liveVideo.hasRenderedPicture {
                                await self.runPocket3FirstPicturePokeIfSafe(generation: myGen)
                            }
                        }
                    }
                }
                if var pendingPoke = self.unresolvedFormatPoke,
                   pendingPoke.phase == .restoringAwaitingTelemetry,
                   pendingPoke.restoreCommandAcknowledged,
                   let ackedAt = self.unresolvedFormatPokeRestoreAckedAt,
                   (currentNow - ackedAt) >= self.timing.controlReplyTimeout
                {
                    pendingPoke.phase = .restoreFailed
                    pendingPoke.restoreCommandAcknowledged = false
                    pendingPoke.restoreRetryAttempts += 1
                    self.unresolvedFormatPoke = pendingPoke
                    self.unresolvedFormatPokeRestoreAckedAt = nil
                    self.admissionRevision &+= 1
                    self.log("livePreview Pocket 3 format restore readback deadline expired; scheduling bounded retry")
                }
                if self.unresolvedFormatPoke?.phase == .restoreFailed,
                   self.telemetry.recording.isConfirmedStopped,
                   self.activeRecordAttempt == nil,
                   !self.isCommandInFlight,
                   !self.isControlCommandInFlight,
                   !self.isTestingCapabilities
                {
                    await self.retryPendingFormatPokeRestoreIfSafe()
                }
                handle.keepalive()
            }
        }
    }

    internal func sampleLinkMetricsNow() {
        guard let handle = datalink else { return }
        sampleLinkMetrics(handle: handle)
    }

    private func sampleLinkMetrics(handle: any DJIDatalinkHandle) {
        let raw = handle.metricsSnapshot()
        let currentNow = now()

        let deltaDatagrams: Int
        let deltaErrors: Int
        if raw.receivedDatagrams < lastMetricDatagrams || raw.receiveErrors < lastMetricErrors {
            // Underlying socket reset its counters; start a fresh delta baseline.
            deltaDatagrams = raw.receivedDatagrams
            deltaErrors = raw.receiveErrors
        } else {
            deltaDatagrams = raw.receivedDatagrams - lastMetricDatagrams
            deltaErrors = raw.receiveErrors - lastMetricErrors
        }
        lastMetricDatagrams = raw.receivedDatagrams
        lastMetricErrors = raw.receiveErrors

        let elapsedSeconds: Double
        if let prev = lastSampleInstant {
            let delta = currentNow - prev
            let seconds = Double(delta.components.seconds)
                + (Double(delta.components.attoseconds) / 1e18)
            elapsedSeconds = max(0.05, seconds)
        } else {
            elapsedSeconds = max(
                0.1,
                Double(timing.keepaliveInterval.components.seconds)
                    + (Double(timing.keepaliveInterval.components.attoseconds) / 1e18)
            )
        }
        lastSampleInstant = currentNow

        let pktPerSec = Int((Double(deltaDatagrams) / elapsedSeconds).rounded())
        let bytesPerSec = Int((Double(receivedBytesSinceLastTick) / elapsedSeconds).rounded())
        receivedBytesSinceLastTick = 0

        let health: LinkHealth
        if !handle.isFlowHealthy || handle.isClosed {
            health = .degraded
        } else if let age = raw.lastDatagramAge, age >= 4.0 {
            health = .degraded
        } else if (raw.lastDatagramAge ?? 0) >= 2.0 || deltaErrors > 0 {
            health = .fair
        } else {
            health = .good
        }

        let next = CameraLinkMetrics(
            health: health,
            datagramsPerSecond: pktPerSec,
            bytesPerSecond: bytesPerSec,
            lastCommandRTTMs: lastCommandRTTMs,
            receiveErrors: raw.receiveErrors
        )
        if next != linkMetrics {
            linkMetrics = next
        }
    }

    private func teardownDatalink(resetRecordingToUnknown: Bool) {
        keepaliveTask?.cancel()
        keepaliveTask = nil
        retransmitTask?.cancel()
        retransmitTask = nil
        activeRecordAttempt = nil
        lastRecordRefusalReason = nil
        lastConfirmedStartTakeEpoch = nil
        capabilityTestLastEvidenceAt = nil
        capabilityTestTelemetryGapDetected = false
        needsDiscontinuityResetAfterPlayback = false
        recordingTransitionState = .unknown
        isCameraLiveStreamEnabled = false
        lastRecordingStatusAt = nil
        lastSampleInstant = nil
        lastMetricErrors = 0
        receivedBytesSinceLastTick = 0
        batteryDrainEstimator.reset()
        audioMeterDecoder.reset()
        audioPocketV2Scale = nil
        audioMeterBallistics.reset()
        lastFallbackAudioMeters = nil
        lastAudioLevelAt = nil
        audioDiagLoggedFrames = 0
        lastAudioDiagPayload = nil
        lastAudioDiagLoggedAt = nil
        lastBatteryFrameAt = nil
        lastLiveViewEnableAt = nil
        lastLiveViewPresentationAttachedAt = nil
        lastManualLiveViewRefreshAt = nil
        liveViewRecoveryAttempts = 0
        loggedFirstLiveAU = false
        loggedLatchedParams = false
        loggedNoPictureDiagnostic = false
        didFirstPictureFormatPoke = false
        activeFormatPokeSleepTask?.cancel()
        activeFormatPokeSleepTask = nil
        if isFormatPokeInFlight {
            isFormatPokeInFlight = false
        }
        // Preserve any unresolved format-poke restoration guard across disconnects/reconnects so
        // a link drop after a temporary kick never allows StageCam Start at the wrong format.
        if var pendingPoke = unresolvedFormatPoke {
            pendingPoke.phase = .restoreFailed
            pendingPoke.restoreCommandAcknowledged = false
            unresolvedFormatPoke = pendingPoke
        }
        unresolvedFormatPokeRestoreAckedAt = nil
        if requestedControlState != DJIRequestedControlState() {
            requestedControlState = DJIRequestedControlState()
        }
        pendingPresetConfirmation = nil
        pendingActiveShotPreset = nil
        pendingPocket3TintCheck = nil
        hasPendingZoomCapabilityConfirmation = false
        readbackRevisions = ControlReadbackRevisions()
        lastAppliedPresetName = nil
        warmNeedsPrime = false
        warmPrimeAttempts = 0
        warmHealthyOutputStartedAt = nil
        lastWarmHealthyOutputAt = nil
        observedNanoDockState = nil
        lastAggregateStorageAt = nil
        lastSDStorageAt = nil
        lastInternalStorageAt = nil
        lastRecordRemainingTimeAt = nil
        awaitingSettingKeys.removeAll()
        receivedSettingReplies.removeAll()
        awaitingMediaReplyKeys.removeAll()
        receivedMediaReplies.removeAll()
        isPlaybackExitUncertain = false
        awaitingPostExitTelemetry = false
        playbackExitBaseline0280Count = nil
        lastArmedExitBaseline0280Count = nil
        lastNonPlayback0280At = nil
        pendingExitPlaybackReplyKey = nil
        pendingPlaybackExitGeneration = nil
        pendingPlaybackExitTask?.cancel()
        pendingPlaybackExitTask = nil
        status0280ObservationCount = 0
        mediaBrowseOwnership = nil
        mediaWireOwnership = nil
        mediaChunkHandlerToken = nil
        onMediaChunkFrame = nil
        #if os(iOS)
        mediaFrameHandlerToken = nil
        #endif
        if isInPlaybackMode {
            isInPlaybackMode = false
        }
        zoomCommandToken &+= 1
        shotRecallToken &+= 1
        isZoomCommandInFlight = false
        pendingOpticalLensID = nil
        pendingZoomStopID = nil
        activeShotPresetID = nil
        pendingShotPresetID = nil
        lastShotRecallResult = nil
        zoomTelemetryRevision = 0
        if opticalCaptureContext != OpticalCaptureContext() {
            opticalCaptureContext = OpticalCaptureContext()
        }
        lastObservedGimbalModeFamily = nil
        lastTrackingPushAt = nil
        trackingClearedAt = nil
        trackingRequestedBox = nil
        trackingRequestedAt = nil
        activeTrackingPollDeadlines.removeAll()
        gimbalStickMapping = GimbalStickMapping()
        lastGimbalYawDeg = nil
        lastGimbalDisplayPitchDeg = nil
        lastGimbalNativePitchDeg = nil
        lastGimbalNativePitchWire = nil
        lastGimbalAttitudeAt = nil
        liveVideo.onFirstPictureRendered = nil
        liveVideo.onStreamRecoveredFromStall = nil
        liveVideo.onWarmDecoderFirstOutput = nil
        liveVideo.onWarmDecoderOutput = nil
        liveVideo.onWarmDecoderFailure = nil
        liveVideo.onWarmDecoderReset = nil
        liveVideo.stopWarmDecoding()
        if let handle = datalink {
            if hasActiveGimbalNudge, !handle.isClosed {
                _ = handle.send(Commands.gimbalStick(axis0: GimbalStick.center, axis1: GimbalStick.center))
            }
            hasActiveGimbalNudge = false
            datalink = nil
            handle.setMediaBrowsing(false)
            handle.setVideoCallbacks(onAccessUnit: nil, onDiscontinuity: nil)
            #if os(iOS)
            handle.setMediaFrameHandler(nil)
            #endif
            // Hard rule: close() never sends recordStop.
            handle.close()
        } else {
            hasActiveGimbalNudge = false
        }
        controlPort.rawStatus = CameraStatus()
        let resetControlState = DJICameraControlState.from(
            status: controlPort.rawStatus,
            model: resolvedModel,
            previous: DJICameraControlState()
        )
        if controlState != resetControlState {
            controlState = resetControlState
        }
        if stealthState != DJIStealthState() {
            stealthState = DJIStealthState()
        }
        if voiceControlState != nil {
            voiceControlState = nil
        }
        if controlError != nil {
            controlError = nil
        }
        if linkMetrics != .offline {
            linkMetrics = .offline
        }
        if audioLevels != nil {
            audioLevels = nil
        }
        if resetRecordingToUnknown {
            // Clear connection-scoped telemetry so reconnecting never surfaces stale low-battery
            // alerts, zoom factors, or firmware strings from a previous link before fresh reports land.
            let cleared = CameraTelemetry(recording: .unknown)
            if cleared != telemetry {
                setTelemetry(cleared)
            }
            if timecode != nil {
                timecode = nil
            }
            if currentZoomFactor != 1.0 {
                currentZoomFactor = 1.0
            }
            if hasReportedZoomFactor {
                hasReportedZoomFactor = false
            }
        }
        if currentZoomFactor != 1.0 {
            currentZoomFactor = 1.0
        }
        if reportedZoomFactor != nil {
            reportedZoomFactor = nil
        }
        if lastAcceptedZoomRequest != nil {
            lastAcceptedZoomRequest = nil
        }
        zoomFeedbackSequence = 0
        refreshAdmissionRevision()
        refreshZoomStopsObservation()
    }

    private func submitRecordingCommand(
        start: Bool,
        expectedToken: TargetTakeToken? = nil
    ) async -> CameraCommandOutcome {
        let label = start ? "startRecording" : "stopRecording"
        let startedAt = now()
        let commandBusy = start ? isCommandInFlight : isRecordingCommandInFlight
        guard !commandBusy else {
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "command already in flight")
            return .notSent("Another command is already in flight.")
        }
        guard linkStatus.isConnected, datalink != nil else {
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "not connected")
            return .notSent("Camera is not connected.")
        }
        if !start, let expectedToken {
            guard connectionGeneration == expectedToken.connectionGeneration,
                  recordingEpoch == expectedToken.recordingEpoch,
                  telemetry.recording.isConfirmedRecording
            else {
                let reason = "Recording take or connection changed before Stop dispatch."
                appendLog(
                    command: label,
                    stage: "notSent",
                    startedAt: startedAt,
                    detail: "stale stop token expected=(\(expectedToken.connectionGeneration),\(expectedToken.recordingEpoch)) current=(\(connectionGeneration),\(recordingEpoch))"
                )
                return finishOutcome(.notSent(reason), start: start, originalRecordingEpoch: recordingEpoch)
            }
        }
        if start, let pendingPoke = unresolvedFormatPoke {
            let msg = "\(camera.nickname) preview format recovery to \(pendingPoke.originalFormat.chipLabel) is not yet confirmed by telemetry; wait for format readback before starting recording."
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "unresolved format poke")
            return finishOutcome(.notSent(msg), start: start, originalRecordingEpoch: recordingEpoch)
        }
        if start && isFormatPokeInFlight {
            let msg = "\(camera.nickname) preview format recovery is in flight; wait before starting recording."
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "format poke in flight")
            return finishOutcome(.notSent(msg), start: start, originalRecordingEpoch: recordingEpoch)
        }

        let startGeneration = generation
        if start, let onWillStart = onRecordingWillStart {
            // Drain active media browse (exiting playback mode) BEFORE setting `isCommandInFlight`
            // so `requestMediaPlaybackFrame(Commands.exitPlayback)` can finish cleanly, while
            // holding `isPreparingStartCommand` so AP restore / live-view gates see pending Start.
            isPreparingStartCommand = true
            defer { isPreparingStartCommand = false }
            await onWillStart()
            guard !Task.isCancelled else {
                appendLog(command: label, stage: "outcomeUnknown", startedAt: startedAt, detail: "cancelled during browse exit")
                return .notSent("Cancelled while exiting media browse.")
            }
            guard generation == startGeneration else {
                appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "connection changed during browse exit")
                return .notSent("Connection changed while exiting media browse.")
            }
            guard !isCommandInFlight else {
                appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "command already in flight")
                return .notSent("Another command is already in flight.")
            }
            guard linkStatus.isConnected, datalink != nil else {
                appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "disconnected during browse exit")
                return .notSent("Camera is not connected.")
            }
        }
        let commandOriginalRecordingEpoch = recordingEpoch
        // Re-check unresolved format poke AFTER any async `onRecordingWillStart` drain so preview
        // recovery that ran during the suspension cannot be bypassed.
        if start, let pendingPoke = unresolvedFormatPoke {
            let msg = "\(camera.nickname) preview format recovery to \(pendingPoke.originalFormat.chipLabel) is not yet confirmed by telemetry; wait for format readback before starting recording."
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "unresolved format poke after drain")
            return finishOutcome(.notSent(msg), start: start, originalRecordingEpoch: commandOriginalRecordingEpoch)
        }
        if start && isFormatPokeInFlight {
            let msg = "\(camera.nickname) preview format recovery is in flight; wait before starting recording."
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "format poke in flight after drain")
            return finishOutcome(.notSent(msg), start: start, originalRecordingEpoch: commandOriginalRecordingEpoch)
        }
        if start && (isInPlaybackMode || isPlaybackExitUncertain) {
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "camera still in playback mode")
            return finishOutcome(
                .notSent("Camera is still in playback mode; exit playback before recording."),
                start: start,
                originalRecordingEpoch: commandOriginalRecordingEpoch
            )
        }

        isRecordingCommandInFlight = true
        syncCommandInFlightFlag()
        lastRecordRefusalReason = nil
        if start {
            lastConfirmedStartTakeEpoch = nil
        }
        commandStatusMessage = start ? "Starting…" : "Stopping…"
        defer {
            isRecordingCommandInFlight = false
            syncCommandInFlightFlag()
            activeRecordAttempt = nil
            retransmitTask?.cancel()
            retransmitTask = nil
            if !usesContinuousWarmPreview,
               isLivePreviewRequested,
               !isCameraLiveStreamEnabled,
               telemetry.recording.isConfirmedStopped,
               let handle = datalink,
               !handle.isClosed
            {
                maybeStartNonWarmLiveView(on: handle, reason: "postCommandIdle")
            }
        }

        let intent: CameraCommandIntent = start ? .startRecording : .stopRecording
        let receipt = adapter.request(intent)
        if receipt.isFinished {
            return finishOutcome(
                mapReceiptStage(receipt.stage, command: label, startedAt: startedAt),
                start: start,
                originalRecordingEpoch: commandOriginalRecordingEpoch
            )
        }

        // Poll `adapter.receipt(of:)` instead of cancelling OpenCine's `adapter.outcome(of:)`
        // `withTaskCancellationHandler` (avoids a Swift 6.2 runtime task-dealloc crash on iOS/macOS 26).
        let op = receipt.operation
        while !Task.isCancelled {
            if let current = adapter.receipt(of: op), current.isFinished {
                return finishOutcome(
                    mapReceiptStage(current.stage, command: label, startedAt: startedAt),
                    start: start,
                    originalRecordingEpoch: commandOriginalRecordingEpoch
                )
            }
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                break
            }
        }

        if let current = adapter.receipt(of: op) {
            return finishOutcome(
                mapReceiptStage(current.stage, command: label, startedAt: startedAt),
                start: start,
                originalRecordingEpoch: commandOriginalRecordingEpoch
            )
        }
        appendLog(command: label, stage: "outcomeUnknown", startedAt: startedAt, detail: "no outcome")
        return finishOutcome(
            .outcomeUnknown,
            start: start,
            originalRecordingEpoch: commandOriginalRecordingEpoch
        )
    }

    private func finishOutcome(
        _ outcome: CameraCommandOutcome,
        start: Bool,
        originalRecordingEpoch: UInt64
    ) -> CameraCommandOutcome {
        let verb = start ? "Start" : "Stop"
        switch outcome {
        case .confirmed:
            commandStatusMessage = nil
        case .refused(let reason):
            commandStatusMessage = "\(verb) refused (\(reason))"
        case .notSent(let reason):
            commandStatusMessage = "\(verb) not sent (\(reason))"
        case .timedOut, .outcomeUnknown, .acceptedUnconfirmed:
            let supersededByNewerTake = !start
                && recordingEpoch != originalRecordingEpoch
                && recordingTransitionState == .recording
                && telemetry.recording.isConfirmedRecording
            if supersededByNewerTake {
                // An older Stop attempt was superseded by a newer confirmed take on this link;
                // preserve the newer take's confirmed recording state and epoch untouched.
                commandStatusMessage = nil
            } else {
                // Codex P1: never leave stale green STOPPED after an unconfirmed command.
                recordingTransitionState = .unknown
                controlPort.rawStatus.recordingReported = false
                var updated = telemetry
                updated.recording = .unknown
                setTelemetry(updated)
                commandStatusMessage = "UNKNOWN — Check camera body"
                adapter.sessionDidChange()
                onRecordingStateChanged?(.unknown)
            }
        }
        return outcome
    }

    fileprivate func dispatchRecordFrame(
        start: Bool,
        admission: DJICommandAdmission?,
        onStage: (@MainActor (ControlWireEvent) -> Void)?
    ) {
        let label = start ? "startRecording" : "stopRecording"
        let startedAt = now()
        guard let handle = datalink, !handle.isClosed, handle.isFlowHealthy else {
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "datalink unavailable")
            onStage?(.notSent)
            return
        }
        if start && (hasUnresolvedFormatPoke || isFormatPokeInFlight) {
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "unresolved format poke at wire dispatch")
            onStage?(.notSent)
            return
        }

        let frame = CaptureCommand.frame(
            mode: controlPort.currentShootingMode,
            model: resolvedModel,
            isRecording: !start
        )

        let attemptID = UUID()
        let originalRecordingEpoch = recordingEpoch
        let originalConfirmedStopCount = confirmedStopCount
        let placeholder = ActiveRecordAttempt(
            id: attemptID,
            targetRecording: start,
            cmdId: frame.cmdId,
            originalRecordingEpoch: originalRecordingEpoch,
            originalConfirmedStopCount: originalConfirmedStopCount,
            activeSequences: [],
            frame: frame,
            admission: admission,
            startedAt: startedAt,
            onStage: onStage
        )
        activeRecordAttempt = placeholder

        let seq: UInt16?
        if let admission {
            seq = handle.send(frame, admission: admission)
        } else {
            seq = handle.send(frame)
        }

        guard let seq else {
            if activeRecordAttempt?.id == attemptID {
                activeRecordAttempt = nil
            }
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "wire write skipped")
            onStage?(.notSent)
            return
        }

        if var current = activeRecordAttempt, current.id == attemptID {
            current.activeSequences.insert(seq)
            activeRecordAttempt = current
            scheduleSingleRetransmit(
                attemptID: attemptID,
                generation: generation,
                expectedRecordingEpoch: originalRecordingEpoch,
                expectedConfirmedStopCount: originalConfirmedStopCount
            )
        }

        appendLog(
            command: label,
            stage: "sent",
            startedAt: startedAt,
            detail: String(format: "0x%02X/0x%02X seq=%u", frame.cmdSet, frame.cmdId, seq)
        )
        onStage?(.sent)
    }

    private func scheduleSingleRetransmit(
        attemptID: UUID,
        generation myGen: Int,
        expectedRecordingEpoch: UInt64,
        expectedConfirmedStopCount: UInt64
    ) {
        retransmitTask?.cancel()
        retransmitTask = nil
        guard timing.retransmitDelay > .zero else { return }
        retransmitTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.sleep(self.timing.retransmitDelay)
            } catch {
                return
            }
            guard !Task.isCancelled,
                self.generation == myGen,
                self.recordingEpoch == expectedRecordingEpoch,
                self.confirmedStopCount == expectedConfirmedStopCount,
                self.hasFreshRecordingTelemetry,
                var attempt = self.activeRecordAttempt,
                attempt.id == attemptID,
                attempt.originalRecordingEpoch == expectedRecordingEpoch,
                attempt.originalConfirmedStopCount == expectedConfirmedStopCount,
                !attempt.acknowledged,
                self.recordingTransitionState == (attempt.targetRecording ? .idle : .recording),
                let handle = self.datalink,
                !handle.isClosed,
                handle.isFlowHealthy
            else { return }

            let seq: UInt16?
            if let admission = attempt.admission {
                seq = handle.send(attempt.frame, admission: admission)
            } else {
                seq = handle.send(attempt.frame)
            }
            if let seq {
                attempt.activeSequences.insert(seq)
                self.activeRecordAttempt = attempt
                let label = attempt.targetRecording ? "startRecording" : "stopRecording"
                self.appendLog(
                    command: label,
                    stage: "retransmit",
                    startedAt: attempt.startedAt,
                    detail: String(format: "seq=%u", seq)
                )
            }
        }
    }

    private func handleInboundFrame(_ frame: Duml.Frame, generation myGen: Int) {
        guard generation == myGen, datalink != nil else { return }
        let currentNow = now()
        lastFrameReceivedAt = currentNow
        receivedBytesSinceLastTick += frame.payload.count + 13

        // Diagnostic logging for live-view enable (0x09/0xA8) replies so field logs prove camera
        // acceptance vs E0/unsupported per receiver byte.
        if frame.cmdSet == 0x09, frame.cmdId == 0xA8 {
            let hex = frame.payload.prefix(32).map { String(format: "%02X", $0) }.joined(separator: " ")
            log(String(
                format: "livePreview RX 09/A8 src=%02X dst=%02X flags=%02X seq=%u len=%d payload=%@",
                frame.sender,
                frame.receiver,
                frame.flags,
                frame.seq,
                frame.payload.count,
                hex
            ))
        }

        // Forward 0x00/0x27 DUML media manifest chunks to any active media browse session.
        if frame.cmdSet == 0x00, frame.cmdId == 0x27 {
            onMediaChunkFrame?(frame)
        }

        // Capture camera ACK replies for pending media playback requests (0x02/0x0C).
        if Duml.isCommandReply(frame.flags) {
            let mediaKey = PendingMediaReplyKey(cmdSet: frame.cmdSet, cmdId: frame.cmdId, seq: frame.seq)
            if awaitingMediaReplyKeys.contains(mediaKey) {
                receivedMediaReplies[mediaKey] = frame
            }
            if mediaKey == pendingExitPlaybackReplyKey {
                pendingExitPlaybackReplyKey = nil
                // Because `0x02/0x0C` replies and `0x02/0x80` status frames share the same FIFO
                // ingress queue, arming the baseline right here fences every pre-exit `0x02/0x80`
                // while immediately accepting any post-exit `0x02/0x80` that follows in the batch.
                if isPlaybackExitUncertain && !awaitingPostExitTelemetry {
                    awaitingPostExitTelemetry = true
                    playbackExitBaseline0280Count = status0280ObservationCount
                    lastArmedExitBaseline0280Count = status0280ObservationCount
                }
            }
        }

        // Capture camera and gimbal ACK replies for pending setting and inspector commands
        // (0x02/* uses flags 0xC0; 0x04/* gimbal replies use flags 0x80).
        var matchedPendingControlReply = false
        if (frame.cmdSet == 0x02 || frame.cmdSet == 0x04), Duml.isCommandReply(frame.flags) {
            let settingKey = PendingSettingKey(cmdSet: frame.cmdSet, cmdId: frame.cmdId, seq: frame.seq)
            if awaitingSettingKeys.contains(settingKey) {
                matchedPendingControlReply = true
                receivedSettingReplies[settingKey] = PendingSettingReply(
                    reply: CameraReply.parse(frame.payload),
                    payload: frame.payload,
                    frame: frame
                )
            }
        }

        // Capture live ActiveTrack box pushes (0x02/0x89) and sequence/freshness-matched tracking
        // poll replies (0x02/0xA5), enforcing `TrackingClearPolicy` and `TrackingStartPolicy`.
        if frame.cmdSet == 0x02 && frame.cmdId == 0x89,
           let liveBox = TrackingBox.parseLivePush(frame.payload)
        {
            let nowDate = dateNow()
            let allowedAfterClear = TrackingClearPolicy.shouldApplyLivePush(
                operatorClearedAt: trackingClearedAt,
                now: nowDate
            )
            let matchesRequested = TrackingStartPolicy.accepts(
                liveBox,
                requested: trackingRequestedBox,
                secondsSinceRequest: trackingRequestedAt.map { nowDate.timeIntervalSince($0) }
            )
            if allowedAfterClear && matchesRequested {
                lastTrackingPushAt = nowDate
                trackingClearedAt = nil
                // Retain `trackingRequestedBox` / `trackingRequestedAt` until `TrackingStartPolicy.settle`
                // expires naturally so delayed pushes for a prior subject cannot slip past afterwards.
                let shouldUpdate: Bool
                if !controlState.trackingActive || controlState.trackingSearching {
                    shouldUpdate = true
                } else if let prev = controlState.trackingBox {
                    shouldUpdate = abs(prev.centerX - liveBox.centerX) >= 0.02
                        || abs(prev.centerY - liveBox.centerY) >= 0.02
                        || abs(prev.width - liveBox.width) >= 0.02
                        || abs(prev.height - liveBox.height) >= 0.02
                } else {
                    shouldUpdate = true
                }
                if shouldUpdate {
                    setConfirmedTracking(active: true, box: liveBox)
                }
                confirmCapability(.builtInTracking)
            }
        } else if frame.cmdSet == 0x02 && frame.cmdId == 0xA5,
                  Duml.isCommandReply(frame.flags)
        {
            pruneExpiredTrackingPolls(at: currentNow)
            if let deadline = activeTrackingPollDeadlines.removeValue(forKey: frame.seq),
               currentNow <= deadline,
               let poll = TrackingPoll.parse(frame.payload)
            {
                switch poll {
                case .locked(let box):
                    markTrackingLockedFromPoll(box: box)
                case .idle:
                    // During an active acquisition search, keep searching until the bounded window ends.
                    if !controlState.trackingSearching {
                        markTrackingIdle()
                    }
                }
            }
        }

        // Match only genuine command replies for the in-flight record command's opcode and sequence.
        if frame.cmdSet == 0x02,
            Duml.isCommandReply(frame.flags),
            var attempt = activeRecordAttempt,
            frame.cmdId == attempt.cmdId,
            attempt.activeSequences.contains(frame.seq)
        {
            let reply = CameraReply.parse(frame.payload)
            let label = attempt.targetRecording ? "startRecording" : "stopRecording"
            if attempt.acknowledged {
                // First packet was already accepted (0x00); ignore any late reply (e.g. 0xDF
                // "already recording") from a retransmitted packet so we never falsely reject.
                appendLog(
                    command: label,
                    stage: "duplicateReplyIgnored",
                    startedAt: attempt.startedAt,
                    detail: String(format: "seq=%u %@", frame.seq, reply.message)
                )
            } else {
                retransmitTask?.cancel()
                retransmitTask = nil
                let rtt = elapsedMilliseconds(since: attempt.startedAt)
                lastCommandRTTMs = rtt
                if reply.isSuccess {
                    attempt.acknowledged = true
                    activeRecordAttempt = attempt
                    appendLog(
                        command: label,
                        stage: "acknowledged",
                        startedAt: attempt.startedAt,
                        detail: String(format: "reply 0x00 seq=%u", frame.seq)
                    )
                    attempt.onStage?(.acknowledged)
                } else {
                    let refusalDetail = Self.describeRecordRefusal(
                        reply,
                        model: resolvedModel,
                        modelId: camera.modelId,
                        isStart: attempt.targetRecording
                    )
                    lastRecordRefusalReason = refusalDetail
                    appendLog(
                        command: label,
                        stage: "refused",
                        startedAt: attempt.startedAt,
                        detail: refusalDetail
                    )
                    activeRecordAttempt = nil
                    attempt.onStage?(.refused)
                }
            }
        }

        // Reject stale/unmatched command replies for inspector GET opcodes (`0x02/0x8E`, `0x02/0xA0`,
        // `0x04/0x50`) so a timed-out refresh cannot overwrite a newer confirmed setting.
        let isInspectorGetReply = Duml.isCommandReply(frame.flags) && (
            (frame.cmdSet == 0x02 && (frame.cmdId == 0x8E || frame.cmdId == 0xA0))
                || (frame.cmdSet == 0x04 && frame.cmdId == 0x50)
        )
        let allowStatusDecode = !isInspectorGetReply || matchedPendingControlReply

        // Clear stale colorMode or zoomLens when an explicit subscribe push carries an
        // unrecognized/invalid value (OpenCine's decoder leaves prior fields intact on nil).
        // Count only valid measurements that actually supply the effective zoom factor
        // (`cam_lens_state` valid lens, or `cam_fov` non-zero raw when no lens is cached).
        var clearedStaleSubscribeField = false
        var isEffectiveZoomFeedback = false
        let subscribePush: (name: String, value: [UInt8])? = if allowStatusDecode,
            frame.cmdSet == 0x00,
            frame.cmdId == 0x99
        {
            SubscribePush.parse(frame.payload)
        } else {
            nil
        }
        if let item = subscribePush {
            if item.name == "cam_image_effect",
               item.value.count > 2,
               ColorMode.parseImageEffect(item.value, model: resolvedModel) == nil,
               controlPort.rawStatus.colorMode != nil
            {
                controlPort.rawStatus.colorMode = nil
                clearedStaleSubscribeField = true
            }
            if item.name == "cam_lens_state", item.value.count >= 16 {
                if CamFov.lensAt14(item.value) != nil {
                    // Clear obsolete cam_fov raw so a later invalid lens push cannot revert to an older FOV value.
                    controlPort.rawStatus.zoomFactorRaw = 0
                    isEffectiveZoomFeedback = true
                } else if controlPort.rawStatus.zoomLens != nil {
                    controlPort.rawStatus.zoomLens = nil
                    clearedStaleSubscribeField = true
                }
            } else if item.name == "cam_fov",
                      let raw = CamFov.rawAt0(item.value),
                      raw > 0,
                      controlPort.rawStatus.zoomLens == nil
            {
                isEffectiveZoomFeedback = true
            }
        }

        // Capture pre-decode storage fields before OpenCine applies 0x02/0x80 or 0x02/0xDC so:
        // (1) blanked 0/0 playback blocks are not misclassified as fresh SD capacity, and
        // (2) time-only 0x02/0x80 frames with 0/0 capacity never zero out a fresh cached freeMB (N36).
        let previousSDTotalMb = controlPort.rawStatus.sdTotalMb
        let previousAggregateTotalMb = controlPort.rawStatus.storageTotalMb
        let previousAggregateFreeMb = controlPort.rawStatus.storageFreeMb
        let storageUpdateFlags = allowStatusDecode
            ? Self.storageFreshnessFlags(frame, previousSDTotalMb: previousSDTotalMb)
            : StorageFreshnessFlags()
        let isRecordRemainingTimeFrame = allowStatusDecode
            && Self.carriesFreshRecordRemainingTime(frame)

        // Decode inbound `0x02/0xA0` GET replies via our length-preserving `DJIAudioDspBlobCodec`
        // so 27-byte Pocket 3 / Pocket 4 Pro blobs retain byte `@26` without OpenCine's 26 B truncation.
        // Also decode matched `0x02/0x8E` GET replies for FOV (`0x0009`) when provided.
        var decodedFovReadback: FovSetting?
        let statusApplied: Bool
        if allowStatusDecode && frame.cmdSet == 0x02 && frame.cmdId == 0xA0 {
            if let blob = DJIAudioDspBlobCodec.decode(frame: frame) {
                DJIAudioDspBlobCodec.apply(blob, to: &controlPort.rawStatus)
                statusApplied = true
            } else {
                statusApplied = false
            }
        } else if allowStatusDecode && frame.cmdSet == 0x02 && frame.cmdId == 0x8E,
                  let parsed = CameraParam.parseGetReply(frame.payload),
                  parsed.pid == CameraParam.fov.rawValue,
                  let fov = FovSetting(rawValue: parsed.value)
        {
            decodedFovReadback = fov
            statusApplied = true
        } else {
            statusApplied = allowStatusDecode && CameraStatusDecoder.apply(frame, to: &controlPort.rawStatus, model: resolvedModel)
        }

        if statusApplied && frame.cmdSet == 0x02 && frame.cmdId == 0x80 && !storageUpdateFlags.aggregate {
            // Preserve prior aggregate capacity when a time-only 0x02/0x80 frame carries 0/0 (or an
            // invalid capacity pair) so OpenCine's `storageFreeMb = 0` write cannot fake a full card.
            controlPort.rawStatus.storageTotalMb = previousAggregateTotalMb
            controlPort.rawStatus.storageFreeMb = previousAggregateFreeMb
        }

        if statusApplied && frame.cmdSet == 0x0D && frame.cmdId == 0x02 {
            // N35: Gate `0x0D/0x02 @27` dock detection strictly to verified Osmo Nano (`0x0019`)
            // so Action 6's constant `0x20` byte (even under an unverified manual-IP name) never
            // reports a false dock. Preserve prior dock state on short (21..33 B) verified Nano frames.
            if let nanoDocked = Self.decodeNanoDockState(
                fromBatteryFrame: frame,
                modelId: camera.modelId,
                model: resolvedModel
            ) {
                controlPort.rawStatus.docked = nanoDocked
                observedNanoDockState = nanoDocked
            } else if !Self.isVerifiedOsmoNano(modelId: camera.modelId, model: resolvedModel) {
                controlPort.rawStatus.docked = false
                observedNanoDockState = nil
            }
        }

        if statusApplied || clearedStaleSubscribeField {
            if let decodedFovReadback {
                setConfirmedFOV(decodedFovReadback)
            }
            if frame.cmdSet == 0x02 && frame.cmdId == 0x80,
               let decodedTransition = DJIRecordingTransitionState.fromStatus0280Payload(frame.payload)
            {
                status0280ObservationCount &+= 1
                recordingTransitionState = decodedTransition
                switch decodedTransition {
                case .idle:
                    controlPort.rawStatus.recordingReported = true
                    controlPort.rawStatus.isRecording = false
                case .recording:
                    controlPort.rawStatus.recordingReported = true
                    controlPort.rawStatus.isRecording = true
                case .starting, .stopping, .unknown:
                    // Transitional states `0x41` (Starting) and `0xC1` (Stopping) must NEVER
                    // collapse into `.stopped` or `.recording` for OpenCine admission or StageCam
                    // pre-roll/recording-only guards.
                    controlPort.rawStatus.recordingReported = false
                    controlPort.rawStatus.isRecording = false
                }
                if decodedTransition == .stopping,
                   var attempt = activeRecordAttempt,
                   attempt.targetRecording
                {
                    // An intervening stop/abort while waiting for Start confirmation means any
                    // subsequent `0x81` may belong to a replacement take, not this Start command.
                    attempt.sawInterveningStopOrAbort = true
                    activeRecordAttempt = attempt
                }
                if isTestingCapabilities, let prevEvidence = capabilityTestLastEvidenceAt {
                    let maxGap = min(timing.staleLinkTimeout, Duration.seconds(2))
                    if (currentNow - prevEvidence) >= maxGap {
                        capabilityTestTelemetryGapDetected = true
                    }
                    capabilityTestLastEvidenceAt = currentNow
                }
                lastRecordingStatusAt = currentNow
                if !controlPort.rawStatus.inPlayback {
                    lastNonPlayback0280At = currentNow
                }
                if decodedTransition == .recording || decodedTransition == .starting || decodedTransition == .stopping {
                    // Abort any active preview format-poke settle delay immediately when recording starts/transitions.
                    activeFormatPokeSleepTask?.cancel()
                }
                if isPlaybackExitUncertain,
                   awaitingPostExitTelemetry,
                   let baseline = playbackExitBaseline0280Count,
                   status0280ObservationCount > baseline,
                   !controlPort.rawStatus.inPlayback
                {
                    isPlaybackExitUncertain = false
                    awaitingPostExitTelemetry = false
                    playbackExitBaseline0280Count = nil
                    pendingPlaybackExitGeneration = nil
                }
                if commandStatusMessage?.hasPrefix("Recording status stale") == true
                    || (controlPort.rawStatus.recordingReported && commandStatusMessage?.hasPrefix("UNKNOWN") == true)
                {
                    commandStatusMessage = nil
                }
            }
            if frame.cmdSet == 0x04 && frame.cmdId == 0x27 {
                gimbalStickMapping.noteBodyFace(controlPort.rawStatus.gimbalFace)
            }
            let isBatteryFrame = (frame.cmdSet == 0x0D && frame.cmdId == 0x02)
            let isAudioFrame = subscribePush?.name == "cam_audio_status_v2"
            let isZoomFrame = Self.carriesFreshZoomTelemetry(
                frame,
                hasCachedLensPosition: controlPort.rawStatus.zoomLens != nil
            )
            // Skip display telemetry diffing on 20-50 Hz pure gimbal attitude heartbeats,
            // updating only the @ObservationIgnored pose cache and rare mode-family transitions.
            if frame.cmdSet == 0x04 && frame.cmdId == 0x05 {
                gimbalStickMapping.applyAttitude(frame.payload)
                if let layout = GimbalStick.AttitudeLayout(frame.payload) {
                    lastGimbalNativePitchWire = layout.nativePitch
                    if let yaw = GimbalStick.yawTenthDeg(frame.payload) {
                        lastGimbalYawDeg = Double(yaw) / 10.0
                    }
                    if let displayPitch = GimbalStick.pitchTenthDeg(frame.payload) {
                        lastGimbalDisplayPitchDeg = Double(displayPitch) / 10.0
                    }
                    if let pitch = GimbalStick.nativePitchTenthDeg(frame.payload) {
                        lastGimbalNativePitchDeg = Double(pitch) / 10.0
                    }
                    lastGimbalAttitudeAt = currentNow
                }
                if controlPort.rawStatus.gimbalModeFamily != lastObservedGimbalModeFamily
                    || requestedControlState.gimbalMode != nil
                {
                    if controlPort.rawStatus.gimbalModeFamily != lastObservedGimbalModeFamily {
                        lastObservedGimbalModeFamily = controlPort.rawStatus.gimbalModeFamily
                        syncControlStateFromRawStatus()
                    }
                    reconcileControlReadback(frame: frame, subscribePush: nil, decodedFov: nil)
                }
            } else if isAudioFrame {
                // 10-30 Hz DJI audio level fast-path: update ONLY isolated `audioLevels` without
                // running full telemetry sync, formatting timecode, rebuilding control state,
                // recomputing zoom stops, or bumping admission state.
                audioFastPathCount &+= 1
                let hadAudioLevels = (audioLevels != nil)
                applyAudioLevelUpdate(from: controlPort.rawStatus, at: currentNow)
                if hadAudioLevels != (audioLevels != nil) {
                    adapter.sessionDidChange()
                }
                return
            } else {
                syncTelemetry(
                    from: controlPort.rawStatus,
                    isBatteryUpdate: isBatteryFrame,
                    isAudioUpdate: isAudioFrame,
                    isZoomUpdate: isZoomFrame,
                    isZoomFeedbackUpdate: isEffectiveZoomFeedback,
                    storageUpdateFlags: storageUpdateFlags,
                    isRecordRemainingTimeUpdate: isRecordRemainingTimeFrame,
                    at: currentNow
                )
                syncControlStateFromRawStatus()
                reconcileControlReadback(
                    frame: frame,
                    subscribePush: subscribePush,
                    decodedFov: decodedFovReadback
                )
                if frame.cmdSet == 0x02 && frame.cmdId == 0x80,
                   controlPort.rawStatus.recordingReported,
                   !controlPort.rawStatus.isRecording,
                   pendingPlaybackExitGeneration == connectionGeneration
                {
                    schedulePendingPlaybackExitRecoveryIfNeeded()
                }
            }
            if var attempt = activeRecordAttempt,
                attempt.targetRecording,
                confirmedStopCount != attempt.originalConfirmedStopCount
            {
                attempt.sawInterveningStopOrAbort = true
                activeRecordAttempt = attempt
            }
            if let attempt = activeRecordAttempt,
                !attempt.targetRecording,
                recordingEpoch != attempt.originalRecordingEpoch
            {
                // Original Stop attempt has been superseded by a newer recording take on this link.
                // Retire immediately without retransmitting or wiping out the newer take's telemetry.
                retransmitTask?.cancel()
                retransmitTask = nil
                appendLog(
                    command: "stopRecording",
                    stage: "superseded",
                    startedAt: attempt.startedAt,
                    detail: "recordingEpoch \(attempt.originalRecordingEpoch) -> \(recordingEpoch)"
                )
                activeRecordAttempt = nil
                attempt.onStage?(.unconfirmed)
            }
            if let attempt = activeRecordAttempt,
                controlPort.rawStatus.recordingReported,
                controlPort.rawStatus.isRecording == attempt.targetRecording,
                recordingTransitionState == (attempt.targetRecording ? .recording : .idle)
            {
                if attempt.targetRecording {
                    // Capability-test ownership requires a matching Start ACK plus no intervening
                    // stop/abort so a lost Start packet + manual on-body Start never grants ownership.
                    if attempt.acknowledged
                        && !attempt.sawInterveningStopOrAbort
                        && confirmedStopCount == attempt.originalConfirmedStopCount
                    {
                        lastConfirmedStartTakeEpoch = recordingEpoch
                    } else {
                        lastConfirmedStartTakeEpoch = nil
                    }
                }
                retransmitTask?.cancel()
                retransmitTask = nil
                let label = attempt.targetRecording ? "startRecording" : "stopRecording"
                appendLog(
                    command: label,
                    stage: "confirmed",
                    startedAt: attempt.startedAt,
                    detail: "0x02/0x80 recording=\(attempt.targetRecording)"
                )
                activeRecordAttempt = nil
                attempt.onStage?(.confirmed)
            }
            // Use `sessionDidChange()` for telemetry updates (`linkDidChange()` aborts in-flight ops).
            adapter.sessionDidChange()
            refreshAdmissionRevision()
            if recordingTransitionState == .idle,
               !usesContinuousWarmPreview,
               isLivePreviewRequested,
               !isCameraLiveStreamEnabled,
               let handle = datalink,
               !handle.isClosed
            {
                maybeStartNonWarmLiveView(on: handle, reason: "confirmedStopped")
            }
        }
    }

    private func pruneExpiredTrackingPolls(at currentNow: MonotonicInstant) {
        activeTrackingPollDeadlines = activeTrackingPollDeadlines.filter { $0.value >= currentNow }
    }

    /// Reconciles per-field `readbackRevisions`, `requestedControlState`,
    /// `pendingPresetConfirmation`, and `unresolvedFormatPoke` strictly from fields decoded out of
    /// the incoming frame payload (never on `0x00` ACK alone or unrelated/partial telemetry).
    private func reconcileControlReadback(
        frame: Duml.Frame,
        subscribePush: (name: String, value: [UInt8])?,
        decodedFov: FovSetting?
    ) {
        if decodedFov != nil {
            readbackRevisions.fov &+= 1
            updateRequestedControlState { $0.fov = nil }
        }

        switch (frame.cmdSet, frame.cmdId) {
        case (0x00, 0x99):
            guard let item = subscribePush else { return }
            switch item.name {
            case "cam_expo_param" where item.value.count >= 8:
                let decodedMode = ExpoMode.parseExpoParam(item.value)
                let decodedShutter = ExpoParam.shutterDenom(item.value)
                let decodedIso = ExpoParam.isoIndex(item.value)
                let decodedEv = ExpoParam.evComp(item.value)
                if decodedMode != nil { readbackRevisions.expoMode &+= 1 }
                if decodedShutter != nil || decodedMode == .auto { readbackRevisions.shutter &+= 1 }
                if decodedIso != nil { readbackRevisions.iso &+= 1 }
                if decodedEv != nil { readbackRevisions.evComp &+= 1 }
                updateRequestedControlState {
                    if decodedMode != nil { $0.expoMode = nil }
                    if decodedShutter != nil || decodedMode == .auto { $0.shutterDenom = nil }
                    if decodedIso != nil { $0.isoIndex = nil }
                    if decodedEv != nil { $0.evComp = nil }
                }
            case ApertureStrategy.stateKey:
                guard ApertureStrategy.parseState(item.value) != nil else { return }
                readbackRevisions.apertureStrategy &+= 1
                updateRequestedControlState { $0.apertureStrategy = nil }
            case "cam_image_effect" where item.value.count > 2:
                let decodedColor = ColorMode.parseImageEffect(item.value, model: resolvedModel)
                let decodedWB = WhiteBalance.parseImageEffect(item.value)
                let pendingWB = requestedControlState.whiteBalance
                readbackRevisions.colorMode &+= 1
                if decodedWB != nil { readbackRevisions.whiteBalance &+= 1 }
                updateRequestedControlState {
                    $0.colorMode = nil
                }
                if let decodedWB {
                    if resolvedModel.isPocket3,
                       let pendingWB,
                       pendingWB.tint != 0
                    {
                        let modeAndKelvinMatch = decodedWB.mode == pendingWB.mode
                            && (pendingWB.mode == .auto || decodedWB.kelvin == pendingWB.kelvin)
                        if decodedWB == pendingWB {
                            pendingPocket3TintCheck = nil
                            updateRequestedControlState { $0.whiteBalance = nil }
                        } else if modeAndKelvinMatch {
                            let currentNow = now()
                            if var tintCheck = pendingPocket3TintCheck,
                               tintCheck.target == pendingWB,
                               tintCheck.isTintOnlyChange
                            {
                                // On a tint-only change (same mode & Kelvin), tolerate 1 delayed
                                // pre-ACK push carrying the previous tint within the bounded window;
                                // reject once a second mismatched push arrives or the deadline expires.
                                tintCheck.observedMismatchedPushes += 1
                                if tintCheck.observedMismatchedPushes >= 2 || currentNow >= tintCheck.deadline {
                                    pendingPocket3TintCheck = nil
                                    updateRequestedControlState { $0.whiteBalance = nil }
                                    reportPocket3TintMismatch(requested: pendingWB.tint, reported: decodedWB.tint)
                                } else {
                                    pendingPocket3TintCheck = tintCheck
                                }
                            } else {
                                pendingPocket3TintCheck = nil
                                updateRequestedControlState { $0.whiteBalance = nil }
                                reportPocket3TintMismatch(requested: pendingWB.tint, reported: decodedWB.tint)
                            }
                        }
                        // Ignore delayed pre-ACK pushes carrying an earlier mode/Kelvin so the
                        // pending request remains live until matching readback arrives.
                    } else {
                        pendingPocket3TintCheck = nil
                        updateRequestedControlState { $0.whiteBalance = nil }
                    }
                }
                if var pending = pendingPresetConfirmation {
                    if decodedColor == pending.color {
                        pending.sawColorReadback = true
                        if pending.sawFormatReadback && pending.sawColorReadback {
                            lastAppliedPresetName = pending.name
                            pendingPresetConfirmation = nil
                            updateRequestedControlState { $0.presetName = nil }
                        } else {
                            pendingPresetConfirmation = pending
                        }
                    } else {
                        pendingPresetConfirmation = nil
                        updateRequestedControlState { $0.presetName = nil }
                    }
                }
            case "cam_video_param_v2" where item.value.count >= 2:
                // Decode exact format directly from the incoming frame payload (never fall back to
                // stale cached `rawStatus.fps` when the incoming FPS index is unknown!).
                let incomingFormat = VideoFormat.parseVideoParamV2(item.value)
                let hasValidIncomingFPS = (incomingFormat?.frameRate.fps ?? 0) > 0
                let exactIncomingFormat: VideoFormat? = hasValidIncomingFPS ? incomingFormat : nil
                readbackRevisions.videoFormat &+= 1
                updateRequestedControlState {
                    $0.frameRate = nil
                    $0.videoFormat = nil
                }
                if var pending = pendingPresetConfirmation {
                    if exactIncomingFormat == pending.format {
                        pending.sawFormatReadback = true
                        if pending.sawFormatReadback && pending.sawColorReadback {
                            lastAppliedPresetName = pending.name
                            pendingPresetConfirmation = nil
                            updateRequestedControlState { $0.presetName = nil }
                        } else {
                            pendingPresetConfirmation = pending
                        }
                    } else {
                        pendingPresetConfirmation = nil
                        updateRequestedControlState { $0.presetName = nil }
                    }
                }
                if var pendingPoke = unresolvedFormatPoke,
                   pendingPoke.phase != .kickedAwaitingRestore,
                   let exactIncomingFormat
                {
                    if exactIncomingFormat == pendingPoke.originalFormat {
                        unresolvedFormatPoke = nil
                        unresolvedFormatPokeRestoreAckedAt = nil
                        if lastError?.contains("preview recovery") == true
                            || lastError?.contains("format recovery") == true
                        {
                            lastError = nil
                        }
                        log("livePreview Pocket 3 format restoration confirmed by fresh cam_video_param_v2 (\(pendingPoke.originalFormat.chipLabel))")
                        admissionRevision &+= 1
                    } else if pendingPoke.phase == .restoringAwaitingTelemetry,
                              pendingPoke.restoreCommandAcknowledged
                    {
                        // Camera reported a different format (e.g. still on temporary kick format)
                        // after ACKing restore: transition to `.restoreFailed` so bounded retry runs
                        // instead of staying stuck in `.restoringAwaitingTelemetry`.
                        pendingPoke.phase = .restoreFailed
                        pendingPoke.restoreCommandAcknowledged = false
                        pendingPoke.restoreRetryAttempts += 1
                        unresolvedFormatPoke = pendingPoke
                        unresolvedFormatPokeRestoreAckedAt = nil
                        admissionRevision &+= 1
                        log("livePreview Pocket 3 restore readback reported \(exactIncomingFormat.chipLabel) instead of \(pendingPoke.originalFormat.chipLabel); marking retryable")
                    }
                }
            case "cam_lens_state" where !item.value.isEmpty:
                let decodedFocusMode = OpenCineCameraVocabulary.FocusMode.parseLensState(item.value)
                let decodedFocusPoint = CamLensState.focusPoint(item.value)
                if decodedFocusMode != nil { readbackRevisions.focusMode &+= 1 }
                if decodedFocusPoint != nil { readbackRevisions.focusPoint &+= 1 }
                updateRequestedControlState {
                    if decodedFocusMode != nil { $0.focusMode = nil }
                    if decodedFocusPoint != nil { $0.focusPoint = nil }
                }
            default:
                break
            }

        case (0x02, 0x8E):
            if FocusTrackMode.parseReply(frame.payload) != nil {
                readbackRevisions.focusTrack &+= 1
                updateRequestedControlState { $0.focusTrack = nil }
            } else if let parsed = CameraParam.parseGetReply(frame.payload) {
                switch parsed.pid {
                case CameraParam.audioChannel.rawValue:
                    readbackRevisions.audioChannel &+= 1
                    updateRequestedControlState { $0.audioChannel = nil }
                case CameraParam.vocalBoost.rawValue:
                    readbackRevisions.vocalBoost &+= 1
                    updateRequestedControlState { $0.vocalBoost = nil }
                case CameraParam.isoLimit.rawValue:
                    readbackRevisions.isoLimit &+= 1
                    updateRequestedControlState { $0.isoLimit = nil }
                default:
                    break
                }
            }

        case (0x02, 0xA0):
            readbackRevisions.audioDsp &+= 1
            updateRequestedControlState {
                $0.windNoiseReduction = nil
                $0.directionalAudio = nil
            }

        case (0x04, 0x05):
            if let family = controlPort.rawStatus.gimbalModeFamily {
                readbackRevisions.gimbalModeFamily &+= 1
                updateRequestedControlState { req in
                    guard let requested = req.gimbalMode else { return }
                    switch family {
                    case .fpv, .directionLock:
                        req.gimbalMode = nil
                    case .follow:
                        if controlState.gimbalMode == requested {
                            req.gimbalMode = nil
                        }
                    }
                }
            }

        case (0x04, 0x50):
            readbackRevisions.gimbalParams &+= 1
            updateRequestedControlState { req in
                req.gimbalSpeed = nil
                if let requested = req.gimbalMode, controlState.gimbalMode == requested {
                    req.gimbalMode = nil
                }
            }

        default:
            break
        }
    }

    private func refreshAdmissionRevision() {
        let fp = AdmissionFingerprint(adapter.current)
        if fp != lastObservedAdmissionFingerprint {
            lastObservedAdmissionFingerprint = fp
            admissionRevision &+= 1
        }
    }

    private static func carriesFreshZoomTelemetry(
        _ frame: Duml.Frame,
        hasCachedLensPosition: Bool
    ) -> Bool {
        guard frame.cmdSet == 0x00, frame.cmdId == 0x99,
              let push = SubscribePush.parse(frame.payload)
        else { return false }
        switch push.name {
        case "cam_fov":
            // `CamFov.hybridFactor` prefers cached `zoomLens` over `cam_fov`, so only treat
            // `cam_fov` as fresh zoom telemetry when no lens position is cached.
            return !hasCachedLensPosition && CamFov.rawAt0(push.value) != nil
        case "cam_lens_state":
            return CamFov.lensAt14(push.value) != nil
        default:
            return false
        }
    }

    private func recordWarmHealthyOutputTick(at tickNow: MonotonicInstant) {
        if let prev = lastWarmHealthyOutputAt, (tickNow - prev) >= .seconds(5) {
            // Restart the sustained-health window after any >= 5 s output gap so two isolated
            // frames straddling a missed stall can never reset the warm-prime retry budget.
            warmHealthyOutputStartedAt = tickNow
        } else if warmHealthyOutputStartedAt == nil {
            warmHealthyOutputStartedAt = tickNow
        }
        lastWarmHealthyOutputAt = tickNow
    }

    private func maybeResetWarmPrimeBudgetIfSustained(at currentNow: MonotonicInstant) {
        guard usesContinuousWarmPreview,
              (warmPrimeAttempts > 0 || (didFirstPictureFormatPoke && !hasUnresolvedFormatPoke)),
              liveVideo.hasWarmDecodedOutput,
              let healthyStart = warmHealthyOutputStartedAt,
              let lastFrame = liveVideo.lastFrameAt
        else { return }
        let requiredWindow = max(Duration.milliseconds(1), timing.warmPrimeBudgetResetWindow)
        // Require continuous decoded output spanning the full window AND still arriving recently
        // so a single frame or two isolated frames across a gap can never reset the retry cap.
        guard (lastFrame - healthyStart) >= requiredWindow,
              (currentNow - lastFrame) < .seconds(5)
        else { return }
        let resetWarmAttempts = warmPrimeAttempts > 0
        warmPrimeAttempts = 0
        if !hasUnresolvedFormatPoke {
            didFirstPictureFormatPoke = false
        }
        warmHealthyOutputStartedAt = currentNow
        lastWarmHealthyOutputAt = currentNow
        if resetWarmAttempts {
            log("livePreview warmVT prime budget reset after sustained healthy output")
        }
    }

    /// True strictly when hardware BLE model ID confirms DJI Osmo Nano (`0x0019`, non-drone).
    /// Used for wire telemetry gates (`0x0D/0x02 @27`) where an unverified manual-IP name must
    /// never trigger Nano-only decoding on another body such as Action 6.
    public nonisolated static func isVerifiedOsmoNano(modelId: Int?, model: CameraModel) -> Bool {
        !model.isDrone && modelId == 0x0019
    }

    /// True for DJI Osmo Nano (`0x0019`, or `.nano` family when BLE model ID is absent).
    /// Used for advisory operator hints (such as `0xD6` USB cable hint on refused Start).
    public nonisolated static func isOsmoNano(modelId: Int?, model: CameraModel) -> Bool {
        guard !model.isDrone else { return false }
        if let modelId {
            return modelId == 0x0019
        }
        return model.family == .nano
    }

    /// Decodes `0x0D/0x02 @27` dock attachment strictly for verified Osmo Nano (`0x0019`).
    /// Returns `nil` for non-Nano bodies (e.g. Action 6's constant `0x20` byte), unverified
    /// manual-IP entries without `modelId == 0x0019`, or short frames.
    public nonisolated static func decodeNanoDockState(
        fromBatteryFrame frame: Duml.Frame,
        modelId: Int?,
        model: CameraModel
    ) -> Bool? {
        guard frame.cmdSet == 0x0D,
              frame.cmdId == 0x02,
              frame.payload.count >= 34,
              isVerifiedOsmoNano(modelId: modelId, model: model)
        else { return nil }
        return frame.payload[27] != 0
    }

    private nonisolated static func u32LE(_ p: [UInt8], _ i: Int) -> UInt32 {
        UInt32(p[i])
            | (UInt32(p[i + 1]) << 8)
            | (UInt32(p[i + 2]) << 16)
            | (UInt32(p[i + 3]) << 24)
    }

    private struct StorageFreshnessFlags {
        var aggregate = false
        var sd = false
        var internalStore = false
    }

    private func reportPocket3TintMismatch(requested: Int, reported: Int) {
        let mismatch = "\(camera.nickname) did not apply WB tint \(requested) (camera reported tint \(reported))."
        recordControlError(mismatch)
        appendLog(
            command: "setWhiteBalance",
            stage: "readbackMismatch",
            startedAt: now(),
            detail: "requested tint \(requested), reported \(reported)"
        )
    }

    private func expirePendingPocket3TintCheckIfNeeded(at currentNow: MonotonicInstant) {
        guard let tintCheck = pendingPocket3TintCheck, currentNow >= tintCheck.deadline else { return }
        pendingPocket3TintCheck = nil
        if requestedControlState.whiteBalance == tintCheck.target {
            updateRequestedControlState { $0.whiteBalance = nil }
            let reportedTint = controlState.whiteBalance?.tint ?? 0
            if reportedTint != tintCheck.target.tint {
                reportPocket3TintMismatch(requested: tintCheck.target.tint, reported: reportedTint)
            }
        }
    }

    private nonisolated static func storageFreshnessFlags(
        _ frame: Duml.Frame,
        previousSDTotalMb: Int
    ) -> StorageFreshnessFlags {
        let p = frame.payload
        switch (frame.cmdSet, frame.cmdId) {
        case (0x02, 0x80) where p.count >= 13:
            let total = Int(u32LE(p, 5))
            let free = Int(u32LE(p, 9))
            let fresh = (1...50_000_000).contains(total)
                && (0...50_000_000).contains(free)
                && free <= total
            return StorageFreshnessFlags(aggregate: fresh, sd: false, internalStore: false)
        case (0x02, 0xDC) where p.count >= 22:
            let sdTotal = Int(u32LE(p, 6))
            let sdFree = Int(u32LE(p, 10))
            let firstBlockBlanked = sdTotal == 0 && previousSDTotalMb > 0
            let freshSD = !firstBlockBlanked
                && (1...50_000_000).contains(sdTotal)
                && (0...50_000_000).contains(sdFree)
                && sdFree <= sdTotal
            let freshInternal: Bool
            if p.count >= 32 {
                let it = Int(u32LE(p, 24))
                let ifree = Int(u32LE(p, 28))
                freshInternal = (1...50_000_000).contains(it)
                    && (0...50_000_000).contains(ifree)
                    && ifree <= it
            } else {
                freshInternal = false
            }
            return StorageFreshnessFlags(aggregate: false, sd: freshSD, internalStore: freshInternal)
        default:
            return StorageFreshnessFlags()
        }
    }

    private nonisolated static func carriesFreshRecordRemainingTime(_ frame: Duml.Frame) -> Bool {
        let p = frame.payload
        guard frame.cmdSet == 0x02, frame.cmdId == 0x80, p.count >= 21 else { return false }
        let remain = Int(u32LE(p, 17))
        return (1...86_400).contains(remain)
    }

    private func computeFreshStorageTelemetry() -> (freeMB: Int?, totalMB: Int?, remainingSeconds: Int?) {
        let liveStatus = controlPort.rawStatus
        let storageFree: Int?
        let storageTotal: Int?
        if lastAggregateStorageAt != nil || lastSDStorageAt != nil {
            if let readout = liveStatus.storageReadout {
                storageFree = Int(readout.freeBytes / 1_048_576)
                storageTotal = readout.totalBytes.map { Int($0 / 1_048_576) }
            } else if lastInternalStorageAt != nil, liveStatus.internalTotalMb > 0, liveStatus.internalFreeMb >= 0 {
                storageFree = liveStatus.internalFreeMb
                storageTotal = liveStatus.internalTotalMb
            } else {
                storageFree = nil
                storageTotal = nil
            }
        } else if lastInternalStorageAt != nil, liveStatus.internalTotalMb > 0, liveStatus.internalFreeMb >= 0 {
            storageFree = liveStatus.internalFreeMb
            storageTotal = liveStatus.internalTotalMb
        } else {
            storageFree = nil
            storageTotal = nil
        }

        let hasFreshCapacity = lastAggregateStorageAt != nil || lastSDStorageAt != nil || lastInternalStorageAt != nil
        let remainSec: Int? = if lastRecordRemainingTimeAt != nil, liveStatus.recordRemainingSec > 0 {
            liveStatus.recordRemainingSec
        } else if hasFreshCapacity, storageFree == 0 {
            0
        } else {
            nil
        }
        return (storageFree, storageTotal, remainSec)
    }

    @discardableResult
    private func applyStorageFreshness(
        flags: StorageFreshnessFlags,
        isRecordRemainingTimeUpdate: Bool,
        at currentNow: MonotonicInstant
    ) -> Bool {
        let timeout = timing.storageTelemetryStaleTimeout
        var anyExpired = false
        if flags.aggregate {
            lastAggregateStorageAt = currentNow
        } else if let ts = lastAggregateStorageAt, (currentNow - ts) >= timeout {
            lastAggregateStorageAt = nil
            controlPort.rawStatus.storageTotalMb = 0
            controlPort.rawStatus.storageFreeMb = 0
            anyExpired = true
        }
        if flags.sd {
            lastSDStorageAt = currentNow
        } else if let ts = lastSDStorageAt, (currentNow - ts) >= timeout {
            lastSDStorageAt = nil
            controlPort.rawStatus.sdTotalMb = 0
            controlPort.rawStatus.sdFreeMb = 0
            anyExpired = true
        }
        if flags.internalStore {
            lastInternalStorageAt = currentNow
        } else if let ts = lastInternalStorageAt, (currentNow - ts) >= timeout {
            lastInternalStorageAt = nil
            controlPort.rawStatus.internalTotalMb = -1
            controlPort.rawStatus.internalFreeMb = -1
            anyExpired = true
        }
        if isRecordRemainingTimeUpdate {
            lastRecordRemainingTimeAt = currentNow
        } else if let ts = lastRecordRemainingTimeAt, (currentNow - ts) >= timeout {
            lastRecordRemainingTimeAt = nil
            controlPort.rawStatus.recordRemainingSec = 0
            anyExpired = true
        }
        return anyExpired
    }

    private func expireStaleStorageTelemetryIfNeeded(at currentNow: MonotonicInstant) {
        let anyExpired = applyStorageFreshness(
            flags: StorageFreshnessFlags(),
            isRecordRemainingTimeUpdate: false,
            at: currentNow
        )
        guard anyExpired else { return }
        let computed = computeFreshStorageTelemetry()
        var updated = telemetry
        updated.storageFreeMB = computed.freeMB
        updated.storageTotalMB = computed.totalMB
        updated.recordRemainingSeconds = computed.remainingSeconds
        if updated != telemetry {
            setTelemetry(updated)
            adapter.sessionDidChange()
            refreshAdmissionRevision()
        } else if presentation.storage.medium != activeStorageMedium {
            presentation.updateStorage(
                CameraStoragePresentation(
                    freeMB: computed.freeMB,
                    totalMB: computed.totalMB,
                    recordRemainingSeconds: computed.remainingSeconds,
                    medium: activeStorageMedium
                )
            )
            onAlertTelemetryChanged?()
        }
    }

    private func applyAudioLevelUpdate(from status: CameraStatus, at currentNow: MonotonicInstant) {
        if let raw = status.audioStatusRaw {
            lastFallbackAudioMeters = nil
            if status.inPlayback {
                maybeLogAudioStatusDiagnostic(
                    raw: raw,
                    decoded: nil,
                    pocketV2Scale: raw.count >= 14 ? effectiveAudioPocketV2Scale : nil,
                    at: currentNow
                )
                audioMeterBallistics.reset()
                lastAudioLevelAt = nil
                if audioLevels != nil {
                    audioLevels = nil
                }
            } else {
                var didUpgradePocketV2Scale = false
                if effectiveAudioPocketV2Scale == .segment0To14,
                   !DJIAudioMeterDecoder.isKnownSegmentPocketV2Model(cachedResolvedModel),
                   DJIAudioMeterDecoder.pocketV2ExceedsSegmentRange(raw)
                {
                    audioPocketV2Scale = .percent0To100
                    didUpgradePocketV2Scale = true
                }
                let activePocketV2Scale = effectiveAudioPocketV2Scale
                let loggedPocketV2Scale: DJIAudioMeterDecoder.PocketV2Scale? =
                    raw.count >= 14 ? activePocketV2Scale : nil
                if let decoded = audioMeterDecoder.decode(
                    raw: raw,
                    pocketV2Scale: activePocketV2Scale
                ) {
                    maybeLogAudioStatusDiagnostic(
                        raw: raw,
                        decoded: decoded,
                        pocketV2Scale: loggedPocketV2Scale,
                        at: currentNow
                    )
                    if didUpgradePocketV2Scale {
                        audioMeterBallistics.reset()
                    } else if let previousAudioAt = lastAudioLevelAt,
                              (currentNow - previousAudioAt) >= Self.audioMeterStaleTimeout
                    {
                        audioMeterBallistics.reset()
                    }
                    lastAudioLevelAt = currentNow
                    let smoothed = audioMeterBallistics.process(decoded, at: currentNow)
                    if smoothed != audioLevels {
                        audioLevels = smoothed
                    }
                } else {
                    maybeLogAudioStatusDiagnostic(
                        raw: raw,
                        decoded: nil,
                        pocketV2Scale: loggedPocketV2Scale,
                        at: currentNow
                    )
                    // Clear visible levels and ballistics on malformed/unknown payloads, while
                    // retaining any connection-scoped learned scales until disconnect/reconnect.
                    audioMeterBallistics.reset()
                    lastAudioLevelAt = nil
                    if audioLevels != nil {
                        audioLevels = nil
                    }
                }
            }
        } else if status.inPlayback {
            audioMeterBallistics.reset()
            lastAudioLevelAt = nil
            if audioLevels != nil {
                audioLevels = nil
            }
        } else if let fallback = status.audioMeters {
            lastFallbackAudioMeters = fallback
            if let previousAudioAt = lastAudioLevelAt,
               (currentNow - previousAudioAt) >= Self.audioMeterStaleTimeout
            {
                audioMeterBallistics.reset()
            }
            lastAudioLevelAt = currentNow
            let incoming = AudioChannelLevel(
                leftDBFS: fallback.left.levelDB,
                rightDBFS: fallback.right.levelDB,
                leftPeakDBFS: fallback.left.peakDB,
                rightPeakDBFS: fallback.right.peakDB
            )
            let smoothed = audioMeterBallistics.process(incoming, at: currentNow)
            if smoothed != audioLevels {
                audioLevels = smoothed
            }
        } else {
            audioMeterBallistics.reset()
            lastFallbackAudioMeters = nil
            lastAudioLevelAt = nil
            if audioLevels != nil {
                audioLevels = nil
            }
        }
    }

    private func syncTelemetry(
        from status: CameraStatus,
        isBatteryUpdate: Bool,
        isAudioUpdate: Bool,
        isZoomUpdate: Bool,
        isZoomFeedbackUpdate: Bool,
        storageUpdateFlags: StorageFreshnessFlags,
        isRecordRemainingTimeUpdate: Bool,
        at currentNow: MonotonicInstant
    ) {
        fullTelemetrySyncCount &+= 1
        let previousRecording = telemetry.recording
        let recording: RecordingState
        switch recordingTransitionState {
        case .recording where status.recordingReported && status.isRecording:
            let reportedSec = status.recordElapsedSec > 0 ? status.recordElapsedSec : nil
            // Pocket 3 pushes elapsed time via both 0x02/0x80 (@29) and 0x00/0x99 cam_record_time,
            // which can lag each other by 1 s. Keep displayed elapsed monotonic within one take.
            if case .recording(let prevSec) = previousRecording, let prevSec {
                recording = .recording(elapsedSeconds: reportedSec.map { max(prevSec, $0) } ?? prevSec)
            } else {
                recording = .recording(elapsedSeconds: reportedSec)
            }
        case .idle where status.recordingReported && !status.isRecording:
            recording = .stopped
        case .starting, .stopping, .unknown:
            recording = .unknown
        default:
            recording = .unknown
        }

        let battery: Int? = (0...100).contains(status.batteryPercent) ? status.batteryPercent : nil
        let milliVolts: Int? = status.batteryMilliVolts > 0 ? status.batteryMilliVolts : nil
        let estimatedMinutes: Int?
        if isBatteryUpdate {
            lastBatteryFrameAt = currentNow
            estimatedMinutes = batteryDrainEstimator.recordSample(
                percent: battery,
                isCharging: status.chargingReading,
                at: currentNow
            )
        } else if let lastBattAt = lastBatteryFrameAt,
            (currentNow - lastBattAt) >= .seconds(180)
        {
            // Expire stale ETA if battery frames stopped arriving for 3+ minutes.
            batteryDrainEstimator.reset()
            estimatedMinutes = nil
        } else {
            estimatedMinutes = telemetry.batteryEstimatedMinutesRemaining
        }
        // N36: Track aggregate (0x02/0x80), SD (0x02/0xDC), internal (0x02/0xDC), and
        // remaining-record-time (0x02/0x80 @17) freshness independently so no stale source can
        // hide behind another source's fresher updates.
        applyStorageFreshness(
            flags: storageUpdateFlags,
            isRecordRemainingTimeUpdate: isRecordRemainingTimeUpdate,
            at: currentNow
        )
        let computedStorage = computeFreshStorageTelemetry()
        let storageFree = computedStorage.freeMB
        let storageTotal = computedStorage.totalMB
        let remainSec = computedStorage.remainingSeconds

        if status.inPlayback != isInPlaybackMode {
            isInPlaybackMode = status.inPlayback
            if status.inPlayback {
                isCameraLiveStreamEnabled = false
                needsDiscontinuityResetAfterPlayback = true
                audioMeterBallistics.reset()
                lastAudioLevelAt = nil
                if audioLevels != nil {
                    audioLevels = nil
                }
            } else if needsDiscontinuityResetAfterPlayback {
                needsDiscontinuityResetAfterPlayback = false
                liveVideo.noteDiscontinuity()
            }
        }

        if isAudioUpdate {
            applyAudioLevelUpdate(from: status, at: currentNow)
        } else if !status.inPlayback,
                  status.audioStatusRaw == nil,
                  let fallback = status.audioMeters,
                  fallback != lastFallbackAudioMeters
        {
            lastFallbackAudioMeters = fallback
            if let previousAudioAt = lastAudioLevelAt,
               (currentNow - previousAudioAt) >= Self.audioMeterStaleTimeout
            {
                audioMeterBallistics.reset()
            }
            lastAudioLevelAt = currentNow
            let incoming = AudioChannelLevel(
                leftDBFS: fallback.left.levelDB,
                rightDBFS: fallback.right.levelDB,
                leftPeakDBFS: fallback.left.peakDB,
                rightPeakDBFS: fallback.right.peakDB
            )
            let smoothed = audioMeterBallistics.process(incoming, at: currentNow)
            if smoothed != audioLevels {
                audioLevels = smoothed
            }
        } else {
            tickAudioMeterDecay(now: currentNow)
        }

        let formattedTimecode: String? = status.timecodeValue.map { tc in
            let sep = tc.dropFrame == true ? ";" : ":"
            return String(format: "%02d:%02d:%02d%@%02d", tc.hours, tc.minutes, tc.seconds, sep, tc.frames)
        }
        if formattedTimecode != timecode {
            timecode = formattedTimecode
        }

        // N24: Do NOT clear an active color-based zoom restriction when color profile becomes
        // unknown (`nil`/unreported); retain the prior restricted color profile until a known
        // color profile refreshes it (while `telemetry.colorModeLabel` still clears honestly).
        let effectiveOpticalColorProfile: OpticalColorProfile?
        if let knownColor = status.colorMode {
            effectiveOpticalColorProfile = OpticalColorProfile(djiColorMode: knownColor)
        } else if let priorColor = opticalCaptureContext.colorProfile,
                  opticalLensProfile.colorRestrictions[priorColor] != nil
        {
            effectiveOpticalColorProfile = priorColor
        } else {
            effectiveOpticalColorProfile = nil
        }
        let nextOpticalContext = OpticalCaptureContext(
            shootingMode: ShootingMode.fromStatus(status.shootingMode).map(OpticalShootingMode.init(djiShootingMode:)),
            resolution: (status.videoFormat?.resolution ?? status.videoResolution).map(OpticalResolutionKey.init(djiResolution:)),
            colorProfile: effectiveOpticalColorProfile
        )
        if nextOpticalContext != opticalCaptureContext {
            opticalCaptureContext = nextOpticalContext
        }

        // Only apply zoom telemetry on genuine `cam_fov` / `cam_lens_state` frames so unrelated
        // battery/status heartbeats never revert an ACK-confirmed switch, while fresh zoom reports
        // (including repeated clamped values on older firmware or 650->651 sensor threshold crossings)
        // always update live readout and active optical lens accurately.
        let activeZoomMax = computeSupportedZoomStops().max()
        if isZoomUpdate {
            zoomTelemetryRevision &+= 1
            if let reportedZoom = status.zoomFactor {
                if let activeZoomMax, reportedZoom <= activeZoomMax + 0.05 {
                    if isZoomFeedbackUpdate {
                        zoomFeedbackSequence &+= 1
                    }
                    if reportedZoomFactor == nil || abs(reportedZoom - (reportedZoomFactor ?? 0)) >= 0.02 {
                        reportedZoomFactor = reportedZoom
                    }
                    let hadReported = hasReportedZoomFactor
                    let lensChanged = !hadReported
                        || opticalLensProfile.activeLens(forZoomFactor: reportedZoom)
                            != opticalLensProfile.activeLens(forZoomFactor: currentZoomFactor)
                    hasReportedZoomFactor = true
                    if lensChanged || abs(reportedZoom - currentZoomFactor) >= 0.02 {
                        currentZoomFactor = reportedZoom
                    }
                    let pendingRequestedFactor = requestedControlState.zoomFactor
                    let pendingRequestedLens = requestedControlState.opticalLensID.flatMap { id in
                        opticalLensProfile.lenses.first(where: { $0.id == id })
                    }
                    updateRequestedControlState {
                        $0.zoomFactor = nil
                        $0.opticalLensID = nil
                    }
                    if hasPendingZoomCapabilityConfirmation {
                        hasPendingZoomCapabilityConfirmation = false
                        let matchesPendingRequest: Bool = {
                            guard let pendingRequestedFactor else { return true }
                            return doesReportedZoom(
                                reportedZoom,
                                matchTargetFactor: pendingRequestedFactor,
                                targetLens: pendingRequestedLens
                            )
                        }()
                        if matchesPendingRequest {
                            confirmCapability(.switchLensOrZoom)
                        }
                    }
                    if let pendingShot = pendingActiveShotPreset {
                        pendingActiveShotPreset = nil
                        if doesReportedZoom(
                            reportedZoom,
                            matchTargetFactor: pendingShot.targetFactor,
                            targetLens: pendingShot.targetLens
                        ) {
                            activeShotPresetID = pendingShot.presetID
                        } else {
                            activeShotPresetID = nil
                        }
                    } else {
                        clearActiveShotPresetIfZoomDisagrees(reportedZoom)
                    }
                    if isZoomFeedbackUpdate, let req = lastAcceptedZoomRequest {
                        if abs(reportedZoom - req.baselineFactor) >= 0.25 {
                            lastAcceptedZoomRequest = nil
                        } else if !req.observedFeedbackAfterAck {
                            lastAcceptedZoomRequest = AcceptedZoomRequest(
                                baselineFactor: req.baselineFactor,
                                requestedFactor: req.requestedFactor,
                                observedFeedbackAfterAck: true
                            )
                        }
                    }
                } else if activeZoomMax == nil, reportedZoom <= 1.05 {
                    // Single-lens or color-restricted (e.g. D-Log2) body reporting 1x still updates
                    // optical lens readout without exposing interactive zoom stops.
                    let hadReported = hasReportedZoomFactor
                    let lensChanged = !hadReported
                        || opticalLensProfile.activeLens(forZoomFactor: reportedZoom)
                            != opticalLensProfile.activeLens(forZoomFactor: currentZoomFactor)
                    hasReportedZoomFactor = true
                    if lensChanged || abs(reportedZoom - currentZoomFactor) >= 0.02 {
                        currentZoomFactor = reportedZoom
                    }
                    let pendingRequestedFactor = requestedControlState.zoomFactor
                    let pendingRequestedLens = requestedControlState.opticalLensID.flatMap { id in
                        opticalLensProfile.lenses.first(where: { $0.id == id })
                    }
                    updateRequestedControlState {
                        $0.zoomFactor = nil
                        $0.opticalLensID = nil
                    }
                    if hasPendingZoomCapabilityConfirmation {
                        hasPendingZoomCapabilityConfirmation = false
                        let matchesPendingRequest: Bool = {
                            guard let pendingRequestedFactor else { return true }
                            return doesReportedZoom(
                                reportedZoom,
                                matchTargetFactor: pendingRequestedFactor,
                                targetLens: pendingRequestedLens
                            )
                        }()
                        if matchesPendingRequest {
                            confirmCapability(.switchLensOrZoom)
                        }
                    }
                    if let pendingShot = pendingActiveShotPreset {
                        pendingActiveShotPreset = nil
                        if doesReportedZoom(
                            reportedZoom,
                            matchTargetFactor: pendingShot.targetFactor,
                            targetLens: pendingShot.targetLens
                        ) {
                            activeShotPresetID = pendingShot.presetID
                        } else {
                            activeShotPresetID = nil
                        }
                    } else {
                        clearActiveShotPresetIfZoomDisagrees(reportedZoom)
                    }
                    if reportedZoomFactor != nil {
                        reportedZoomFactor = nil
                    }
                    if lastAcceptedZoomRequest != nil {
                        lastAcceptedZoomRequest = nil
                    }
                } else {
                    // Reject delayed or out-of-range lens feedback (e.g., 4x arriving after switching
                    // Pocket 3 to 4K [1, 2]) and clear cached raw zoom fields so it cannot stick.
                    controlPort.rawStatus.zoomFactorRaw = 0
                    controlPort.rawStatus.zoomLens = nil
                    controlPort.rawStatus.zoomFactorOverride = nil
                    if reportedZoomFactor != nil {
                        reportedZoomFactor = nil
                    }
                    if lastAcceptedZoomRequest != nil {
                        lastAcceptedZoomRequest = nil
                    }
                }
            } else {
                if reportedZoomFactor != nil {
                    reportedZoomFactor = nil
                }
                if lastAcceptedZoomRequest != nil {
                    lastAcceptedZoomRequest = nil
                }
            }
        } else if status.zoomFactor == nil {
            if reportedZoomFactor != nil {
                reportedZoomFactor = nil
            }
            if lastAcceptedZoomRequest != nil {
                lastAcceptedZoomRequest = nil
            }
        }

        let reportedFrameRate: Double?
        if let vf = status.videoFormat {
            // An explicit videoFormat with an unrecognized FPS index clears any stale FPS instead of
            // falling back to an older `status.fps` or `telemetry.frameRate`.
            reportedFrameRate = vf.frameRate.fps > 0 ? Double(vf.frameRate.fps) : nil
        } else if status.fps > 0 {
            reportedFrameRate = Double(status.fps)
        } else {
            reportedFrameRate = nil
        }

        let previousFirmware = telemetry.firmware
        let nextFirmware = status.firmware ?? telemetry.firmware
        let reportedResolution = status.videoFormat?.resolution ?? status.videoResolution
        let videoResolutionLabel: String? = reportedResolution.flatMap { res in
            let label = res.label
            return label.hasPrefix("0x") ? nil : label
        }
        let profile = cachedCaptureProfile
        let colorModeLabel = status.colorMode?.label(in: profile.labels)

        let next = CameraTelemetry(
            recording: recording,
            batteryPercent: battery,
            isCharging: status.chargingReading,
            isDocked: observedNanoDockState,
            batteryMilliVolts: milliVolts,
            batteryEstimatedMinutesRemaining: estimatedMinutes,
            storageFreeMB: storageFree,
            storageTotalMB: storageTotal,
            recordRemainingSeconds: remainSec,
            firmware: nextFirmware,
            frameRate: reportedFrameRate,
            videoResolutionLabel: videoResolutionLabel,
            colorModeLabel: colorModeLabel
        )
        if next != telemetry {
            setTelemetry(next)
        } else if presentation.storage.medium != activeStorageMedium {
            presentation.updateStorage(
                CameraStoragePresentation(
                    freeMB: storageFree,
                    totalMB: storageTotal,
                    recordRemainingSeconds: remainSec,
                    medium: activeStorageMedium
                )
            )
        }
        if let reportedFW = status.firmware, !reportedFW.isEmpty, reportedFW != previousFirmware {
            onFirmwareObserved?(cameraID, reportedFW)
        }
        refreshZoomStopsObservation()
        // Only advance `recordingEpoch` when entering `.recording` from stopped/unknown — never
        // on elapsed-second jitter between 0x02/0x80 and 0x00/0x99 cam_record_time pushes.
        if !previousRecording.isConfirmedRecording && recording.isConfirmedRecording {
            recordingEpoch &+= 1
        }
        // Track genuine confirmed stops separately so temporary `.unknown` telemetry gaps never
        // split an active take sidecar or invalidate its corner REC timer.
        if !previousRecording.isConfirmedStopped && recording.isConfirmedStopped {
            confirmedStopCount &+= 1
        }
        if case .recording(let elapsedSec?) = recording {
            onRecordingElapsedObserved?(elapsedSec)
        }
        let bucketChanged =
            previousRecording.isConfirmedRecording != recording.isConfirmedRecording
            || previousRecording.isConfirmedStopped != recording.isConfirmedStopped
        if bucketChanged {
            onRecordingStateChanged?(recording)
        }
    }

    private static func isUncertainOutcome(_ outcome: CameraCommandOutcome) -> Bool {
        switch outcome {
        case .timedOut, .outcomeUnknown, .acceptedUnconfirmed, .notSent: true
        case .confirmed, .refused: false
        }
    }

    private func mapReceiptStage(
        _ stage: CommandStage,
        command: String,
        startedAt: MonotonicInstant
    ) -> CameraCommandOutcome {
        switch stage {
        case .confirmed:
            return .confirmed
        case .accepted:
            appendLog(command: command, stage: "acceptedUnconfirmed", startedAt: startedAt)
            return .acceptedUnconfirmed
        case .rejected(let reason):
            let message = lastRecordRefusalReason ?? String(describing: reason)
            lastRecordRefusalReason = nil
            appendLog(command: command, stage: "rejected", startedAt: startedAt, detail: message)
            return .refused(message)
        case .failed(let reason):
            let message = String(describing: reason)
            appendLog(command: command, stage: "failed", startedAt: startedAt, detail: message)
            return .notSent(message)
        case .timedOut:
            activeRecordAttempt = nil
            appendLog(command: command, stage: "timedOut", startedAt: startedAt)
            return .timedOut
        case .outcomeUnknown:
            activeRecordAttempt = nil
            appendLog(command: command, stage: "outcomeUnknown", startedAt: startedAt)
            return .outcomeUnknown
        case .created, .admitted, .sent, .awaitingObservation:
            activeRecordAttempt = nil
            appendLog(command: command, stage: "outcomeUnknown", startedAt: startedAt, detail: "cancelled")
            return .outcomeUnknown
        }
    }

    public nonisolated static func describeRecordRefusal(
        _ reply: CameraReply,
        model: CameraModel? = nil,
        modelId: Int? = nil,
        isStart: Bool = true
    ) -> String {
        switch reply {
        case .other(0xD6):
            let isNano = model.map { Self.isOsmoNano(modelId: modelId, model: $0) }
                ?? (modelId == 0x0019)
            if isStart && isNano {
                return "Camera busy — check if USB cable is connected (0xD6)"
            }
            return reply.message
        case .other(0xD8):
            return "Storage full or missing SD card (0xD8)"
        case .wrongState:
            return "Camera not ready / wrong shooting mode (0xD9)"
        default:
            return reply.message
        }
    }

    private func elapsedMilliseconds(since startedAt: MonotonicInstant) -> Int {
        let elapsed = now() - startedAt
        let ms = Int((Double(elapsed.components.seconds) * 1000.0)
            + (Double(elapsed.components.attoseconds) / 1e15))
        return max(0, ms)
    }

    private func appendLog(
        command: String,
        stage: String,
        startedAt: MonotonicInstant,
        detail: String? = nil
    ) {
        let ms = elapsedMilliseconds(since: startedAt)
        commandLog.insert(
            CommandTimingEntry(
                timestamp: dateNow(),
                command: command,
                stage: stage,
                elapsedMilliseconds: ms,
                detail: detail
            ),
            at: 0
        )
        if commandLog.count > 40 {
            commandLog.removeLast(commandLog.count - 40)
        }
        log("[\(ms)ms] \(command) -> \(stage) \(detail ?? "")")
    }

    /// Steps stale audio meter ballistics toward floor when `cam_audio_status_v2` pushes pause,
    /// and clears `audioLevels` once the last fresh audio frame ages past `audioMeterStaleTimeout`.
    internal func tickAudioMeterDecay(now currentNow: MonotonicInstant? = nil) {
        let timestamp = currentNow ?? now()
        if isInPlaybackMode {
            audioMeterBallistics.reset()
            lastAudioLevelAt = nil
            if audioLevels != nil {
                audioLevels = nil
            }
            return
        }
        guard let currentLevels = audioLevels, let lastAudioAt = lastAudioLevelAt else {
            return
        }
        let age = timestamp - lastAudioAt
        guard age > Self.audioMeterDecayHoldDuration else {
            return
        }
        if age >= Self.audioMeterStaleTimeout {
            audioMeterBallistics.reset()
            lastAudioLevelAt = nil
            audioLevels = nil
            return
        }
        let floorSample = AudioChannelLevel(
            leftDBFS: currentLevels.leftDBFS != nil ? DJIAudioMeterDecoder.floorDB : nil,
            rightDBFS: currentLevels.rightDBFS != nil ? DJIAudioMeterDecoder.floorDB : nil,
            leftPeakDBFS: currentLevels.leftDBFS != nil ? DJIAudioMeterDecoder.floorDB : nil,
            rightPeakDBFS: currentLevels.rightDBFS != nil ? DJIAudioMeterDecoder.floorDB : nil
        )
        let decayed = audioMeterBallistics.process(floorSample, at: timestamp)
        if decayed != audioLevels {
            audioLevels = decayed
        }
    }

    private var effectiveAudioPocketV2Scale: DJIAudioMeterDecoder.PocketV2Scale {
        audioPocketV2Scale ?? DJIAudioMeterDecoder.defaultPocketV2Scale(for: resolvedModel)
    }

    private func maybeLogAudioStatusDiagnostic(
        raw: [UInt8],
        decoded: AudioChannelLevel?,
        pocketV2Scale: DJIAudioMeterDecoder.PocketV2Scale?,
        at currentNow: MonotonicInstant
    ) {
        guard let logStore else { return }
        guard audioDiagLoggedFrames < Self.audioDiagMaxPerConnection else { return }
        let shouldLog: Bool
        if audioDiagLoggedFrames < Self.audioDiagInitialBurstLimit {
            shouldLog = true
        } else if raw != lastAudioDiagPayload {
            if let lastLoggedAt = lastAudioDiagLoggedAt {
                shouldLog = (currentNow - lastLoggedAt) >= Self.audioDiagChangeThrottleInterval
            } else {
                shouldLog = true
            }
        } else {
            shouldLog = false
        }
        guard shouldLog else { return }

        audioDiagLoggedFrames += 1
        lastAudioDiagPayload = raw
        lastAudioDiagLoggedAt = currentNow

        let prefix = raw.prefix(Self.audioDiagMaxHexBytes)
        let hexBody = prefix.map { String(format: "%02X", $0) }.joined(separator: " ")
        let hex = raw.count > Self.audioDiagMaxHexBytes ? "\(hexBody)..." : hexBody
        let decodedSummary: String
        if let decoded {
            let leftText = decoded.leftDBFS.map { String(format: "%.1f", $0) } ?? "nil"
            let rightText = decoded.rightDBFS.map { String(format: "%.1f", $0) } ?? "nil"
            decodedSummary = "L:\(leftText) R:\(rightText)"
        } else {
            decodedSummary = "nil"
        }
        let scaleField = pocketV2Scale.map { " scale=\($0.diagnosticLabel)" } ?? ""
        logStore.append(
            "audio",
            "cam=\(camera.nickname) cam_audio_status_v2 len=\(raw.count)\(scaleField) decoded=\(decodedSummary) hex=\(hex)",
            severity: .info
        )
    }

    private func log(_ message: String, severity: ActivityLogSeverity? = nil) {
        logStore?.append("cam:\(camera.nickname)", message, severity: severity)
    }

    // MARK: - OpenCine DJIControlPort bridge

    @MainActor
    private final class PortBridge: DJIControlPort {
        private weak var session: DJIStationSession?
        var rawStatus = CameraStatus()
        var connectedCameraID: String?
        var connectedModel: CameraModel?
        var link: DJILinkState = .notLinked
        var controlNote: String?

        init(session: DJIStationSession) {
            self.session = session
        }

        var commandOwner: DJICommandOwner? { session?.datalink?.commandOwner }
        var status: CameraStatus { rawStatus }
        var whiteBalanceDisplayStatus: CameraStatus { rawStatus }
        var currentShootingMode: ShootingMode? {
            ShootingMode.fromStatus(rawStatus.shootingMode)
        }
        var admitsMultiviewControl: Bool { true }
        var isBusy: Bool { session?.activeRecordAttempt != nil }
        var captureControlState: DJICaptureControlState? { nil }

        func setRecording(_ start: Bool, onStage: (@MainActor (ControlWireEvent) -> Void)?) {
            session?.dispatchRecordFrame(start: start, admission: nil, onStage: onStage)
        }

        func setRecording(
            _ start: Bool,
            admission: DJICommandAdmission,
            onStage: (@MainActor (ControlWireEvent) -> Void)?
        ) {
            session?.dispatchRecordFrame(start: start, admission: admission, onStage: onStage)
        }

        // Non-recording controls are out of scope for Chunk 2; refuse honestly.
        func writeShutter(_ denominator: Int, onStage: @escaping @MainActor (ControlWireEvent) -> Void) { onStage(.notSent) }
        func writeExposureCompensation(_ value: EvComp, onStage: @escaping @MainActor (ControlWireEvent) -> Void) { onStage(.notSent) }
        func writeFocusMode(_ value: OpenCineCameraVocabulary.FocusMode, onStage: @escaping @MainActor (ControlWireEvent) -> Void) { onStage(.notSent) }
        func writeZoom(_ ratio: Double, onStage: @escaping @MainActor (ControlWireEvent) -> Void) { onStage(.notSent) }
        func takePhoto() {}
        func setISO(_ index: IsoIndex, onStage: (@MainActor (ControlWireEvent) -> Void)?) { onStage?(.notSent) }
        func setWhiteBalanceAuto(tint: Int?, onStage: (@MainActor (ControlWireEvent) -> Void)?) { onStage?(.notSent) }
        func setWhiteBalanceCustom(kelvin: Int, tint: Int, onStage: (@MainActor (ControlWireEvent) -> Void)?) { onStage?(.notSent) }
    }
}

#if DEBUG
extension DJIStationSession {
    /// Seeds realistic link, audio, format, color, zoom, and battery-ETA telemetry for automated simulator screenshots and UI QA.
    public func applyDemoOverlay(
        audioLevels: AudioChannelLevel?,
        linkMetrics: CameraLinkMetrics,
        estimatedBatteryMinutes: Int?,
        videoResolution: VideoResolution? = nil,
        frameRate: Double? = nil,
        colorMode: ColorMode? = nil,
        colorModeLabel: String? = nil,
        zoomFactor: Double? = nil
    ) {
        self.audioLevels = audioLevels
        self.linkMetrics = linkMetrics
        if let videoResolution {
            controlPort.rawStatus.videoResolution = videoResolution
        }
        if let colorMode {
            controlPort.rawStatus.colorMode = colorMode
        }
        let nextOpticalContext = OpticalCaptureContext(
            djiRawShootingMode: controlPort.rawStatus.shootingMode,
            djiResolution: controlPort.rawStatus.videoFormat?.resolution ?? controlPort.rawStatus.videoResolution,
            djiColorMode: controlPort.rawStatus.colorMode
        )
        if nextOpticalContext != opticalCaptureContext {
            opticalCaptureContext = nextOpticalContext
        }
        var updated = telemetry
        updated.batteryEstimatedMinutesRemaining = estimatedBatteryMinutes
        if let videoResolution {
            updated.videoResolutionLabel = videoResolution.label
        }
        if let frameRate {
            updated.frameRate = frameRate
        }
        if let colorModeLabel {
            updated.colorModeLabel = colorModeLabel
        } else if let colorMode {
            let profile = cachedCaptureProfile
            updated.colorModeLabel = colorMode.label(in: profile.labels)
        }
        setTelemetry(updated)
        if let zoomFactor {
            currentZoomFactor = zoomFactor
            reportedZoomFactor = zoomFactor
            hasReportedZoomFactor = true
        }
        refreshZoomStopsObservation()
    }
}
#endif
