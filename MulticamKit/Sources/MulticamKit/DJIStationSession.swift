import Foundation
import Observation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

/// Platform-neutral DJI station session wrapping OpenCine's `DJICameraSessionAdapter` and
/// `DJIControlPort`.
///
/// Hard safety guarantees:
/// - Never sends `recordStop` on link loss, disconnect, reconnect, or close.
/// - Unknown recording state stays `.unknown` (never coerced to `.stopped`).
/// - Explicit `startRecording()` and `stopRecording()` commands (never toggle).
@MainActor
@Observable
public final class DJIStationSession: CameraSessionController {
    public struct TimingPolicy: Equatable, Sendable {
        public var readbackTimeout: Duration
        public var wireTimeout: Duration
        public var retransmitDelay: Duration
        public var keepaliveInterval: Duration
        public var staleLinkTimeout: Duration
        public var reconnectDelays: [Duration]
        public var capabilityTestHold: Duration

        public init(
            readbackTimeout: Duration = .seconds(6),
            wireTimeout: Duration = .seconds(5),
            retransmitDelay: Duration = .milliseconds(300),
            keepaliveInterval: Duration = .seconds(1),
            staleLinkTimeout: Duration = .seconds(10),
            reconnectDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8)],
            capabilityTestHold: Duration = .seconds(3)
        ) {
            self.readbackTimeout = readbackTimeout
            self.wireTimeout = wireTimeout
            self.retransmitDelay = retransmitDelay
            self.keepaliveInterval = keepaliveInterval
            self.staleLinkTimeout = staleLinkTimeout
            self.reconnectDelays = reconnectDelays
            self.capabilityTestHold = capabilityTestHold
        }
    }

    public let cameraID: UUID
    public private(set) var camera: KitCamera
    public private(set) var linkStatus: CameraLinkStatus = .disconnected
    public private(set) var telemetry: CameraTelemetry = CameraTelemetry()
    /// Isolated from `telemetry` so 10-30 Hz audio pushes do not re-render cards without meters.
    public private(set) var audioLevels: AudioChannelLevel?
    public private(set) var lastError: String?
    public private(set) var commandLog: [CommandTimingEntry] = []
    public private(set) var isCommandInFlight = false
    public private(set) var isTestingCapabilities = false

    @ObservationIgnored private let transport: any DJIStationTransport
    @ObservationIgnored private let claimedHosts: @MainActor () -> Set<String>
    @ObservationIgnored private let onCameraUpdated: @MainActor (KitCamera) -> Void
    @ObservationIgnored private let timing: TimingPolicy
    @ObservationIgnored private let now: @Sendable () -> MonotonicInstant
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    @ObservationIgnored private var datalink: (any DJIDatalinkHandle)?
    @ObservationIgnored private var controlPort: PortBridge!
    @ObservationIgnored public private(set) var adapter: DJICameraSessionAdapter!
    @ObservationIgnored private var keepaliveTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var retransmitTask: Task<Void, Never>?
    @ObservationIgnored private var intentionallyDisconnected = false
    @ObservationIgnored private var lastFrameReceivedAt: MonotonicInstant?
    @ObservationIgnored private var activeRecordAttempt: ActiveRecordAttempt?
    @ObservationIgnored private var generation = 0

    private struct ActiveRecordAttempt {
        let id: UUID
        let targetRecording: Bool
        let cmdId: UInt8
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
        claimedHosts: @escaping @MainActor () -> Set<String> = { [] },
        onCameraUpdated: @escaping @MainActor (KitCamera) -> Void = { _ in },
        timing: TimingPolicy = TimingPolicy(),
        now: @escaping @Sendable () -> MonotonicInstant = MonotonicInstant.now,
        dateNow: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.cameraID = camera.id
        self.camera = camera
        self.transport = transport
        self.claimedHosts = claimedHosts
        self.onCameraUpdated = onCameraUpdated
        self.timing = timing
        self.now = now
        self.dateNow = dateNow
        self.sleep = sleep

        let bridge = PortBridge(session: self)
        self.controlPort = bridge
        let sessionAdapter = DJICameraSessionAdapter(session: bridge, now: now)
        sessionAdapter.readbackTimeout = timing.readbackTimeout
        sessionAdapter.wireTimeout = timing.wireTimeout
        self.adapter = sessionAdapter
    }

    /// Resolved DJI `CameraModel` for OpenCine wire framing/decoding.
    public var resolvedModel: CameraModel {
        CameraModel.resolve(
            modelId: camera.modelId,
            name: camera.bleAdvertisedName ?? camera.modelName
        )
    }

    /// Connects to the camera over the `SHOW` station network, trying `explicitHost` / `lastKnownHost`
    /// first (when unclaimed by a sibling), then probing the subnet if DHCP changed its IP.
    public func connect(explicitHost: String? = nil) async {
        reconnectTask?.cancel()
        reconnectTask = nil
        intentionallyDisconnected = false
        lastError = nil
        generation += 1
        let myGen = generation

        teardownDatalink(resetRecordingToUnknown: true)
        linkStatus = .connecting(phase: "Looking for camera on show network")
        controlPort.link = .connecting(.negotiating)
        adapter.linkDidChange()

        do {
            let (host, handle) = try await openVerifiedDatalink(
                preferred: explicitHost ?? camera.lastKnownHost,
                generation: myGen
            )
            guard generation == myGen, !intentionallyDisconnected else {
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
            linkStatus = .disconnected
            controlPort.link = .notLinked
            adapter.linkDidChange()
        }
    }

    /// Disconnects the local datalink without ever sending a stop-recording command.
    /// Cameras keep recording if the iPad disconnects or closes.
    public func disconnect() {
        intentionallyDisconnected = true
        generation += 1
        reconnectTask?.cancel()
        reconnectTask = nil
        teardownDatalink(resetRecordingToUnknown: true)
        linkStatus = .disconnected
        controlPort.link = .notLinked
        adapter.linkDidChange()
    }

    /// Explicitly starts recording via OpenCine's `DJICameraSessionAdapter` (never toggles).
    @discardableResult
    public func startRecording() async -> CameraCommandOutcome {
        await submitRecordingCommand(start: true)
    }

    /// Explicitly stops recording via OpenCine's `DJICameraSessionAdapter` (never toggles).
    @discardableResult
    public func stopRecording() async -> CameraCommandOutcome {
        await submitRecordingCommand(start: false)
    }

    /// Runs a short add-a-camera verification test (start → hold → stop) and updates
    /// evidence-based capabilities on `camera`. Refuses unless the camera is confirmed stopped so
    /// an active recording can never be interrupted.
    @discardableResult
    public func runCapabilityTest() async -> Bool {
        guard linkStatus.isConnected else {
            lastError = "Connect the camera before running the 3 s test."
            return false
        }
        guard telemetry.recording == .stopped else {
            lastError = "Test 3 s requires the camera to be confirmed stopped."
            return false
        }
        guard !isCommandInFlight, !isTestingCapabilities else {
            lastError = "Wait for the current command to finish before testing."
            return false
        }

        isTestingCapabilities = true
        defer { isTestingCapabilities = false }

        let startOutcome = await startRecording()
        let startConfirmed = startOutcome == .confirmed && telemetry.recording.isConfirmedRecording

        if startConfirmed {
            do {
                try await sleep(timing.capabilityTestHold)
            } catch {
                // Cancellation: do not send an unexpected stop behind the user's back.
                lastError = "3 s test cancelled; check camera recording state."
                return false
            }
        }

        let stopOutcome: CameraCommandOutcome
        if startConfirmed {
            stopOutcome = await stopRecording()
        } else {
            stopOutcome = .notSent("start not confirmed")
        }
        let stopConfirmed = stopOutcome == .confirmed && telemetry.recording.isConfirmedStopped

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
        camera.capabilities[.readTimecode] = telemetry.timecode != nil ? .confirmed : .unknown
        camera.firmwareWhenTested = telemetry.firmware ?? camera.firmwareWhenTested
        camera.lastTestedAt = dateNow()
        onCameraUpdated(camera)
        return camera.isHardwareVerified
    }

    /// Triggers bounded automatic reconnection after an unexpected link drop.
    public func scheduleReconnect(reason: String) {
        guard !intentionallyDisconnected else { return }
        guard reconnectTask == nil else { return }

        lastError = reason
        teardownDatalink(resetRecordingToUnknown: true)
        controlPort.link = .recovering
        adapter.linkDidChange()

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
                }
            }

            guard !self.intentionallyDisconnected, self.generation == expectedGen else { return }
            self.linkStatus = .disconnected
            self.controlPort.link = .notLinked
            self.adapter.linkDidChange()
        }
    }

    // MARK: - Private helpers

    private func adoptDatalink(_ handle: any DJIDatalinkHandle, host: String, generation myGen: Int) {
        datalink = handle
        lastFrameReceivedAt = now()
        lastError = nil
        linkStatus = .connected(host: host)
        controlPort.link = .ready
        controlPort.connectedCameraID = camera.id.uuidString
        controlPort.connectedModel = resolvedModel
        adapter.sessionDidChange()
        adapter.linkDidChange()

        if camera.lastKnownHost != host || camera.capabilities[.joinShowNetwork] != .confirmed {
            camera.lastKnownHost = host
            camera.capabilities[.joinShowNetwork] = .confirmed
            onCameraUpdated(camera)
        }

        startKeepaliveLoop(generation: myGen)
    }

    /// Resolves and opens a verified datalink. Tries `preferred` directly first (avoiding an
    /// unnecessary full `/24` sweep and preserving manual IP fallback on large subnets), falling
    /// back to subnet discovery only if `preferred` is absent, claimed, unreachable, or fails open.
    private func openVerifiedDatalink(
        preferred: String?,
        generation myGen: Int
    ) async throws -> (String, any DJIDatalinkHandle) {
        let excluded = claimedHosts()
        var lastOpenError: Error?
        var triedPreferred: String?

        if let preferred, !preferred.isEmpty, !excluded.contains(preferred) {
            if await transport.probeHost(preferred) {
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
                } catch {
                    lastOpenError = error
                }
            }
        }

        var discoveryExcluded = excluded
        if let triedPreferred {
            discoveryExcluded.insert(triedPreferred)
        }
        let discovered = try await transport.discoverCandidateHosts(excluding: discoveryExcluded)
        for host in discovered {
            try Task.checkCancellation()
            guard generation == myGen, !intentionallyDisconnected else {
                throw CancellationError()
            }
            linkStatus = .connecting(phase: "Opening datalink to \(host)")
            do {
                let handle = try await transport.openDatalink(
                    host: host,
                    model: resolvedModel,
                    expectedIdentity: camera.stationIdentity
                ) { [weak self] frame in
                    self?.handleInboundFrame(frame, generation: myGen)
                }
                return (host, handle)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastOpenError = error
            }
        }

        throw lastOpenError ?? DJIStationError.cameraNotFoundOnNetwork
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
                if handle.isClosed || !handle.isFlowHealthy {
                    self.scheduleReconnect(reason: "Datalink unhealthy")
                    return
                }
                if let last = self.lastFrameReceivedAt,
                    (self.now() - last) >= self.timing.staleLinkTimeout
                {
                    self.scheduleReconnect(reason: "Camera status timed out")
                    return
                }
                handle.keepalive()
            }
        }
    }

    private func teardownDatalink(resetRecordingToUnknown: Bool) {
        keepaliveTask?.cancel()
        keepaliveTask = nil
        retransmitTask?.cancel()
        retransmitTask = nil
        activeRecordAttempt = nil
        if let handle = datalink {
            datalink = nil
            // Hard rule: close() never sends recordStop.
            handle.close()
        }
        controlPort.rawStatus = CameraStatus()
        if resetRecordingToUnknown {
            var updated = telemetry
            updated.recording = .unknown
            if updated != telemetry {
                telemetry = updated
            }
            if audioLevels != nil {
                audioLevels = nil
            }
        }
    }

    private func submitRecordingCommand(start: Bool) async -> CameraCommandOutcome {
        let label = start ? "startRecording" : "stopRecording"
        let startedAt = now()
        guard !isCommandInFlight else {
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "command already in flight")
            return .notSent("Another command is already in flight.")
        }
        guard linkStatus.isConnected, datalink != nil else {
            appendLog(command: label, stage: "notSent", startedAt: startedAt, detail: "not connected")
            return .notSent("Camera is not connected.")
        }

        isCommandInFlight = true
        defer {
            isCommandInFlight = false
            activeRecordAttempt = nil
            retransmitTask?.cancel()
            retransmitTask = nil
        }

        let intent: CameraCommandIntent = start ? .startRecording : .stopRecording
        let receipt = adapter.request(intent)
        if receipt.isFinished {
            return mapReceiptStage(receipt.stage, command: label, startedAt: startedAt)
        }

        // Poll `adapter.receipt(of:)` instead of cancelling OpenCine's `adapter.outcome(of:)`
        // `withTaskCancellationHandler`, which hits a Swift 6.2 runtime `swift_task_dealloc` crash
        // on macOS 26 / iPadOS 26 when cancelled mid-flight.
        let op = receipt.operation
        while !Task.isCancelled {
            if let current = adapter.receipt(of: op), current.isFinished {
                return mapReceiptStage(current.stage, command: label, startedAt: startedAt)
            }
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                break
            }
        }

        if let current = adapter.receipt(of: op) {
            return mapReceiptStage(current.stage, command: label, startedAt: startedAt)
        }
        appendLog(command: label, stage: "outcomeUnknown", startedAt: startedAt, detail: "no outcome")
        return .outcomeUnknown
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

        let frame = CaptureCommand.frame(
            mode: controlPort.currentShootingMode,
            model: resolvedModel,
            isRecording: !start
        )

        let attemptID = UUID()
        let placeholder = ActiveRecordAttempt(
            id: attemptID,
            targetRecording: start,
            cmdId: frame.cmdId,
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
            scheduleSingleRetransmit(attemptID: attemptID, generation: generation)
        }

        appendLog(
            command: label,
            stage: "sent",
            startedAt: startedAt,
            detail: String(format: "0x%02X/0x%02X seq=%u", frame.cmdSet, frame.cmdId, seq)
        )
        onStage?(.sent)
    }

    /// Mirrors OpenCine `DjiAppleControlExchange`'s single 300 ms UDP retransmit if no ACK arrives.
    private func scheduleSingleRetransmit(attemptID: UUID, generation myGen: Int) {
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
                var attempt = self.activeRecordAttempt,
                attempt.id == attemptID,
                !attempt.acknowledged,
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
        lastFrameReceivedAt = now()

        // Match only genuine command replies for the in-flight record command's opcode and sequence.
        if frame.cmdSet == 0x02,
            Duml.isCommandReply(frame.flags),
            var attempt = activeRecordAttempt,
            frame.cmdId == attempt.cmdId,
            attempt.activeSequences.contains(frame.seq)
        {
            retransmitTask?.cancel()
            retransmitTask = nil
            let reply = CameraReply.parse(frame.payload)
            let label = attempt.targetRecording ? "startRecording" : "stopRecording"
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
                appendLog(
                    command: label,
                    stage: "refused",
                    startedAt: attempt.startedAt,
                    detail: reply.message
                )
                activeRecordAttempt = nil
                attempt.onStage?(.refused)
            }
        }

        if CameraStatusDecoder.apply(frame, to: &controlPort.rawStatus, model: resolvedModel) {
            // Skip display telemetry diffing on 20-50 Hz pure gimbal attitude heartbeats.
            if !(frame.cmdSet == 0x04 && frame.cmdId == 0x05) {
                syncTelemetry(from: controlPort.rawStatus)
            }
            if let attempt = activeRecordAttempt,
                controlPort.rawStatus.recordingReported,
                controlPort.rawStatus.isRecording == attempt.targetRecording
            {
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
            // Important: use `sessionDidChange()` for telemetry updates; `linkDidChange()` aborts
            // every in-flight operation in OpenCine's `DJICameraSessionAdapter`.
            adapter.sessionDidChange()
        }
    }

    private func syncTelemetry(from status: CameraStatus) {
        let recording: RecordingState
        if !status.recordingReported {
            recording = .unknown
        } else if status.isRecording {
            recording = .recording(elapsedSeconds: status.recordElapsedSec > 0 ? status.recordElapsedSec : nil)
        } else {
            recording = .stopped
        }

        let battery: Int? = (0...100).contains(status.batteryPercent) ? status.batteryPercent : nil

        let storageFree: Int?
        let storageTotal: Int?
        if let readout = status.storageReadout {
            storageFree = Int(readout.freeBytes / 1_048_576)
            storageTotal = readout.totalBytes.map { Int($0 / 1_048_576) }
        } else if status.internalTotalMb > 0, status.internalFreeMb >= 0 {
            storageFree = status.internalFreeMb
            storageTotal = status.internalTotalMb
        } else {
            storageFree = nil
            storageTotal = nil
        }

        let audio: AudioChannelLevel? = status.audioMeters.map {
            AudioChannelLevel(leftDBFS: $0.left.levelDB, rightDBFS: $0.right.levelDB)
        }
        if audio != audioLevels {
            audioLevels = audio
        }

        let formattedTimecode: String? = status.timecodeValue.map { tc in
            let sep = tc.dropFrame == true ? ";" : ":"
            return String(format: "%02d:%02d:%02d%@%02d", tc.hours, tc.minutes, tc.seconds, sep, tc.frames)
        }

        let next = CameraTelemetry(
            recording: recording,
            batteryPercent: battery,
            isCharging: status.chargingReading,
            storageFreeMB: storageFree,
            storageTotalMB: storageTotal,
            timecode: formattedTimecode,
            firmware: status.firmware ?? telemetry.firmware
        )
        // Avoid firing @Observable updates when display state is unchanged.
        if next != telemetry {
            telemetry = next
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
            let message = String(describing: reason)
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

    private func appendLog(
        command: String,
        stage: String,
        startedAt: MonotonicInstant,
        detail: String? = nil
    ) {
        let elapsed = now() - startedAt
        let ms = Int((Double(elapsed.components.seconds) * 1000.0)
            + (Double(elapsed.components.attoseconds) / 1e15))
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
        if commandLog.count > 40 {
            commandLog.removeLast(commandLog.count - 40)
        }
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
