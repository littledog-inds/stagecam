import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Isolated test doubles

@MainActor
private final class SafetyDatalinkHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var nextSeq: UInt16 = 0x5001
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var startLiveViewCount = 0
    var recoverStalledLiveViewCount = 0
    var stopLiveViewCount = 0
    var keepaliveCount = 0
    var onSend: ((UInt16, Duml.Frame) -> Void)?

    init(host: String) {
        self.host = host
    }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed, isFlowHealthy else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        sentFrames.append((seq, frame))
        onSend?(seq, frame)
        return seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func startLiveView(model: CameraModel) {
        startLiveViewCount += 1
    }

    func recoverStalledLiveView(model: CameraModel) {
        recoverStalledLiveViewCount += 1
    }

    func stopLiveView(model: CameraModel) {
        stopLiveViewCount += 1
    }

    func metricsSnapshot() -> DJIDatalinkMetrics {
        DJIDatalinkMetrics(receivedDatagrams: 20, receiveErrors: 0, lastDatagramAge: 0.1)
    }

    func keepalive() {
        keepaliveCount += 1
    }

    func close() {
        isClosed = true
    }
}

@MainActor
private final class SafetyStationTransport: DJIStationTransport {
    var localIP: String? = "192.168.8.175"
    var reachableHosts: Set<String> = ["192.168.8.201"]
    var handlesByHost: [String: SafetyDatalinkHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var openHandler: (@MainActor (String) async throws -> SafetyDatalinkHandle)?
    var commissionCalls: [(DJIDiscoveredCamera, String, String)] = []
    var restoredAPCalls: [(UUID, String, Int?)] = []
    var restoreAPHandler: (@MainActor (UUID) async -> Bool)?
    var restoreAPSucceeds = true

    func localStationAddress() -> String? { localIP }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { reachableHosts.contains(host) }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        if let openHandler {
            let handle = try await openHandler(host)
            handlesByHost[host] = handle
            onFrameByHost[host] = onFrame
            return handle
        }
        guard reachableHosts.contains(host) else {
            throw DJIStationError.cameraNotFoundOnNetwork
        }
        let handle = SafetyDatalinkHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        return handle
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> {
        AsyncStream { $0.finish() }
    }

    func stopBLEScan() {}

    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        commissionCalls.append((camera, ssid, password))
        return DJICommissionResult(verifiedHost: "192.168.8.201", stationIdentity: Data([0xAA]))
    }

    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool {
        restoredAPCalls.append((bleIdentifier, name, modelId))
        if let restoreAPHandler {
            return await restoreAPHandler(bleIdentifier)
        }
        return restoreAPSucceeds
    }
}

private final class SafetyManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var milliseconds: Int64 = 1_000

    func now() -> MonotonicInstant {
        lock.withLock { MonotonicInstant(.milliseconds(milliseconds)) }
    }

    func advance(milliseconds delta: Int64) {
        lock.withLock { milliseconds += delta }
    }
}

private func makeRaw0280Frame(
    byte0: UInt8,
    inPlayback: Bool = false,
    elapsedSeconds: UInt16 = 0,
    shootingMode: UInt8 = 0x01
) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = byte0
    if inPlayback {
        payload[3] = 0x40
    }
    let totalMB: UInt32 = 128_000
    let freeMB: UInt32 = 96_000
    payload[5] = UInt8(totalMB & 0xFF)
    payload[6] = UInt8((totalMB >> 8) & 0xFF)
    payload[7] = UInt8((totalMB >> 16) & 0xFF)
    payload[8] = UInt8((totalMB >> 24) & 0xFF)
    payload[9] = UInt8(freeMB & 0xFF)
    payload[10] = UInt8((freeMB >> 8) & 0xFF)
    payload[11] = UInt8((freeMB >> 16) & 0xFF)
    payload[12] = UInt8((freeMB >> 24) & 0xFF)
    payload[29] = UInt8(elapsedSeconds & 0xFF)
    payload[30] = UInt8((elapsedSeconds >> 8) & 0xFF)
    payload[57] = shootingMode
    return Duml.Frame(
        sender: 0x02,
        receiver: Duml.senderApp,
        seq: 1,
        flags: 0x00,
        cmdSet: 0x02,
        cmdId: 0x80,
        payload: payload
    )
}

private func makeAckFrame(for frame: Duml.Frame, seq: UInt16, returnCode: UInt8 = 0x00) -> Duml.Frame {
    Duml.Frame(
        sender: frame.receiver,
        receiver: frame.sender,
        seq: seq,
        flags: 0xC0,
        cmdSet: frame.cmdSet,
        cmdId: frame.cmdId,
        payload: [returnCode]
    )
}

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(5),
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

@MainActor
private func stopRecordFrameCount(in handle: SafetyDatalinkHandle) -> Int {
    handle.sentFrames.filter {
        $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
    }.count
}

@MainActor
private func startRecordFrameCount(in handle: SafetyDatalinkHandle) -> Int {
    handle.sentFrames.filter {
        $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x01]
    }.count
}

@Suite("Issue #101 DJI Recording-Epoch, 2-Bit 02/80 Transition, AP Restore & 09/A8 Safety")
struct DJIRecordingSafetyTests {

    // MARK: - P0-01 Capability test epoch guard

