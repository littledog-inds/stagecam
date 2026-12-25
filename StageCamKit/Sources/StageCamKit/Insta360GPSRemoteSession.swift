import Foundation
import Observation
import OpenCineCore

/// Platform-neutral Insta360 GO 3S and model-qualified X-series (`X3`, `X4`, `X5`, `X6`) session
/// speaking the `CE80` BLE peripheral protocol behind `CameraSessionController` and
/// `GroupRecordableSession`.
///
/// Hard safety guarantees:
/// - **Model qualification:** Only explicitly qualified `CE80` models (`GO 3S`, `X3`, `X4`, `X5`,
///   `X6`) may connect or transmit `CE82` triggers. Model qualification never replaces per-unit
///   3-second hardware verification.
/// - **Toggle protection:** `CE80` shutter is a toggle trigger, never an idempotent start/stop.
///   `startRecording()` refuses cleanly (`.notSent`) unless `telemetry.recording == .stopped`.
///   `stopRecording()` refuses cleanly (`.notSent`) unless `telemetry.recording.isConfirmedRecording`.
///   Zero toggle packets are ever sent when recording state is `.unknown` or already in target state.
/// - **Disconnect-never-stops:** Local `disconnect()`, unexpected BLE unsubscribe, or telemetry
///   staleness ALWAYS transitions `telemetry.recording = .unknown` and NEVER sends a stop toggle.
/// - **Generation-bound 3 s test:** `runCapabilityTest()` requires confirmed `.stopped` state and
///   checks connection generation after the hold so a mid-test drop never sends a late Stop.
/// - **Opt-in GPS:** GPS payload frames (`0x83`) are strictly off by default (`isGPSInjectionEnabled
///   == false`) and coordinates are never logged.
@MainActor
@Observable
public final class Insta360GPSRemoteSession: GroupRecordableSession, Identifiable {
    nonisolated public let cameraID: UUID
    nonisolated public var id: UUID { cameraID }
    nonisolated public let multicamSessionID: CameraSessionID

    public struct TimingPolicy: Equatable, Sendable {
        public var commandConfirmationTimeout: Duration
        public var telemetryStaleTimeout: Duration
        public var heartbeatInterval: Duration
        public var capabilityTestHold: Duration
        public var postUncertainToggleCooldown: Duration
        public var pollInterval: Duration

        public init(
            commandConfirmationTimeout: Duration = .seconds(5),
            telemetryStaleTimeout: Duration = .seconds(6),
            heartbeatInterval: Duration = .seconds(1),
            capabilityTestHold: Duration = .seconds(3),
            postUncertainToggleCooldown: Duration = .seconds(2),
            pollInterval: Duration = .milliseconds(25)
        ) {
            self.commandConfirmationTimeout = commandConfirmationTimeout
            self.telemetryStaleTimeout = telemetryStaleTimeout
            self.heartbeatInterval = heartbeatInterval
            self.capabilityTestHold = capabilityTestHold
            self.postUncertainToggleCooldown = postUncertainToggleCooldown
            self.pollInterval = pollInterval
        }
    }

    public private(set) var camera: KitCamera
    public private(set) var linkStatus: CameraLinkStatus = .disconnected
    public private(set) var telemetry: CameraTelemetry = CameraTelemetry(recording: .unknown)
    public private(set) var linkMetrics: CameraLinkMetrics = .offline
    public private(set) var cameraMode: Insta360CameraMode = .unknown
    public private(set) var connectedCentralID: UUID?
    public private(set) var discoveredCameraIdentifier: String?
    public private(set) var commandStatusMessage: String?
    public private(set) var lastError: String?
    public private(set) var commandLog: [CommandTimingEntry] = []
    public private(set) var isCommandInFlight = false
    public private(set) var isTestingCapabilities = false
    /// Strictly opt-in (default `false`). Zero GPS packets are built or sent while `false`.
    public var isGPSInjectionEnabled = false
    /// Optional read-only protocol inspector tap (`nil` by default for zero overhead).
    @ObservationIgnored public var wireTap: ProtocolWireTap?

    /// Monotonic token bumped on every connection lifecycle change; binds Stop All and 3 s test.
    public private(set) var connectionGeneration: UInt64 = 0
    /// Monotonic token bumped each time the camera enters a confirmed recording take.
    public private(set) var recordingEpoch: UInt64 = 0
    /// Monotonic token bumped whenever group-admission-relevant state changes.
    public private(set) var admissionRevision: UInt64 = 0

    /// Model-qualified `CE80` profile resolved from `camera.modelName` and `camera.bleAdvertisedName`,
    /// or `nil` when the camera model is unqualified or contradictory.
    public var qualifiedModel: Insta360CE80Model? {
        Insta360CE80Model.identify(modelName: camera.modelName, advertisedName: camera.bleAdvertisedName)
    }

    /// `true` when this camera belongs to a model-qualified `CE80` line (`GO 3S`, `X3`, `X4`, `X5`, `X6`).
    /// Note: model qualification NEVER grants `camera.isHardwareVerified`; each unit must still
    /// pass its own independent 3-second hardware capability test.
    public var isModelQualified: Bool {
        qualifiedModel != nil
    }

    /// Unified, brand-neutral hardware capability profile layering catalog defaults, CE80 BLE
    /// driver profile, and live runtime mode/link state.
    public var featureProfile: CameraFeatureProfile {
        let mode: OpticalShootingMode? = switch cameraMode {
        case .video: .video
        case .photo: .photo
        case .timelapse: .timeLapse
        case .unknown: nil
        }
        return CameraFeatureProfile.resolve(
            camera: camera,
            driver: .insta360GPSRemote(model: qualifiedModel),
            probe: CameraFeatureRuntimeProbe(
                telemetryFirmware: telemetry.firmware,
                captureContext: OpticalCaptureContext(shootingMode: mode),
                recordingState: telemetry.recording,
                linkStatus: linkStatus
            )
        )
    }

    @ObservationIgnored private let transport: any Insta360BLEPeripheralTransport
    @ObservationIgnored private let onCameraUpdated: @MainActor (KitCamera) -> Void
    @ObservationIgnored private let timing: TimingPolicy
    @ObservationIgnored private let now: @Sendable () -> MonotonicInstant
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let logStore: SessionLogStore?

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var isSessionActive = false
    @ObservationIgnored private var buttonSequence = Insta360ButtonSequence()
    @ObservationIgnored private var gpsSequence = Insta360ButtonSequence()
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var lastPacketReceivedAt: MonotonicInstant?
    @ObservationIgnored private var lastStatusUpdateAt: MonotonicInstant?
    @ObservationIgnored private var uncertainToggleCooldownUntil: MonotonicInstant?
    @ObservationIgnored private var pendingToggle: PendingToggle?

