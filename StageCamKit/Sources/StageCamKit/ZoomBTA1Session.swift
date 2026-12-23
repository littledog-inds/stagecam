import Foundation
import Observation
import OpenCineCore
import OpenCineMulticam

/// Public alias matching the Issue #32 driver name (`ZoomBLEDriver`).
public typealias ZoomBLEDriver = ZoomBTA1Session

/// Clean-room MIT Zoom BTA-1 Bluetooth LE session controller (`ZoomBLEDriver`).
///
/// Hard safety guarantees:
/// - **Provisional opcode guard:** Refuses to transmit any BLE command bytes until a
///   `.wireConfirmed` profile with distinct Start/Stop opcodes is supplied.
/// - **Never stop on disconnect:** Closing, cancelling, dropping BLE, or reconnecting NEVER sends
///   Stop Recording.
/// - **Unknown stays unknown:** Recording state starts `.unknown`, resets to `.unknown` on drop or
///   stale telemetry, and never guesses `.stopped` or `.recording` without explicit confirmation.
/// - **Explicit Start / Stop only:** Separate Start and Stop commands; never sends blind toggles.
/// - **Independent 3-second hardware verification gate:** Recorders are excluded from group
///   recording until `runCapabilityTest()` confirms Start → 3 s hold → Stop on real hardware.
@MainActor
@Observable
public final class ZoomBTA1Session: CameraSessionController, GroupRecordableSession, Identifiable {
    nonisolated public let cameraID: UUID
    nonisolated public var id: UUID { cameraID }
    nonisolated public let multicamSessionID: CameraSessionID

    public struct TimingPolicy: Equatable, Sendable {
        public var readbackTimeout: Duration
        public var wireTimeout: Duration
        public var keepaliveInterval: Duration
        public var staleTelemetryTimeout: Duration
        public var reconnectDelays: [Duration]
        public var capabilityTestHold: Duration