    @Test("P0-01: Capability test aborts with ZERO Stop frames if take A is replaced by take B on the same link during 3 s hold")
    @MainActor
    func capabilityTestAbortsOnSameLinkReplacementTakeDuringHold() async throws {
        let clock = SafetyManualClock()
        let transport = SafetyStationTransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.201"
        )
        let holdDuration: Duration = .milliseconds(35)
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .zero,
                capabilityTestHold: holdDuration
            ),
            now: { clock.now() },
            sleep: { delta in
                if delta == holdDuration {
                    // Simulate operator manually stopping take A and starting take B on-body
                    // during the 3 s hold WITHOUT disconnecting (same connection generation!).
                    await MainActor.run {
                        guard let push = transport.onFrameByHost["192.168.8.201"] else { return }
                        push(makeRaw0280Frame(byte0: 0xC1, elapsedSeconds: 1))
                        push(makeRaw0280Frame(byte0: 0x01, elapsedSeconds: 0))
                        push(makeRaw0280Frame(byte0: 0x41, elapsedSeconds: 0))
                        push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 1))
                    }
                } else {
                    await Task.yield()
                }
            }
        )

        await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.201"])
        let push = try #require(transport.onFrameByHost["192.168.8.201"])
        push(makeRaw0280Frame(byte0: 0x01))

        let generationBefore = session.connectionGeneration
        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0x02 else { return }
            let isStart = frame.payload == [0x01]
            Task { @MainActor in
                push(makeAckFrame(for: frame, seq: seq))
                if isStart {
                    push(makeRaw0280Frame(byte0: 0x41))
                    push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 1))
                } else {
                    push(makeRaw0280Frame(byte0: 0xC1))
                    push(makeRaw0280Frame(byte0: 0x01))
                }
            }
        }

        let passed = await session.runCapabilityTest()
        #expect(passed == false)
        // Same connection generation throughout, yet recordingEpoch advanced from take A (1) to take B (2).
        #expect(session.connectionGeneration == generationBefore)
        #expect(session.recordingEpoch == 2)
        #expect(session.telemetry.recording.isConfirmedRecording == true)
        #expect(startRecordFrameCount(in: handle) == 1)
        // Hard P0 invariant: ZERO Stop frames sent to replacement take B!
        #expect(stopRecordFrameCount(in: handle) == 0)
        #expect(session.isTestingCapabilities == false)

        session.disconnect()
    }

    @Test("P0-01: Capability test passes cleanly across full 01 -> 41 -> 81 -> C1 -> 01 lifecycle when take A is undisturbed")
    @MainActor
    func capabilityTestPassesAcrossFullTwoBitTransitionLifecycle() async throws {
        let clock = SafetyManualClock()
        let transport = SafetyStationTransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.201"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .zero,
                capabilityTestHold: .milliseconds(5)
            ),
            now: { clock.now() },
            sleep: { _ in
                clock.advance(milliseconds: 500)
                await Task.yield()
            }
        )

        await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.201"])
        let push = try #require(transport.onFrameByHost["192.168.8.201"])
        push(makeRaw0280Frame(byte0: 0x01))

        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0x02 else { return }
            let isStart = frame.payload == [0x01]
            Task { @MainActor in
                push(makeAckFrame(for: frame, seq: seq))
                if isStart {
                    push(makeRaw0280Frame(byte0: 0x41))
                    push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 1))
                } else {
                    push(makeRaw0280Frame(byte0: 0xC1, elapsedSeconds: 3))
                    push(makeRaw0280Frame(byte0: 0x01))
                }
            }
        }

        let passed = await session.runCapabilityTest()
        #expect(passed == true)
        #expect(session.camera.capabilities[.startStopRecording] == .confirmed)
        #expect(session.camera.capabilities[.recordingState] == .confirmed)
        #expect(session.recordingEpoch == 1)
        #expect(startRecordFrameCount(in: handle) == 1)
        #expect(stopRecordFrameCount(in: handle) == 1)

        session.disconnect()
    }

    @Test("P0-01 Codex P1: Capability Start ACK followed by intervening 41 -> C1 -> 01 -> 41 -> 81 never claims or stops the replacement take")
    @MainActor
    func capabilityTestRejectsStartOwnershipAfterInterveningStop() async throws {
        let clock = SafetyManualClock()
        let transport = SafetyStationTransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.201"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .zero,
                capabilityTestHold: .milliseconds(10)
            ),
            now: { clock.now() },
            sleep: { _ in await Task.yield() }
        )

        await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.201"])
        let push = try #require(transport.onFrameByHost["192.168.8.201"])
        push(makeRaw0280Frame(byte0: 0x01))

        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0x02, frame.payload == [0x01] else { return }
            Task { @MainActor in
                push(makeAckFrame(for: frame, seq: seq))
                // First take aborts before ever reporting 0x81; operator starts a replacement take.
                push(makeRaw0280Frame(byte0: 0x41))
                push(makeRaw0280Frame(byte0: 0xC1))
                push(makeRaw0280Frame(byte0: 0x01))
                push(makeRaw0280Frame(byte0: 0x41))
                push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 1))
            }
        }

        let passed = await session.runCapabilityTest()
        #expect(passed == false)
        // Lost ownership is inconclusive, NOT `.notWorking`!
        #expect(session.camera.capabilities[.startStopRecording] != .notWorking)
        #expect(startRecordFrameCount(in: handle) == 1)
        #expect(stopRecordFrameCount(in: handle) == 0)

        session.disconnect()
    }

    @Test("P0-01 Codex P1: Capability test requires matching Start ACK (lost Start + manual 0x81 never grants ownership) and invalidates across mid-hold telemetry gap")
    @MainActor
    func capabilityTestRequiresStartAckAndContinuousFreshTelemetry() async throws {
        // 1. Lost Start packet (no ACK) + manual on-body 0x81 must NEVER grant capability-test ownership!
        do {
            let clock = SafetyManualClock()
            let transport = SafetyStationTransport()
            let cam = KitCamera(
                nickname: "Pocket 4P",
                family: .djiStation,
                modelName: "Osmo Pocket 4 Pro",
                lastKnownHost: "192.168.8.201"
            )
            let session = DJIStationSession(
                camera: cam,
                transport: transport,
                timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, capabilityTestHold: .milliseconds(5)),
                now: { clock.now() },
                sleep: { _ in await Task.yield() }
            )
            await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
            let handle = try #require(transport.handlesByHost["192.168.8.201"])
            let push = try #require(transport.onFrameByHost["192.168.8.201"])
            push(makeRaw0280Frame(byte0: 0x01))

            handle.onSend = { _, frame in
                guard frame.cmdSet == 0x02, frame.cmdId == 0x02, frame.payload == [0x01] else { return }
                Task { @MainActor in
                    // NO 0x00 ACK — simulate manual on-body Start!
                    push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 1))
                }
            }

            let passed = await session.runCapabilityTest()
            #expect(passed == false)
            #expect(session.camera.capabilities[.startStopRecording] != .notWorking)
            #expect(startRecordFrameCount(in: handle) == 1)
            #expect(stopRecordFrameCount(in: handle) == 0)
            session.disconnect()
        }

        // 2. Mid-hold 2.2 s telemetry gap followed by resumed 0x81 right before hold ends MUST STILL ABORT!
        do {
            let clock = SafetyManualClock()
            let transport = SafetyStationTransport()
            let cam = KitCamera(
                nickname: "Pocket 4P",
                family: .djiStation,
                modelName: "Osmo Pocket 4 Pro",
                lastKnownHost: "192.168.8.201"
            )
            let holdDuration: Duration = .seconds(3)
            let session = DJIStationSession(
                camera: cam,
                transport: transport,
                timing: .init(
                    retransmitDelay: .zero,
                    keepaliveInterval: .zero,
                    staleLinkTimeout: .seconds(10),
                    capabilityTestHold: holdDuration
                ),
                now: { clock.now() },
                sleep: { delta in
                    if delta == holdDuration {
                        // 2.2 s silence, then resumed 0x81 right at 2.9 s (looks fresh at 3.0 s!).
                        clock.advance(milliseconds: 2_200)
                        await MainActor.run {
                            transport.onFrameByHost["192.168.8.201"]?(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 2))
                        }
                        clock.advance(milliseconds: 800)
                    }
                    await Task.yield()
                }
            )
            await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
            let handle = try #require(transport.handlesByHost["192.168.8.201"])
            let push = try #require(transport.onFrameByHost["192.168.8.201"])
            push(makeRaw0280Frame(byte0: 0x01))

            handle.onSend = { seq, frame in
                guard frame.cmdSet == 0x02, frame.cmdId == 0x02 else { return }
                Task { @MainActor in
                    push(makeAckFrame(for: frame, seq: seq))
                    if frame.payload == [0x01] {
                        push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 1))
                    }
                }
            }

            let passed = await session.runCapabilityTest()
            #expect(passed == false)
            #expect(startRecordFrameCount(in: handle) == 1)
            #expect(stopRecordFrameCount(in: handle) == 0)
            session.disconnect()
        }
    }

    @Test("P0-01 Codex P1: Capability test aborts with ZERO Stop frames if 0x02/0x80 telemetry goes silent during 3 s hold")
    @MainActor
    func capabilityTestAbortsWhenRecordingEvidenceGoesSilentDuringHold() async throws {
        let clock = SafetyManualClock()
        let transport = SafetyStationTransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.201"
        )
        let holdDuration: Duration = .seconds(3)
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .zero,
                staleLinkTimeout: .seconds(10),
                capabilityTestHold: holdDuration
            ),
            now: { clock.now() },
            sleep: { delta in
                if delta == holdDuration {
                    // Advance 3 s with ZERO fresh 0x02/0x80 frames during the hold.
                    clock.advance(milliseconds: 3_000)
                }
                await Task.yield()
            }
        )

        await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.201"])
        let push = try #require(transport.onFrameByHost["192.168.8.201"])
        push(makeRaw0280Frame(byte0: 0x01))

        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0x02 else { return }
            Task { @MainActor in
                push(makeAckFrame(for: frame, seq: seq))
                if frame.payload == [0x01] {
                    push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 1))
                }
            }
        }

        let passed = await session.runCapabilityTest()
        #expect(passed == false)
        // Lost ownership is inconclusive, NOT `.notWorking`!
        #expect(session.camera.capabilities[.startStopRecording] != .notWorking)
        #expect(startRecordFrameCount(in: handle) == 1)
        #expect(stopRecordFrameCount(in: handle) == 0)

        session.disconnect()
    }

    // MARK: - P1-04 Explicit 2-bit 0x02/0x80 recording transition state machine

    @Test("P1-04: Replaying 01 -> 41 -> 81 -> C1 -> 01 blocks stopped-only and recording-only writes in transitional states and preserves epoch across C1")
    @MainActor
    func twoBitStatusTransitionsBlockUnsafeWritesAndPreserveEpochAcrossStopping() async throws {
        let transport = SafetyStationTransport()
        let cam = KitCamera(
            nickname: "Action 6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            lastKnownHost: "192.168.8.201"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.201"])
        let push = try #require(transport.onFrameByHost["192.168.8.201"])

        // 1. Stable idle (0x01 -> bits 00)
        push(makeRaw0280Frame(byte0: 0x01))
        #expect(session.recordingTransitionState == .idle)
        #expect(session.telemetry.recording == .stopped)
        #expect(session.telemetry.recording.isConfirmedStopped == true)
        #expect(session.recordingEpoch == 0)
        let stopsAtIdle = session.confirmedStopCount

        // 2. Starting (0x41 -> bits 01): MUST NOT collapse into .stopped!
        push(makeRaw0280Frame(byte0: 0x41))
        #expect(session.recordingTransitionState == .starting)
        #expect(session.telemetry.recording == .unknown)
        #expect(session.telemetry.recording.isConfirmedStopped == false)
        #expect(session.telemetry.recording.isConfirmedRecording == false)
        #expect(session.recordingEpoch == 0)
        #expect(session.confirmedStopCount == stopsAtIdle)

        let testPreset = CameraPreset(name: "4K30", resolution: .p4K, frameRate: .fps30, colorMode: .normal)
        let framesBeforeStartingGuards = handle.sentFrames.count
        let presetDuringStarting = await session.applyPreset(testPreset)
        let fpsDuringStarting = await session.setFrameRate(.fps30)
        let mediaQueryDuringStarting = session.sendMediaQueryFrame(
            Duml.Frame(sender: Duml.senderApp, receiver: Duml.rxCamera, seq: 0, flags: Duml.flagRequest, cmdSet: 0x00, cmdId: 0x26, payload: [0x01])
        )
        let capTestDuringStarting = await session.runCapabilityTest()
        let stopDuringStarting = await session.stopRecording()
        #expect(presetDuringStarting == false)
        #expect(fpsDuringStarting == false)
        #expect(mediaQueryDuringStarting == nil)
        #expect(capTestDuringStarting == false)
        let stopRefusedDuringStarting: Bool = if case .refused = stopDuringStarting { true } else { false }
        #expect(stopRefusedDuringStarting == true)
        #expect(handle.sentFrames.count == framesBeforeStartingGuards)

        // 3. Stable recording (0x81 -> bits 10): bumps recordingEpoch to 1.
        push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 2))
        #expect(session.recordingTransitionState == .recording)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 2))
        #expect(session.telemetry.recording.isConfirmedRecording == true)
        #expect(session.recordingEpoch == 1)

        // 4. Stopping (0xC1 -> bits 11): MUST NOT collapse into .recording OR .stopped, and MUST preserve recordingEpoch!
        push(makeRaw0280Frame(byte0: 0xC1, elapsedSeconds: 4))
        #expect(session.recordingTransitionState == .stopping)
        #expect(session.telemetry.recording == .unknown)
        #expect(session.telemetry.recording.isConfirmedStopped == false)
        #expect(session.telemetry.recording.isConfirmedRecording == false)
        #expect(session.recordingEpoch == 1)
        #expect(session.confirmedStopCount == stopsAtIdle)

        let framesBeforeStoppingGuards = handle.sentFrames.count
        let presetDuringStopping = await session.applyPreset(testPreset)
        let mediaQueryDuringStopping = session.sendMediaQueryFrame(
            Duml.Frame(sender: Duml.senderApp, receiver: Duml.rxCamera, seq: 0, flags: Duml.flagRequest, cmdSet: 0x00, cmdId: 0x26, payload: [0x01])
        )
        let stopDuringStopping = await session.stopRecording()
        let startDuringStopping = await session.startRecording()
        #expect(presetDuringStopping == false)
        #expect(mediaQueryDuringStopping == nil)
        let stopRefusedDuringStopping: Bool = if case .refused = stopDuringStopping { true } else { false }
        let startRefusedDuringStopping: Bool = if case .refused = startDuringStopping { true } else { false }
        #expect(stopRefusedDuringStopping == true)
        #expect(startRefusedDuringStopping == true)
        #expect(handle.sentFrames.count == framesBeforeStoppingGuards)

        // 5. Stable idle returns (0x01 -> bits 00): confirmedStopCount increments, epoch stays 1.
        push(makeRaw0280Frame(byte0: 0x01))
        #expect(session.recordingTransitionState == .idle)
        #expect(session.telemetry.recording == .stopped)
        #expect(session.telemetry.recording.isConfirmedStopped == true)
        #expect(session.recordingEpoch == 1)
        #expect(session.confirmedStopCount == stopsAtIdle + 1)

        session.disconnect()
    }

    @Test("P1-04: Start confirms only on 0x81 (not 0x41) and Stop confirms only on 0x01 (not 0xC1)")
    @MainActor
    func startAndStopCommandsAwaitStableStatesAcrossTransitionalFrames() async throws {
        let transport = SafetyStationTransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.201"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.201"])
        let push = try #require(transport.onFrameByHost["192.168.8.201"])
        push(makeRaw0280Frame(byte0: 0x01))

        // Start flow: ACK + 0x41 must keep command in flight until 0x81 arrives.
        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0x02 else { return }
            Task { @MainActor in
                push(makeAckFrame(for: frame, seq: seq))
                push(makeRaw0280Frame(byte0: 0x41))
            }
        }
        let startTask = Task { @MainActor in
            await session.startRecording()
        }
        let enteredStarting = await waitUntil {
            session.isCommandInFlight && session.recordingTransitionState == .starting
        }
        #expect(enteredStarting == true)
        #expect(session.isCommandInFlight == true)
        #expect(session.recordingTransitionState == .starting)

        push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 1))
        let startOutcome = await startTask.value
        #expect(startOutcome == .confirmed)
        #expect(session.recordingTransitionState == .recording)
        #expect(session.recordingEpoch == 1)

        // Stop flow: ACK + 0xC1 must keep command in flight until 0x01 arrives.
        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0x02 else { return }
            Task { @MainActor in
                push(makeAckFrame(for: frame, seq: seq))
                push(makeRaw0280Frame(byte0: 0xC1, elapsedSeconds: 2))
            }
        }
        let stopTask = Task { @MainActor in
            await session.stopRecording()
        }
        let enteredStopping = await waitUntil {
            session.isCommandInFlight && session.recordingTransitionState == .stopping
        }
        #expect(enteredStopping == true)
        #expect(session.isCommandInFlight == true)
        #expect(session.recordingTransitionState == .stopping)
        #expect(session.recordingEpoch == 1)

        push(makeRaw0280Frame(byte0: 0x01))
        let stopOutcome = await stopTask.value
        #expect(stopOutcome == .confirmed)
        #expect(session.recordingTransitionState == .idle)
        #expect(session.telemetry.recording == .stopped)
        #expect(session.recordingEpoch == 1)

        session.disconnect()
    }

    // MARK: - N11 Record retry bound to original recordingEpoch

    @Test("N11: Unacknowledged Stop retry never retransmits onto a newer recordingEpoch")
    @MainActor
    func stopRetransmitAbortsWhenTakeEpochAdvancesBeforeRetryFires() async throws {
        let clock = SafetyManualClock()
        let transport = SafetyStationTransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.201"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(
                readbackTimeout: .seconds(5),
                wireTimeout: .seconds(5),
                retransmitDelay: .milliseconds(35),
                keepaliveInterval: .zero
            ),
            now: { clock.now() }
        )

        await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.201"])
        let push = try #require(transport.onFrameByHost["192.168.8.201"])
        push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 5))
        #expect(session.recordingEpoch == 1)

        // Drop ACK for the initial Stop and simulate take A stopping + take B starting
        // (with 0x01 lost on UDP so Stop attempt stays unconfirmed) before the 35 ms retry fires.
        handle.onSend = { _, frame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0x02, frame.payload == [0x00] else { return }
            Task { @MainActor in
                push(makeRaw0280Frame(byte0: 0xC1, elapsedSeconds: 5))
                push(makeRaw0280Frame(byte0: 0x41, elapsedSeconds: 0))
                push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 1))
            }
        }

        let outcome = await session.stopRecording()
        #expect(outcome != .confirmed)
        #expect(session.recordingEpoch == 2)
        // Codex P1: superseded Stop MUST preserve take B's confirmed recording state and epoch!
        #expect(session.recordingTransitionState == .recording)
        #expect(session.telemetry.recording.isConfirmedRecording == true)
        push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 2))
        #expect(session.recordingEpoch == 2)
        // Exactly ONE initial Stop was sent for take A; ZERO retry Stop sent to take B!
        #expect(stopRecordFrameCount(in: handle) == 1)
        let hasRetransmitLog = session.commandLog.contains(where: { $0.stage == "retransmit" })
        #expect(hasRetransmitLog == false)

        session.disconnect()
    }

    @Test("N11: Unacknowledged Stop retry aborts deterministically during 0xC1 Stopping and expired telemetry, while still retrying on fresh 0x81 take")
    @MainActor
    func stopRetransmitAbortsDuringStoppingAndRetriesOnSameTake() async throws {
        final class SleepGate: @unchecked Sendable {
            private let lock = NSLock()
            private var cont: CheckedContinuation<Void, Error>?
            var isWaiting: Bool { lock.withLock { cont != nil } }
            func wait() async throws {
                try await withCheckedThrowingContinuation { c in
                    lock.withLock { cont = c }
                }
            }
            func release() {
                let c = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    let current = cont
                    cont = nil
                    return current
                }
                c?.resume()
            }
        }

        // 1. Same take (0x81) with lost first packet: single retry MUST fire and confirm on ACK + 0x01.
        do {
            let clock = SafetyManualClock()
            let transport = SafetyStationTransport()
            let cam = KitCamera(
                nickname: "Pocket 4P",
                family: .djiStation,
                modelName: "Osmo Pocket 4 Pro",
                lastKnownHost: "192.168.8.201"
            )
            let session = DJIStationSession(
                camera: cam,
                transport: transport,
                timing: .init(
                    readbackTimeout: .seconds(5),
                    wireTimeout: .seconds(5),
                    retransmitDelay: .milliseconds(25),
                    keepaliveInterval: .zero
                ),
                now: { clock.now() },
                sleep: { _ in await Task.yield() }
            )
            await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
            let handle = try #require(transport.handlesByHost["192.168.8.201"])
            let push = try #require(transport.onFrameByHost["192.168.8.201"])
            push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 5))

            var stopSends = 0
            handle.onSend = { seq, frame in
                guard frame.cmdSet == 0x02, frame.cmdId == 0x02, frame.payload == [0x00] else { return }
                stopSends += 1
                if stopSends == 2 {
                    Task { @MainActor in
                        push(makeAckFrame(for: frame, seq: seq))
                        push(makeRaw0280Frame(byte0: 0x01))
                    }
                }
            }
            let retryOutcome = await session.stopRecording()
            #expect(retryOutcome == .confirmed)
            #expect(stopSends == 2)
            session.disconnect()
        }

        // 2. Deterministic continuation-synchronized retry during 0xC1 Stopping -> ZERO retry sent.
        do {
            let clock = SafetyManualClock()
            let retryGate = SleepGate()
            let transport = SafetyStationTransport()
            let cam = KitCamera(
                nickname: "Pocket 4P",
                family: .djiStation,
                modelName: "Osmo Pocket 4 Pro",
                lastKnownHost: "192.168.8.201"
            )
            let session = DJIStationSession(
                camera: cam,
                transport: transport,
                timing: .init(
                    readbackTimeout: .seconds(5),
                    wireTimeout: .seconds(5),
                    retransmitDelay: .milliseconds(25),
                    keepaliveInterval: .zero
                ),
                now: { clock.now() },
                sleep: { delta in
                    if delta == .milliseconds(25) {
                        try await retryGate.wait()
                    } else {
                        await Task.yield()
                    }
                }
            )
            await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
            let handle = try #require(transport.handlesByHost["192.168.8.201"])
            let push = try #require(transport.onFrameByHost["192.168.8.201"])
            push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 1))

            let stopTask = Task { @MainActor in
                await session.stopRecording()
            }
            let retryParked = await waitUntil { retryGate.isWaiting }
            #expect(retryParked == true)
            // Transition into 0xC1 Stopping BEFORE releasing the retry task!
            push(makeRaw0280Frame(byte0: 0xC1, elapsedSeconds: 2))
            retryGate.release()
            for _ in 0..<5 {
                await Task.yield()
            }
            // Retry woke up while in 0xC1 Stopping and MUST NOT have sent a second Stop!
            #expect(stopRecordFrameCount(in: handle) == 1)
            push(makeRaw0280Frame(byte0: 0x01))
            let outcome = await stopTask.value
            #expect(outcome == .confirmed)
            #expect(stopRecordFrameCount(in: handle) == 1)
            session.disconnect()
        }

        // 3. Deterministic expired recording evidence before retry fires -> ZERO retry sent.
        do {
            let clock = SafetyManualClock()
            let retryGate = SleepGate()
            let transport = SafetyStationTransport()
            let cam = KitCamera(
                nickname: "Pocket 4P",
                family: .djiStation,
                modelName: "Osmo Pocket 4 Pro",
                lastKnownHost: "192.168.8.201"
            )
            let session = DJIStationSession(
                camera: cam,
                transport: transport,
                timing: .init(
                    readbackTimeout: .seconds(5),
                    wireTimeout: .seconds(5),
                    retransmitDelay: .milliseconds(25),
                    keepaliveInterval: .zero,
                    staleLinkTimeout: .seconds(10)
                ),
                now: { clock.now() },
                sleep: { delta in
                    if delta == .milliseconds(25) {
                        try await retryGate.wait()
                    } else {
                        await Task.yield()
                    }
                }
            )
            await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
            let handle = try #require(transport.handlesByHost["192.168.8.201"])
            let push = try #require(transport.onFrameByHost["192.168.8.201"])
            push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 5))

            let stopTask = Task { @MainActor in
                await session.stopRecording()
            }
            let retryParked = await waitUntil { retryGate.isWaiting }
            #expect(retryParked == true)
            // Advance monotonic clock past staleLinkTimeout before releasing retry task.
            clock.advance(milliseconds: 11_000)
            retryGate.release()
            for _ in 0..<5 {
                await Task.yield()
            }
            #expect(stopRecordFrameCount(in: handle) == 1)
            // Finish command cleanly without waiting for wall-clock wireTimeout.
            if let sent = handle.sentFrames.last {
                push(makeAckFrame(for: sent.frame, seq: sent.seq, returnCode: 0xD9))
            }
            _ = await stopTask.value
            #expect(stopRecordFrameCount(in: handle) == 1)
            session.disconnect()
        }
    }

    // MARK: - N12 Cancelled LAN retry never enters BLE commissioning

    @Test("N12: Cancelled/disconnected LAN retry after BluetoothSerialGate (CancellationError, ordinary LAN error, or late handle) never enters BLE commissioning")
    @MainActor
    func cancelledLANRetryAfterBluetoothQueueNeverEntersBLECommissioning() async throws {
        enum RetryOutcome {
            case cancellationError
            case ordinaryLANError
            case lateHandleAfterDisconnect
        }

        for scenario in [RetryOutcome.cancellationError, .ordinaryLANError, .lateHandleAfterDisconnect] {
            let gate = BluetoothSerialGate()
            let transport = SafetyStationTransport()
            transport.reachableHosts = ["192.168.8.201"]

            let cam = KitCamera(
                nickname: "Pocket 3",
                family: .djiStation,
                modelName: "Osmo Pocket 3",
                bleIdentifier: UUID(),
                bleAdvertisedName: "OsmoPocket3-1234",
                lastKnownHost: "192.168.8.201"
            )

            var sessionRef: DJIStationSession?
            var openAttempts = 0
            var lateHandle: SafetyDatalinkHandle?
            transport.openHandler = { host in
                openAttempts += 1
                if openAttempts == 1 {
                    throw DJIStationError.cameraNotFoundOnNetwork
                }
                // Second attempt is the post-queue LAN retry inside `bluetoothGate.withExclusiveAccess`.
                sessionRef?.disconnect()
                switch scenario {
                case .cancellationError:
                    throw CancellationError()
                case .ordinaryLANError:
                    throw DJIStationError.cameraNotFoundOnNetwork
                case .lateHandleAfterDisconnect:
                    let handle = SafetyDatalinkHandle(host: host)
                    lateHandle = handle
                    return handle
                }
            }

            let session = DJIStationSession(
                camera: cam,
                transport: transport,
                bluetoothGate: gate,
                showNetworkCredentials: { ("SHOW", "password123") },
                timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
            )
            sessionRef = session

            // Hold the Bluetooth gate deterministically via continuation until the session queues.
            var releaseGate: CheckedContinuation<Void, Never>?
            let gateAcquired = Task { @MainActor in
                try? await gate.withExclusiveAccess {
                    await withCheckedContinuation { continuation in
                        releaseGate = continuation
                    }
                }
            }
            let gateHeld = await waitUntil { releaseGate != nil }
            #expect(gateHeld == true)

            let connectTask = Task { @MainActor in
                await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: true)
            }
            let queued = await waitUntil {
                session.linkStatus == .connecting(phase: "Waiting for Bluetooth…")
            }
            #expect(queued == true)

            releaseGate?.resume()
            await gateAcquired.value
            await connectTask.value

            #expect(openAttempts == 2)
            #expect(transport.commissionCalls.isEmpty)
            #expect(session.linkStatus == .disconnected)
            if scenario == .lateHandleAfterDisconnect {
                #expect(lateHandle?.isClosed == true)
            }
        }
    }

    // MARK: - N13 AP restore safety guards

    @Test("N13: AP restore refuses disconnect and BLE restore when recording, unknown, transitioning, or busy")
    @MainActor
    func apRestoreRefusesWhenRecordingUnknownTransitioningOrBusy() async throws {
        let transport = SafetyStationTransport()
        let bleID = UUID()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            bleIdentifier: bleID,
            bleAdvertisedName: "OsmoPocket4P-0001",
            lastKnownHost: "192.168.8.201"
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await store.connectCamera(cam.id)
        let session = try #require(store.sessions[cam.id])
        let push = try #require(transport.onFrameByHost["192.168.8.201"])
        #expect(session.linkStatus.isConnected == true)

        // 1. Connected with `.unknown` recording state -> refused without disconnecting.
        let unknownRestore = await store.restoreAccessPoint(for: cam.id)
        let unknownRemove = await store.removeCamera(cam.id, restoreAccessPoint: true)
        #expect(unknownRestore == false)
        #expect(unknownRemove == false)
        #expect(session.linkStatus.isConnected == true)
        #expect(transport.restoredAPCalls.isEmpty)
        #expect(store.kit.cameras.count == 1)

        // 2. Starting (0x41) -> refused without disconnecting.
        push(makeRaw0280Frame(byte0: 0x41))
        #expect(await store.restoreAccessPoint(for: cam.id) == false)
        #expect(session.linkStatus.isConnected == true)
        #expect(transport.restoredAPCalls.isEmpty)

        // 3. Active recording (0x81) -> refused without disconnecting.
        push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 3))
        #expect(await store.restoreAccessPoint(for: cam.id) == false)
        #expect(await store.removeCamera(cam.id, restoreAccessPoint: true) == false)
        #expect(session.linkStatus.isConnected == true)
        #expect(transport.restoredAPCalls.isEmpty)

        // 4. Stopping (0xC1) -> refused without disconnecting.
        push(makeRaw0280Frame(byte0: 0xC1, elapsedSeconds: 4))
        #expect(await store.restoreAccessPoint(for: cam.id) == false)
        #expect(session.linkStatus.isConnected == true)
        #expect(transport.restoredAPCalls.isEmpty)

        // 5. Command in flight while stopped -> refused without disconnecting.
        push(makeRaw0280Frame(byte0: 0x01))
        let startTask = Task { @MainActor in
            await session.startRecording()
        }
        let commandStarted = await waitUntil {
            session.isCommandInFlight && (transport.handlesByHost["192.168.8.201"]?.sentFrames.isEmpty == false)
        }
        #expect(commandStarted == true)
        #expect(await store.restoreAccessPoint(for: cam.id) == false)
        #expect(session.linkStatus.isConnected == true)
        #expect(transport.restoredAPCalls.isEmpty)
        // Finish the in-flight command cleanly by refusing it.
        if let sent = transport.handlesByHost["192.168.8.201"]?.sentFrames.last {
            push(makeAckFrame(for: sent.frame, seq: sent.seq, returnCode: 0xD9))
        }
        _ = await startTask.value

        // 6. Confirmed stopped (0x01) and idle -> allowed cleanly!
        #expect(session.telemetry.recording.isConfirmedStopped == true)
        #expect(await store.restoreAccessPoint(for: cam.id) == true)
        #expect(transport.restoredAPCalls.count == 1)
    }

    @Test("N13 Codex P1/P2: AP restore refuses during zoom, media playback request, or stale recording telemetry")
    @MainActor
    func apRestoreRefusesDuringZoomMediaReplyAndStaleTelemetry() async throws {
        let transport = SafetyStationTransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            bleIdentifier: UUID(),
            bleAdvertisedName: "OsmoPocket4P-0002",
            lastKnownHost: "192.168.8.201"
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, staleLinkTimeout: .milliseconds(150))
        )

        await store.connectCamera(cam.id)
        let session = try #require(store.sessions[cam.id])
        let handle = try #require(transport.handlesByHost["192.168.8.201"])
        let push = try #require(transport.onFrameByHost["192.168.8.201"])
        push(makeRaw0280Frame(byte0: 0x01))

        // 1. Pending zoom command (`isZoomCommandInFlight`) -> refused without disconnecting.
        let zoomTask = Task { @MainActor in
            await session.setZoom(factor: 2.0)
        }
        let zoomStarted = await waitUntil { session.isZoomCommandInFlight }
        #expect(zoomStarted == true)
        #expect(await store.restoreAccessPoint(for: cam.id) == false)
        #expect(session.linkStatus.isConnected == true)
        #expect(transport.restoredAPCalls.isEmpty)
        if let sent = handle.sentFrames.last {
            push(makeAckFrame(for: sent.frame, seq: sent.seq))
        }
        _ = await zoomTask.value

        // 2. Pending media playback frame (`awaitingMediaReplyKeys`) -> refused without disconnecting.
        push(makeRaw0280Frame(byte0: 0x01))
        let mediaTask = Task { @MainActor in
            try? await session.requestMediaPlaybackFrame(
                Commands.exitPlayback(seq: 0),
                timeout: .seconds(1)
            )
        }
        let mediaStarted = await waitUntil { session.hasAnyCommandInFlight }
        #expect(mediaStarted == true)
        #expect(await store.restoreAccessPoint(for: cam.id) == false)
        #expect(session.linkStatus.isConnected == true)
        #expect(transport.restoredAPCalls.isEmpty)
        if let sent = handle.sentFrames.last {
            push(makeAckFrame(for: sent.frame, seq: sent.seq))
        }
        _ = await mediaTask.value

        // 3. Stale recording telemetry (past staleLinkTimeout with keepalive disabled) -> refused!
        push(makeRaw0280Frame(byte0: 0x01))
        try? await Task.sleep(for: .milliseconds(220))
        #expect(session.telemetry.recording == .stopped) // cached, watchdog has not run
        #expect(await store.restoreAccessPoint(for: cam.id) == false)
        #expect(session.linkStatus.isConnected == true)
        #expect(transport.restoredAPCalls.isEmpty)

        session.disconnect()
    }

    @Test("N13 Codex P2: Queued AP restore & removeCamera re-check safety after BluetoothSerialGate and during Start preparation")
    @MainActor
    func apRestoreRechecksSafetyAfterBluetoothGateAndDuringStartPreparation() async throws {
        let transport = SafetyStationTransport()
        transport.reachableHosts = ["192.168.8.201", "192.168.8.202"]
        let targetBLE = UUID()
        let blockerBLE = UUID()
        let camTarget = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            bleIdentifier: targetBLE,
            bleAdvertisedName: "OsmoPocket4P-0003",
            lastKnownHost: "192.168.8.201"
        )
        let camBlocker = KitCamera(
            nickname: "Action 6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            bleIdentifier: blockerBLE,
            bleAdvertisedName: "OsmoAction6-0004",
            lastKnownHost: "192.168.8.202"
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camTarget, camBlocker])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await store.connectCamera(camTarget.id)
        let targetSession = try #require(store.sessions[camTarget.id])
        let pushTarget = try #require(transport.onFrameByHost["192.168.8.201"])
        pushTarget(makeRaw0280Frame(byte0: 0x01))

        // 1. Both `restoreAccessPoint(for:)` and `removeCamera(_:, restoreAccessPoint: true)` must
        //    abort WITHOUT disconnecting if recording starts while queued on `BluetoothSerialGate`.
        for useRemove in [false, true] {
            await store.connectCamera(camBlocker.id)
            let pushBlocker = try #require(transport.onFrameByHost["192.168.8.202"])
            pushBlocker(makeRaw0280Frame(byte0: 0x01))
            pushTarget(makeRaw0280Frame(byte0: 0x01))

            var releaseBlocker: CheckedContinuation<Void, Never>?
            transport.restoreAPHandler = { bleID in
                if bleID == blockerBLE {
                    await withCheckedContinuation { c in
                        releaseBlocker = c
                    }
                }
                return true
            }

            let blockerTask = Task { @MainActor in
                await store.restoreAccessPoint(for: camBlocker.id)
            }
            let blockerHoldingGate = await waitUntil { releaseBlocker != nil }
            #expect(blockerHoldingGate == true)

            let opTask = Task { @MainActor in
                if useRemove {
                    return await store.removeCamera(camTarget.id, restoreAccessPoint: true)
                } else {
                    return await store.restoreAccessPoint(for: camTarget.id)
                }
            }
            let targetQueued = await waitUntil { store.isRestoringCamera(camTarget.id) }
            #expect(targetQueued == true)

            // Recording starts on camTarget while queued behind camBlocker on the BLE gate!
            pushTarget(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 1))
            releaseBlocker?.resume()
            _ = await blockerTask.value
            let result = await opTask.value
            #expect(result == false)
            #expect(targetSession.linkStatus.isConnected == true)
            let targetRestoreCount = transport.restoredAPCalls.filter { $0.0 == targetBLE }.count
            #expect(targetRestoreCount == 0)
            #expect(store.kit.cameras.count == 2)
        }

        // 2. Pending Start preparation (`onRecordingWillStart`) blocks AP restore!
        transport.restoreAPHandler = nil
        pushTarget(makeRaw0280Frame(byte0: 0x01))
        var releaseStartPrep: CheckedContinuation<Void, Never>?
        targetSession.onRecordingWillStart = {
            await withCheckedContinuation { c in
                releaseStartPrep = c
            }
        }
        let startTask = Task { @MainActor in
            await targetSession.startRecording()
        }
        let inPrep = await waitUntil { releaseStartPrep != nil }
        #expect(inPrep == true)
        #expect(await store.restoreAccessPoint(for: camTarget.id) == false)
        #expect(targetSession.linkStatus.isConnected == true)
        let targetRestoreCountAfterPrep = transport.restoredAPCalls.filter { $0.0 == targetBLE }.count
        #expect(targetRestoreCountAfterPrep == 0)
        releaseStartPrep?.resume()
        targetSession.disconnect()
        _ = await startTask.value
    }

    // MARK: - N25 & N26 Non-Pocket-3 0x09/0xA8 recording & GOP safety

    @Test("N25-N26: Non-Pocket-3 startLiveView is blocked during recording/unknown/in-flight and never resends redundant 09/A8 across UI toggles")
    @MainActor
    func nonPocket3LiveViewBlockedDuringRecordingAndNeverResendsRedundant09A8() async throws {
        let transport = SafetyStationTransport()
        let cam = KitCamera(
            nickname: "Action 6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            lastKnownHost: "192.168.8.201"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.201"])
        let push = try #require(transport.onFrameByHost["192.168.8.201"])

        // 1. Unknown state: enabling preview attaches decoder without firing 09/A8.
        session.setInlinePreviewEnabled(true)
        #expect(handle.startLiveViewCount == 0)
        #expect(session.isCameraLiveStreamEnabled == false)
        #expect(session.liveVideo.state == .waitingForKeyframe)

        // 2. Starting (0x41), Recording (0x81), and Stopping (0xC1): toggling views sends ZERO 09/A8.
        push(makeRaw0280Frame(byte0: 0x41))
        session.setLivePreviewActive(true)
        #expect(handle.startLiveViewCount == 0)

        push(makeRaw0280Frame(byte0: 0x81, elapsedSeconds: 2))
        session.setInlinePreviewEnabled(false)
        session.setLivePreviewActive(false)
        session.setInlinePreviewEnabled(true)
        session.setLivePreviewActive(true)
        #expect(handle.startLiveViewCount == 0)
        #expect(handle.stopLiveViewCount == 0)

        push(makeRaw0280Frame(byte0: 0xC1, elapsedSeconds: 3))
        #expect(handle.startLiveViewCount == 0)

        // 3. Confirmed stopped (0x01): camera stream activates ONCE (09/A8 count = 1).
        push(makeRaw0280Frame(byte0: 0x01))
        #expect(handle.startLiveViewCount == 1)
        #expect(session.isCameraLiveStreamEnabled == true)

        // 4. Repeatedly toggling inline preview, Woodstock, and thermal critical -> nominal
        //    must NEVER resend redundant 09/A8 (preserving encoder GOP!).
        session.setInlinePreviewEnabled(false)
        session.setLivePreviewActive(false)
        #expect(session.liveVideo.state == .idle)
        #expect(handle.stopLiveViewCount == 0)
        #expect(session.isCameraLiveStreamEnabled == true)

        session.setInlinePreviewEnabled(true)
        session.setLivePreviewActive(true)
        session.applyPreviewPolicy(PreviewPanePolicy(decodeEnabled: false, keyframeOnly: true))
        session.applyPreviewPolicy(PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false))
        session.setLivePreviewActive(false)
        session.setInlinePreviewEnabled(false)
        session.setLivePreviewActive(true)
        #expect(handle.startLiveViewCount == 1)
        #expect(handle.stopLiveViewCount == 0)

        // 5. Entering playback mode clears camera stream state; exiting playback allows clean restore
        //    ONLY when confirmed stopped and idle, and immediate restoreLiveViewAfterMediaBrowse()
        //    reuses the fresh enable instead of sending a duplicate 09/A8.
        push(makeRaw0280Frame(byte0: 0x01, inPlayback: true))
        #expect(session.isInPlaybackMode == true)
        #expect(session.isCameraLiveStreamEnabled == false)
        push(makeRaw0280Frame(byte0: 0x81, inPlayback: false))
        #expect(session.restoreLiveViewAfterMediaBrowse() == false)
        #expect(handle.startLiveViewCount == 1)
        push(makeRaw0280Frame(byte0: 0x01, inPlayback: false))
        #expect(session.isCameraLiveStreamEnabled == true)
        #expect(handle.startLiveViewCount == 2)
        #expect(session.restoreLiveViewAfterMediaBrowse() == true)
        #expect(handle.startLiveViewCount == 2)

        session.disconnect()
    }

    @Test("N25-N26 Codex P1/P2: Playback blocks stall recovery, zoom blocks 09/A8, and reattached preview gets an 8 s grace period under keepalive")
    @MainActor
    func liveViewStallRecoveryPlaybackZoomAndReattachGracePeriod() async throws {
        let clock = SafetyManualClock()
        let transport = SafetyStationTransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.201"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .milliseconds(15),
                staleLinkTimeout: .seconds(60)
            ),
            now: { clock.now() }
        )

        await session.connect(explicitHost: "192.168.8.201", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.201"])
        let push = try #require(transport.onFrameByHost["192.168.8.201"])
        push(makeRaw0280Frame(byte0: 0x01))

        // 1. Opening preview while zoom command is in flight sends ZERO 09/A8.
        let zoomTask = Task { @MainActor in
            await session.setZoom(factor: 2.0)
        }
        let zoomActive = await waitUntil { session.isZoomCommandInFlight }
        #expect(zoomActive == true)
        session.setInlinePreviewEnabled(true)
        #expect(handle.startLiveViewCount == 0)
        if let sent = handle.sentFrames.last {
            push(makeAckFrame(for: sent.frame, seq: sent.seq))
        }
        _ = await zoomTask.value

        // 2. Now idle and stopped: toggle preview to activate once (count == 1).
        session.setInlinePreviewEnabled(false)
        session.setInlinePreviewEnabled(true)
        #expect(handle.startLiveViewCount == 1)
        #expect(session.isCameraLiveStreamEnabled == true)

        // 3. Advance 20 s, detach and reattach preview: keepalive MUST NOT fire stall recovery
        //    during the 8 s reattach grace window!
        clock.advance(milliseconds: 20_000)
        push(makeRaw0280Frame(byte0: 0x01))
        session.setInlinePreviewEnabled(false)
        session.setInlinePreviewEnabled(true)
        clock.advance(milliseconds: 2_000)
        let keepalivesBeforeGraceCheck = handle.keepaliveCount
        let graceTicksRan = await waitUntil { handle.keepaliveCount >= keepalivesBeforeGraceCheck + 2 }
        #expect(graceTicksRan == true)
        #expect(handle.recoverStalledLiveViewCount == 0)
        #expect(handle.startLiveViewCount == 1)

        // 4. Enter playback mode and advance past cooldown: keepalive stall recovery MUST NOT fire
        //    or set `isCameraLiveStreamEnabled = true` during playback!
        push(makeRaw0280Frame(byte0: 0x01, inPlayback: true))
        #expect(session.isCameraLiveStreamEnabled == false)
        clock.advance(milliseconds: 12_000)
        let keepalivesBeforePlaybackCheck = handle.keepaliveCount
        let playbackTicksRan = await waitUntil { handle.keepaliveCount >= keepalivesBeforePlaybackCheck + 2 }
        #expect(playbackTicksRan == true)
        #expect(handle.recoverStalledLiveViewCount == 0)
        #expect(session.isCameraLiveStreamEnabled == false)

        // 5. Exit playback -> automatic activation fires ONCE; after >= 2 s retry is allowed;
        //    once recording telemetry goes stale past staleLinkTimeout, 09/A8 is blocked again.
        push(makeRaw0280Frame(byte0: 0x01, inPlayback: false))
        #expect(session.isCameraLiveStreamEnabled == true)
        #expect(handle.startLiveViewCount == 2)
        #expect(session.restoreLiveViewAfterMediaBrowse() == true)
        #expect(handle.startLiveViewCount == 2)
        clock.advance(milliseconds: 2_500)
        #expect(session.restoreLiveViewAfterMediaBrowse() == true)
        #expect(handle.startLiveViewCount == 3)
        clock.advance(milliseconds: 65_000)
        #expect(session.restoreLiveViewAfterMediaBrowse() == false)
        #expect(handle.startLiveViewCount == 3)

        session.disconnect()
    }
}
