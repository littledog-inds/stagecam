import Foundation
import Observation
import OpenCineCore
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Platform-neutral decoded preview image container produced off `@MainActor`.
public struct PhonePreviewDecodedImage: @unchecked Sendable {
    #if canImport(CoreGraphics)
    public let cgImage: CGImage
    #endif
    #if canImport(UIKit)
    public let uiImage: UIImage
    #endif

    #if canImport(UIKit)
    public init(cgImage: CGImage, uiImage: UIImage) {
        self.cgImage = cgImage
        self.uiImage = uiImage
    }
    #elseif canImport(CoreGraphics)
    public init(cgImage: CGImage) {
        self.cgImage = cgImage
    }
    #endif
}

/// Dedicated off-`@MainActor` JPEG preview decoder with single-slot drop-if-busy backpressure
/// and monotonic generation gating so stale or superseded preview frames never pile up in RAM
/// or overwrite newer/cleared preview state.
public final class PhonePreviewJPEGDecoder: @unchecked Sendable {
    public typealias DecodeTransform = @Sendable (Data) -> PhonePreviewDecodedImage?

    private let decodeQueue = DispatchQueue(
        label: "com.littledoginds.stagecam.phone-jpeg-decode",
        qos: .userInitiated
    )
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var isDecoding = false
    private var pendingJPEG: Data?
    private var droppedCount = 0
    private var decodedCount = 0
    private let decodeTransform: DecodeTransform
    private var onDecoded: (@Sendable (PhonePreviewDecodedImage, UInt64, Int, Int) -> Void)?

    public init(
        decodeTransform: @escaping DecodeTransform = PhonePreviewJPEGDecoder.defaultDecodeJPEG,
        onDecoded: (@Sendable (PhonePreviewDecodedImage, UInt64, Int, Int) -> Void)? = nil
    ) {
        self.decodeTransform = decodeTransform
        self.onDecoded = onDecoded
    }

    public func setOnDecoded(_ handler: (@Sendable (PhonePreviewDecodedImage, UInt64, Int, Int) -> Void)?) {
        lock.withLock {
            onDecoded = handler
        }
    }

    public var currentGeneration: UInt64 {
        lock.withLock { generation }
    }

    public var stats: (decoded: Int, dropped: Int) {
        lock.withLock { (decodedCount, droppedCount) }
    }

    /// Enqueues a JPEG payload for off-main decoding. If a decode is already running, replaces the
    /// single pending slot (dropping any older unstarted frame) instead of building an unbounded queue.
    /// Returns the number of dropped frames observed so far.
    @discardableResult
    public func enqueue(_ jpeg: Data) -> Int {
        var shouldStartDrain = false
        var currentDropped = 0
        lock.lock()
        if isDecoding {
            if pendingJPEG != nil {
                droppedCount += 1
            }
            pendingJPEG = jpeg
        } else {
            isDecoding = true
            pendingJPEG = jpeg
            shouldStartDrain = true
        }
        currentDropped = droppedCount
        lock.unlock()

        if shouldStartDrain {
            decodeQueue.async { [weak self] in
                self?.drainOnQueue()
            }
        }
        return currentDropped
    }

    /// Invalidates all in-flight and pending decodes immediately and releases queued JPEG bytes.
    @discardableResult
    public func reset() -> UInt64 {
        lock.withLock {
            generation &+= 1
            pendingJPEG = nil
            return generation
        }
    }

    private func drainOnQueue() {
        while true {
            let work: (jpeg: Data, expectedGen: UInt64)? = lock.withLock {
                guard let next = pendingJPEG else {
                    isDecoding = false
                    return nil
                }
                pendingJPEG = nil
                return (next, generation)
            }
            guard let work else { return }

            let decoded = decodeTransform(work.jpeg)
            let delivery: (
                handler: (@Sendable (PhonePreviewDecodedImage, UInt64, Int, Int) -> Void)?,
                gen: UInt64,
                decodedTotal: Int,
                droppedTotal: Int
            )? = lock.withLock {
                guard generation == work.expectedGen, decoded != nil else { return nil }
                decodedCount += 1
                return (onDecoded, work.expectedGen, decodedCount, droppedCount)
            }
            if let decoded, let delivery {
                delivery.handler?(decoded, delivery.gen, delivery.decodedTotal, delivery.droppedTotal)
            }
        }
    }

    /// Decodes JPEG bytes off `@MainActor` via ImageIO and prepares display backing on UIKit so
    /// SwiftUI view evaluation never runs synchronous `UIImage(data:)` decompression on MainActor.
    public static func defaultDecodeJPEG(_ jpeg: Data) -> PhonePreviewDecodedImage? {
        #if canImport(ImageIO) && canImport(CoreGraphics)
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let decodeOptions: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary) else {
            return nil
        }
        #if canImport(UIKit)
        let baseUIImage = UIImage(cgImage: cgImage)
        let prepared = baseUIImage.preparingForDisplay() ?? baseUIImage
        return PhonePreviewDecodedImage(cgImage: cgImage, uiImage: prepared)
        #else
        return PhonePreviewDecodedImage(cgImage: cgImage)
        #endif
        #else
        return nil
        #endif
    }
}

/// Controller-side session driving one iPhone Camera Node over StageCam's local-LAN TCP protocol.
///
/// Hard safety guarantees:
/// - Separate `startRecording()` and `stopRecording()` commands — NEVER a toggle.
/// - Disconnecting or reconnecting NEVER sends `stopRecording` to the iPhone Camera Node.
/// - Unknown recording state stays `.unknown` until an explicit `welcome` or `status` payload confirms it.
/// - Reconnecting during an active recording re-syncs `.recording` state without interrupting footage.
@MainActor
@Observable
public final class PhoneCameraSession: GroupRecordableSession, Identifiable {
    nonisolated public let cameraID: UUID
    nonisolated public var id: UUID { cameraID }

    public struct TimingPolicy: Equatable, Sendable {
        public var commandTimeout: Duration
        public var keepaliveInterval: Duration
        public var staleStatusTimeout: Duration
        public var stalePreviewTimeout: Duration
        public var reconnectDelays: [Duration]
        public var capabilityTestHold: Duration