    // 1 Hz BLE telemetry throughput sampling.
    @ObservationIgnored private var packetsSinceLastSample = 0
    @ObservationIgnored private var bytesSinceLastSample = 0
    @ObservationIgnored private var lastMetricSampleAt: MonotonicInstant?
    @ObservationIgnored private var lastCommandRTTMs: Int?
    @ObservationIgnored private var rejectedCentralIDs: Set<UUID> = []
    @ObservationIgnored private var pendingSubscribedCentrals: Set<UUID> = []
    @ObservationIgnored private var verifiedIdentifierByCentral: [UUID: String] = [:]

    private struct PendingToggle {
        let targetRecording: Bool
        let generation: Int
        let startedAt: MonotonicInstant
        var confirmed = false
        var confirmedTakeEpoch: UInt64?
    }

    @ObservationIgnored private var lastConfirmedStartTakeEpoch: UInt64?

    public init(
        camera: KitCamera,
        transport: any Insta360BLEPeripheralTransport,
        onCameraUpdated: @escaping @MainActor (KitCamera) -> Void = { _ in },
        timing: TimingPolicy = TimingPolicy(),
        now: @escaping @Sendable () -> MonotonicInstant = MonotonicInstant.now,
        dateNow: @escaping @Sendable () -> Date = Date.init,
        // Named `hostSleep(for:)` avoids Swift 6.2 cross-module closure-literal async default
        // crash on macos-26 CI (swiftlang/swift#92017).
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:),
        logStore: SessionLogStore? = SessionLogStore.shared
    ) {
        self.cameraID = camera.id
        // Fresh per-instance session ID so a recreated session for the same KitCamera can never
        // match a stale PendingGroupStopPlan from an earlier session instance.
        self.multicamSessionID = CameraSessionID()
        self.camera = camera
        self.transport = transport
        self.onCameraUpdated = onCameraUpdated
        self.timing = timing
        self.now = now
        self.dateNow = dateNow
        self.sleep = sleep
        self.logStore = logStore

        self.transport.onEvent = { [weak self] event in
            self?.handleTransportEvent(event)
        }
    }

    /// Updates editable camera metadata without resetting an active BLE link.
    public func applyMetadataUpdate(_ updated: KitCamera) {
        let verifiedChanged = camera.isHardwareVerified != updated.isHardwareVerified
        let oldQualified = qualifiedModel
        camera = updated
        if verifiedChanged || oldQualified != qualifiedModel {
            admissionRevision &+= 1
        }
    }

    /// Starts advertising the `CE80` GPS Remote peripheral service and awaits a camera central.
    /// Does not block waiting indefinitely for the camera to pair; `linkStatus` transitions to
    /// `.connected` once the camera subscribes to `CE82`. Recording state remains `.unknown` until
    /// confirmed by an inbound `CE81` status packet.
    public func connect(explicitHost: String? = nil) async {
        guard let model = qualifiedModel else {
            let reason = "Model '\(camera.modelName)' is not qualified for Insta360 CE80 GPS Remote control."
            if linkStatus != .disconnected {
                disconnect()
            } else {
                admissionRevision &+= 1
            }
            lastError = reason
            commandStatusMessage = reason
            log("connect refused: unqualified modelName=\(camera.modelName)")
            return
        }

        // Tear down any prior advertising/subscription cleanly on repeated connect calls so the
        // peripheral transport re-publishes CE80 and receives a fresh subscription callback.
        if isSessionActive || transport.isAdvertising {
            transport.stopAdvertising()
        }
        monitorTask?.cancel()
        monitorTask = nil
        pendingToggle = nil
        lastConfirmedStartTakeEpoch = nil
        rejectedCentralIDs.removeAll()
        pendingSubscribedCentrals.removeAll()
        verifiedIdentifierByCentral.removeAll()

        isSessionActive = true
        generation += 1
        connectionGeneration &+= 1
        let myGen = generation

        buttonSequence.reset()
        gpsSequence.reset()
        connectedCentralID = nil
        discoveredCameraIdentifier = nil
        lastPacketReceivedAt = nil
        lastStatusUpdateAt = nil
        lastError = nil
        commandStatusMessage = nil
        cameraMode = .unknown
        telemetry = CameraTelemetry(recording: .unknown)
        linkMetrics = .offline
        linkStatus = .connecting(phase: "Advertising Insta360 GPS Remote (CE80) for \(model.displayName)…")
        admissionRevision &+= 1

        log("connect start advertising CE80 model=\(model.rawValue) remoteName=\(Insta360CE80Protocol.advertisedRemoteName)")
        transport.startAdvertising(remoteName: Insta360CE80Protocol.advertisedRemoteName)

        // Start staleness & link-metrics monitor loop if advertising didn't immediately fail.
        if isSessionActive && generation == myGen && linkStatus != .disconnected {
            startMonitorLoop(generation: myGen)
        }
    }

    /// Stops advertising and resets local session state without EVER sending a stop toggle.
    public func disconnect() {
        isSessionActive = false
        generation += 1
        connectionGeneration &+= 1
        monitorTask?.cancel()
        monitorTask = nil
        pendingToggle = nil
        rejectedCentralIDs.removeAll()
        pendingSubscribedCentrals.removeAll()
        verifiedIdentifierByCentral.removeAll()

        connectedCentralID = nil
        discoveredCameraIdentifier = nil
        buttonSequence.reset()
        gpsSequence.reset()
        lastPacketReceivedAt = nil
        lastStatusUpdateAt = nil
        cameraMode = .unknown
        telemetry = CameraTelemetry(recording: .unknown)
        linkMetrics = .offline
        linkStatus = .disconnected
        commandStatusMessage = nil
        admissionRevision &+= 1

        // Hard safety rule: stopAdvertising() never sends a shutter toggle.
        transport.stopAdvertising()
        log("disconnect (local only; no stop sent)")
    }

    /// Sends a `CE82` shutter toggle ONLY when the camera is connected and confirmed `.stopped`.
    /// Refuses cleanly (`.notSent`, zero BLE packets sent) if recording state is `.unknown` or
    /// already `.recording`.
    @discardableResult
    public func startRecording() async -> CameraCommandOutcome {
        await submitShutterToggle(targetRecording: true)
    }

    /// Sends a `CE82` shutter toggle ONLY when the camera is connected and confirmed `.recording`.
    /// Refuses cleanly (`.notSent`, zero BLE packets sent) if recording state is `.unknown` or
    /// already `.stopped`.
    @discardableResult
    public func stopRecording() async -> CameraCommandOutcome {
        await submitShutterToggle(targetRecording: false, expectedToken: nil)
    }

    /// Sends a `CE82` shutter toggle bound to an approved `(connectionGeneration, recordingEpoch)`
    /// take token, re-validated immediately before dispatch.
    @discardableResult
    public func stopRecording(expectedToken: TargetTakeToken?) async -> CameraCommandOutcome {
        await submitShutterToggle(targetRecording: false, expectedToken: expectedToken)
    }

    /// Sends a `CE82` mode-cycle button press ONLY when model-qualified and confirmed `.stopped`.
    @discardableResult
    public func cycleMode() async -> CameraCommandOutcome {
        let startedAt = now()
        guard !Task.isCancelled else {
            return .notSent("Command cancelled before transmission.")
        }
        guard isModelQualified else {
            return .notSent("Model '\(camera.modelName)' is not qualified for Insta360 CE80 control.")
        }
        evaluateStaleness(at: startedAt)
        guard !isCommandInFlight, !isTestingCapabilities else {
            return .notSent("Another command is already in flight.")
        }
        guard linkStatus.isConnected, let centralID = connectedCentralID else {
            return .notSent("Camera is not connected.")
        }
        guard telemetry.recording == .stopped else {
            return .notSent("Mode button requires camera to be confirmed stopped.")
        }

        let packet = Insta360CE80Protocol.modeButtonPacket(sequence: buttonSequence.value)
        guard transport.sendNotification(packet, to: centralID) else {
            appendLog(command: "cycleMode", stage: "notSent", startedAt: startedAt, detail: "BLE transmit busy")
            return .notSent("Bluetooth peripheral transmit queue busy.")
        }
        emitCE80WireTap(characteristic: .ce82, direction: .tx, data: packet)
        buttonSequence.didSend()
        // Invalidate the previous cameraMode and recording state after cycling mode so no
        // shutter command can fire before the camera reports its new mode display.
        cameraMode = .unknown
        telemetry.recording = .unknown
        lastStatusUpdateAt = nil
        commandStatusMessage = "Mode changed — awaiting camera display"
        admissionRevision &+= 1
        appendLog(command: "cycleMode", stage: "sent", startedAt: startedAt, detail: "seq=\(buttonSequence.value)")
        return .acceptedUnconfirmed
    }

    /// Sends a `CE82` short power/screen toggle (`01 00 00`) for display wake/sleep without
    /// altering recording state. Refuses cleanly when unqualified, disconnected, or busy.
    @discardableResult
    public func toggleScreen() async -> CameraCommandOutcome {
        let startedAt = now()
        guard !Task.isCancelled else {
            return .notSent("Command cancelled before transmission.")
        }
        guard let model = qualifiedModel, model.supportsScreenToggle else {
            return .notSent("Model '\(camera.modelName)' is not qualified for Insta360 CE80 screen toggle.")
        }
        guard !isCommandInFlight, !isTestingCapabilities else {
            return .notSent("Another command is already in flight.")
        }
        guard linkStatus.isConnected, let centralID = connectedCentralID else {
            return .notSent("Camera is not connected.")
        }

        let sentSeq = buttonSequence.value
        let packet = Insta360CE80Protocol.screenTogglePacket(sequence: sentSeq)
        guard transport.sendNotification(packet, to: centralID) else {
            appendLog(command: "toggleScreen", stage: "notSent", startedAt: startedAt, detail: "BLE transmit busy")
            return .notSent("Bluetooth peripheral transmit queue busy.")
        }
        emitCE80WireTap(characteristic: .ce82, direction: .tx, data: packet)
        buttonSequence.didSend()
        appendLog(command: "toggleScreen", stage: "sent", startedAt: startedAt, detail: String(format: "seq=0x%02X", sentSeq))
        return .acceptedUnconfirmed
    }

    /// Transmits an optional opt-in `CE82` GPS location frame (`0x83`) when `isGPSInjectionEnabled`
    /// is explicitly `true`, the model is qualified, and a camera is connected. Never logs coordinates.
    @discardableResult
    public func sendGPSFix(_ sample: LocationSample) -> Bool {
        guard isGPSInjectionEnabled else { return false }
        guard let model = qualifiedModel, model.supportsGPSInjection else { return false }
        guard linkStatus.isConnected, let centralID = connectedCentralID else { return false }
        guard let packet = Insta360CE80Protocol.gpsLocationPacket(
            sample: sample,
            sequence: gpsSequence.value
        ) else { return false }

        guard transport.sendNotification(packet, to: centralID) else { return false }
        emitCE80WireTap(characteristic: .ce82, direction: .tx, data: packet)
        gpsSequence.didSend()
        return true
    }

    /// Runs the 3-second hardware capability verification test (start -> hold -> stop).
    ///
    /// Strictly gated on confirmed `.stopped` state and bound to `generation` so any mid-test
    /// disconnect or reconnect aborts without sending a late Stop toggle.
    @discardableResult
    public func runCapabilityTest() async -> Bool {
        evaluateStaleness(at: now())
        guard let model = qualifiedModel else {
            lastError = "Model '\(camera.modelName)' is not qualified for Insta360 CE80 hardware verification."
            return false
        }
        guard linkStatus.isConnected else {
            lastError = "Connect \(camera.nickname) before running the 3 s test."
            return false
        }
        guard telemetry.recording == .stopped else {
            lastError = "Test 3 s requires \(camera.nickname) to be confirmed stopped."
            return false
        }
        guard cameraMode != .photo else {
            lastError = "\(camera.nickname) is in Photo mode — switch to Video mode before testing."
            return false
        }
        guard !isCommandInFlight, !isTestingCapabilities else {
            lastError = "Wait for the current command to finish before testing."
            return false
        }

        let testGeneration = generation
        isTestingCapabilities = true
        admissionRevision &+= 1
        defer {
            isTestingCapabilities = false
            admissionRevision &+= 1
        }

        let startOutcome = await startRecording()
        let startedTakeEpoch = lastConfirmedStartTakeEpoch
        let startConfirmed = startOutcome == .confirmed
            && generation == testGeneration
            && telemetry.recording.isConfirmedRecording
            && startedTakeEpoch != nil
            && startedTakeEpoch == recordingEpoch

        if startConfirmed, let pinnedTakeEpoch = startedTakeEpoch {
            do {
                try await sleep(timing.capabilityTestHold)
            } catch {
                lastError = "3 s test cancelled; check \(camera.nickname) body."
                return false
            }
            evaluateStaleness(at: now())
            // Generation + take-epoch + state guard: never send a late Stop if the link changed
            // OR if the operator manually stopped and started a new take during the 3 s hold.
            guard generation == testGeneration,
                  recordingEpoch == pinnedTakeEpoch,
                  linkStatus.isConnected,
                  telemetry.recording.isConfirmedRecording
            else {
                lastError = "Connection or recording take changed during 3 s test; check \(camera.nickname) body."
                return false
            }
        }

        let stopOutcome: CameraCommandOutcome
        if startConfirmed {
            stopOutcome = await stopRecording()
        } else {
            stopOutcome = .notSent("start not confirmed")
        }
        let stopConfirmed = stopOutcome == .confirmed
            && generation == testGeneration
            && telemetry.recording.isConfirmedStopped

        camera.capabilities[.pair] = .confirmed
        if startConfirmed && stopConfirmed {
            camera.capabilities[.startStopRecording] = .confirmed
            camera.capabilities[.recordingState] = .confirmed
            camera.lastTestedAt = dateNow()
            // Bind hardware verification to the exact physical camera that passed the test so a
            // different Insta360 unit cannot inherit verified capabilities on reconnect.
            if let centralID = connectedCentralID {
                camera.bleIdentifier = centralID
            }
            if let verifiedID = discoveredCameraIdentifier,
               Insta360CE80Protocol.cameraIdentifierString(from: camera.bleAdvertisedName ?? "") == nil
            {
                camera.bleAdvertisedName = "\(model.shortAdvertisedPrefix) \(verifiedID)"
            }
            lastError = nil
        } else if Self.isUncertainOutcome(startOutcome) || (startConfirmed && Self.isUncertainOutcome(stopOutcome)) {
            camera.capabilities[.startStopRecording] = .unknown
            camera.capabilities[.recordingState] = telemetry.recording == .unknown ? .unknown : .confirmed
            lastError = "3 s test inconclusive (timeout or link interruption); check \(camera.nickname) body."
        } else {
            camera.capabilities[.startStopRecording] = .notWorking
            camera.capabilities[.recordingState] = telemetry.recording == .unknown ? .notWorking : .confirmed
            lastError = "3 s test failed; check \(camera.nickname) body."
        }

        if telemetry.batteryPercent != nil {
            camera.capabilities[.battery] = .confirmed
        }
        admissionRevision &+= 1
        onCameraUpdated(camera)
        return camera.isHardwareVerified
    }

    /// Evaluates telemetry staleness against `timing.telemetryStaleTimeout`.
    /// When recording/idle status frames stop arriving, transitions `telemetry.recording` to
    /// `.unknown` and NEVER sends a stop toggle.
    public func evaluateStaleness(at currentNow: MonotonicInstant? = nil) {
        let nowInstant = currentNow ?? now()
        guard linkStatus.isConnected else { return }
        if let lastStatus = lastStatusUpdateAt,
           (nowInstant - lastStatus) >= timing.telemetryStaleTimeout,
           telemetry.recording != .unknown
        {
            var updated = telemetry
            updated.recording = .unknown
            telemetry = updated
            commandStatusMessage = "Recording status stale — check camera"
            admissionRevision &+= 1
            log("CE81 recording telemetry stale -> UNKNOWN (no stop sent)")
        }
    }

    /// Builds an OpenCine `CameraSnapshot` so `GroupRecordCoordinator` can evaluate this Insta360
    /// session via `OpenCineMulticam.RecordPlan.make(.eligibleSubset)` alongside DJI cameras.
    public func multicamSnapshot(at currentNow: MonotonicInstant) -> CameraSnapshot {
        let connection: ConnectionState
        switch linkStatus {
        case .disconnected:
            connection = .disconnected(isSessionActive ? .linkLost : .requested)
        case .connecting:
            connection = .connecting(ConnectionAttemptID(cameraID), .link)
        case .reconnecting:
            connection = .recovering(ConnectionAttemptID(cameraID))
        case .connected:
            connection = .ready
        }

        let authority: ControlAuthority = linkStatus.isConnected ? .owner : .unavailable(.link)
        var snapshot = CameraSnapshot(
            session: multicamSessionID,
            epoch: ControlEpoch(connectionGeneration),
            device: discoveredCameraIdentifier.map {
                CameraDeviceID.durable($0, integration: IntegrationID("com.littledoginds.stagecam.insta360-ce80"))
            },
            connection: connection,
            authority: authority
        )

        var caps = CapabilitySnapshot()
        caps.revision = CapabilityRevision(admissionRevision)
        if !isModelQualified {
            caps.unsupported.insert(.recording)
        } else {
            let recordingAvailability: Availability
            if isCommandInFlight || isTestingCapabilities {
                recordingAvailability = .unavailable(.busy)
            } else if cameraMode == .photo {
                recordingAvailability = .unavailable(.mode)
            } else {
                recordingAvailability = .available
            }
            caps.descriptors[.recording] = SettingDescriptor(
                .recording,
                access: .readWrite,
                domain: nil,
                availability: recordingAvailability,
                semantics: SettingSemantics(
                    implementation: .emulated,
                    confirmation: .readback,
                    qualification: camera.isHardwareVerified ? .qualified : .unqualified
                )
            )
        }
        snapshot.capabilities = caps

        if cameraMode != .unknown {
            let role: CaptureMode.Role = switch cameraMode {
            case .video, .timelapse: .video
            case .photo: .photo
            case .unknown: .other
            }
            snapshot.mode = ObservedValue(
                CaptureMode(
                    role: role,
                    id: "com.littledoginds.stagecam.insta360.\(cameraMode.rawValue)",
                    title: cameraMode.rawValue.capitalized
                ),
                origin: .cameraReported,
                at: lastStatusUpdateAt ?? currentNow
            )
        }

        // Enforce freshness at snapshot evaluation time so stale telemetry never passes group
        // admission even if the periodic monitor tick has not fired yet.
        let isFresh = isRecordingStatusFresh(at: currentNow)
        if !isFresh {
            snapshot.recording = .unknown
        } else {
            switch telemetry.recording {
            case .unknown:
                snapshot.recording = .unknown
            case .stopped:
                snapshot.recording = ObservedValue(.idle, origin: .cameraReported, at: lastStatusUpdateAt ?? currentNow)
            case .recording:
                snapshot.recording = ObservedValue(.recording, origin: .cameraReported, at: lastStatusUpdateAt ?? currentNow)
            }
        }

        if let pct = telemetry.batteryPercent {
            snapshot.power.battery = ObservedValue(
                Double(pct) / 100.0,
                origin: .cameraReported,
                at: lastPacketReceivedAt ?? currentNow
            )
        }

        return snapshot
    }

    // MARK: - Private Shutter Command Pipeline

    private func submitShutterToggle(
        targetRecording: Bool,
        expectedToken: TargetTakeToken? = nil
    ) async -> CameraCommandOutcome {
        let label = targetRecording ? "startRecording" : "stopRecording"
        let startedAt = now()

        guard !Task.isCancelled else {
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "cancelled before transmit")
            return .notSent("Command cancelled before transmission.")
        }

        guard isModelQualified else {
            let reason = "Model '\(camera.modelName)' is not qualified for Insta360 CE80 control."
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: reason)
            commandStatusMessage = reason
            return .notSent(reason)
        }

        // Always enforce freshness right before evaluating shutter admission.
        evaluateStaleness(at: startedAt)

        guard !isCommandInFlight else {
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "command already in flight")
            return .notSent("Another command is already in flight.")
        }
        guard linkStatus.isConnected, let centralID = connectedCentralID else {
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "not connected")
            return .notSent("Camera is not connected.")
        }
        if !targetRecording, let expectedToken {
            guard connectionGeneration == expectedToken.connectionGeneration,
                  recordingEpoch == expectedToken.recordingEpoch,
                  telemetry.recording.isConfirmedRecording
            else {
                let reason = "Recording take or connection changed before Stop dispatch."
                appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "stale stop token")
                commandStatusMessage = "Stop not sent (\(reason))"
                return .notSent(reason)
            }
        }

        // Enforce cooldown after an uncertain toggle so rapid retries never blind-toggle the camera.
        if let cooldownUntil = uncertainToggleCooldownUntil, startedAt < cooldownUntil {
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "post-toggle cooldown active")
            return .notSent("Waiting for previous shutter toggle to settle.")
        }

        // HARD SAFETY RULE: because CE80 shutter is a toggle, refuse unless exact opposite state is confirmed.
        if targetRecording {
            guard cameraMode != .photo else {
                let reason = "Camera is in Photo mode — switch to Video mode before starting recording."
                appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: reason)
                commandStatusMessage = "Start not sent (\(reason))"
                return .notSent(reason)
            }
            guard telemetry.recording == .stopped else {
                let reason = telemetry.recording.isConfirmedRecording
                    ? "Camera is already recording — refusing to send shutter toggle."
                    : "Recording state is unknown — refusing to send shutter toggle."
                appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: reason)
                commandStatusMessage = "Start not sent (\(reason))"
                return .notSent(reason)
            }
        } else {
            guard telemetry.recording.isConfirmedRecording else {
                let reason = telemetry.recording.isConfirmedStopped
                    ? "Camera is already stopped — refusing to send shutter toggle."
                    : "Recording state is unknown — refusing to send shutter toggle."
                appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: reason)
                commandStatusMessage = "Stop not sent (\(reason))"
                return .notSent(reason)
            }
        }

        let startGen = generation
        let sentSeq = buttonSequence.value
        let packet = Insta360CE80Protocol.shutterTogglePacket(sequence: sentSeq)

        // Arm pending state BEFORE sending so synchronous transport callbacks cannot miss confirmation.
        isCommandInFlight = true
        commandStatusMessage = targetRecording ? "Starting…" : "Stopping…"
        pendingToggle = PendingToggle(
            targetRecording: targetRecording,
            generation: startGen,
            startedAt: startedAt
        )
        admissionRevision &+= 1
        defer {
            if pendingToggle?.generation == startGen {
                pendingToggle = nil
            }
            isCommandInFlight = false
            admissionRevision &+= 1
        }

        guard transport.sendNotification(packet, to: centralID) else {
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "BLE transmit busy")
            commandStatusMessage = "\(targetRecording ? "Start" : "Stop") not sent (Bluetooth busy)"
            return .notSent("Bluetooth peripheral transmit queue busy.")
        }
        emitCE80WireTap(characteristic: .ce82, direction: .tx, data: packet)
        // Only advance sequence AFTER CoreBluetooth accepted the notification.
        if generation == startGen {
            buttonSequence.didSend()
        }
        appendLog(command: label, stage: "sent", startedAt: startedAt, detail: String(format: "CE82 shutter seq=0x%02X", sentSeq))

        let deadline = startedAt + timing.commandConfirmationTimeout
        while !Task.isCancelled {
            guard generation == startGen, linkStatus.isConnected else {
                // Disconnected mid-command: telemetry is already `.unknown`, never send a retry.
                uncertainToggleCooldownUntil = now() + timing.postUncertainToggleCooldown
                commandStatusMessage = "UNKNOWN — Check camera body"
                appendLog(command: label, stage: "outcomeUnknown", startedAt: startedAt, detail: "link dropped")
                return .outcomeUnknown
            }
            if let pending = pendingToggle, pending.generation == startGen, pending.confirmed {
                if targetRecording {
                    lastConfirmedStartTakeEpoch = pending.confirmedTakeEpoch
                }
                lastCommandRTTMs = elapsedMilliseconds(since: startedAt)
                commandStatusMessage = nil
                appendLog(command: label, stage: "confirmed", startedAt: startedAt, detail: "recording=\(targetRecording)")
                return .confirmed
            }
            if now() >= deadline {
                // Timed out after transmitting a toggle: we MUST transition to `.unknown` so we
                // never keep a stale green STOPPED or red REC badge and never auto-send a second toggle.
                var updated = telemetry
                updated.recording = .unknown
                telemetry = updated
                uncertainToggleCooldownUntil = now() + timing.postUncertainToggleCooldown
                commandStatusMessage = "UNKNOWN — Check camera body"
                admissionRevision &+= 1
                appendLog(command: label, stage: "timedOut", startedAt: startedAt, detail: "state -> UNKNOWN")
                return .timedOut
            }
            do {
                try await sleep(timing.pollInterval)
            } catch {
                break
            }
        }

        // Cancelled while awaiting confirmation after toggle left the radio -> unknown.
        var updated = telemetry
        updated.recording = .unknown
        telemetry = updated
        uncertainToggleCooldownUntil = now() + timing.postUncertainToggleCooldown
        commandStatusMessage = "UNKNOWN — Check camera body"
        admissionRevision &+= 1
        appendLog(command: label, stage: "outcomeUnknown", startedAt: startedAt, detail: "cancelled")
        return .outcomeUnknown
    }

    // MARK: - Transport Event Handling

    private func handleTransportEvent(_ event: Insta360PeripheralEvent) {
        switch event {
        case .bluetoothStateChanged(let state):
            if state != .poweredOn, isSessionActive {
                if state == .poweredOff || state == .unauthorized || state == .unsupported {
                    lastError = state.userFacingReason
                }
            }

        case .advertisingStarted:
            if isSessionActive && !linkStatus.isConnected {
                lastError = nil
                linkStatus = .connecting(phase: "Waiting for \(camera.nickname) to connect (CE80)…")
                ensureMonitorRunning()
            }

        case .advertisingFailed(let reason):
            if isSessionActive {
                lastError = reason
                if !linkStatus.isConnected {
                    linkStatus = .disconnected
                    admissionRevision &+= 1
                }
            }

        case .centralSubscribed(let centralID):
            guard isSessionActive else { return }
            guard !rejectedCentralIDs.contains(centralID) else { return }
            if let existing = connectedCentralID, existing != centralID {
                log("ignoring second central \(centralID.uuidString.prefix(8)) while bound to \(existing.uuidString.prefix(8))")
                return
            }
            if let expected = expectedCameraIdentifier {
                // Keep control unavailable until CE81 0x07 confirms this central matches the
                // expected camera identifier so a different Insta360 camera cannot hijack control.
                if let verified = verifiedIdentifierByCentral[centralID],
                   verified.caseInsensitiveCompare(expected) == .orderedSame
                {
                    bindSubscribedCentral(centralID, verifiedIdentifier: verified)
                } else {
                    pendingSubscribedCentrals.insert(centralID)
                    linkStatus = .connecting(phase: "Verifying \(camera.nickname) identity (\(expected))…")
                    ensureMonitorRunning()
                    log("central subscribed peer=\(centralID.uuidString.prefix(8)); awaiting CE81 0x07 identifier \(expected)")
                }
                return
            }
            // When no 6-char advertised suffix is saved, still enforce a previously verified
            // `camera.bleIdentifier` so another camera cannot inherit verified capabilities.
            if let pinnedBLEID = camera.bleIdentifier, pinnedBLEID != centralID {
                rejectedCentralIDs.insert(centralID)
                lastError = "Connected Bluetooth peer does not match verified camera \(camera.nickname)."
                log("rejected mismatched BLE central peer=\(centralID.uuidString.prefix(8)) expected=\(pinnedBLEID.uuidString.prefix(8))")
                return
            }
            bindSubscribedCentral(centralID, verifiedIdentifier: verifiedIdentifierByCentral[centralID])

        case .centralUnsubscribed(let centralID):
            pendingSubscribedCentrals.remove(centralID)
            verifiedIdentifierByCentral.removeValue(forKey: centralID)
            guard connectedCentralID == centralID else { return }
            // HARD SAFETY RULE: unexpected disconnect transitions to `.unknown` and NEVER stops!
            generation += 1
            connectionGeneration &+= 1
            connectedCentralID = nil
            discoveredCameraIdentifier = nil
            pendingToggle = nil
            buttonSequence.reset()
            gpsSequence.reset()
            lastPacketReceivedAt = nil
            lastStatusUpdateAt = nil
            cameraMode = .unknown
            telemetry = CameraTelemetry(recording: .unknown)
            linkMetrics = .offline
            if isSessionActive {
                linkStatus = .connecting(phase: "Camera disconnected — advertising CE80 for reconnect…")
                commandStatusMessage = "Disconnected — recording state unknown"
            } else {
                linkStatus = .disconnected
                commandStatusMessage = nil
            }
            admissionRevision &+= 1
            log("central unsubscribed peer=\(centralID.uuidString.prefix(8)) -> UNKNOWN (no stop sent)")

        case .receivedCameraWrite(let centralID, let data):
            guard isSessionActive else { return }
            handleCameraWrite(centralID: centralID, data: data)

        case .readyToUpdateSubscribers:
            break
        }
    }

    private func emitCE80WireTap(
        characteristic: Insta360CE80Characteristic,
        direction: ProtocolWireDirection,
        data: Data
    ) {
        guard let tap = wireTap else { return }
        tap(
            ProtocolWireRawEvent.insta360CE80(
                timestamp: dateNow(),
                cameraID: cameraID,
                cameraName: camera.nickname,
                characteristic: characteristic,
                direction: direction,
                payload: Array(data)
            )
        )
    }

    private func bindSubscribedCentral(_ centralID: UUID, verifiedIdentifier: String?) {
        pendingSubscribedCentrals.remove(centralID)
        generation += 1
        connectionGeneration &+= 1
        connectedCentralID = centralID
        discoveredCameraIdentifier = verifiedIdentifier
        buttonSequence.reset()
        gpsSequence.reset()
        lastPacketReceivedAt = now()
        lastStatusUpdateAt = nil
        lastMetricSampleAt = now()
        packetsSinceLastSample = 0
        bytesSinceLastSample = 0
        lastError = nil
        commandStatusMessage = nil
        cameraMode = .unknown
        // HARD SAFETY RULE: stay `.unknown` on connect until CE81 status confirms state.
        telemetry = CameraTelemetry(recording: .unknown)
        linkMetrics = CameraLinkMetrics(
            health: .good,
            datagramsPerSecond: 0,
            bytesPerSecond: 0,
            lastCommandRTTMs: lastCommandRTTMs,
            receiveErrors: 0
        )
        linkStatus = .connected(host: "BLE:\(centralID.uuidString.prefix(8))")
        admissionRevision &+= 1
        ensureMonitorRunning()
        log("connected CE82 subscriber peer=\(centralID.uuidString.prefix(8)) (recording=UNKNOWN until CE81 telemetry)")
    }

    private func handleCameraWrite(centralID: UUID, data: Data) {
        guard !rejectedCentralIDs.contains(centralID) else { return }
        // Only accept writes from the bound central once subscribed; allow 0x07 identifier
        // handshakes from pending/unverified peers before binding.
        if let bound = connectedCentralID, bound != centralID {
            return
        }
        guard let packet = Insta360CE80Protocol.parseCameraPacket(data) else {
            return
        }

        // Enforce strict peer identity BEFORE tapping so neither mismatched handshakes,
        // unpinned/wrong BLE peripherals, nor pre-binding packets from unrelated BLE cameras
        // are ever attributed to this session.
        switch packet {
        case .cameraIdentifier(let identifier):
            if let pinnedBLEID = camera.bleIdentifier, pinnedBLEID != centralID {
                break
            }
            if let expected = expectedCameraIdentifier,
               identifier.caseInsensitiveCompare(expected) != .orderedSame
            {
                break
            }
            emitCE80WireTap(characteristic: .ce81, direction: .rx, data: data)
        case .statusUpdate, .heartbeat, .unknown:
            if connectedCentralID == centralID {
                emitCE80WireTap(characteristic: .ce81, direction: .rx, data: data)
            }
        }

        let currentNow = now()

        switch packet {
        case .cameraIdentifier(let identifier):
            if let expected = expectedCameraIdentifier, expected.caseInsensitiveCompare(identifier) != .orderedSame {
                rejectedCentralIDs.insert(centralID)
                pendingSubscribedCentrals.remove(centralID)
                verifiedIdentifierByCentral.removeValue(forKey: centralID)
                lastError = "Connected Insta360 ID \(identifier) does not match \(camera.nickname) (\(expected))."
                log("rejected mismatched camera identifier got=\(identifier) expected=\(expected)")
                if connectedCentralID == centralID {
                    generation += 1
                    connectionGeneration &+= 1
                    connectedCentralID = nil
                    discoveredCameraIdentifier = nil
                    pendingToggle = nil
                    telemetry = CameraTelemetry(recording: .unknown)
                    cameraMode = .unknown
                    linkMetrics = .offline
                    linkStatus = .connecting(phase: "Waiting for \(camera.nickname) (\(expected))…")
                    admissionRevision &+= 1
                }
                return
            }
            verifiedIdentifierByCentral[centralID] = identifier
            if connectedCentralID == nil {
                if pendingSubscribedCentrals.contains(centralID) {
                    bindSubscribedCentral(centralID, verifiedIdentifier: identifier)
                }
            } else if connectedCentralID == centralID {
                discoveredCameraIdentifier = identifier
                lastPacketReceivedAt = currentNow
                packetsSinceLastSample += 1
                bytesSinceLastSample += data.count
            }
            log("identified camera serial suffix=\(identifier)")

        case .heartbeat:
            guard connectedCentralID == centralID else { return }
            // Liveness only; never alters recording state or refreshes recording status timestamp.
            lastPacketReceivedAt = currentNow
            packetsSinceLastSample += 1
            bytesSinceLastSample += data.count

        case .unknown:
            guard connectedCentralID == centralID else { return }
            lastPacketReceivedAt = currentNow
            packetsSinceLastSample += 1
            bytesSinceLastSample += data.count

        case .statusUpdate(let update):
            // Ignore status writes from unbound/unverified peers so another camera cannot populate
            // telemetry or trigger recording commands.
            guard connectedCentralID == centralID else { return }
            lastPacketReceivedAt = currentNow
            packetsSinceLastSample += 1
            bytesSinceLastSample += data.count
            applyStatusUpdate(update, at: currentNow)
        }
    }

    private func applyStatusUpdate(_ update: Insta360CameraStatusUpdate, at currentNow: MonotonicInstant) {
        // Expire stale prior telemetry BEFORE applying a new status packet so a silent gap
        // exceeding `telemetryStaleTimeout` always invalidates the previous take/epoch!
        if lastStatusUpdateAt != nil && !isRecordingStatusFresh(at: currentNow) && telemetry.recording != .unknown {
            evaluateStaleness(at: currentNow)
        }

        var nextTelemetry = telemetry
        var changedAdmission = false
        var bumpedRecordingEpoch = false

        if let battery = update.batteryPercent {
            nextTelemetry.batteryPercent = battery
        }
        if update.cameraMode != .unknown, update.cameraMode != cameraMode {
            cameraMode = update.cameraMode
            changedAdmission = true
        }

        // Conflicting/ambiguous recording markers (e.g., `REC 00:00:65 4K|30` or `RECORDING 4K|30`)
        // MUST clear stale `.stopped`/`.recording` evidence to `.unknown` immediately.
        if update.hasAmbiguousRecordingEvidence {
            lastStatusUpdateAt = nil
            if nextTelemetry.recording != .unknown {
                nextTelemetry.recording = .unknown
                changedAdmission = true
            }
            commandStatusMessage = "Ambiguous camera display — check camera body"
        } else if let isRec = update.isRecording {
            // If a recording timer confirms active recording while stale `.photo` mode was cached,
            // clear the incompatible photo mode so confirmed Stop All is not blocked.
            if isRec && cameraMode == .photo {
                cameraMode = .unknown
                changedAdmission = true
            }
            // Only filter trailing packets / accept toggle confirmation while the toggle is still
            // UNCONFIRMED and within its confirmation deadline!
            if var pending = pendingToggle,
               pending.generation == generation,
               !pending.confirmed,
               currentNow < (pending.startedAt + timing.commandConfirmationTimeout)
            {
                if pending.targetRecording == isRec {
                    lastStatusUpdateAt = currentNow
                    let previousKind = Self.recordingKind(of: nextTelemetry.recording)
                    let timerReset = applyConfirmedRecordingState(isRec, elapsed: update.elapsedSeconds, to: &nextTelemetry)
                    if previousKind != Self.recordingKind(of: nextTelemetry.recording) || timerReset {
                        changedAdmission = true
                    }
                    if (!telemetry.recording.isConfirmedRecording && nextTelemetry.recording.isConfirmedRecording) || timerReset {
                        recordingEpoch &+= 1
                        bumpedRecordingEpoch = true
                        changedAdmission = true
                    }
                    pending.confirmed = true
                    pending.confirmedTakeEpoch = isRec ? recordingEpoch : nil
                    pendingToggle = pending
                } else {
                    // Trailing packet in the old state while awaiting toggle confirmation:
                    // update elapsed display if still recording, but keep awaiting confirmation.
                    if isRec, case .recording(let prevSec) = nextTelemetry.recording {
                        let merged = update.elapsedSeconds.map { newSec in
                            prevSec.map { max(newSec, $0) } ?? newSec
                        } ?? prevSec
                        nextTelemetry.recording = .recording(elapsedSeconds: merged)
                    }
                }
            } else {
                lastStatusUpdateAt = currentNow
                let previousKind = Self.recordingKind(of: nextTelemetry.recording)
                let timerReset = applyConfirmedRecordingState(isRec, elapsed: update.elapsedSeconds, to: &nextTelemetry)
                // Only bump admissionRevision on recording state KIND transitions or timer resets,
                // NEVER on routine monotonic elapsed-second ticks (which would invalidate Stop All!).
                if previousKind != Self.recordingKind(of: nextTelemetry.recording) || timerReset {
                    changedAdmission = true
                }
                if timerReset {
                    recordingEpoch &+= 1
                    bumpedRecordingEpoch = true
                }
                if commandStatusMessage?.hasPrefix("Recording status stale") == true
                    || commandStatusMessage?.hasPrefix("UNKNOWN") == true
                    || commandStatusMessage?.hasPrefix("Mode changed") == true
                    || commandStatusMessage?.hasPrefix("Ambiguous") == true
                {
                    commandStatusMessage = nil
                }
            }
        }

        let wasRecording = telemetry.recording.isConfirmedRecording
        if nextTelemetry != telemetry {
            telemetry = nextTelemetry
        }
        if !bumpedRecordingEpoch && !wasRecording && telemetry.recording.isConfirmedRecording {
            recordingEpoch &+= 1
            changedAdmission = true
        }
        if changedAdmission {
            admissionRevision &+= 1
        }
    }

    private enum RecordingKind: Equatable {
        case unknown
        case stopped
        case recording
    }

    private static func recordingKind(of state: RecordingState) -> RecordingKind {
        switch state {
        case .unknown: .unknown
        case .stopped: .stopped
        case .recording: .recording
        }
    }

    private func isRecordingStatusFresh(at currentNow: MonotonicInstant) -> Bool {
        guard let lastStatus = lastStatusUpdateAt else { return false }
        return (currentNow - lastStatus) < timing.telemetryStaleTimeout
    }

    private func ensureMonitorRunning() {
        guard isSessionActive, monitorTask == nil, timing.heartbeatInterval > .zero else { return }
        startMonitorLoop(generation: generation)
    }

    /// Applies confirmed recording state and returns `true` if an active recording timer reset
    /// significantly backwards (more than 1 s drop), indicating a replacement take.
    @discardableResult
    private func applyConfirmedRecordingState(
        _ isRecording: Bool,
        elapsed: Int?,
        to telemetry: inout CameraTelemetry
    ) -> Bool {
        if isRecording {
            if case .recording(let prevSec) = telemetry.recording, let prevSec {
                if let elapsed {
                    // Treat any jump back to 0 s (even 1 -> 0) or any drop > 1 s as a new take!
                    if (elapsed == 0 && prevSec > 0) || (elapsed + 1 < prevSec) {
                        telemetry.recording = .recording(elapsedSeconds: elapsed)
                        return true
                    }
                    telemetry.recording = .recording(elapsedSeconds: max(prevSec, elapsed))
                    return false
                }
                telemetry.recording = .recording(elapsedSeconds: prevSec)
                return false
            } else {
                telemetry.recording = .recording(elapsedSeconds: elapsed)
                return false
            }
        } else {
            telemetry.recording = .stopped
            return false
        }
    }

    private var expectedCameraIdentifier: String? {
        guard let name = camera.bleAdvertisedName, !name.isEmpty else { return nil }
        return Insta360CE80Protocol.cameraIdentifierString(from: name)
    }

    // MARK: - Monitor Loop & Diagnostics

    private func startMonitorLoop(generation myGen: Int) {
        monitorTask?.cancel()
        monitorTask = nil
        guard timing.heartbeatInterval > .zero else { return }
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isSessionActive else { return }
                do {
                    try await self.sleep(self.timing.heartbeatInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.isSessionActive else { return }
                let currentNow = self.now()
                self.evaluateStaleness(at: currentNow)
                self.sampleLinkMetrics(at: currentNow)
            }
        }
    }

    private func sampleLinkMetrics(at currentNow: MonotonicInstant) {
        guard linkStatus.isConnected else {
            if linkMetrics != .offline {
                linkMetrics = .offline
            }
            return
        }
        let elapsedSeconds: Double
        if let prev = lastMetricSampleAt {
            let delta = currentNow - prev
            elapsedSeconds = max(
                0.25,
                Double(delta.components.seconds) + Double(delta.components.attoseconds) / 1e18
            )
        } else {
            elapsedSeconds = 1.0
        }
        lastMetricSampleAt = currentNow
        let pktPerSec = Int((Double(packetsSinceLastSample) / elapsedSeconds).rounded())
        let bytesPerSec = Int((Double(bytesSinceLastSample) / elapsedSeconds).rounded())
        packetsSinceLastSample = 0
        bytesSinceLastSample = 0

        let health: LinkHealth
        if let lastPacket = lastPacketReceivedAt {
            let age = currentNow - lastPacket
            if age >= timing.telemetryStaleTimeout {
                health = .degraded
            } else if age >= .seconds(3) {
                health = .fair
            } else {
                health = .good
            }
        } else {
            health = .fair
        }

        linkMetrics = CameraLinkMetrics(
            health: health,
            datagramsPerSecond: pktPerSec,
            bytesPerSecond: bytesPerSec,
            lastCommandRTTMs: lastCommandRTTMs,
            receiveErrors: 0
        )
    }

    private static func isUncertainOutcome(_ outcome: CameraCommandOutcome) -> Bool {
        switch outcome {
        case .timedOut, .outcomeUnknown, .acceptedUnconfirmed, .notSent: true
        case .confirmed, .refused: false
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

    private func log(_ message: String) {
        logStore?.append("insta360:\(camera.nickname)", message)
    }
}