        public init(
            readbackTimeout: Duration = .seconds(5),
            wireTimeout: Duration = .seconds(2),
            keepaliveInterval: Duration = .seconds(2),
            staleTelemetryTimeout: Duration = .seconds(12),
            reconnectDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8)],
            capabilityTestHold: Duration = .seconds(3)
        ) {
            self.readbackTimeout = readbackTimeout
            self.wireTimeout = wireTimeout
            self.keepaliveInterval = keepaliveInterval
            self.staleTelemetryTimeout = staleTelemetryTimeout
            self.reconnectDelays = reconnectDelays
            self.capabilityTestHold = capabilityTestHold
        }
    }

    public private(set) var camera: KitCamera
    public private(set) var profile: ZoomBTA1GATTProfile
    public private(set) var linkStatus: CameraLinkStatus = .disconnected
    public private(set) var telemetry: CameraTelemetry = CameraTelemetry()
    /// Isolated from `telemetry` so high-rate audio meter notifications do not redraw controls.
    public private(set) var audioLevels: AudioChannelLevel?
    public private(set) var mediaState: ZoomBTA1MediaState = .unknown
    public private(set) var linkMetrics: CameraLinkMetrics = .offline
    public private(set) var lastRSSI: Int?
    public private(set) var lastError: String?
    public private(set) var commandLog: [CommandTimingEntry] = []
    public private(set) var isCommandInFlight = false
    public private(set) var isTestingCapabilities = false
    /// Monotonic token bumped on each connection lifecycle change; binds Stop All dialogs.
    public private(set) var connectionGeneration: UInt64 = 0
    /// Monotonic token bumped only when transitioning into a new confirmed recording take.
    public private(set) var recordingEpoch: UInt64 = 0
    /// Monotonic token bumped whenever admission-relevant state changes.
    public private(set) var admissionRevision: UInt64 = 0

    @ObservationIgnored private let transport: any ZoomBTA1Transport
    @ObservationIgnored private let codec: any ZoomBTA1FrameCodec
    @ObservationIgnored private let bluetoothGate: BluetoothSerialGate?
    @ObservationIgnored private let onCameraUpdated: @MainActor (KitCamera) -> Void
    @ObservationIgnored private let timing: TimingPolicy
    @ObservationIgnored private let now: @Sendable () -> MonotonicInstant
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let logStore: SessionLogStore?

    @ObservationIgnored private var linkHandle: (any ZoomBTA1LinkHandle)?
    @ObservationIgnored private var activeConnectTask: Task<Void, Never>?
    @ObservationIgnored private var keepaliveTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var intentionallyDisconnected = false
    @ObservationIgnored private var generation: Int = 0
    @ObservationIgnored private var nextSequence: UInt8 = 1
    @ObservationIgnored private var controlEpoch = ControlEpoch(1)
    @ObservationIgnored private var capabilityRevision = CapabilityRevision(1)
    @ObservationIgnored private var snapshotRevision = SnapshotRevision(1)

    @ObservationIgnored private var lastRecordingObservedAt: MonotonicInstant?
    @ObservationIgnored private var lastBatteryObservedAt: MonotonicInstant?
    @ObservationIgnored private var lastStorageObservedAt: MonotonicInstant?
    @ObservationIgnored private var isRecorderTransitioning = false
    @ObservationIgnored private var hasRecorderError = false
    @ObservationIgnored private var batteryDrainEstimator = BatteryDrainEstimator()
    @ObservationIgnored private var receivedPacketsInWindow = 0
    @ObservationIgnored private var receivedBytesInWindow = 0
    @ObservationIgnored private var decodeErrorCount = 0
    @ObservationIgnored private var lastMetricTickAt: MonotonicInstant?
    @ObservationIgnored private var lastCommandRTTMs: Int?
    @ObservationIgnored private var pendingAckByKey: [PendingAckKey: AckRecord] = [:]
    @ObservationIgnored private var awaitingAckKeys: Set<PendingAckKey> = []

    /// Hook invoked whenever recording state transitions (`.unknown` / `.stopped` / `.recording`).
    @ObservationIgnored public var onRecordingStateChanged: (@MainActor (RecordingState) -> Void)?

    private struct PendingAckKey: Hashable {
        let command: ZoomBTA1CommandKind
        let sequence: UInt8
    }

    private struct AckRecord {
        let status: ZoomBTA1AckStatus
        let detail: String?
        let receivedAt: MonotonicInstant
    }

    public init(
        camera: KitCamera,
        transport: any ZoomBTA1Transport,
        profile: ZoomBTA1GATTProfile? = nil,
        codec: any ZoomBTA1FrameCodec = ZoomBTA1StandardCodec(),
        bluetoothGate: BluetoothSerialGate? = nil,
        onCameraUpdated: @escaping @MainActor (KitCamera) -> Void = { _ in },
        timing: TimingPolicy = TimingPolicy(),
        now: @escaping @Sendable () -> MonotonicInstant = MonotonicInstant.now,
        dateNow: @escaping @Sendable () -> Date = Date.init,
        // Use OpenCineCore's named `hostSleep(for:)` instead of a closure-literal default to avoid
        // Swift 6.2 cross-module async context size mismatch (swiftlang/swift#92017).
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:),
        logStore: SessionLogStore? = SessionLogStore.shared
    ) {
        self.cameraID = camera.id
        self.multicamSessionID = CameraSessionID(camera.id)
        self.camera = camera
        let resolvedModel = ZoomRecorderModel.resolve(
            advertisedName: camera.bleAdvertisedName,
            modelName: camera.modelName
        )
        self.profile = profile ?? ZoomBTA1GATTProfile.defaultProfile(for: resolvedModel)
        self.transport = transport
        self.codec = codec
        self.bluetoothGate = bluetoothGate
        self.onCameraUpdated = onCameraUpdated
        self.timing = timing
        self.now = now
        self.dateNow = dateNow
        self.sleep = sleep
        self.logStore = logStore
    }

    /// Resolved Zoom recorder model inferred from BLE/model metadata (display/profile lookup only).
    public var resolvedModel: ZoomRecorderModel {
        ZoomRecorderModel.resolve(
            advertisedName: camera.bleAdvertisedName,
            modelName: camera.modelName
        )
    }

    /// True only when the active GATT profile is `.wireConfirmed` with distinct Start/Stop opcodes.
    public var isProtocolWireConfirmed: Bool {
        profile.isCommandTransmissionPermitted
    }

    /// Unified, brand-neutral hardware capability profile layering catalog defaults, `ZoomBTA1GATTProfile`
    /// wire-confirmation evidence, and live runtime telemetry.
    public var featureProfile: CameraFeatureProfile {
        CameraFeatureProfile.resolve(
            camera: camera,
            driver: .zoomBTA1(profile: profile),
            probe: CameraFeatureRuntimeProbe(
                telemetryFirmware: telemetry.firmware,
                recordingState: telemetry.recording,
                linkStatus: linkStatus
            )
        )
    }

    /// Connects to the Zoom BTA-1 recorder over BLE without disrupting concurrent DJI Wi-Fi links.
    /// If `explicitHost` is a valid UUID string, it overrides `camera.bleIdentifier` for this attempt.
    public func connect(explicitHost: String? = nil) async {
        activeConnectTask?.cancel()
        activeConnectTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        intentionallyDisconnected = false
        lastError = nil
        generation += 1
        connectionGeneration &+= 1
        controlEpoch = controlEpoch.next()
        let myGen = generation

        teardownLink(resetRecordingToUnknown: true)

        guard profile.isCommandTransmissionPermitted else {
            let reason = "Blocked Zoom BTA-1 connect for \(profile.model.displayName): profile is \(profile.evidence.rawValue) (\(profile.evidenceNote))."
            lastError = reason
            linkStatus = .disconnected
            bumpAdmission()
            log(reason)
            return
        }

        let targetPeripheralID: UUID?
        if let explicitHost, let parsed = UUID(uuidString: explicitHost) {
            targetPeripheralID = parsed
        } else {
            targetPeripheralID = camera.bleIdentifier
        }
        guard let peripheralID = targetPeripheralID else {
            lastError = ZoomBTA1TransportError.missingPeripheralIdentifier.localizedDescription
            linkStatus = .disconnected
            bumpAdmission()
            log("connect aborted: missing BLE peripheral identifier")
            return
        }

        linkStatus = .connecting(phase: "Connecting to \(profile.model.displayName) over Bluetooth…")
        bumpAdmission()

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runConnect(peripheralID: peripheralID, generation: myGen)
            if self.generation == myGen {
                self.activeConnectTask = nil
            }
        }
        activeConnectTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Disconnects the local BLE GATT link (or cancels connect/reconnect) WITHOUT ever sending Stop.
    public func disconnect() {
        intentionallyDisconnected = true
        generation += 1
        connectionGeneration &+= 1
        controlEpoch = controlEpoch.next()
        activeConnectTask?.cancel()
        activeConnectTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        teardownLink(resetRecordingToUnknown: true)
        linkStatus = .disconnected
        bumpAdmission()
        log("disconnect (local BLE close only; no stop sent)")
    }

    /// Explicitly starts recording using the wire-confirmed Start opcode (never a blind toggle).
    @discardableResult
    public func startRecording() async -> CameraCommandOutcome {
        await submitRecordingCommand(start: true)
    }

    /// Explicitly stops recording using the wire-confirmed Stop opcode (never a blind toggle).
    @discardableResult
    public func stopRecording() async -> CameraCommandOutcome {
        await submitRecordingCommand(start: false, expectedToken: nil)
    }

    /// Explicitly stops recording bound to an approved `(connectionGeneration, recordingEpoch)`
    /// take token, re-validated immediately before dispatch.
    @discardableResult
    public func stopRecording(expectedToken: TargetTakeToken?) async -> CameraCommandOutcome {
        await submitRecordingCommand(start: false, expectedToken: expectedToken)
    }

    /// Independent 3-second hardware verification gate (Start → hold → Stop).
    /// Must pass on physical hardware before this recorder is eligible for group Start/Stop All.
    @discardableResult
    public func runCapabilityTest() async -> Bool {
        guard profile.isCommandTransmissionPermitted else {
            lastError = "Cannot verify \(profile.model.displayName): protocol profile is \(profile.evidence.rawValue)."
            return false
        }
        guard linkStatus.isConnected else {
            lastError = "Connect the Zoom recorder before running the 3 s test."
            return false
        }
        guard telemetry.recording == .stopped else {
            lastError = "Test 3 s requires the Zoom recorder to be confirmed stopped."
            return false
        }
        guard !isCommandInFlight, !isTestingCapabilities else {
            lastError = "Wait for the current command to finish before testing."
            return false
        }

        let testGeneration = generation
        isTestingCapabilities = true
        bumpAdmission()
        defer {
            isTestingCapabilities = false
            bumpAdmission()
        }

        let startOutcome = await startRecording()
        let startConfirmed = startOutcome == .confirmed && telemetry.recording.isConfirmedRecording
        let testStartEpoch = recordingEpoch

        var heldRecordingThroughout = startConfirmed
        if startConfirmed {
            do {
                try await sleep(timing.capabilityTestHold)
            } catch {
                lastError = "3 s test cancelled; check Zoom recorder body."
                return false
            }
            // Hard safety rule: if BLE link changed or dropped during hold, never send Stop on a new link.
            guard generation == testGeneration, linkStatus.isConnected else {
                lastError = "Bluetooth link changed during 3 s test; check Zoom recorder body."
                return false
            }
            // Verify the recorder stayed continuously rolling in the same take across the 3 s hold;
            // never let an early self-stop hit Stop's idempotency fast-path and falsely verify Stop.
            if !telemetry.recording.isConfirmedRecording || recordingEpoch != testStartEpoch {
                heldRecordingThroughout = false
            }
        }

        let stopOutcome: CameraCommandOutcome
        if heldRecordingThroughout {
            stopOutcome = await stopRecording(
                expectedToken: TargetTakeToken(
                    connectionGeneration: connectionGeneration,
                    recordingEpoch: testStartEpoch
                )
            )
        } else if startConfirmed {
            stopOutcome = .refused("Recorder stopped or changed take before 3 s hold completed.")
            lastError = "Zoom recorder stopped before the 3 s hold completed; Stop command could not be verified."
        } else {
            stopOutcome = .notSent("start not confirmed")
        }
        let stopConfirmed = heldRecordingThroughout && stopOutcome == .confirmed && telemetry.recording.isConfirmedStopped

        camera.capabilities[.discover] = .confirmed
        camera.capabilities[.pair] = .confirmed
        if startConfirmed && stopConfirmed {
            camera.capabilities[.startStopRecording] = .confirmed
            camera.capabilities[.recordingState] = .confirmed
        } else if Self.isUncertainOutcome(startOutcome) || (startConfirmed && Self.isUncertainOutcome(stopOutcome)) {
            camera.capabilities[.startStopRecording] = .unknown
            camera.capabilities[.recordingState] = telemetry.recording == .unknown ? .unknown : .confirmed
            lastError = "3 s test inconclusive (timeout or BLE drop); check Zoom recorder body."
        } else {
            camera.capabilities[.startStopRecording] = .notWorking
            camera.capabilities[.recordingState] = telemetry.recording == .unknown ? .notWorking : .confirmed
        }

        camera.capabilities[.battery] = telemetry.batteryPercent != nil ? .confirmed : .unknown
        camera.capabilities[.storage] = (telemetry.storageFreeMB != nil || telemetry.recordRemainingSeconds != nil)
            ? .confirmed
            : .unknown

        // Preserve previously verified firmware baseline on failed retest so drift is never masked.
        if startConfirmed && stopConfirmed {
            if let fw = telemetry.firmware, !fw.isEmpty {
                camera.firmwareWhenTested = fw
            }
            camera.lastTestedAt = dateNow()
        }
        capabilityRevision = capabilityRevision.next()
        bumpAdmission()
        onCameraUpdated(camera)
        return camera.isHardwareVerified
    }

    /// Produces a real `OpenCineCore.CameraSnapshot` so `OpenCineMulticam.RecordPlan.make` evaluates
    /// this Zoom BTA-1 recorder alongside DJI cameras using identical admission & unknown-state rules.
    public func multicamSnapshot(at now: MonotonicInstant) -> CameraSnapshot {
        let connection: ConnectionState
        switch linkStatus {
        case .disconnected:
            connection = .disconnected(intentionallyDisconnected ? .requested : .linkLost)
        case .connecting:
            connection = .connecting(ConnectionAttemptID(), .negotiating)
        case .connected:
            connection = .ready
        case .reconnecting:
            connection = .recovering(ConnectionAttemptID())
        }

        let authority: ControlAuthority = (connection == .ready && profile.isCommandTransmissionPermitted)
            ? .owner
            : .unavailable(.link)

        var snapshot = CameraSnapshot(
            session: multicamSessionID,
            epoch: controlEpoch,
            device: .durable(camera.id.uuidString, integration: IntegrationID("com.littledoginds.stagecam.zoom.bta1")),
            connection: connection,
            authority: authority
        )
        snapshot.revision = snapshotRevision

        let recordingAvailability: Availability
        if !profile.isCommandTransmissionPermitted {
            recordingAvailability = .unavailable(.notReady)
        } else if connection != .ready {
            recordingAvailability = .unavailable(.link)
        } else if hasRecorderError {
            // Exclude errored recorders from both Start All and Stop All so an error state never
            // enters Stop All targets and rejects Stop for rolling sibling cameras.
            recordingAvailability = .unavailable(.notReady)
        } else if !telemetry.recording.isConfirmedRecording,
                  (mediaState == .absent || mediaState == .full || mediaState == .writeProtected || mediaState == .error)
        {
            // Gate unhealthy SD media only when NOT actively recording; a rolling recorder whose
            // card fills or errors mid-take MUST remain eligible for Stop All.
            recordingAvailability = .unavailable(.notReady)
        } else {
            recordingAvailability = .available
        }

        let recordingDescriptor = SettingDescriptor(
            .recording,
            access: .readWrite,
            domain: nil,
            availability: recordingAvailability,
            semantics: SettingSemantics(
                implementation: .native,
                confirmation: .readback,
                qualification: camera.isHardwareVerified ? .qualified : .unqualified
            )
        )
        snapshot.capabilities = CapabilitySnapshot(
            revision: capabilityRevision,
            descriptors: [recordingDescriptor],
            unsupported: [.iso, .shutter, .aperture, .zoom, .focusPoint],
            timecode: .unknown,
            audioLevels: audioLevels != nil ? .supported : .unknown
        )

        if hasRecorderError {
            snapshot.recording = ObservedValue(.error, origin: .cameraReported, at: lastRecordingObservedAt)
        } else if isRecorderTransitioning {
            snapshot.recording = ObservedValue(.transitioning, origin: .cameraReported, at: lastRecordingObservedAt)
        } else {
            switch telemetry.recording {
            case .unknown:
                snapshot.recording = .unknown
            case .stopped:
                snapshot.recording = ObservedValue(.idle, origin: .cameraReported, at: lastRecordingObservedAt)
            case .recording:
                snapshot.recording = ObservedValue(.recording, origin: .cameraReported, at: lastRecordingObservedAt)
            }
        }

        if let pct = telemetry.batteryPercent {
            snapshot.power.battery = ObservedValue(
                Double(min(max(pct, 0), 100)) / 100.0,
                origin: .cameraReported,
                at: lastBatteryObservedAt
            )
        }
        if let charging = telemetry.isCharging {
            snapshot.power.charging = ObservedValue(charging, origin: .cameraReported, at: lastBatteryObservedAt)
        }

        if mediaState != .unknown || telemetry.storageFreeMB != nil || telemetry.recordRemainingSeconds != nil {
            let mappedMedia: ObservedValue<MediaState>
            switch mediaState {
            case .ready: mappedMedia = ObservedValue(.ready, origin: .cameraReported, at: lastStorageObservedAt)
            case .absent: mappedMedia = ObservedValue(.absent, origin: .cameraReported, at: lastStorageObservedAt)
            case .full: mappedMedia = ObservedValue(.full, origin: .cameraReported, at: lastStorageObservedAt)
            case .writeProtected, .error:
                mappedMedia = ObservedValue(.error, origin: .cameraReported, at: lastStorageObservedAt)
            case .unknown: mappedMedia = .unknown
            }
            let freeBytes: ObservedValue<UInt64> = telemetry.storageFreeMB.map {
                ObservedValue(UInt64(max(0, $0)) * 1_048_576, origin: .cameraReported, at: lastStorageObservedAt)
            } ?? .unknown
            let totalBytes: ObservedValue<UInt64> = telemetry.storageTotalMB.map {
                ObservedValue(UInt64(max(0, $0)) * 1_048_576, origin: .cameraReported, at: lastStorageObservedAt)
            } ?? .unknown
            let remainDur: ObservedValue<Duration> = telemetry.recordRemainingSeconds.map {
                ObservedValue(.seconds(max(0, $0)), origin: .cameraReported, at: lastStorageObservedAt)
            } ?? .unknown
            let volume = StorageVolume(
                id: "sd",
                media: mappedMedia,
                freeBytes: freeBytes,
                totalBytes: totalBytes,
                remainingRecordingTime: remainDur
            )
            snapshot.storage = ObservedValue([volume], origin: .cameraReported, at: lastStorageObservedAt)
        }

        _ = now
        return snapshot
    }

    // MARK: - Private connect & lifecycle

    private func runConnect(peripheralID: UUID, generation myGen: Int) async {
        do {
            let handle = try await openBLELink(peripheralID: peripheralID, generation: myGen)

            guard !Task.isCancelled, generation == myGen, !intentionallyDisconnected else {
                handle.close()
                return
            }

            adoptLink(handle, peripheralID: peripheralID, generation: myGen)
        } catch is CancellationError {
            if generation == myGen {
                teardownLink(resetRecordingToUnknown: true)
                linkStatus = .disconnected
                bumpAdmission()
            }
        } catch {
            guard generation == myGen else { return }
            teardownLink(resetRecordingToUnknown: true)
            lastError = error.localizedDescription
            linkStatus = .disconnected
            bumpAdmission()
            log("connect failed: \(error.localizedDescription)")
        }
    }

    private func adoptLink(_ handle: any ZoomBTA1LinkHandle, peripheralID: UUID, generation myGen: Int) {
        linkHandle = handle
        connectionGeneration &+= 1
        controlEpoch = controlEpoch.next()
        let currentNow = now()
        lastMetricTickAt = currentNow
        receivedPacketsInWindow = 0
        receivedBytesInWindow = 0
        decodeErrorCount = 0
        batteryDrainEstimator.reset()
        lastError = nil
        linkStatus = .connected(host: "BLE:\(peripheralID.uuidString.prefix(8))")
        linkMetrics = CameraLinkMetrics(
            health: .good,
            datagramsPerSecond: 0,
            bytesPerSecond: 0,
            lastCommandRTTMs: lastCommandRTTMs,
            receiveErrors: 0
        )
        // Recording remains `.unknown` until the recorder pushes fresh telemetry.
        bumpAdmission()
        onRecordingStateChanged?(telemetry.recording)
        log("BLE connected peripheral=\(peripheralID.uuidString) model=\(profile.model.displayName)")

        if camera.bleIdentifier != peripheralID {
            camera.bleIdentifier = peripheralID
            onCameraUpdated(camera)
        }

        // Send optional non-mutating handshake & status poll if configured on the wire-confirmed profile.
        Task { @MainActor [weak self] in
            guard let self, self.generation == myGen else { return }
            if self.profile.transportOpcodes?.handshake != nil {
                _ = await self.writeGuardedCommand(.handshake, expectedGeneration: myGen)
            }
            if self.profile.transportOpcodes?.statusPoll != nil {
                _ = await self.writeGuardedCommand(.statusPoll, expectedGeneration: myGen)
            }
        }

        startKeepaliveLoop(generation: myGen)
    }

    private func teardownLink(resetRecordingToUnknown: Bool) {
        keepaliveTask?.cancel()
        keepaliveTask = nil
        if let handle = linkHandle {
            linkHandle = nil
            // Hard safety rule: close() NEVER sends Stop Recording.
            handle.close()
        }
        awaitingAckKeys.removeAll()
        pendingAckByKey.removeAll()
        lastRecordingObservedAt = nil
        lastBatteryObservedAt = nil
        lastStorageObservedAt = nil
        isRecorderTransitioning = false
        hasRecorderError = false
        batteryDrainEstimator.reset()
        linkMetrics = .offline
        lastRSSI = nil
        audioLevels = nil
        mediaState = .unknown

        var cleared = CameraTelemetry()
        if !resetRecordingToUnknown {
            cleared.recording = telemetry.recording
        }
        let priorRecording = telemetry.recording
        telemetry = cleared
        if priorRecording != telemetry.recording {
            onRecordingStateChanged?(telemetry.recording)
        }
    }

    private func scheduleReconnect(reason: String) {
        guard !intentionallyDisconnected else { return }
        guard reconnectTask == nil else { return }
        guard let peripheralID = camera.bleIdentifier else {
            teardownLink(resetRecordingToUnknown: true)
            linkStatus = .disconnected
            bumpAdmission()
            return
        }

        lastError = reason
        // Immediately retire the dropped generation so no late callbacks from the old link apply
        // during backoff or when reconnectDelays is empty.
        generation += 1
        // Hard safety rule: disconnect/drop NEVER stops recording; reset displayed state to `.unknown`.
        teardownLink(resetRecordingToUnknown: true)
        connectionGeneration &+= 1
        controlEpoch = controlEpoch.next()

        let delays = timing.reconnectDelays
        if delays.isEmpty {
            linkStatus = .disconnected
            bumpAdmission()
            log("BLE link dropped (\(reason)); no reconnect retries configured -> disconnected (no stop sent)")
            return
        }

        linkStatus = .reconnecting(attempt: 1, maxAttempts: delays.count)
        bumpAdmission()
        log("BLE link dropped (\(reason)); scheduling reconnect (no stop sent)")

        var expectedGen = generation
        reconnectTask = Task { @MainActor [weak self] in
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
                self.linkStatus = .reconnecting(attempt: index + 1, maxAttempts: delays.count)
                self.bumpAdmission()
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
                    let handle = try await self.openBLELink(peripheralID: peripheralID, generation: expectedGen)
                    guard !Task.isCancelled, !self.intentionallyDisconnected, self.generation == expectedGen else {
                        handle.close()
                        return
                    }
                    self.adoptLink(handle, peripheralID: peripheralID, generation: expectedGen)
                    return
                } catch is CancellationError {
                    return
                } catch {
                    self.lastError = error.localizedDescription
                    self.log("BLE reconnect attempt \(index + 1)/\(delays.count) failed: \(error.localizedDescription)")
                }
            }

            guard !self.intentionallyDisconnected, self.generation == expectedGen else { return }
            self.linkStatus = .disconnected
            self.bumpAdmission()
            self.log("BLE reconnect exhausted -> disconnected")
        }
    }

    private func openBLELink(peripheralID: UUID, generation myGen: Int) async throws -> any ZoomBTA1LinkHandle {
        if let bluetoothGate {
            return try await bluetoothGate.withExclusiveAccess(
                onWaiting: { [weak self] in
                    guard let self, self.generation == myGen else { return }
                    if case .connecting = self.linkStatus {
                        self.linkStatus = .connecting(phase: "Waiting for Bluetooth slot…")
                    }
                },
                operation: {
                    guard !Task.isCancelled, self.generation == myGen, !self.intentionallyDisconnected else {
                        throw CancellationError()
                    }
                    return try await self.transport.connect(
                        peripheralID: peripheralID,
                        profile: self.profile,
                        onEvent: { [weak self] event in
                            self?.handleLinkEvent(event, generation: myGen)
                        }
                    )
                }
            )
        }
        return try await transport.connect(
            peripheralID: peripheralID,
            profile: profile,
            onEvent: { [weak self] event in
                self?.handleLinkEvent(event, generation: myGen)
            }
        )
    }

    private func startKeepaliveLoop(generation myGen: Int) {
        keepaliveTask?.cancel()
        guard timing.keepaliveInterval > .zero else { return }
        keepaliveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.generation == myGen, let handle = self.linkHandle, !handle.isClosed {
                do {
                    try await self.sleep(self.timing.keepaliveInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.generation == myGen, let liveHandle = self.linkHandle, !liveHandle.isClosed else {
                    return
                }
                self.sampleMetricsAndStaleness(generation: myGen)
                if self.profile.transportOpcodes?.keepalive != nil, !self.isCommandInFlight {
                    _ = await self.writeGuardedCommand(.keepalive, expectedGeneration: myGen)
                }
            }
        }
    }

    private func sampleMetricsAndStaleness(generation myGen: Int) {
        guard generation == myGen else { return }
        let currentNow = now()
        let elapsedSeconds: Double
        if let last = lastMetricTickAt {
            let diff = currentNow - last
            elapsedSeconds = max(0.25, Double(diff.components.seconds) + Double(diff.components.attoseconds) / 1e18)
        } else {
            elapsedSeconds = 1.0
        }
        lastMetricTickAt = currentNow
        let pps = Int((Double(receivedPacketsInWindow) / elapsedSeconds).rounded())
        let bps = Int((Double(receivedBytesInWindow) / elapsedSeconds).rounded())
        receivedPacketsInWindow = 0
        receivedBytesInWindow = 0

        // Expire stale recording/transitioning/error telemetry to `.unknown` (never `.stopped`, never sends Stop!).
        var health: LinkHealth = .good
        if let lastRec = lastRecordingObservedAt,
           timing.staleTelemetryTimeout > .zero,
           (currentNow - lastRec) > timing.staleTelemetryTimeout
        {
            health = .degraded
            if telemetry.recording != .unknown || isRecorderTransitioning || hasRecorderError {
                let priorRecording = telemetry.recording
                var updated = telemetry
                updated.recording = .unknown
                telemetry = updated
                isRecorderTransitioning = false
                hasRecorderError = false
                bumpAdmission()
                if priorRecording != .unknown {
                    onRecordingStateChanged?(.unknown)
                }
                log("recording telemetry stale (> \(timing.staleTelemetryTimeout)) -> .unknown")
            }
        } else if let rssi = lastRSSI {
            if rssi < -85 {
                health = .degraded
            } else if rssi < -72 {
                health = .fair
            }
        }

        // Expire stale battery drain ETA after 180 s without fresh battery telemetry.
        if let lastBat = lastBatteryObservedAt,
           (currentNow - lastBat) > .seconds(180),
           telemetry.batteryEstimatedMinutesRemaining != nil
        {
            var updated = telemetry
            updated.batteryEstimatedMinutesRemaining = nil
            telemetry = updated
        }

        linkMetrics = CameraLinkMetrics(
            health: health,
            datagramsPerSecond: pps,
            bytesPerSecond: bps,
            lastCommandRTTMs: lastCommandRTTMs,
            receiveErrors: decodeErrorCount
        )
    }

    // MARK: - Private recording command execution

    private func submitRecordingCommand(
        start: Bool,
        expectedToken: TargetTakeToken? = nil
    ) async -> CameraCommandOutcome {
        let commandKind: ZoomBTA1CommandKind = start ? .startRecording : .stopRecording
        let startedAt = now()

        guard profile.isCommandTransmissionPermitted else {
            let reason = "Provisional Zoom BTA-1 profile (\(profile.evidence.rawValue)): capture wire opcodes before sending \(commandKind.label)."
            lastError = reason
            appendLog(command: commandKind.label, stage: "blocked", startedAt: startedAt, detail: reason)
            return .notSent(reason)
        }
        guard linkStatus.isConnected, let handle = linkHandle, !handle.isClosed else {
            let reason = "Zoom recorder is not connected."
            lastError = reason
            appendLog(command: commandKind.label, stage: "notSent", startedAt: startedAt, detail: reason)
            return .notSent(reason)
        }
        guard !isCommandInFlight else {
            let reason = "Another command is already in flight."
            appendLog(command: commandKind.label, stage: "notSent", startedAt: startedAt, detail: reason)
            return .notSent(reason)
        }
        if !start, let expectedToken {
            guard connectionGeneration == expectedToken.connectionGeneration,
                  recordingEpoch == expectedToken.recordingEpoch,
                  telemetry.recording.isConfirmedRecording
            else {
                let reason = "Recording take or connection changed before Stop dispatch."
                appendLog(command: commandKind.label, stage: "notSent", startedAt: startedAt, detail: "stale stop token")
                return .notSent(reason)
            }
        }

        // Hard safety rule: never command when recording state is unknown.
        if telemetry.recording == .unknown {
            let reason = "Recording state unknown — wait for Zoom recorder telemetry or check recorder body."
            lastError = reason
            appendLog(command: commandKind.label, stage: "refused", startedAt: startedAt, detail: reason)
            return .refused(reason)
        }
        // Idempotency: skip wire traffic if already confirmed in target state.
        if start && telemetry.recording.isConfirmedRecording {
            appendLog(command: commandKind.label, stage: "alreadyRecording", startedAt: startedAt)
            return .confirmed
        }
        if !start && telemetry.recording.isConfirmedStopped {
            appendLog(command: commandKind.label, stage: "alreadyStopped", startedAt: startedAt)
            return .confirmed
        }

        let startGen = generation
        isCommandInFlight = true
        defer {
            isCommandInFlight = false
        }

        // Register ACK tracking BEFORE awaiting BLE write so fast/synchronous Command ACK/NACK
        // notifications arriving ahead of the ATT Write Response are never dropped.
        let seq = allocateSequence()
        let ackKey = PendingAckKey(command: commandKind, sequence: seq)
        awaitingAckKeys.insert(ackKey)
        defer {
            awaitingAckKeys.remove(ackKey)
            pendingAckByKey.removeValue(forKey: ackKey)
        }

        let writeResult = await writeGuardedCommand(
            commandKind,
            sequence: seq,
            expectedGeneration: startGen,
            expectedStopToken: start ? nil : expectedToken
        )
        switch writeResult {
        case .sent:
            break
        case .timedOut:
            lastError = "\(camera.nickname) timed out waiting for BLE write confirmation on \(commandKind.label)."
            appendLog(command: commandKind.label, stage: "wireTimedOut", startedAt: startedAt)
            return .timedOut
        case .linkLost:
            appendLog(command: commandKind.label, stage: "outcomeUnknown", startedAt: startedAt, detail: "link dropped during write")
            return .outcomeUnknown
        case .blocked(let reason), .failed(let reason):
            appendLog(command: commandKind.label, stage: "notSent", startedAt: startedAt, detail: reason)
            return .notSent(reason)
        }

        let deadline = now() + timing.readbackTimeout
        var acceptedAck = false

        while !Task.isCancelled {
            guard generation == startGen, linkStatus.isConnected, let active = linkHandle, !active.isClosed else {
                appendLog(command: commandKind.label, stage: "outcomeUnknown", startedAt: startedAt, detail: "BLE link lost mid-command")
                return .outcomeUnknown
            }

            if let ack = pendingAckByKey.removeValue(forKey: ackKey) {
                lastCommandRTTMs = Self.elapsedMilliseconds(from: startedAt, to: ack.receivedAt)
                if ack.status.isAccepted {
                    acceptedAck = true
                    appendLog(command: commandKind.label, stage: "ackAccepted", startedAt: startedAt)
                } else {
                    let msg = ack.detail ?? ack.status.reasonDescription
                    lastError = "\(camera.nickname): \(msg)"
                    appendLog(command: commandKind.label, stage: "refused", startedAt: startedAt, detail: msg)
                    return .refused(msg)
                }
            }

            let targetConfirmed = start
                ? telemetry.recording.isConfirmedRecording
                : telemetry.recording.isConfirmedStopped
            if targetConfirmed {
                lastError = nil
                appendLog(command: commandKind.label, stage: "confirmed", startedAt: startedAt)
                return .confirmed
            }

            if now() >= deadline {
                if acceptedAck {
                    lastError = "\(camera.nickname) accepted \(commandKind.label), awaiting telemetry confirmation."
                    appendLog(command: commandKind.label, stage: "acceptedUnconfirmed", startedAt: startedAt)
                    return .acceptedUnconfirmed
                }
                lastError = "\(camera.nickname) timed out waiting for \(commandKind.label) confirmation."
                appendLog(command: commandKind.label, stage: "timedOut", startedAt: startedAt)
                return .timedOut
            }

            do {
                try await sleep(.milliseconds(10))
            } catch {
                return .outcomeUnknown
            }
        }
        return .outcomeUnknown
    }

    private enum WriteDispatchResult: Sendable {
        case sent(UInt8)
        case blocked(String)
        case failed(String)
        case timedOut
        case linkLost
    }

    private struct StaleStopTokenError: Error {}

    @discardableResult
    private func writeGuardedCommand(
        _ command: ZoomBTA1CommandKind,
        sequence explicitSequence: UInt8? = nil,
        expectedGeneration myGen: Int,
        expectedStopToken: TargetTakeToken? = nil
    ) async -> WriteDispatchResult {
        guard generation == myGen,
              let handle = linkHandle,
              !handle.isClosed,
              let writeUUID = profile.commandWriteCharacteristicUUID
        else { return .linkLost }

        let seq = explicitSequence ?? allocateSequence()
        switch ZoomBTA1CommandGuard.prepareCommand(command, sequence: seq, profile: profile, codec: codec) {
        case .failure(let error):
            let msg = error.localizedDescription
            lastError = msg
            log("command guard blocked \(command.label): \(msg)")
            return .blocked(msg)
        case .success(let data):
            let withResponse = profile.usesWriteWithResponse
            let wireTimeout = timing.wireTimeout
            let sleepFn = sleep
            let writeTask = Task { @MainActor [weak self] in
                guard let self, self.generation == myGen, !handle.isClosed else {
                    throw CancellationError()
                }
                // Re-validate approved stop token immediately before dispatching BLE write so a
                // stop/restart notification processed before this Task starts cannot stop a newer take.
                if let expectedStopToken {
                    guard self.connectionGeneration == expectedStopToken.connectionGeneration,
                          self.recordingEpoch == expectedStopToken.recordingEpoch,
                          self.telemetry.recording.isConfirmedRecording
                    else {
                        throw StaleStopTokenError()
                    }
                }
                try await handle.writeCommand(data, to: writeUUID, withResponse: withResponse)
            }
            let timeoutTask: Task<Void, Never>? = wireTimeout > .zero
                ? Task { @MainActor in
                    try? await sleepFn(wireTimeout)
                    guard !Task.isCancelled else { return }
                    writeTask.cancel()
                }
                : nil

            do {
                try await withTaskCancellationHandler {
                    try await writeTask.value
                } onCancel: {
                    writeTask.cancel()
                    timeoutTask?.cancel()
                }
                timeoutTask?.cancel()
                return .sent(seq)
            } catch is StaleStopTokenError {
                timeoutTask?.cancel()
                return .blocked("Recording take or connection changed before Stop dispatch.")
            } catch is CancellationError {
                timeoutTask?.cancel()
                if Task.isCancelled || generation != myGen || linkHandle?.isClosed != false {
                    return .linkLost
                }
                log("BLE write \(command.label) timed out after \(wireTimeout)")
                return .timedOut
            } catch {
                timeoutTask?.cancel()
                if generation != myGen || linkHandle?.isClosed != false {
                    return .linkLost
                }
                let msg = error.localizedDescription
                lastError = msg
                log("BLE write \(command.label) failed: \(msg)")
                return .failed(msg)
            }
        }
    }

    private func allocateSequence() -> UInt8 {
        let seq = nextSequence
        nextSequence = nextSequence == UInt8.max ? 1 : (nextSequence &+ 1)
        return seq
    }

    // MARK: - Private inbound BLE event handling

    private func handleLinkEvent(_ event: ZoomBTA1LinkEvent, generation myGen: Int) {
        guard generation == myGen else { return }

        switch event {
        case .characteristicNotification(_, let data):
            receivedPacketsInWindow += 1
            receivedBytesInWindow += data.count
            do {
                let decoded = try codec.decodeNotification(data)
                applyTelemetryEvent(decoded)
            } catch {
                decodeErrorCount += 1
                // Never corrupt recording state on malformed/truncated BLE frames.
                log("BLE decode error (ignored): \(error.localizedDescription)")
            }

        case .standardBatteryPercent(let pct):
            let clamped = min(max(pct, 0), 100)
            let currentNow = now()
            lastBatteryObservedAt = currentNow
            var updated = telemetry
            updated.batteryPercent = clamped
            updated.batteryEstimatedMinutesRemaining = batteryDrainEstimator.recordSample(
                percent: clamped,
                isCharging: updated.isCharging,
                at: currentNow
            )
            telemetry = updated

        case .standardFirmwareRevision(let fw):
            if !fw.isEmpty {
                var updated = telemetry
                updated.firmware = fw
                telemetry = updated
            }

        case .rssiUpdated(let rssi):
            lastRSSI = rssi

        case .disconnected(let reason):
            // Hard safety rule: unexpected BLE drop NEVER sends Stop Recording.
            scheduleReconnect(reason: reason ?? "Zoom BTA-1 Bluetooth link lost")
        }
    }

    private func applyTelemetryEvent(_ event: ZoomBTA1TelemetryEvent) {
        let currentNow = now()
        switch event {
        case .commandAck(let command, let sequence, let status, let detail):
            let key = PendingAckKey(command: command, sequence: sequence)
            if awaitingAckKeys.contains(key) {
                pendingAckByKey[key] = AckRecord(status: status, detail: detail, receivedAt: currentNow)
            }

        case .status(let status):
            var updated = telemetry
            var admissionChanged = false
            let priorRecording = telemetry.recording

            if status.hasRecordingError {
                hasRecorderError = true
                isRecorderTransitioning = false
                updated.recording = .unknown
                lastRecordingObservedAt = currentNow
                admissionChanged = true
            } else if status.isTransitioning {
                hasRecorderError = false
                isRecorderTransitioning = true
                updated.recording = .unknown
                lastRecordingObservedAt = currentNow
                admissionChanged = true
            } else if let reportedRecording = status.recording {
                hasRecorderError = false
                isRecorderTransitioning = false
                lastRecordingObservedAt = currentNow
                switch reportedRecording {
                case .unknown:
                    updated.recording = .unknown
                case .stopped:
                    updated.recording = .stopped
                case .recording(let reportedElapsed):
                    if case .recording(let priorElapsed) = priorRecording {
                        // Keep elapsed monotonic within an active take (never falsely bump epoch on jitter).
                        let mergedElapsed: Int?
                        switch (priorElapsed, reportedElapsed) {
                        case let (prev?, curr?): mergedElapsed = max(prev, curr)
                        case let (nil, curr?): mergedElapsed = curr
                        case let (prev?, nil): mergedElapsed = prev
                        case (nil, nil): mergedElapsed = nil
                        }
                        updated.recording = .recording(elapsedSeconds: mergedElapsed)
                    } else {
                        recordingEpoch &+= 1
                        updated.recording = .recording(elapsedSeconds: reportedElapsed)
                    }
                }
                if priorRecording.isConfirmedRecording != updated.recording.isConfirmedRecording
                    || priorRecording.isConfirmedStopped != updated.recording.isConfirmedStopped
                {
                    admissionChanged = true
                }
            }

            if let isCharging = status.isCharging {
                updated.isCharging = isCharging
            }
            if let mv = status.batteryMilliVolts {
                updated.batteryMilliVolts = mv
            }
            if let pct = status.batteryPercent {
                let clamped = min(max(pct, 0), 100)
                updated.batteryPercent = clamped
                lastBatteryObservedAt = currentNow
                updated.batteryEstimatedMinutesRemaining = batteryDrainEstimator.recordSample(
                    percent: clamped,
                    isCharging: (updated.isCharging == true || status.isExternalPower == true) ? true : updated.isCharging,
                    at: currentNow
                )
            }

            if let reportedMedia = status.mediaState {
                if mediaState != reportedMedia {
                    mediaState = reportedMedia
                    capabilityRevision = capabilityRevision.next()
                    admissionChanged = true
                }
                lastStorageObservedAt = currentNow
            }
            if let free = status.storageFreeMB {
                updated.storageFreeMB = free
                lastStorageObservedAt = currentNow
            }
            if let total = status.storageTotalMB {
                updated.storageTotalMB = total
                lastStorageObservedAt = currentNow
            }
            if let remain = status.recordRemainingSeconds {
                updated.recordRemainingSeconds = remain
                lastStorageObservedAt = currentNow
            }
            if let fw = status.firmware, !fw.isEmpty {
                updated.firmware = fw
            }
            if let levels = status.audioLevels {
                audioLevels = levels
            }

            telemetry = updated
            snapshotRevision = snapshotRevision.next()
            if admissionChanged {
                bumpAdmission()
            }
            if priorRecording != updated.recording {
                onRecordingStateChanged?(updated.recording)
            }

        case .unrecognized(let data):
            log("unrecognized BLE notification (\(data.count) bytes) — preserved for capture diagnostics")
        }
    }

    private func bumpAdmission() {
        admissionRevision &+= 1
        snapshotRevision = snapshotRevision.next()
    }

    private static func isUncertainOutcome(_ outcome: CameraCommandOutcome) -> Bool {
        switch outcome {
        case .timedOut, .outcomeUnknown, .acceptedUnconfirmed: true
        case .confirmed, .refused, .notSent: false
        }
    }

    private func appendLog(
        command: String,
        stage: String,
        startedAt: MonotonicInstant,
        detail: String? = nil
    ) {
        let elapsed = Self.elapsedMilliseconds(from: startedAt, to: now())
        commandLog.append(
            CommandTimingEntry(
                timestamp: dateNow(),
                command: command,
                stage: stage,
                elapsedMilliseconds: elapsed,
                detail: detail
            )
        )
        if commandLog.count > 100 {
            commandLog.removeFirst(commandLog.count - 100)
        }
    }

    private static func elapsedMilliseconds(from start: MonotonicInstant, to end: MonotonicInstant) -> Int {
        let diff = end - start
        let ms = Double(diff.components.seconds) * 1000.0 + Double(diff.components.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }

    private func log(_ message: String) {
        logStore?.append("zoom-bta1", "[\(camera.nickname)] \(message)")
    }
}