        public init(
            commandTimeout: Duration = .seconds(5),
            keepaliveInterval: Duration = .seconds(2),
            staleStatusTimeout: Duration = .seconds(10),
            stalePreviewTimeout: Duration = .seconds(4),
            reconnectDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8)],
            capabilityTestHold: Duration = .seconds(3)
        ) {
            self.commandTimeout = commandTimeout
            self.keepaliveInterval = keepaliveInterval
            self.staleStatusTimeout = staleStatusTimeout
            self.stalePreviewTimeout = stalePreviewTimeout
            self.reconnectDelays = reconnectDelays
            self.capabilityTestHold = capabilityTestHold
        }
    }

    /// Per-session isolated presentation state (`rosterStatus`, `recordingElapsedSeconds`,
    /// `battery`, `storage`, `link`) so 1 Hz REC timer ticks and throughput updates invalidate
    /// only their dedicated SwiftUI leaves.
    public let presentation: CameraPresentationState
    /// Isolated decoded preview picture observed ONLY by `PhonePreviewSurface`.
    public let previewPicture = PhonePreviewPictureState()

    public private(set) var camera: KitCamera {
        didSet {
            if camera != oldValue {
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
            // Reset alert latches immediately on disconnect; on connect, wait until `applyStatus`
            // installs fresh telemetry so stale readings from a prior connection never false-alert.
            if oldValue.isConnected && !linkStatus.isConnected {
                onAlertTelemetryChanged?()
            }
        }
    }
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

    private func setRecordingUnknown() {
        if structuralTelemetry.recording != .unknown || _latestElapsedSeconds != nil {
            var updated = telemetry
            updated.recording = .unknown
            setTelemetry(updated)
        }
    }

    /// iPhone and Android Camera Nodes record to on-device internal storage.
    public var activeStorageMedium: CameraStorageMedium { .internalStorage }
    public private(set) var linkMetrics: CameraLinkMetrics = .offline {
        didSet {
            if linkMetrics != oldValue {
                presentation.updateLink(status: linkStatus, metrics: linkMetrics)
            }
        }
    }
    public private(set) var timecode: String? {
        didSet {
            if (oldValue == nil) != (timecode == nil) {
                syncPresentationRosterStatus()
            }
        }
    }
    public private(set) var audioLevels: AudioChannelLevel? {
        didSet {
            if (oldValue == nil) != (audioLevels == nil) {
                syncPresentationRosterStatus()
            }
        }
    }
    public private(set) var isAudioAvailable: Bool = true
    public private(set) var recordingAlert: String?
    public private(set) var activeLens: PhoneCameraLens?
    public private(set) var availableLenses: [PhoneLensDescriptor] = []
    public private(set) var pendingZoomStopID: String?
    public private(set) var activeTakeID: UUID?
    public private(set) var thermalState: PhoneThermalState?
    public private(set) var resolution: PresetResolution?
    public private(set) var movieFragmentIntervalSeconds: Double?
    public private(set) var nodePlatform: PhoneNodePlatform?
    public private(set) var containerFormat: String?
    public private(set) var videoCodec: String?
    public private(set) var clockSyncEstimate: PhoneClockSyncEstimate?
    public private(set) var remoteMetadataExtensionVersion: Int?
    public private(set) var reportedOptics: PhoneNodeOpticsSnapshot?
    public private(set) var reportedAudioRoute: PhoneNodeAudioRouteSnapshot?
    public private(set) var pendingStampCount: Int?
    @ObservationIgnored public private(set) var latestPreviewJPEG: Data?
    #if canImport(CoreGraphics)
    public var latestDecodedPreviewCGImage: CGImage? { previewPicture.cgImage }
    #endif
    #if canImport(UIKit)
    public var latestDecodedPreviewImage: UIImage? { previewPicture.uiImage }
    #endif
    public private(set) var previewState: LivePreviewState = .idle
    @ObservationIgnored public private(set) var previewFramesReceived: Int = 0
    @ObservationIgnored public private(set) var previewFramesDecoded: Int = 0
    @ObservationIgnored public private(set) var previewDecodesDropped: Int = 0
    public private(set) var isWoodstockPreviewRequested = false
    public private(set) var isInlinePreviewEnabled = false
    /// True whenever either Woodstock mosaic or the main Controls card's inline preview is enabled.
    public var isLivePreviewRequested: Bool {
        isWoodstockPreviewRequested || isInlinePreviewEnabled
    }
    public private(set) var commandStatusMessage: String?
    public private(set) var lastError: String?
    public private(set) var commandLog: [CommandTimingEntry] = []
    public private(set) var isCommandInFlight = false {
        didSet {
            if isCommandInFlight != oldValue {
                syncPresentationRosterStatus()
            }
        }
    }
    /// True ONLY while an explicit Start/Stop recording command is actively executing.
    /// Pre-roll setting writes (`selectLens`, `setFormat`) never set this flag so Stop Recording
    /// and Stop All are never blocked behind a slow setting reply.
    public private(set) var isRecordingCommandInFlight = false {
        didSet {
            if isRecordingCommandInFlight != oldValue {
                syncPresentationRosterStatus()
            }
        }
    }
    public var isStopBlockedByCommandInFlight: Bool { isRecordingCommandInFlight }
    @ObservationIgnored private var settingWriteInFlightCount = 0
    public private(set) var isTestingCapabilities = false {
        didSet {
            if isTestingCapabilities != oldValue {
                syncPresentationRosterStatus()
            }
        }
    }
    public private(set) var activeShotPresetID: UUID?
    public private(set) var pendingShotPresetID: UUID?
    public private(set) var lastShotRecallResult: ShotRecallResult?
    public private(set) var connectionGeneration: UInt64 = 0
    public private(set) var recordingEpoch: UInt64 = 0
    /// Monotonic counter incremented only on genuine confirmed transitions into `.stopped`, so
    /// temporary `.unknown` gaps never split an active take sidecar or invalidate its REC timer.
    public private(set) var confirmedStopCount: UInt64 = 0
    public private(set) var admissionRevision: UInt64 = 0 {
        didSet {
            if admissionRevision != oldValue {
                syncPresentationRosterStatus()
            }
        }
    }

    @ObservationIgnored public let multicamSessionID: CameraSessionID
    @ObservationIgnored public var onLinkDropped: (@MainActor () -> Void)?
    @ObservationIgnored public var onLinkConnected: (@MainActor () -> Void)?
    @ObservationIgnored public var onRecordingWillStart: (@MainActor () async -> Void)?
    @ObservationIgnored public var onRecordingStateChanged: (@MainActor (RecordingState) -> Void)?
    @ObservationIgnored public var onAlertTelemetryChanged: (@MainActor () -> Void)?
    /// Optional controller-supplied take context attached to `startRecording`
    /// when the remote Camera Node advertises `metadataExtensionVersion`.
    @ObservationIgnored public var takeContextProvider: (@MainActor () -> PhoneNodeTakeContext?)?
    /// Optional continuity-checked reconciliation provider invoked on reconnect while recording.
    /// Receives the node's live `activeTakeID` and returns `(context, cues)` ONLY when the
    /// controller confirms that the node is still rolling the same take.
    @ObservationIgnored public var reconnectTakeReconciliationProvider: (@MainActor (UUID?) -> (PhoneNodeTakeContext, [PhoneNodeCuePayload])?)?
    @ObservationIgnored private let transport: any PhoneCameraTransport
    @ObservationIgnored private let controllerID: UUID
    @ObservationIgnored private let controllerName: String
    @ObservationIgnored private let authTokenProvider: @MainActor () -> String?
    @ObservationIgnored private let onCameraUpdated: @MainActor (KitCamera) -> Void
    @ObservationIgnored private let timing: TimingPolicy
    @ObservationIgnored private let now: @Sendable () -> MonotonicInstant
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let logStore: SessionLogStore?
    @ObservationIgnored public var lastSeenInventoryFirmwareProvider: (@MainActor () -> String?)?

    @ObservationIgnored private var handle: (any PhoneCameraConnectionHandle)?
    @ObservationIgnored private var decoder = PhoneCameraFrameDecoder()
    @ObservationIgnored private var activeConnectTask: Task<Void, Never>?
    @ObservationIgnored private var keepaliveTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var intentionallyDisconnected = false
    @ObservationIgnored private var generation: Int = 0
    @ObservationIgnored private var shotRecallToken: UInt64 = 0
    @ObservationIgnored private var activeShotPresetLens: PhoneCameraLens?
    @ObservationIgnored private var lastSentPreviewCommand: (active: Bool, keyframeOnly: Bool)?
    @ObservationIgnored private var previewCommandSequence: UInt64 = 0
    @ObservationIgnored private var lastInboundAt: MonotonicInstant?
    @ObservationIgnored private var lastStatusAt: MonotonicInstant?
    @ObservationIgnored private var lastPreviewFrameAt: MonotonicInstant?
    @ObservationIgnored private var receivedBytesSinceTick = 0
    @ObservationIgnored private var receivedFramesSinceTick = 0
    @ObservationIgnored private var pendingPingSentAt: [Int64: MonotonicInstant] = [:]
    @ObservationIgnored private var clockSyncEstimator = PhoneClockSyncEstimator()
    @ObservationIgnored private var batteryDrainEstimator = BatteryDrainEstimator()
    @ObservationIgnored private var previewPolicy = PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false)
    @ObservationIgnored private let previewDecoder: PhonePreviewJPEGDecoder
    @ObservationIgnored private var previewDecodeGeneration: UInt64 = 0

    private struct ReplyResult: Sendable {
        let accepted: Bool
        let errorCode: String?
        let message: String?
        let status: PhoneCameraStatus?
    }

    @ObservationIgnored private var pendingReplies: [UUID: CheckedContinuation<ReplyResult?, Never>] = [:]
    @ObservationIgnored private var identityWaiter: (requestID: UUID, continuation: CheckedContinuation<UUID?, Never>)?
    @ObservationIgnored private var bufferedIdentity: (requestID: UUID, nodeID: UUID)?
    @ObservationIgnored private var welcomeWaiter: CheckedContinuation<PhoneCameraStatus?, Never>?
    @ObservationIgnored private var bufferedWelcomeStatus: PhoneCameraStatus?
    @ObservationIgnored private var welcomeRejected = false

    public init(
        camera: KitCamera,
        transport: any PhoneCameraTransport,
        controllerID: UUID = UUID(),
        controllerName: String = "StageCam Controller",
        authTokenProvider: @escaping @MainActor () -> String? = { nil },
        onCameraUpdated: @escaping @MainActor (KitCamera) -> Void = { _ in },
        timing: TimingPolicy = TimingPolicy(),
        now: @escaping @Sendable () -> MonotonicInstant = MonotonicInstant.now,
        dateNow: @escaping @Sendable () -> Date = Date.init,
        // Named Sendable function default for Swift 6.2 cross-module compatibility.
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:),
        logStore: SessionLogStore? = SessionLogStore.shared,
        previewDecoder: PhonePreviewJPEGDecoder? = nil
    ) {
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
            ),
            storage: CameraStoragePresentation(medium: .internalStorage)
        )
        // Unique session ID per instance so replacing a session always invalidates pending Stop plans.
        self.multicamSessionID = CameraSessionID()
        self.camera = camera
        self.transport = transport
        self.controllerID = controllerID
        self.controllerName = controllerName
        self.authTokenProvider = authTokenProvider
        self.onCameraUpdated = onCameraUpdated
        self.timing = timing
        self.now = now
        self.dateNow = dateNow
        self.sleep = sleep
        self.logStore = logStore
        self.previewDecoder = previewDecoder ?? PhonePreviewJPEGDecoder()
        self.previewDecodeGeneration = self.previewDecoder.currentGeneration
        self.previewDecoder.setOnDecoded { [weak self] decoded, expectedGen, decodedTotal, droppedTotal in
            Task { @MainActor [weak self] in
                guard let self,
                      self.previewDecodeGeneration == expectedGen,
                      self.isLivePreviewRequested,
                      self.previewPolicy.decodeEnabled,
                      self.linkStatus.isConnected
                else { return }
                self.previewPicture.update(with: decoded)
                self.previewFramesDecoded = decodedTotal
                self.previewDecodesDropped = droppedTotal
            }
        }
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
            hasUnresolvedFormatPoke: false,
            isFormatPokeInFlight: false,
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

    /// Projects this iPhone Camera Node session onto `OpenCineCore.CameraSnapshot` so
    /// `OpenCineMulticam.RecordPlan.make(.eligibleSubset)` and `isCurrent(in:at:)` evaluate
    /// DJI, Insta360, and iPhone cameras uniformly without observing high-frequency telemetry.
    public func multicamSnapshot(at now: MonotonicInstant) -> CameraSnapshot {
        multicamSnapshot
    }

    public var multicamSnapshot: CameraSnapshot {
        let roster = presentation.rosterStatus
        let connection: ConnectionState = switch roster.linkStatus {
        case .connected: .ready
        case .connecting: .connecting(ConnectionAttemptID(cameraID), .negotiating)
        case .reconnecting: .recovering(ConnectionAttemptID(cameraID))
        case .disconnected: .disconnected(.requested)
        }
        var snapshot = CameraSnapshot(
            session: multicamSessionID,
            epoch: ControlEpoch(connectionGeneration),
            device: .durable(
                camera.phoneNodeID?.uuidString ?? cameraID.uuidString,
                integration: IntegrationID("com.littledoginds.stagecam.iphone")
            ),
            connection: connection,
            authority: roster.isConnected ? .owner : .unavailable(.link)
        )
        let recAvailability: Availability = (roster.isStopBlockedByCommandInFlight || roster.isTestingCapabilities)
            ? .unavailable(.busy)
            : .available
        snapshot.capabilities = CapabilitySnapshot(
            revision: CapabilityRevision(roster.admissionRevision),
            descriptors: [SettingDescriptor(.recording, availability: recAvailability)],
            timecode: roster.hasTimecode ? .supported : .unknown,
            audioLevels: roster.hasAudioLevels ? .supported : .unknown
        )
        let observedAt = lastStatusAt ?? now()
        snapshot.mode = ObservedValue(
            CaptureMode(role: .video, id: "stagecam.iphone.video", title: "Video"),
            origin: .cameraReported,
            at: observedAt
        )
        switch roster.recordingPhase {
        case .unknown:
            snapshot.recording = .unknown
        case .stopped:
            snapshot.recording = ObservedValue(.idle, origin: .cameraReported, at: observedAt)
        case .recording:
            snapshot.recording = ObservedValue(.recording, origin: .cameraReported, at: observedAt)
        }
        return snapshot
    }

    public func applyMetadataUpdate(_ updated: KitCamera) {
        let verifiedChanged = camera.isHardwareVerified != updated.isHardwareVerified
        camera = updated
        if verifiedChanged {
            admissionRevision &+= 1
        }
    }

    public func connect(explicitHost: String? = nil) async {
        await connect(explicitHost: explicitHost, explicitPort: nil)
    }

    public func connect(explicitHost: String?, explicitPort: UInt16?) async {
        activeConnectTask?.cancel()
        activeConnectTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        intentionallyDisconnected = false
        lastError = nil
        commandStatusMessage = nil
        generation += 1
        connectionGeneration &+= 1
        let myGen = generation

        teardownConnection(resetRecordingToUnknown: true)
        linkStatus = .connecting(phase: "Connecting to iPhone camera node…")
        admissionRevision &+= 1

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runConnect(
                explicitHost: explicitHost,
                explicitPort: explicitPort,
                generation: myGen
            )
            if self.generation == myGen {
                self.activeConnectTask = nil
            }
        }
        activeConnectTask = task
        await task.value
    }

    /// Disconnects the local TCP connection WITHOUT EVER sending `stopRecording`.
    public func disconnect() {
        intentionallyDisconnected = true
        generation += 1
        connectionGeneration &+= 1
        activeConnectTask?.cancel()
        activeConnectTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        isInlinePreviewEnabled = false
        teardownConnection(resetRecordingToUnknown: true)
        linkStatus = .disconnected
        admissionRevision &+= 1
        onLinkDropped?()
        log("disconnect (local only; no stop sent)")
    }

    /// Sends explicit `startRecording` (never a toggle) and waits for confirmation.
    @discardableResult
    public func startRecording() async -> CameraCommandOutcome {
        await submitRecordingCommand(start: true)
    }

    /// Sends explicit `stopRecording` (never a toggle) and waits for confirmation.
    @discardableResult
    public func stopRecording() async -> CameraCommandOutcome {
        await submitRecordingCommand(start: false, expectedToken: nil, expectedTakeID: nil)
    }

    /// Sends explicit `stopRecording` bound to an approved `(connectionGeneration, recordingEpoch)`
    /// token, re-validated immediately before dispatch.
    @discardableResult
    public func stopRecording(expectedToken: TargetTakeToken?) async -> CameraCommandOutcome {
        await submitRecordingCommand(start: false, expectedToken: expectedToken, expectedTakeID: nil)
    }

    /// Switches the iPhone's active physical rear lens when connected and stopped.
    @discardableResult
    public func selectLens(_ lens: PhoneCameraLens) async -> Bool {
        guard linkStatus.isConnected, let handle, !handle.isClosed else {
            lastError = "\(camera.nickname) is not connected."
            return false
        }
        guard !isCommandInFlight, !isTestingCapabilities else {
            lastError = "\(camera.nickname) is busy with another command."
            return false
        }
        guard telemetry.recording.isConfirmedStopped else {
            lastError = "Stop \(camera.nickname) before switching lenses."
            return false
        }
        if !availableLenses.isEmpty && !availableLenses.contains(where: { $0.lens == lens }) {
            lastError = "\(lens.displayName) is not available on \(camera.nickname)."
            return false
        }

        let startGen = generation
        let startedAt = now()
        let selectedDescriptor = availableLenses.first(where: { $0.lens == lens })
        let rawFactor = selectedDescriptor?.zoomFactor ?? lens.defaultZoomFactor
        let safeFactor = (rawFactor.isFinite && rawFactor > 0 && rawFactor <= 100.0) ? rawFactor : lens.defaultZoomFactor
        pendingZoomStopID = OpticalLens.defaultID(forZoomFactor: safeFactor)
        settingWriteInFlightCount += 1
        syncCommandInFlightFlag()
        defer {
            settingWriteInFlightCount = max(0, settingWriteInFlightCount - 1)
            syncCommandInFlightFlag()
            pendingZoomStopID = nil
        }

        let reqID = UUID()
        guard let reply = await sendCommandAndAwaitReply(
            .selectLens(requestID: reqID, lens: lens),
            requestID: reqID
        ) else {
            // Preserve disconnect/reconnect errors when teardown resumed the pending reply.
            guard generation == startGen, linkStatus.isConnected else {
                return false
            }
            appendLog(command: "selectLens", stage: "timeout", startedAt: startedAt, detail: lens.displayName)
            lastError = "Timed out switching lens on \(camera.nickname)."
            return false
        }
        guard generation == startGen, linkStatus.isConnected else {
            return false
        }
        guard reply.accepted else {
            let reason = reply.message ?? reply.errorCode ?? "rejected"
            appendLog(command: "selectLens", stage: "refused", startedAt: startedAt, detail: reason)
            lastError = reason
            return false
        }
        lastError = nil
        activeShotPresetID = nil
        activeShotPresetLens = nil
        appendLog(command: "selectLens", stage: "confirmed", startedAt: startedAt, detail: lens.displayName)
        return true
    }

    /// Hardware-derived Shot Recall capability for this iPhone Camera Node (lens-only while stopped,
    /// never motorized gimbal).
    public var shotRecallCapability: ShotRecallCapability {
        ShotRecallCapability.make(
            for: camera,
            phoneAvailableLenses: availableLenses.isEmpty ? nil : availableLenses
        )
    }

    /// Current reported zoom factor resolved from `activeLens` and live `availableLenses`.
    public var currentZoomFactor: Double {
        guard let activeLens else { return 1.0 }
        return availableLenses.first(where: { $0.lens == activeLens })?.zoomFactor ?? activeLens.defaultZoomFactor
    }

    public var hasReportedZoomFactor: Bool {
        activeLens != nil
    }

    /// Unified, brand-neutral hardware capability profile layering catalog defaults, Phone Node
    /// driver rules (stopped-only lens switching), and live physical rear lenses reported by the node.
    /// Cached telemetry is gated on `linkStatus.isConnected` so disconnected sessions never report
    /// stale observations as live.
    public var featureProfile: CameraFeatureProfile {
        let roster = presentation.rosterStatus
        let isConnected = roster.isConnected
        return CameraFeatureProfile.resolve(
            camera: camera,
            driver: .phoneNode(
                platform: nodePlatform,
                shotRecallCapability: shotRecallCapability
            ),
            probe: CameraFeatureRuntimeProbe(
                telemetryFirmware: isConnected ? roster.firmware : nil,
                lastSeenInventoryFirmware: lastSeenInventoryFirmwareProvider?(),
                recordingState: isConnected ? roster.recordingPhase.representativeRecordingState : .unknown,
                linkStatus: roster.linkStatus,
                reportedZoomFactor: (isConnected && activeLens != nil) ? currentZoomFactor : nil,
                phoneLenses: (isConnected && !availableLenses.isEmpty) ? availableLenses : nil,
                phonePlatform: isConnected ? nodePlatform : nil
            )
        )
    }

    /// Selects a normalized zoom stop from `featureProfile` by resolving it to a physical rear
    /// lens on this Camera Node (strictly honoring stopped-only lens switching).
    @discardableResult
    public func selectZoomStop(_ stop: CameraZoomStopOption) async -> Bool {
        let zoomCaps = featureProfile.lensAndZoom
        if let blockReason = zoomCaps.writeBlockReason {
            lastError = blockReason
            return false
        }
        guard stop.isAvailable else {
            lastError = stop.unavailableReason ?? "\(stop.displayLabel) is not available on \(camera.nickname)."
            return false
        }
        guard let matched = availableLenses.first(where: {
            abs($0.zoomFactor - stop.zoomFactor) <= OpticalLensProfile.zoomMatchTolerance
        }) else {
            lastError = "\(stop.displayLabel) is not available on \(camera.nickname)."
            return false
        }
        return await selectLens(matched.lens)
    }

    public func clearActiveShotPresetIfMatches(_ presetID: UUID? = nil) {
        if let presetID {
            if activeShotPresetID == presetID {
                activeShotPresetID = nil
                activeShotPresetLens = nil
            }
        } else if activeShotPresetID != nil {
            activeShotPresetID = nil
            activeShotPresetLens = nil
        }
    }

    /// Recalls a lens-only `ShotRecallPreset` on a multi-lens iPhone Camera Node while stopped.
    /// Rejects gimbal-only presets honestly and never interrupts active recording.
    @discardableResult
    public func recallShotPreset(_ preset: ShotRecallPreset) async -> ShotRecallResult {
        let normalized = preset.normalized()
        let cap = shotRecallCapability

        func finish(
            outcome: ShotRecallOutcome,
            gimbalStage: ShotRecallStageStatus,
            lensStage: ShotRecallStageStatus,
            summary: String
        ) -> ShotRecallResult {
            let result = ShotRecallResult(
                presetID: normalized.id,
                presetName: normalized.name,
                outcome: outcome,
                gimbalStage: gimbalStage,
                lensOrZoomStage: lensStage,
                summaryMessage: summary
            )
            lastShotRecallResult = result
            if outcome.isSuccess {
                activeShotPresetID = normalized.id
            } else {
                activeShotPresetID = nil
                if let msg = outcome.errorMessage {
                    lastError = msg
                }
            }
            return result
        }

        let gimbalSkipped = ShotRecallStageStatus.skipped(reason: "iPhone Camera Node has no motorized gimbal")

        guard cap.supportsOpticalLens else {
            return finish(
                outcome: .blockedUnsupported(cap.summaryReason),
                gimbalStage: gimbalSkipped,
                lensStage: .skipped(reason: "Unsupported"),
                summary: cap.summaryReason
            )
        }

        guard let lensID = normalized.opticalLensID else {
            let reason = "\(camera.nickname) only supports optical lens shot stops (no motorized gimbal)."
            return finish(
                outcome: .blockedUnsupported(reason),
                gimbalStage: gimbalSkipped,
                lensStage: .skipped(reason: "No optical lens specified"),
                summary: reason
            )
        }

        guard let targetLens = resolvePhoneLens(forOpticalLensID: lensID) else {
            let reason = "\(camera.nickname) does not have optical lens \(lensID)."
            return finish(
                outcome: .failed(reason),
                gimbalStage: gimbalSkipped,
                lensStage: .failed(reason: reason),
                summary: reason
            )
        }

        guard linkStatus.isConnected else {
            let reason = "\(camera.nickname) is not connected."
            return finish(
                outcome: .blockedDisconnected(reason),
                gimbalStage: gimbalSkipped,
                lensStage: .skipped(reason: "Disconnected"),
                summary: reason
            )
        }

        guard !isCommandInFlight, !isTestingCapabilities, pendingShotPresetID == nil else {
            let reason = "\(camera.nickname) is busy with another command."
            return finish(
                outcome: .blockedBusy(reason),
                gimbalStage: gimbalSkipped,
                lensStage: .skipped(reason: "Busy"),
                summary: reason
            )
        }

        guard telemetry.recording.isConfirmedStopped else {
            let reason = "Stop \(camera.nickname) before switching lenses."
            return finish(
                outcome: .blockedWhileRecording(reason),
                gimbalStage: gimbalSkipped,
                lensStage: .failed(reason: reason),
                summary: reason
            )
        }

        let startGen = generation
        shotRecallToken &+= 1
        let myToken = shotRecallToken
        pendingShotPresetID = normalized.id
        defer {
            if shotRecallToken == myToken && pendingShotPresetID == normalized.id {
                pendingShotPresetID = nil
            }
        }

        let ok = await selectLens(targetLens)
        // Ignore retired connections so a disconnect during `selectLens` never overwrites the
        // connection error or publishes a stale failure after `teardownConnection` cleared state.
        guard generation == startGen, shotRecallToken == myToken, linkStatus.isConnected else {
            return ShotRecallResult(
                presetID: normalized.id,
                presetName: normalized.name,
                outcome: .failed("Connection changed during lens recall."),
                gimbalStage: gimbalSkipped,
                lensOrZoomStage: .failed(reason: "Connection changed"),
                summaryMessage: "Connection changed during lens recall."
            )
        }
        if ok {
            activeShotPresetLens = targetLens
            return finish(
                outcome: .succeeded,
                gimbalStage: gimbalSkipped,
                lensStage: .confirmed(detail: targetLens.shortLabel),
                summary: "Recalled \(normalized.name) (\(targetLens.shortLabel))"
            )
        } else {
            activeShotPresetLens = nil
            let reason = lastError ?? "Failed to switch lens on \(camera.nickname)."
            return finish(
                outcome: .failed(reason),
                gimbalStage: gimbalSkipped,
                lensStage: .failed(reason: reason),
                summary: reason
            )
        }
    }

    private func resolvePhoneLens(forOpticalLensID lensID: String) -> PhoneCameraLens? {
        if let direct = PhoneCameraLens(rawValue: lensID) {
            return direct
        }
        for desc in availableLenses {
            if OpticalLens.defaultID(forZoomFactor: desc.zoomFactor) == lensID {
                return desc.lens
            }
        }
        let lower = lensID.lowercased()
        if lower.contains("ultrawide") || lower.contains("0.5x") { return .ultraWide }
        if lower.contains("wide-1x") || lower == "1x" { return .wide }
        if lower.contains("5x") || lower.contains("supertele") { return .superTelephoto }
        if lower.contains("tele") { return .telephoto }
        return nil
    }

    /// Changes video resolution and frame rate when connected and confirmed stopped.
    @discardableResult
    public func setFormat(resolution: PresetResolution, frameRate: Int) async -> Bool {
        guard linkStatus.isConnected, let handle, !handle.isClosed else {
            lastError = "\(camera.nickname) is not connected."
            return false
        }
        guard !isCommandInFlight, !isTestingCapabilities else {
            lastError = "\(camera.nickname) is busy with another command."
            return false
        }
        guard telemetry.recording.isConfirmedStopped else {
            lastError = "Stop \(camera.nickname) before changing video format."
            return false
        }

        let startGen = generation
        let startedAt = now()
        settingWriteInFlightCount += 1
        syncCommandInFlightFlag()
        defer {
            settingWriteInFlightCount = max(0, settingWriteInFlightCount - 1)
            syncCommandInFlightFlag()
        }

        let reqID = UUID()
        guard let reply = await sendCommandAndAwaitReply(
            .setFormat(requestID: reqID, resolution: resolution, frameRate: frameRate),
            requestID: reqID
        ) else {
            // Preserve disconnect/reconnect errors when teardown resumed the pending reply.
            guard generation == startGen, linkStatus.isConnected else {
                return false
            }
            appendLog(command: "setFormat", stage: "timeout", startedAt: startedAt, detail: "\(resolution.label) \(frameRate)p")
            lastError = "Timed out updating format on \(camera.nickname)."
            return false
        }
        guard generation == startGen, linkStatus.isConnected else {
            return false
        }
        guard reply.accepted else {
            let reason = reply.message ?? reply.errorCode ?? "rejected"
            appendLog(command: "setFormat", stage: "refused", startedAt: startedAt, detail: reason)
            lastError = reason
            return false
        }
        lastError = nil
        appendLog(command: "setFormat", stage: "confirmed", startedAt: startedAt, detail: "\(resolution.label) \(frameRate)p")
        return true
    }

    /// Applies resolution + frame rate from a saved `CameraPreset` (color mode is DJI-specific).
    @discardableResult
    public func applyPreset(_ preset: CameraPreset) async -> Bool {
        await setFormat(resolution: preset.resolution, frameRate: preset.frameRate.rawValue)
    }

    /// Changes ONLY frame rate while keeping the iPhone's current reported resolution.
    @discardableResult
    public func setFrameRate(_ targetFPS: PresetFrameRate) async -> Bool {
        await setFormat(resolution: resolution ?? .p4K, frameRate: targetFPS.rawValue)
    }

    /// Requests an immediate status refresh without altering recording state.
    @discardableResult
    public func refreshStatus() async -> Bool {
        guard linkStatus.isConnected else { return false }
        let reqID = UUID()
        guard let reply = await sendCommandAndAwaitReply(
            .identifyStatus(requestID: reqID),
            requestID: reqID
        ) else { return false }
        return reply.accepted
    }

    /// Sends one LAN clock-sync `ping` carrying the controller's epoch millisecond timestamp (`t1`).
    /// When the camera node replies with `pong(timestampMs:nodeReceiveTimestampMs:nodeTransmitTimestampMs:)`,
    /// `clockSyncEstimate` updates using the minimum-RTT 4-timestamp NTP / RecSync offset filter.
    public func sendClockSyncPing() async {
        guard linkStatus.isConnected, let handle, !handle.isClosed else { return }
        let currentNow = now()
        let pingMs = Int64(dateNow().timeIntervalSince1970 * 1000)
        pendingPingSentAt[pingMs] = currentNow
        if pendingPingSentAt.count > 8 {
            pendingPingSentAt.removeAll()
            pendingPingSentAt[pingMs] = currentNow
        }
        if let pingData = try? PhoneCameraFrameCodec.encodeCommand(.ping(timestampMs: pingMs)) {
            try? await handle.send(pingData)
        }
    }

    /// Non-blocking fire-and-forget take-context + cue reconciliation for nodes advertising
    /// `metadataExtensionVersion`. Bound to `expectedTakeID` so an offline stop/restart can never
    /// inherit a previous take's identity or cues. Never blocks, delays, or alters recording state.
    public func syncTakeContextAndCues(
        _ context: PhoneNodeTakeContext,
        cues: [PhoneNodeCuePayload] = [],
        expectedTakeID: UUID? = nil
    ) async {
        guard linkStatus.isConnected,
              remoteMetadataExtensionVersion != nil,
              let handle, !handle.isClosed
        else { return }
        let boundTakeID = expectedTakeID ?? activeTakeID
        var enriched = context
        // Never overwrite an already-captured start-of-take clock offset on reconnect: classify
        // mid-take sync estimates as `.periodic` so start-time alignment and drift stay intact.
        if enriched.startClockObservation == nil, let estimate = clockSyncEstimate {
            enriched.startClockObservation = PhoneClockObservation(
                phase: .periodic,
                estimate: estimate,
                observedAtControllerUTC: dateNow()
            )
        }
        guard let encoded = try? PhoneCameraFrameCodec.encodeCommand(
            .syncTakeContext(
                requestID: UUID(),
                takeContext: enriched,
                cues: cues,
                expectedTakeID: boundTakeID
            )
        ) else { return }
        try? await handle.send(encoded)
    }

    /// Non-blocking fire-and-forget live UUID cue relay while recording, bound to `expectedTakeID`.
    /// Metadata errors or disconnects NEVER affect recording state or link health.
    public func sendLiveCue(_ cue: PhoneNodeCuePayload, expectedTakeID: UUID? = nil) async {
        guard linkStatus.isConnected,
              remoteMetadataExtensionVersion != nil,
              let handle, !handle.isClosed
        else { return }
        let boundTakeID = expectedTakeID ?? activeTakeID
        guard let encoded = try? PhoneCameraFrameCodec.encodeCommand(
            .recordCue(requestID: UUID(), cue: cue, expectedTakeID: boundTakeID)
        ) else { return }
        try? await handle.send(encoded)
    }

    /// Non-blocking fire-and-forget LAN clock offset + uncertainty relay to a metadata-capable node.
    public func sendClockSyncObservation(_ observation: PhoneClockObservation, expectedTakeID: UUID? = nil) async {
        guard linkStatus.isConnected,
              remoteMetadataExtensionVersion != nil,
              let handle, !handle.isClosed
        else { return }
        let boundTakeID = expectedTakeID ?? activeTakeID
        guard let encoded = try? PhoneCameraFrameCodec.encodeCommand(
            .clockSync(requestID: UUID(), observation: observation, expectedTakeID: boundTakeID)
        ) else { return }
        try? await handle.send(encoded)
    }

    /// Runs a 3-second verification test (start -> hold -> stop), bound to connection generation
    /// so a mid-test drop/reconnect never issues a surprise Stop on a replacement link.
    @discardableResult
    public func runCapabilityTest() async -> Bool {
        guard linkStatus.isConnected else {
            lastError = "Connect \(camera.nickname) before running the 3 s test."
            return false
        }
        guard telemetry.recording == .stopped else {
            lastError = "Test 3 s requires \(camera.nickname) to be confirmed stopped."
            return false
        }
        guard !isCommandInFlight, !isTestingCapabilities else {
            lastError = "Wait for the current command to finish before testing."
            return false
        }

        let testGen = generation
        isTestingCapabilities = true
        defer { isTestingCapabilities = false }

        let startOutcome = await submitRecordingCommand(start: true, requireStopped: true)
        let startConfirmed = startOutcome == .confirmed && telemetry.recording.isConfirmedRecording && activeTakeID != nil
        let testTakeID = activeTakeID
        let testRecordingEpoch = recordingEpoch
        if startConfirmed {
            do {
                try await sleep(timing.capabilityTestHold)
            } catch {
                lastError = "3 s test cancelled; check iPhone recording state."
                return false
            }
            // Bind Stop strictly to the exact link generation, recording epoch, and take ID
            // started by this capability test so a local stop or new take is never disturbed.
            guard generation == testGen,
                  linkStatus.isConnected,
                  telemetry.recording.isConfirmedRecording,
                  recordingEpoch == testRecordingEpoch,
                  activeTakeID == testTakeID
            else {
                lastError = "Recording state or take changed during 3 s test; check iPhone screen."
                camera.capabilities[.startStopRecording] = .unknown
                admissionRevision &+= 1
                onCameraUpdated(camera)
                return false
            }
        }

        let stopOutcome: CameraCommandOutcome = startConfirmed
            ? await stopRecording(
                expectedToken: TargetTakeToken(
                    connectionGeneration: connectionGeneration,
                    recordingEpoch: testRecordingEpoch
                ),
                expectedTakeID: testTakeID
            )
            : .notSent("start not confirmed")
        let stopConfirmed = stopOutcome == .confirmed && telemetry.recording.isConfirmedStopped

        camera.capabilities[.joinShowNetwork] = .confirmed
        if startConfirmed && stopConfirmed {
            camera.capabilities[.startStopRecording] = .confirmed
            camera.capabilities[.recordingState] = .confirmed
            if let fw = telemetry.firmware, !fw.isEmpty {
                camera.firmwareWhenTested = fw
            }
            camera.lastTestedAt = dateNow()
        } else if startOutcome == .timedOut || startOutcome == .outcomeUnknown || stopOutcome == .timedOut || stopOutcome == .outcomeUnknown {
            camera.capabilities[.startStopRecording] = .unknown
            lastError = "3 s test inconclusive; check the iPhone screen."
        } else {
            camera.capabilities[.startStopRecording] = .notWorking
        }
        camera.capabilities[.battery] = telemetry.batteryPercent != nil ? .confirmed : .unknown
        camera.capabilities[.storage] = telemetry.storageFreeMB != nil ? .confirmed : .unknown
        camera.capabilities[.switchLensOrZoom] = availableLenses.count > 1 ? .confirmed : .unknown
        camera.capabilities[.readTimecode] = timecode != nil ? .confirmed : .unknown
        admissionRevision &+= 1
        onCameraUpdated(camera)
        return camera.isHardwareVerified
    }

    /// Enables or pauses low-bitrate LAN preview frames for Woodstock mosaic without affecting
    /// recording or the main Controls card's independent inline preview toggle.
    public func setLivePreviewActive(_ active: Bool) {
        isWoodstockPreviewRequested = active
        syncPreviewStreamingState()
    }

    /// Toggles inline live preview directly on the main Controls screen card without entering
    /// Woodstock mosaic and without ever affecting recording stability.
    public func setInlinePreviewEnabled(_ enabled: Bool) {
        isInlinePreviewEnabled = enabled
        syncPreviewStreamingState()
    }

    /// Releases retained compressed and decoded preview frame caches (for example under iOS memory
    /// pressure) without dropping the TCP control link or interrupting active recordings.
    public func clearDecodedPreviewCache() {
        clearPreviewFrameBuffers()
        lastPreviewFrameAt = nil
        if isLivePreviewRequested && previewState == .streaming {
            previewState = .waitingForKeyframe
        }
    }

    private func clearPreviewFrameBuffers() {
        previewDecodeGeneration = previewDecoder.reset()
        latestPreviewJPEG = nil
        previewPicture.clear()
    }

    private func syncPreviewStreamingState() {
        let active = isLivePreviewRequested
        guard linkStatus.isConnected, let handle, !handle.isClosed else {
            if previewState != .idle { previewState = .idle }
            clearPreviewFrameBuffers()
            lastSentPreviewCommand = nil
            return
        }
        if active {
            if !previewPolicy.decodeEnabled {
                if previewState != .pausedForThermal { previewState = .pausedForThermal }
                clearPreviewFrameBuffers()
                sendPreviewControlIfChanged(start: false)
            } else {
                let nextState: LivePreviewState = latestPreviewJPEG != nil ? .streaming : .waitingForKeyframe
                if previewState != nextState { previewState = nextState }
                sendPreviewControlIfChanged(start: true)
            }
        } else {
            if previewState != .idle { previewState = .idle }
            clearPreviewFrameBuffers()
            sendPreviewControlIfChanged(start: false)
        }
    }

    public func applyPreviewPolicy(_ policy: PreviewPanePolicy) {
        guard policy != previewPolicy else { return }
        previewPolicy = policy
        guard isLivePreviewRequested, linkStatus.isConnected else { return }
        if !policy.decodeEnabled {
            clearPreviewFrameBuffers()
            if previewState != .pausedForThermal { previewState = .pausedForThermal }
            sendPreviewControlIfChanged(start: false)
        } else {
            let nextState: LivePreviewState = latestPreviewJPEG != nil ? .streaming : .waitingForKeyframe
            if previewState != nextState { previewState = nextState }
            sendPreviewControlIfChanged(start: true)
        }
    }

    // MARK: - Private connection & command machinery

    private func runConnect(
        explicitHost: String?,
        explicitPort: UInt16?,
        generation myGen: Int,
        isReconnectAttempt: Bool = false
    ) async {
        do {
            let opened = try await openConnection(
                explicitHost: explicitHost,
                explicitPort: explicitPort,
                generation: myGen
            )
            guard !Task.isCancelled, generation == myGen, !intentionallyDisconnected else {
                opened.close()
                return
            }

            self.handle = opened
            self.decoder.reset()
            self.lastInboundAt = now()
            self.lastStatusAt = nil
            self.lastPreviewFrameAt = nil
            self.receivedBytesSinceTick = 0
            self.receivedFramesSinceTick = 0
            self.batteryDrainEstimator.reset()
            self.bufferedIdentity = nil
            self.bufferedWelcomeStatus = nil
            self.welcomeRejected = false

            let resolvedToken = authTokenProvider()?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nonEmptyToken = (resolvedToken?.isEmpty == false) ? resolvedToken : nil

            // When a saved passcode AND an expected nodeID exist, verify peer identity BEFORE
            // transmitting credentials so a reassigned IP can never harvest the passcode.
            if let expectedID = camera.phoneNodeID, nonEmptyToken != nil {
                let probeID = UUID()
                let probeData = try PhoneCameraFrameCodec.encodeCommand(.probeIdentity(requestID: probeID))
                try await opened.send(probeData)
                guard !Task.isCancelled, generation == myGen, !intentionallyDisconnected else {
                    opened.close()
                    return
                }
                let answeredNodeID = await awaitIdentityProbe(requestID: probeID, generation: myGen)
                guard !Task.isCancelled, generation == myGen, !intentionallyDisconnected else {
                    opened.close()
                    return
                }
                if answeredNodeID != expectedID {
                    opened.close()
                    teardownConnection(resetRecordingToUnknown: true)
                    lastError = answeredNodeID == nil
                        ? "Could not verify Camera Node identity at \(opened.resolvedHost); passcode was not sent."
                        : "A different Camera Node answered at \(opened.resolvedHost); passcode was not sent."
                    if !isReconnectAttempt {
                        linkStatus = .disconnected
                        admissionRevision &+= 1
                    }
                    return
                }
            }

            // Send hello and wait for authoritative `welcome(status:)` before marking connected.
            let hello = PhoneCameraCommand.hello(
                protocolVersion: Int(PhoneCameraProtocol.protocolVersion),
                controllerID: controllerID,
                controllerName: controllerName,
                authToken: nonEmptyToken
            )
            let helloData = try PhoneCameraFrameCodec.encodeCommand(hello)
            try await opened.send(helloData)

            guard let welcomeStatus = await awaitWelcome(generation: myGen) else {
                guard generation == myGen else { return }
                opened.close()
                teardownConnection(resetRecordingToUnknown: true)
                if lastError == nil {
                    lastError = "Timed out waiting for iPhone node handshake."
                }
                if !isReconnectAttempt {
                    linkStatus = .disconnected
                    admissionRevision &+= 1
                }
                return
            }

            guard !Task.isCancelled, generation == myGen, !intentionallyDisconnected else {
                opened.close()
                return
            }

            // Guard against DHCP IP reassignment connecting to a different iPhone node.
            if let expectedID = camera.phoneNodeID, expectedID != welcomeStatus.nodeID {
                opened.close()
                teardownConnection(resetRecordingToUnknown: true)
                lastError = "A different iPhone answered at \(opened.resolvedHost)."
                if !isReconnectAttempt {
                    linkStatus = .disconnected
                    admissionRevision &+= 1
                }
                return
            }

            adoptAuthenticatedConnection(opened, status: welcomeStatus, generation: myGen)
        } catch is CancellationError {
            if generation == myGen && !isReconnectAttempt {
                teardownConnection(resetRecordingToUnknown: true)
                linkStatus = .disconnected
                admissionRevision &+= 1
            }
        } catch {
            guard generation == myGen else { return }
            teardownConnection(resetRecordingToUnknown: true)
            lastError = error.localizedDescription
            if !isReconnectAttempt {
                linkStatus = .disconnected
                admissionRevision &+= 1
            }
            log("connect failed: \(error.localizedDescription)")
        }
    }

    private func openConnection(
        explicitHost: String?,
        explicitPort: UInt16?,
        generation myGen: Int
    ) async throws -> any PhoneCameraConnectionHandle {
        let onData: @MainActor (Data) -> Void = { [weak self] chunk in
            guard let self, self.generation == myGen else { return }
            self.handleInboundData(chunk, generation: myGen)
        }
        let onDisconnect: @MainActor (String?) -> Void = { [weak self] reason in
            guard let self, self.generation == myGen else { return }
            self.handleUnexpectedDisconnect(reason: reason ?? "Connection lost", generation: myGen)
        }

        let preferredHost = explicitHost ?? camera.lastKnownHost
        let preferredPort = explicitPort ?? camera.lastKnownPort ?? PhoneCameraProtocol.defaultPort

        if let host = preferredHost, !host.isEmpty {
            do {
                return try await transport.connect(
                    host: host,
                    port: preferredPort,
                    onData: onData,
                    onDisconnect: onDisconnect
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let directError {
                // Fall back to Bonjour service name if DHCP reassigned the iPhone's IP.
                guard let serviceName = camera.bonjourServiceName, !serviceName.isEmpty else {
                    throw directError
                }
                return try await transport.connect(
                    bonjourServiceName: serviceName,
                    onData: onData,
                    onDisconnect: onDisconnect
                )
            }
        }

        if let serviceName = camera.bonjourServiceName, !serviceName.isEmpty {
            return try await transport.connect(
                bonjourServiceName: serviceName,
                onData: onData,
                onDisconnect: onDisconnect
            )
        }

        throw PhoneCameraTransportError.invalidHost("")
    }

    private func adoptAuthenticatedConnection(
        _ opened: any PhoneCameraConnectionHandle,
        status: PhoneCameraStatus,
        generation myGen: Int
    ) {
        connectionGeneration &+= 1
        lastError = nil
        commandStatusMessage = nil
        linkStatus = .connected(host: opened.resolvedHost)
        linkMetrics = CameraLinkMetrics(
            health: .good,
            datagramsPerSecond: 1,
            bytesPerSecond: 0,
            lastCommandRTTMs: linkMetrics.lastCommandRTTMs,
            receiveErrors: 0
        )

        var cameraChanged = false
        if camera.phoneNodeID != status.nodeID {
            camera.phoneNodeID = status.nodeID
            cameraChanged = true
        }
        if StageControllerStore.isValidIPv4(opened.resolvedHost), camera.lastKnownHost != opened.resolvedHost {
            camera.lastKnownHost = opened.resolvedHost
            cameraChanged = true
        }
        let reportedPort = status.serverPort > 0 ? status.serverPort : opened.resolvedPort
        if reportedPort > 0, camera.lastKnownPort != reportedPort {
            camera.lastKnownPort = reportedPort
            cameraChanged = true
        }
        if !status.modelName.isEmpty, camera.modelName != status.modelName {
            camera.modelName = status.modelName
            cameraChanged = true
        }
        if camera.capabilities[.joinShowNetwork] != .confirmed {
            camera.capabilities[.joinShowNetwork] = .confirmed
            cameraChanged = true
        }
        if camera.capabilities[.recordingState] != .confirmed {
            camera.capabilities[.recordingState] = .confirmed
            cameraChanged = true
        }
        if status.batteryPercent != nil, camera.capabilities[.battery] != .confirmed {
            camera.capabilities[.battery] = .confirmed
            cameraChanged = true
        }
        if status.storageFreeMB != nil, camera.capabilities[.storage] != .confirmed {
            camera.capabilities[.storage] = .confirmed
            cameraChanged = true
        }
        if status.availableLenses.count > 1, camera.capabilities[.switchLensOrZoom] != .confirmed {
            camera.capabilities[.switchLensOrZoom] = .confirmed
            cameraChanged = true
        }
        if status.timecode != nil, camera.capabilities[.readTimecode] != .confirmed {
            camera.capabilities[.readTimecode] = .confirmed
            cameraChanged = true
        }
        if cameraChanged {
            onCameraUpdated(camera)
        }

        applyStatus(status)
        onAlertTelemetryChanged?()
        admissionRevision &+= 1
        log("connected host=\(opened.resolvedHost):\(reportedPort) recording=\(status.isRecording) lens=\(status.activeLens.rawValue)")

        lastSentPreviewCommand = nil
        if isLivePreviewRequested {
            if previewPolicy.canPresentVideo {
                previewState = .waitingForKeyframe
                sendPreviewControlIfChanged(start: true)
            } else {
                previewState = .pausedForThermal
            }
        }

        startKeepaliveLoop(generation: myGen)
        if remoteMetadataExtensionVersion != nil {
            Task { @MainActor [weak self] in
                guard let self, self.generation == myGen, self.linkStatus.isConnected else { return }
                await self.sendClockSyncPing()
                if status.isRecording,
                   let (context, cues) = self.reconnectTakeReconciliationProvider?(status.activeTakeID)
                {
                    await self.syncTakeContextAndCues(
                        context,
                        cues: cues,
                        expectedTakeID: status.activeTakeID
                    )
                }
            }
        }
        onLinkConnected?()
    }

    /// Sends explicit `stopRecording` bound to a specific take ID when known (never a toggle).
    @discardableResult
    public func stopRecording(expectedTakeID: UUID?) async -> CameraCommandOutcome {
        await submitRecordingCommand(start: false, expectedToken: nil, expectedTakeID: expectedTakeID)
    }

    /// Sends explicit `stopRecording` bound to both an approved `(connectionGeneration, recordingEpoch)`
    /// token and take ID, re-validated immediately before dispatch.
    @discardableResult
    public func stopRecording(
        expectedToken: TargetTakeToken?,
        expectedTakeID: UUID?
    ) async -> CameraCommandOutcome {
        await submitRecordingCommand(
            start: false,
            expectedToken: expectedToken,
            expectedTakeID: expectedTakeID
        )
    }

    private func submitRecordingCommand(
        start: Bool,
        expectedToken: TargetTakeToken? = nil,
        expectedTakeID: UUID? = nil,
        requireStopped: Bool = false
    ) async -> CameraCommandOutcome {
        let cmdLabel = start ? "startRecording" : "stopRecording"
        let startedAt = now()

        guard linkStatus.isConnected, let handle, !handle.isClosed else {
            return .notSent("Camera is disconnected.")
        }
        let commandBusy = start ? isCommandInFlight : isRecordingCommandInFlight
        guard !commandBusy else {
            return .notSent("Another command is already in flight.")
        }
        if !start, let expectedToken {
            guard connectionGeneration == expectedToken.connectionGeneration,
                  recordingEpoch == expectedToken.recordingEpoch,
                  telemetry.recording.isConfirmedRecording
            else {
                let reason = "Recording take or connection changed before Stop dispatch."
                appendLog(
                    command: cmdLabel,
                    stage: "notSent",
                    startedAt: startedAt,
                    detail: "stale stop token expected=(\(expectedToken.connectionGeneration),\(expectedToken.recordingEpoch)) current=(\(connectionGeneration),\(recordingEpoch))"
                )
                return .notSent(reason)
            }
            if let expectedTakeID, activeTakeID != expectedTakeID {
                let reason = "Active take changed before Stop dispatch."
                appendLog(command: cmdLabel, stage: "notSent", startedAt: startedAt, detail: "stale take ID")
                return .notSent(reason)
            }
        }
        if start && telemetry.recording.isConfirmedRecording {
            return requireStopped ? .refused("Camera is already recording.") : .confirmed
        }
        if !start && telemetry.recording.isConfirmedStopped {
            return .confirmed
        }

        let boundTakeID: UUID? = start ? nil : (expectedTakeID ?? activeTakeID)
        let startGen = generation

        if start {
            await onRecordingWillStart?()
            guard !Task.isCancelled,
                  generation == startGen,
                  linkStatus.isConnected,
                  let liveHandle = self.handle,
                  !liveHandle.isClosed
            else {
                return .notSent("Camera reconnected or disconnected before recording started.")
            }
            guard !isCommandInFlight else {
                return .notSent("Another command is already in flight.")
            }
            if telemetry.recording.isConfirmedRecording {
                return requireStopped ? .refused("Camera is already recording.") : .confirmed
            }
        }

        isRecordingCommandInFlight = true
        syncCommandInFlightFlag()
        commandStatusMessage = start ? "Starting recording…" : "Stopping recording…"
        defer {
            isRecordingCommandInFlight = false
            syncCommandInFlightFlag()
            commandStatusMessage = nil
        }

        let reqID = UUID()
        let cmd: PhoneCameraCommand
        if start {
            var startTakeContext: PhoneNodeTakeContext?
            if !requireStopped, remoteMetadataExtensionVersion != nil, var supplied = takeContextProvider?() {
                if supplied.startClockObservation == nil, let estimate = clockSyncEstimate {
                    supplied.startClockObservation = PhoneClockObservation(
                        phase: .start,
                        estimate: estimate,
                        observedAtControllerUTC: dateNow()
                    )
                }
                startTakeContext = supplied
            }
            cmd = .startRecording(
                requestID: reqID,
                requireStopped: requireStopped,
                takeContext: startTakeContext
            )
        } else {
            let stopClockObs: PhoneClockObservation? = if remoteMetadataExtensionVersion != nil,
                                                          let estimate = clockSyncEstimate
            {
                PhoneClockObservation(
                    phase: .stop,
                    estimate: estimate,
                    observedAtControllerUTC: dateNow()
                )
            } else {
                nil
            }
            cmd = .stopRecording(
                requestID: reqID,
                expectedTakeID: boundTakeID,
                clockObservation: stopClockObs
            )
        }

        var blockedBeforeSendReason: String?
        let preSendGuard: (@MainActor () -> String?)?
        if !start, let expectedToken {
            preSendGuard = { [weak self] in
                guard let self else {
                    blockedBeforeSendReason = "Camera session unavailable."
                    return blockedBeforeSendReason
                }
                guard self.connectionGeneration == expectedToken.connectionGeneration,
                      self.recordingEpoch == expectedToken.recordingEpoch,
                      self.telemetry.recording.isConfirmedRecording
                else {
                    blockedBeforeSendReason = "Recording take or connection changed before Stop dispatch."
                    return blockedBeforeSendReason
                }
                if let expectedTakeID, self.activeTakeID != expectedTakeID {
                    blockedBeforeSendReason = "Active take changed before Stop dispatch."
                    return blockedBeforeSendReason
                }
                return nil
            }
        } else {
            preSendGuard = nil
        }

        guard let reply = await sendCommandAndAwaitReply(
            cmd,
            requestID: reqID,
            preSendGuard: preSendGuard
        ) else {
            if let blockedBeforeSendReason {
                appendLog(command: cmdLabel, stage: "notSent", startedAt: startedAt, detail: "stale stop token at send")
                return .notSent(blockedBeforeSendReason)
            }
            appendLog(command: cmdLabel, stage: "timeout", startedAt: startedAt)
            lastError = "No confirmation from \(camera.nickname) · check iPhone screen."
            let alreadyObservedTarget = start
                ? telemetry.recording.isConfirmedRecording
                : telemetry.recording.isConfirmedStopped
            if !alreadyObservedTarget {
                setRecordingUnknown()
                if activeTakeID != nil { activeTakeID = nil }
                admissionRevision &+= 1
                onRecordingStateChanged?(.unknown)
            }
            return .timedOut
        }

        guard reply.accepted else {
            let reason = reply.message ?? reply.errorCode ?? "Command refused"
            appendLog(command: cmdLabel, stage: "refused", startedAt: startedAt, detail: reason)
            lastError = reason
            return .refused(reason)
        }

        let matched = start
            ? (reply.status?.isRecording == true || telemetry.recording.isConfirmedRecording)
            : (reply.status?.isRecording == false || telemetry.recording.isConfirmedStopped)
        if matched {
            lastError = nil
            appendLog(command: cmdLabel, stage: "confirmed", startedAt: startedAt)
            return .confirmed
        }

        setRecordingUnknown()
        if activeTakeID != nil { activeTakeID = nil }
        admissionRevision &+= 1
        onRecordingStateChanged?(.unknown)
        appendLog(command: cmdLabel, stage: "acceptedUnconfirmed", startedAt: startedAt)
        return .acceptedUnconfirmed
    }

    private func sendCommandAndAwaitReply(
        _ command: PhoneCameraCommand,
        requestID: UUID,
        preSendGuard: (@MainActor () -> String?)? = nil
    ) async -> ReplyResult? {
        guard let handle, !handle.isClosed else { return nil }
        let encoded: Data
        do {
            encoded = try PhoneCameraFrameCodec.encodeCommand(command)
        } catch {
            lastError = error.localizedDescription
            return nil
        }

        let myGen = generation
        let timeoutTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.sleep(self.timing.commandTimeout)
            guard !Task.isCancelled, self.generation == myGen else { return }
            if let waiter = self.pendingReplies.removeValue(forKey: requestID) {
                waiter.resume(returning: nil)
            }
        }
        defer { timeoutTask.cancel() }

        return await withCheckedContinuation { (continuation: CheckedContinuation<ReplyResult?, Never>) in
            pendingReplies[requestID] = continuation
            Task { @MainActor [weak self] in
                guard let self else { return }
                if preSendGuard?() != nil {
                    if let waiter = self.pendingReplies.removeValue(forKey: requestID) {
                        waiter.resume(returning: nil)
                    }
                    return
                }
                do {
                    try await handle.send(encoded)
                } catch {
                    if let waiter = self.pendingReplies.removeValue(forKey: requestID) {
                        waiter.resume(returning: nil)
                    }
                }
            }
        }
    }

    private func awaitWelcome(generation myGen: Int) async -> PhoneCameraStatus? {
        if let buffered = bufferedWelcomeStatus {
            bufferedIdentity = nil
        bufferedWelcomeStatus = nil
            return buffered
        }
        if welcomeRejected {
            return nil
        }
        let timeoutTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.sleep(self.timing.commandTimeout)
            guard !Task.isCancelled, self.generation == myGen else { return }
            if let waiter = self.welcomeWaiter {
                self.welcomeWaiter = nil
                waiter.resume(returning: nil)
            }
        }
        defer { timeoutTask.cancel() }

        return await withCheckedContinuation { continuation in
            welcomeWaiter = continuation
        }
    }

    private func sendPreviewControlIfChanged(start: Bool) {
        let desired = (active: start, keyframeOnly: previewPolicy.keyframeOnly)
        if let last = lastSentPreviewCommand,
           last.active == desired.active,
           (!start || last.keyframeOnly == desired.keyframeOnly)
        {
            return
        }
        sendPreviewControl(start: start)
    }

    private func sendPreviewControl(start: Bool) {
        guard let handle, !handle.isClosed else { return }
        lastSentPreviewCommand = (active: start, keyframeOnly: previewPolicy.keyframeOnly)
        previewCommandSequence &+= 1
        let mySeq = previewCommandSequence
        let myGen = generation
        let reqID = UUID()
        let cmd: PhoneCameraCommand = start
            ? .startPreview(
                requestID: reqID,
                maxFPS: previewPolicy.keyframeOnly ? 2 : 15,
                maxWidth: previewPolicy.keyframeOnly ? 480 : 640,
                jpegQuality: 0.50
            )
            : .stopPreview(requestID: reqID)
        guard let data = try? PhoneCameraFrameCodec.encodeCommand(cmd) else {
            lastSentPreviewCommand = nil
            return
        }
        Task { @MainActor [weak self] in
            do {
                try await handle.send(data)
            } catch {
                guard let self,
                      self.generation == myGen,
                      self.previewCommandSequence == mySeq
                else { return }
                self.lastSentPreviewCommand = nil
            }
        }
    }

    private func handleInboundData(_ chunk: Data, generation myGen: Int) {
        guard generation == myGen else { return }
        let currentNow = now()
        lastInboundAt = currentNow
        receivedBytesSinceTick += chunk.count

        let frames: [PhoneCameraWireFrame]
        do {
            frames = try decoder.append(chunk)
        } catch {
            lastError = error.localizedDescription
            handleUnexpectedDisconnect(reason: error.localizedDescription, generation: myGen)
            return
        }

        for frame in frames {
            receivedFramesSinceTick += 1
            switch frame {
            case .controlJSON(let payload):
                guard let event = try? PhoneCameraFrameCodec.decodeEvent(payload) else { continue }
                handleEvent(event, at: currentNow)

            case .preview(let preview):
                guard isLivePreviewRequested, previewPolicy.decodeEnabled else { continue }
                if preview.codec == .jpeg, !preview.data.isEmpty {
                    latestPreviewJPEG = preview.data
                    previewDecodesDropped = previewDecoder.enqueue(preview.data)
                    lastPreviewFrameAt = currentNow
                    previewFramesReceived += 1
                    if previewState != .streaming {
                        previewState = .streaming
                    }
                    if camera.capabilities[.livePreview] != .confirmed {
                        camera.capabilities[.livePreview] = .confirmed
                        onCameraUpdated(camera)
                    }
                }
            }
        }
    }

    private func awaitIdentityProbe(requestID: UUID, generation myGen: Int) async -> UUID? {
        if let buffered = bufferedIdentity, buffered.requestID == requestID {
            bufferedIdentity = nil
            return buffered.nodeID
        }
        let timeout = min(timing.commandTimeout, .seconds(2))
        return await withCheckedContinuation { continuation in
            self.identityWaiter = (requestID: requestID, continuation: continuation)
            Task { @MainActor [weak self] in
                try? await self?.sleep(timeout)
                guard let self, self.generation == myGen else { return }
                if let waiter = self.identityWaiter, waiter.requestID == requestID {
                    self.identityWaiter = nil
                    waiter.continuation.resume(returning: nil)
                }
            }
        }
    }

    private func handleEvent(_ event: PhoneCameraEvent, at instant: MonotonicInstant) {
        switch event {
        case let .identity(requestID, nodeID, _, _):
            if let waiter = identityWaiter, waiter.requestID == requestID {
                identityWaiter = nil
                waiter.continuation.resume(returning: nodeID)
            } else {
                bufferedIdentity = (requestID: requestID, nodeID: nodeID)
            }

        case let .welcome(_, status):
            if let waiter = welcomeWaiter {
                welcomeWaiter = nil
                waiter.resume(returning: status)
            } else if !linkStatus.isConnected {
                bufferedWelcomeStatus = status
            } else {
                applyStatus(status)
            }

        case let .status(status):
            applyStatus(status)

        case let .commandReply(requestID, _, accepted, errorCode, message, status):
            if let status {
                applyStatus(status)
            }
            if let waiter = pendingReplies.removeValue(forKey: requestID) {
                waiter.resume(returning: ReplyResult(
                    accepted: accepted,
                    errorCode: errorCode,
                    message: message,
                    status: status
                ))
            }

        case let .pong(timestampMs, nodeReceiveTimestampMs, nodeTransmitTimestampMs):
            if let sentAt = pendingPingSentAt.removeValue(forKey: timestampMs) {
                let elapsed = instant - sentAt
                let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
                let nextRTT = max(0, ms)
                if linkMetrics.lastCommandRTTMs != nextRTT {
                    linkMetrics.lastCommandRTTMs = nextRTT
                }
                if let t2 = nodeReceiveTimestampMs, let t3 = nodeTransmitTimestampMs {
                    let t4 = Int64(dateNow().timeIntervalSince1970 * 1000)
                    if let estimate = clockSyncEstimator.recordExchange(
                        t1ControllerSendMs: timestampMs,
                        t2NodeReceiveMs: t2,
                        t3NodeTransmitMs: t3,
                        t4ControllerReceiveMs: t4
                    ) {
                        if clockSyncEstimate != estimate {
                            clockSyncEstimate = estimate
                        }
                        if telemetry.recording.isConfirmedRecording,
                           remoteMetadataExtensionVersion != nil,
                           let obs = PhoneClockObservation(
                               phase: .periodic,
                               estimate: estimate,
                               observedAtControllerUTC: dateNow()
                           )
                        {
                            let currentGen = generation
                            Task { @MainActor [weak self] in
                                guard let self, self.generation == currentGen else { return }
                                await self.sendClockSyncObservation(obs)
                            }
                        }
                    }
                }
            }

        case let .error(code, message):
            lastError = message
            log("node error code=\(code) message=\(message)")
            if code == "decode_error", let waiter = identityWaiter {
                identityWaiter = nil
                waiter.continuation.resume(returning: nil)
            }
            if code == "unauthorized" || code == "auth_unavailable" || code == "unsupported_version" {
                if linkStatus.isConnected {
                    // Active session revoked (e.g., passcode changed on Camera Node): mark disconnected
                    // immediately and reset recording state to `.unknown` instead of retaining stale state.
                    teardownConnection(resetRecordingToUnknown: true)
                    linkStatus = .disconnected
                    admissionRevision &+= 1
                    onLinkDropped?()
                } else {
                    welcomeRejected = true
                    if let waiter = welcomeWaiter {
                        welcomeWaiter = nil
                        waiter.resume(returning: nil)
                    }
                }
            }
        }
    }

    private func applyStatus(_ status: PhoneCameraStatus) {
        let currentNow = now()
        lastStatusAt = currentNow

        let previousRecording = telemetry.recording
        let previousTakeID = activeTakeID
        let nextRecording: RecordingState = status.isRecording
            ? .recording(elapsedSeconds: status.recordingElapsedSeconds)
            : .stopped

        let enteredNewTake = (!previousRecording.isConfirmedRecording && nextRecording.isConfirmedRecording)
            || (nextRecording.isConfirmedRecording && status.activeTakeID != nil && status.activeTakeID != previousTakeID)
        if enteredNewTake {
            recordingEpoch &+= 1
        }
        if !previousRecording.isConfirmedStopped && nextRecording.isConfirmedStopped {
            confirmedStopCount &+= 1
        }
        let nextTakeID = status.isRecording ? status.activeTakeID : nil
        if activeTakeID != nextTakeID {
            activeTakeID = nextTakeID
        }

        let estimatedMinutes = batteryDrainEstimator.recordSample(
            percent: status.batteryPercent,
            isCharging: status.isCharging,
            at: currentNow
        )

        let previousRecordingForCallback = previousRecording
        setTelemetry(
            CameraTelemetry(
                recording: nextRecording,
                batteryPercent: status.batteryPercent,
                isCharging: status.isCharging,
                batteryMilliVolts: nil,
                batteryEstimatedMinutesRemaining: estimatedMinutes,
                storageFreeMB: status.storageFreeMB,
                storageTotalMB: status.storageTotalMB,
                recordRemainingSeconds: status.recordRemainingSeconds,
                firmware: status.osVersion,
                frameRate: status.frameRate
            )
        )
        if nextRecording != previousRecordingForCallback {
            onRecordingStateChanged?(nextRecording)
        }
        if timecode != status.timecode {
            timecode = status.timecode
        }
        if let audioAvail = status.isAudioAvailable {
            if isAudioAvailable != audioAvail {
                isAudioAvailable = audioAvail
            }
            if !audioAvail && audioLevels != nil {
                audioLevels = nil
            }
        }
        if let alert = status.recordingAlert, !alert.isEmpty {
            if recordingAlert != alert {
                recordingAlert = alert
                lastError = alert
                log("node recording alert: \(alert)", severity: .critical)
            }
        } else if status.recordingAlert == nil {
            if let previousAlert = recordingAlert {
                recordingAlert = nil
                if lastError == previousAlert {
                    lastError = nil
                }
            }
        }
        if isAudioAvailable, status.audioLeftDBFS != nil || status.audioRightDBFS != nil {
            let nextAudio = AudioChannelLevel(
                leftDBFS: status.audioLeftDBFS,
                rightDBFS: status.audioRightDBFS
            )
            if audioLevels != nextAudio {
                audioLevels = nextAudio
            }
        }
        if activeLens != status.activeLens {
            activeLens = status.activeLens
        }
        if pendingShotPresetID == nil,
           let expectedLens = activeShotPresetLens,
           status.activeLens != expectedLens
        {
            if activeShotPresetID != nil { activeShotPresetID = nil }
            activeShotPresetLens = nil
        }
        if availableLenses != status.availableLenses {
            availableLenses = status.availableLenses
        }
        if thermalState != status.thermalState {
            thermalState = status.thermalState
        }
        if resolution != status.resolution {
            resolution = status.resolution
        }
        if movieFragmentIntervalSeconds != status.movieFragmentIntervalSeconds {
            movieFragmentIntervalSeconds = status.movieFragmentIntervalSeconds
        }
        if let platform = status.platform, nodePlatform != platform {
            nodePlatform = platform
        }
        if let containerFormat = status.containerFormat, self.containerFormat != containerFormat {
            self.containerFormat = containerFormat
        }
        if let videoCodec = status.videoCodec, self.videoCodec != videoCodec {
            self.videoCodec = videoCodec
        }
        if remoteMetadataExtensionVersion != status.metadataExtensionVersion {
            remoteMetadataExtensionVersion = status.metadataExtensionVersion
        }
        if reportedOptics != status.optics {
            reportedOptics = status.optics
        }
        if reportedAudioRoute != status.audioRoute {
            reportedAudioRoute = status.audioRoute
        }
        if pendingStampCount != status.pendingStampCount {
            pendingStampCount = status.pendingStampCount
        }
        if clockSyncEstimate == nil,
           let offsetMs = status.clockOffsetMs,
           offsetMs.isFinite
        {
            let rawUncertainty = status.clockUncertaintyMs ?? 0.0
            let uncertaintyMs = rawUncertainty.isFinite ? min(max(0.0, rawUncertainty), 60_000.0) : 0.0
            clockSyncEstimate = PhoneClockSyncEstimate(
                offsetMs: offsetMs,
                roundTripMs: Int64((uncertaintyMs * 2.0).rounded()),
                uncertaintyMs: uncertaintyMs,
                sampleCount: 1
            )
        }

        // Clear stale preview frames whenever the phone reports preview streaming has stopped
        // (e.g., thermal pause or capture interruption on the phone) so a frozen image never looks live.
        if isLivePreviewRequested && !status.isPreviewStreaming {
            clearPreviewFrameBuffers()
            lastPreviewFrameAt = nil
            if status.thermalState >= .critical || !previewPolicy.decodeEnabled {
                if previewState != .pausedForThermal { previewState = .pausedForThermal }
                lastSentPreviewCommand = nil
            } else if previewState == .streaming {
                previewState = .waitingForKeyframe
            }
        }

        // Only advance `admissionRevision` on admission-relevant changes (stopped/recording/unknown
        // category or active take ID), NEVER on routine 1 Hz elapsedSeconds ticks.
        let admissionCategoryChanged =
            (previousRecording.isConfirmedRecording != nextRecording.isConfirmedRecording)
            || (previousRecording.isConfirmedStopped != nextRecording.isConfirmedStopped)
            || (previousTakeID != activeTakeID)
        if admissionCategoryChanged {
            admissionRevision &+= 1
        }
    }

    private func handleUnexpectedDisconnect(reason: String, generation myGen: Int) {
        guard generation == myGen, !intentionallyDisconnected else { return }
        if welcomeRejected {
            return
        }
        if let waiter = welcomeWaiter {
            welcomeWaiter = nil
            waiter.resume(returning: nil)
            return
        }
        guard linkStatus.isConnected else { return }
        scheduleReconnect(reason: reason)
    }

    /// Triggers bounded automatic reconnect after an unexpected drop WITHOUT EVER stopping recording.
    public func scheduleReconnect(reason: String) {
        guard !intentionallyDisconnected else { return }
        guard reconnectTask == nil else { return }

        let wasRecording = telemetry.recording.isConfirmedRecording
        lastError = reason
        isInlinePreviewEnabled = false
        teardownConnection(resetRecordingToUnknown: true)
        onLinkDropped?()
        admissionRevision &+= 1
        if wasRecording {
            log(
                "disconnected while recording: scheduleReconnect reason=\(reason) (recording untouched on node)",
                severity: .critical
            )
        } else {
            log("scheduleReconnect reason=\(reason) (recording untouched on node)", severity: .warning)
        }

        let delays = timing.reconnectDelays
        guard !delays.isEmpty else {
            linkStatus = .disconnected
            return
        }
        linkStatus = .reconnecting(attempt: 1, maxAttempts: delays.count)
        var expectedGen = generation
        reconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.generation == expectedGen {
                    self.reconnectTask = nil
                }
            }

            for (idx, delay) in delays.enumerated() {
                guard !Task.isCancelled, !self.intentionallyDisconnected, self.generation == expectedGen else {
                    return
                }
                let attempt = idx + 1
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
                await self.runConnect(
                    explicitHost: nil,
                    explicitPort: nil,
                    generation: expectedGen,
                    isReconnectAttempt: true
                )
                if self.linkStatus.isConnected {
                    return
                }
            }

            guard !self.intentionallyDisconnected, self.generation == expectedGen else { return }
            self.linkStatus = .disconnected
            self.admissionRevision &+= 1
        }
    }

    private func startKeepaliveLoop(generation myGen: Int) {
        keepaliveTask?.cancel()
        guard timing.keepaliveInterval > .zero else { return }
        keepaliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == myGen else { break }
                do {
                    try await self.sleep(self.timing.keepaliveInterval)
                } catch {
                    break
                }
                guard !Task.isCancelled, self.generation == myGen else { break }
                guard let handle = self.handle, !handle.isClosed else { break }

                let currentNow = self.now()
                // Update 1-tick throughput metrics.
                let intervalSeconds = max(
                    0.1,
                    Double(self.timing.keepaliveInterval.components.seconds)
                        + Double(self.timing.keepaliveInterval.components.attoseconds) / 1e18
                )
                let bps = Int(Double(self.receivedBytesSinceTick) / intervalSeconds)
                let pps = Int(Double(self.receivedFramesSinceTick) / intervalSeconds)
                self.receivedBytesSinceTick = 0
                self.receivedFramesSinceTick = 0

                if let lastStatus = self.lastStatusAt,
                   (currentNow - lastStatus) >= self.timing.staleStatusTimeout
                {
                    if self.telemetry.recording != .unknown {
                        self.setRecordingUnknown()
                        self.admissionRevision &+= 1
                    }
                    self.scheduleReconnect(reason: "iPhone node stopped responding")
                    break
                }

                // Expire frozen preview independently of control telemetry so a stalled phone
                // capture session never retains a LIVE badge over an old JPEG frame.
                if self.isLivePreviewRequested,
                   self.previewState == .streaming,
                   let lastPreview = self.lastPreviewFrameAt,
                   (currentNow - lastPreview) >= self.timing.stalePreviewTimeout
                {
                    self.clearPreviewFrameBuffers()
                    self.lastPreviewFrameAt = nil
                    self.previewState = .waitingForKeyframe
                }

                let health: LinkHealth = if let rtt = self.linkMetrics.lastCommandRTTMs, rtt > 500 {
                    .fair
                } else {
                    .good
                }
                let nextMetrics = CameraLinkMetrics(
                    health: health,
                    datagramsPerSecond: pps,
                    bytesPerSecond: bps,
                    lastCommandRTTMs: self.linkMetrics.lastCommandRTTMs,
                    receiveErrors: 0
                )
                if self.linkMetrics != nextMetrics {
                    self.linkMetrics = nextMetrics
                }

                let pingMs = Int64(self.dateNow().timeIntervalSince1970 * 1000)
                self.pendingPingSentAt[pingMs] = currentNow
                if self.pendingPingSentAt.count > 8 {
                    self.pendingPingSentAt.removeAll()
                    self.pendingPingSentAt[pingMs] = currentNow
                }
                if let pingData = try? PhoneCameraFrameCodec.encodeCommand(.ping(timestampMs: pingMs)) {
                    try? await handle.send(pingData)
                }
            }
        }
    }

    private func teardownConnection(resetRecordingToUnknown: Bool) {
        keepaliveTask?.cancel()
        keepaliveTask = nil
        bufferedIdentity = nil
        bufferedWelcomeStatus = nil
        welcomeRejected = false
        if let waiter = identityWaiter {
            identityWaiter = nil
            waiter.continuation.resume(returning: nil)
        }
        if let waiter = welcomeWaiter {
            welcomeWaiter = nil
            waiter.resume(returning: nil)
        }
        let waiters = pendingReplies
        pendingReplies.removeAll()
        for (_, cont) in waiters {
            cont.resume(returning: nil)
        }
        pendingPingSentAt.removeAll()
        clockSyncEstimator.reset()
        clockSyncEstimate = nil
        remoteMetadataExtensionVersion = nil
        reportedOptics = nil
        reportedAudioRoute = nil
        pendingStampCount = nil
        handle?.close()
        handle = nil
        decoder.reset()
        if linkMetrics != .offline { linkMetrics = .offline }
        clearPreviewFrameBuffers()
        lastPreviewFrameAt = nil
        if previewState != .idle { previewState = .idle }
        lastSentPreviewCommand = nil
        shotRecallToken &+= 1
        if activeShotPresetID != nil { activeShotPresetID = nil }
        activeShotPresetLens = nil
        if pendingShotPresetID != nil { pendingShotPresetID = nil }
        if lastShotRecallResult != nil { lastShotRecallResult = nil }
        if resetRecordingToUnknown {
            setRecordingUnknown()
            if activeTakeID != nil { activeTakeID = nil }
        }
    }

    private func syncCommandInFlightFlag() {
        let next = isRecordingCommandInFlight || settingWriteInFlightCount > 0
        if isCommandInFlight != next {
            isCommandInFlight = next
        }
    }

    private func appendLog(command: String, stage: String, startedAt: MonotonicInstant, detail: String? = nil) {
        let elapsed = now() - startedAt
        let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        commandLog.insert(
            CommandTimingEntry(
                timestamp: dateNow(),
                command: command,
                stage: stage,
                elapsedMilliseconds: max(0, ms),
                detail: detail
            ),
            at: 0
        )
        if commandLog.count > 50 {
            commandLog.removeLast(commandLog.count - 50)
        }
        log("\(command) -> \(stage) (\(max(0, ms))ms)\(detail.map { " \($0)" } ?? "")")
    }

    private func log(_ message: String, severity: ActivityLogSeverity? = nil) {
        logStore?.append("phone:\(camera.nickname)", message, severity: severity)
    }
}
