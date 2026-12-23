import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@MainActor
private final class FakeDatalinkHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var nextSeq: UInt16 = 0xA001
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var keepaliveCount = 0
    var metrics = DJIDatalinkMetrics(receivedDatagrams: 10, receiveErrors: 0, lastDatagramAge: 0.2)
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

    func metricsSnapshot() -> DJIDatalinkMetrics {
        metrics
    }

    func keepalive() {
        keepaliveCount += 1
    }

    func close() {
        isClosed = true
    }
}

@MainActor
private final class FakeDJIStationTransport: DJIStationTransport {
    var localIP: String? = "192.168.8.175"
    var reachableHosts: Set<String> = ["192.168.8.203"]
    var discoveredHosts: [String] = []
    var discoverError: Error?
    var hostIdentities: [String: Data] = [:]
    var requireExpectedIdentity = false
    var emitFrameBeforeOpenError: Duml.Frame?
    var openErrorsRemaining: [Error] = []
    var openError: Error?
    var lastOpenedHandle: FakeDatalinkHandle?
    var lastOnFrame: (@MainActor (Duml.Frame) -> Void)?
    var onOpen: ((FakeDatalinkHandle, @escaping @MainActor (Duml.Frame) -> Void) -> Void)?
    var restoredAPCalls: [(UUID, String, Int?)] = []
    var restoreAPSucceeds = true
    var commissionCalls: [(DJIDiscoveredCamera, String, String)] = []
    var onCommission: (() -> Void)?
    var commissionHandler: (@MainActor (DJIDiscoveredCamera, String, String) async throws -> DJICommissionResult)?
    var commissionResult = DJICommissionResult(verifiedHost: "192.168.8.203", stationIdentity: Data([0xAA, 0xBB]))
    var bleEvents: [DJIBLEScanEvent] = []
    var discoverCallsExcluding: [Set<String>] = []
    var probedHosts: [String] = []

    func localStationAddress() -> String? { localIP }

    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] {
        discoverCallsExcluding.append(excluding)
        if let discoverError { throw discoverError }
        return discoveredHosts.filter { !excluding.contains($0) }
    }

    func probeHost(_ host: String) async -> Bool {
        probedHosts.append(host)
        return reachableHosts.contains(host)
    }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        if !openErrorsRemaining.isEmpty {
            throw openErrorsRemaining.removeFirst()
        }
        if let openError { throw openError }
        if let expectedIdentity, !expectedIdentity.isEmpty,
            let actual = hostIdentities[host], actual != expectedIdentity
        {
            if let leakedFrame = emitFrameBeforeOpenError {
                onFrame(leakedFrame)
            }
            throw DJIStationError.identityMismatch(host)
        }
        if requireExpectedIdentity {
            guard let expectedIdentity, !expectedIdentity.isEmpty,
                hostIdentities[host] == expectedIdentity
            else {
                throw DJIStationError.identityMismatch(host)
            }
        }
        let handle = FakeDatalinkHandle(host: host)
        lastOpenedHandle = handle
        lastOnFrame = onFrame
        onOpen?(handle, onFrame)
        return handle
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> {
        let events = bleEvents
        return AsyncStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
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
        progress("Joining \(ssid)")
        if let commissionHandler {
            return try await commissionHandler(camera, ssid, password)
        }
        onCommission?()
        return commissionResult
    }

    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool {
        restoredAPCalls.append((bleIdentifier, name, modelId))
        return restoreAPSucceeds
    }
}

private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var milliseconds: Int64 = 1_000

    func now() -> MonotonicInstant {
        lock.withLock { MonotonicInstant(.milliseconds(milliseconds)) }
    }

    func advance(milliseconds delta: Int64) {
        lock.withLock { milliseconds += delta }
    }
}

private func makeStatus0280Frame(
    recording: Bool,
    elapsedSeconds: UInt16 = 0,
    totalMB: UInt32 = 128_000,
    freeMB: UInt32 = 96_000,
    shootingMode: UInt8 = 0x01
) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    let flags: UInt32 = recording ? 0x0000_0080 : 0
    payload[0] = UInt8(flags & 0xFF)
    payload[1] = UInt8((flags >> 8) & 0xFF)
    payload[2] = UInt8((flags >> 16) & 0xFF)
    payload[3] = UInt8((flags >> 24) & 0xFF)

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

private func makeBatteryFrame(percent: UInt8) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 34)
    payload[1] = 0xD0
    payload[2] = 0x0F
    payload[20] = percent
    payload[32] = 0
    return Duml.Frame(
        sender: 0x0D,
        receiver: Duml.senderApp,
        seq: 2,
        flags: 0x00,
        cmdSet: 0x0D,
        cmdId: 0x02,
        payload: payload
    )
}

private func makeGimbalHeartbeatFrame() -> Duml.Frame {
    Duml.Frame(
        sender: 0x04,
        receiver: Duml.senderApp,
        seq: 4,
        flags: 0x00,
        cmdSet: 0x04,
        cmdId: 0x05,
        payload: [UInt8](repeating: 0, count: 50)
    )
}

private func makeRecordReplyFrame(seq: UInt16, code: UInt8, flags: UInt8 = Duml.flagResponse) -> Duml.Frame {
    Duml.Frame(
        sender: 0x02,
        receiver: Duml.senderApp,
        seq: seq,
        flags: flags,
        cmdSet: 0x02,
        cmdId: 0x02,
        payload: [code]
    )
}

@Suite("DJI Station Session", .serialized)
struct DJIStationSessionTests {
    @Test("Unknown recording state stays unknown until camera reports and resets on disconnect")
    @MainActor
    func unknownStatePreserved() async {
        let transport = FakeDJIStationTransport()
        let camera = KitCamera(
            nickname: "Pocket 4P",
            role: "Close-up",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.203"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        #expect(session.telemetry.recording == .unknown)
        await session.connect()
        #expect(session.linkStatus == .connected(host: "192.168.8.203"))
        #expect(session.telemetry.recording == .unknown)

        // Start/stop while unknown must be refused without touching the wire.
        let refusedWhileUnknown = await session.startRecording()
        if case .refused = refusedWhileUnknown {} else {
            Issue.record("Expected refusal while unknown, got \(refusedWhileUnknown)")
        }
        let recordFramesWhileUnknown = transport.lastOpenedHandle?.sentFrames.filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02
        } ?? []
        #expect(recordFramesWhileUnknown.isEmpty)

        transport.lastOnFrame?(makeStatus0280Frame(recording: true, elapsedSeconds: 14))
        transport.lastOnFrame?(makeBatteryFrame(percent: 87))
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 14))
        #expect(session.telemetry.batteryPercent == 87)
        #expect(session.telemetry.storageFreeMB == 96_000)

        session.disconnect()
        #expect(session.linkStatus == .disconnected)
        #expect(session.telemetry.recording == .unknown)
    }

    @Test("Disconnect while recording NEVER sends a stop-recording command")
    @MainActor
    func disconnectNeverStopsRecording() async {
        let transport = FakeDJIStationTransport()
        transport.reachableHosts = ["192.168.8.187"]
        let camera = KitCamera(
            nickname: "Pocket 3",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.187"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect()
        transport.lastOnFrame?(makeStatus0280Frame(recording: true, elapsedSeconds: 30))
        #expect(session.telemetry.recording.isConfirmedRecording)

        let handle = try! #require(transport.lastOpenedHandle)
        session.disconnect()

        #expect(handle.isClosed)
        let stopFrames = handle.sentFrames.filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
        }
        #expect(stopFrames.isEmpty)
    }

    @Test("Interleaved gimbal/battery/pre-flip status frames do not abort in-flight record command")
    @MainActor
    func interleavedStatusFramesDoNotAbortCommand() async {
        let transport = FakeDJIStationTransport()
        transport.reachableHosts = ["192.168.8.187"]
        let camera = KitCamera(
            nickname: "Pocket 3",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.187"
        )

        transport.onOpen = { handle, onFrame in
            handle.onSend = { seq, frame in
                guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
                let wantRecording = frame.payload == [0x01]
                Task { @MainActor in
                    // Routine traffic arriving BEFORE ACK and BEFORE recording state flips.
                    onFrame(makeGimbalHeartbeatFrame())
                    onFrame(makeBatteryFrame(percent: 82))
                    onFrame(makeStatus0280Frame(recording: !wantRecording))
                    // Stale/wrong-seq refusal frame must be ignored.
                    onFrame(makeRecordReplyFrame(seq: seq &+ 99, code: 0xD9))
                    // Non-reply flags must be ignored.
                    onFrame(makeRecordReplyFrame(seq: seq, code: 0xD9, flags: Duml.flagRequest))
                    // Real ACK followed by gimbal heartbeat then final state flip.
                    onFrame(makeRecordReplyFrame(seq: seq, code: 0x00))
                    onFrame(makeGimbalHeartbeatFrame())
                    try? await Task.sleep(for: .milliseconds(15))
                    onFrame(makeStatus0280Frame(recording: wantRecording, elapsedSeconds: wantRecording ? 1 : 0))
                }
            }
        }

        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(readbackTimeout: .seconds(6), wireTimeout: .seconds(5), retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect()
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))

        let startOutcome = await session.startRecording()
        #expect(startOutcome == .confirmed)
        #expect(session.telemetry.recording.isConfirmedRecording)

        let stopOutcome = await session.stopRecording()
        #expect(stopOutcome == .confirmed)
        #expect(session.telemetry.recording == .stopped)

        let stages = Set(session.commandLog.map(\.stage))
        #expect(stages.contains("sent"))
        #expect(stages.contains("acknowledged"))
        #expect(stages.contains("confirmed"))
        #expect(!stages.contains("refused"))
        session.disconnect()
    }

    @Test("Single 300 ms UDP retransmit fires when first packet gets no ACK")
    @MainActor
    func singleUDPRetransmitRecoverDroppedPacket() async {
        let transport = FakeDJIStationTransport()
        let camera = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.203"
        )
        var sendCount = 0
        transport.onOpen = { handle, onFrame in
            handle.onSend = { seq, frame in
                guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
                sendCount += 1
                if sendCount == 2 {
                    Task { @MainActor in
                        onFrame(makeRecordReplyFrame(seq: seq, code: 0x00))
                        onFrame(makeStatus0280Frame(recording: true, elapsedSeconds: 1))
                    }
                }
            }
        }

        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .milliseconds(15), keepaliveInterval: .zero)
        )
        await session.connect()
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))

        let outcome = await session.startRecording()
        #expect(outcome == .confirmed)
        #expect(sendCount == 2)
        #expect(session.commandLog.contains(where: { $0.stage == "retransmit" }))
        session.disconnect()
    }

    @Test("Refused record command surfaces refusal and does not fabricate recording state")
    @MainActor
    func refusedRecordCommand() async {
        let transport = FakeDJIStationTransport()
        let camera = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.203"
        )
        transport.onOpen = { handle, onFrame in
            handle.onSend = { seq, frame in
                guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
                Task { @MainActor in
                    onFrame(makeRecordReplyFrame(seq: seq, code: 0xD9))
                }
            }
        }

        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session.connect()
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))

        let outcome = await session.startRecording()
        if case .refused = outcome {} else {
            Issue.record("Expected .refused, got \(outcome)")
        }
        #expect(session.telemetry.recording == .stopped)
        session.disconnect()
    }

    @Test("Concurrent recording commands are rejected cleanly while one is in flight")
    @MainActor
    func concurrentCommandRejected() async {
        let transport = FakeDJIStationTransport()
        let camera = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.203"
        )
        var captured: (UInt16, @MainActor (Duml.Frame) -> Void)?
        transport.onOpen = { handle, onFrame in
            handle.onSend = { seq, _ in captured = (seq, onFrame) }
        }

        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session.connect()
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))

        let first = Task { await session.startRecording() }
        for _ in 0..<20 where !session.isCommandInFlight {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let second = await session.stopRecording()
        if case .notSent = second {} else {
            Issue.record("Expected second concurrent command .notSent, got \(second)")
        }

        if let (seq, onFrame) = captured {
            onFrame(makeRecordReplyFrame(seq: seq, code: 0x00))
            onFrame(makeStatus0280Frame(recording: true, elapsedSeconds: 1))
        }
        #expect(await first.value == .confirmed)
        session.disconnect()
    }

    @Test("Multi-attempt reconnect retries past attempt-1 failure and settles to disconnected on exhaustion")
    @MainActor
    func reconnectMultiAttemptAndExhaustion() async {
        let transport = FakeDJIStationTransport()
        transport.reachableHosts = ["192.168.8.187"]
        let camera = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            stationIdentity: Data([0x33]),
            lastKnownHost: "192.168.8.187"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .zero,
                reconnectDelays: [.milliseconds(1), .milliseconds(1)]
            ),
            sleep: { _ in }
        )

        await session.connect()
        #expect(session.linkStatus == .connected(host: "192.168.8.187"))

        // Fail attempt 1 openDatalink, succeed on attempt 2 at new DHCP IP.
        transport.reachableHosts = ["192.168.8.211"]
        transport.discoveredHosts = ["192.168.8.211"]
        transport.openErrorsRemaining = [DJIStationError.cameraNotFoundOnNetwork]

        session.scheduleReconnect(reason: "link dropped")
        for _ in 0..<30 where session.linkStatus != .connected(host: "192.168.8.211") {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.linkStatus == .connected(host: "192.168.8.211"))

        // Exhaust all attempts -> must settle to .disconnected, never freeze in .reconnecting.
        transport.reachableHosts = []
        transport.discoveredHosts = []
        session.scheduleReconnect(reason: "router gone")
        for _ in 0..<30 where session.linkStatus != .disconnected {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.linkStatus == .disconnected)
    }

    @Test("Host resolution never hijacks a sibling-claimed preferred IP and skips identity mismatches")
    @MainActor
    func hostResolutionSkipsClaimedPreferredAndIdentityMismatch() async {
        let transport = FakeDJIStationTransport()
        let p3Identity = Data([0x33, 0x33])
        let p4Identity = Data([0x44, 0x44])
        transport.reachableHosts = ["192.168.8.187", "192.168.8.211", "192.168.8.212"]
        transport.discoveredHosts = ["192.168.8.187", "192.168.8.211", "192.168.8.212"]
        transport.hostIdentities = [
            "192.168.8.211": p4Identity,
            "192.168.8.212": p3Identity,
        ]

        let camera = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            stationIdentity: p3Identity,
            lastKnownHost: "192.168.8.187"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            claimedHosts: { ["192.168.8.187"] },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect()
        // Preferred .187 is claimed by a sibling so it must NOT be probed.
        #expect(!transport.probedHosts.contains("192.168.8.187"))
        // .211 mismatched identity, so session must advance to .212.
        #expect(session.linkStatus == .connected(host: "192.168.8.212"))
        session.disconnect()
    }

    @Test("Stale-link watchdog triggers reconnect without sending stop-recording")
    @MainActor
    func staleLinkWatchdogReconnectsSafely() async {
        let clock = ManualClock()
        let transport = FakeDJIStationTransport()
        transport.reachableHosts = ["192.168.8.203"]
        let camera = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.203"
        )

        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .milliseconds(10),
                staleLinkTimeout: .seconds(5),
                reconnectDelays: [.milliseconds(10)]
            ),
            now: { clock.now() }
        )

        await session.connect()
        transport.lastOnFrame?(makeStatus0280Frame(recording: true, elapsedSeconds: 5))
        let firstHandle = try! #require(transport.lastOpenedHandle)

        // Advance monotonic clock past staleLinkTimeout while keeping host unreachable.
        transport.reachableHosts = []
        clock.advance(milliseconds: 6_000)

        for _ in 0..<30 where session.linkStatus != .disconnected {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.linkStatus == .disconnected)
        #expect(firstHandle.isClosed)
        let stopFrames = firstHandle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00] }
        #expect(stopFrames.isEmpty)
    }

    @Test("Capability test refuses when already recording and confirms when stopped")
    @MainActor
    func capabilityTestSafetyAndEvidence() async {
        let transport = FakeDJIStationTransport()
        let camera = KitCamera(
            nickname: "Osmo Nano",
            family: .djiStation,
            modelName: "Osmo Nano",
            modelId: 0x0019,
            lastKnownHost: "192.168.8.203"
        )
        transport.onOpen = { handle, onFrame in
            handle.onSend = { seq, frame in
                guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
                let wantRecording = frame.payload == [0x01]
                Task { @MainActor in
                    onFrame(makeRecordReplyFrame(seq: seq, code: 0x00))
                    onFrame(makeStatus0280Frame(recording: wantRecording, elapsedSeconds: wantRecording ? 3 : 0, totalMB: 64_000, freeMB: 0))
                }
            }
        }

        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, capabilityTestHold: .milliseconds(1)),
            sleep: { _ in }
        )

        await session.connect()
        // If already recording, Test 3 s MUST refuse and never stop the recording.
        transport.lastOnFrame?(makeStatus0280Frame(recording: true, elapsedSeconds: 10))
        let refusedWhileRec = await session.runCapabilityTest()
        #expect(!refusedWhileRec)
        let recordFramesWhileUnknown = transport.lastOpenedHandle?.sentFrames.filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02
        } ?? []
        #expect(recordFramesWhileUnknown.isEmpty)

        // When stopped (even with 0 MB free full card), Test 3 s runs and preserves 0 MB storage readout.
        transport.lastOnFrame?(makeStatus0280Frame(recording: false, totalMB: 64_000, freeMB: 0))
        transport.lastOnFrame?(makeBatteryFrame(percent: 91))
        #expect(session.telemetry.storageFreeMB == 0)

        let passed = await session.runCapabilityTest()
        #expect(passed)
        #expect(session.camera.isHardwareVerified)
        #expect(session.camera.support(for: .storage) == .confirmed)
        session.disconnect()
    }

    @Test("ShowKit persistence, Keychain isolation, BLE upsert, AP restore name, and corrupt JSON recovery")
    @MainActor
    func kitPersistenceAndStoreFlows() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-kit-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("show-kit.json")
        let persistence = JSONFileShowKitStore(fileURL: fileURL)
        let secrets = InMemorySecretStore()
        let transport = FakeDJIStationTransport()
        transport.reachableHosts = ["192.168.8.203"]
        transport.discoveredHosts = ["192.168.8.203"]
        transport.commissionResult = DJICommissionResult(
            verifiedHost: "192.168.8.203",
            stationIdentity: Data([0x11, 0x22])
        )

        let store = StageControllerStore(
            transport: transport,
            persistence: persistence,
            secrets: secrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(store.saveShowNetwork(ssid: "SHOW", password: "super-secret-passphrase"))

        let bleID = UUID()
        let discovered = DJIDiscoveredCamera(
            id: bleID,
            name: "OsmoPocket3-9876",
            modelName: "Osmo Pocket 3",
            modelId: nil
        )
        let saved = try #require(await store.addCameraByCommissioning(discovered, nickname: "Wide", role: "Wide"))
        #expect(saved.connected)
        #expect(saved.camera.bleAdvertisedName == "OsmoPocket3-9876")
        #expect(saved.camera.stationIdentity == Data([0x11, 0x22]))

        // Disconnect first (active sessions are protected from accidental BLE re-commissioning),
        // then verify re-commissioning the same BLE peripheral upserts rather than duplicating.
        store.sessions[saved.camera.id]?.disconnect()
        let recom = try #require(await store.addCameraByCommissioning(discovered, nickname: "Wide Updated", role: "Wide"))
        #expect(recom.camera.id == saved.camera.id)
        #expect(store.kit.cameras.count == 1)

        // Password never appears in JSON.
        let rawJSON = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(!rawJSON.contains("super-secret-passphrase"))

        // Confirm stopped telemetry before attempting AP restore (N13 blocks AP restore while unknown).
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))

        // If Restore AP fails, Remove & Restore AP must retain the camera so BLE ID isn't lost.
        transport.restoreAPSucceeds = false
        let failedRemove = await store.removeCamera(saved.camera.id, restoreAccessPoint: true)
        #expect(!failedRemove)
        #expect(store.kit.cameras.count == 1)

        // Reconnect and confirm stopped before retrying AP restore (failed attempt disconnected first).
        await store.connectCamera(saved.camera.id)
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))

        // Once Restore AP succeeds, camera is removed and BLE advertised name was passed (not nickname).
        transport.restoreAPSucceeds = true
        let okRemove = await store.removeCamera(saved.camera.id, restoreAccessPoint: true)
        #expect(okRemove)
        #expect(store.kit.cameras.isEmpty)
        #expect(transport.restoredAPCalls.last?.1 == "OsmoPocket3-9876")

        // Corrupt JSON file must recover gracefully instead of crashing.
        try Data("{corrupt".utf8).write(to: fileURL)
        let recovered = StageControllerStore(
            transport: transport,
            persistence: persistence,
            secrets: secrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(recovered.kit.cameras.isEmpty)
        #expect(recovered.lastError != nil)
    }

    @Test("Strict IPv4 validation rejects signs and leading zeros, and BLE unavailable surfaces error")
    @MainActor
    func strictIPv4AndBLEUnavailable() async {
        #expect(!StageControllerStore.isValidIPv4("+192.168.8.1"))
        #expect(!StageControllerStore.isValidIPv4("192.168.08.1"))
        #expect(!StageControllerStore.isValidIPv4("127.0.0.1"))
        #expect(!StageControllerStore.isValidIPv4("256.0.0.1"))
        #expect(StageControllerStore.isValidIPv4("192.168.8.203"))

        let transport = FakeDJIStationTransport()
        transport.bleEvents = [.unavailable("Bluetooth is off")]
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        store.startBLEScan()
        for _ in 0..<20 where store.isScanningBLE {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(!store.isScanningBLE)
        #expect(store.lastError == "Bluetooth is off")
    }

    @Test("Cancelling an in-flight recording command clears busy state so subsequent commands succeed")
    @MainActor
    func cancelledCommandClearsBusyState() async {
        let transport = FakeDJIStationTransport()
        let camera = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.203"
        )
        var sendCount = 0
        transport.onOpen = { handle, onFrame in
            handle.onSend = { seq, frame in
                guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
                sendCount += 1
                if sendCount == 2 {
                    Task { @MainActor in
                        onFrame(makeRecordReplyFrame(seq: seq, code: 0x00))
                        onFrame(makeStatus0280Frame(recording: true, elapsedSeconds: 1))
                    }
                }
            }
        }

        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session.connect()
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))

        let cancelledTask = Task { await session.startRecording() }
        for _ in 0..<20 where !session.isCommandInFlight {
            try? await Task.sleep(for: .milliseconds(5))
        }
        cancelledTask.cancel()
        let firstOutcome = await cancelledTask.value
        #expect(firstOutcome == .outcomeUnknown)
        #expect(!session.isCommandInFlight)
        #expect(session.telemetry.recording == .unknown)

        // Once a fresh 0x02/0x80 status arrives, the next command must NOT be rejected as .busy.
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))
        let secondOutcome = await session.startRecording()
        #expect(secondOutcome == .confirmed)
        session.disconnect()
    }

    @Test("Wire timeout without ACK and readback timeout after ACK surface honest timeout outcomes")
    @MainActor
    func wireAndReadbackTimeouts() async {
        let transport = FakeDJIStationTransport()
        let camera = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.203"
        )
        var ackOnly = false
        transport.onOpen = { handle, onFrame in
            handle.onSend = { seq, frame in
                guard frame.cmdSet == 0x02 && frame.cmdId == 0x02, ackOnly else { return }
                Task { @MainActor in
                    onFrame(makeRecordReplyFrame(seq: seq, code: 0x00))
                }
            }
        }

        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(
                readbackTimeout: .milliseconds(30),
                wireTimeout: .milliseconds(30),
                retransmitDelay: .zero,
                keepaliveInterval: .zero
            )
        )
        await session.connect()
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))

        // 1. No ACK at all -> wireTimeout expires -> recording becomes .unknown with warning.
        let noAckOutcome = await session.startRecording()
        #expect(noAckOutcome == .timedOut || noAckOutcome == .outcomeUnknown)
        #expect(session.telemetry.recording == .unknown)
        #expect(session.commandStatusMessage?.contains("UNKNOWN") == true)

        // 2. Restore stopped state; ACK arrives, but 0x02/0x80 never flips -> readbackTimeout expires.
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))
        ackOnly = true
        let noReadbackOutcome = await session.startRecording()
        #expect(noReadbackOutcome == .timedOut || noReadbackOutcome == .outcomeUnknown)
        #expect(session.commandLog.contains(where: { $0.stage == "acknowledged" }))
        #expect(session.telemetry.recording == .unknown)
        session.disconnect()
    }

    @Test("Inbound frames during failed/mismatched open never pollute telemetry.recording")
    @MainActor
    func unadoptedOpenFramesCannotContaminateTelemetry() async {
        let transport = FakeDJIStationTransport()
        let p3Identity = Data([0x33])
        let p4Identity = Data([0x44])
        transport.reachableHosts = ["192.168.8.203"]
        transport.hostIdentities = ["192.168.8.203": p4Identity]
        transport.emitFrameBeforeOpenError = makeStatus0280Frame(recording: true, elapsedSeconds: 99)

        let camera = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            stationIdentity: p3Identity,
            lastKnownHost: "192.168.8.203"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect()
        #expect(session.linkStatus == .disconnected)
        #expect(session.telemetry.recording == .unknown)
    }

    @Test("Preferred host connects immediately without subnet sweep even if discovery throws")
    @MainActor
    func preferredHostBypassesSubnetSweep() async {
        let transport = FakeDJIStationTransport()
        transport.reachableHosts = ["192.168.8.203"]
        transport.discoverError = DJIStationError.noLocalStationNetwork

        let camera = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.203"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect()
        #expect(session.linkStatus == .connected(host: "192.168.8.203"))
        #expect(transport.discoverCallsExcluding.isEmpty)
        session.disconnect()
    }

    @Test("saveShowNetwork(password: nil) preserves Keychain secret and manual IP deduplicates host")
    @MainActor
    func saveNetworkPreservesSecretAndManualIPDedups() async throws {
        let secrets = InMemorySecretStore()
        let transport = FakeDJIStationTransport()
        transport.reachableHosts = ["192.168.8.203"]
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(),
            secrets: secrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        #expect(store.saveShowNetwork(ssid: "SHOW", password: "keep-me"))
        #expect(store.saveShowNetwork(ssid: "SHOW-5G", password: nil))
        #expect(try store.loadShowNetworkPassword() == "keep-me")
        #expect(store.kit.showNetworkSSID == "SHOW-5G")

        let first = try #require(await store.addCameraByManualIP(host: "192.168.8.203", nickname: "Cam A", role: "Wide"))
        let second = try #require(await store.addCameraByManualIP(host: "192.168.8.203", nickname: "Cam A Updated", role: "Close"))
        #expect(first.camera.id == second.camera.id)
        #expect(store.kit.cameras.count == 1)
        #expect(store.kit.cameras.first?.nickname == "Cam A Updated")
        #expect(store.updateCamera(first.camera.id, nickname: "Renamed", role: "Overhead", host: "192.168.8.204"))
        #expect(store.kit.cameras.first?.role == "Overhead")
        #expect(store.kit.cameras.first?.lastKnownHost == "192.168.8.204")
        store.disconnectCamera(first.camera.id)
    }

    @Test("Identity-free manual IP camera never falls back to blind subnet discovery")
    @MainActor
    func manualIPNeverBlindlyDiscoversAnotherCamera() async {
        let transport = FakeDJIStationTransport()
        transport.reachableHosts = ["192.168.8.211"]
        transport.discoveredHosts = ["192.168.8.211"]

        let camera = KitCamera(
            nickname: "Manual Cam",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            stationIdentity: nil,
            lastKnownHost: "192.168.8.203"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect()
        #expect(session.linkStatus == .disconnected)
        #expect(transport.discoverCallsExcluding.isEmpty)
    }

    @Test("Recording status expires to UNKNOWN independently of gimbal heartbeats without sending stop")
    @MainActor
    func recordingStatusExpiresIndependentlyOfGimbalHeartbeats() async {
        let clock = ManualClock()
        let transport = FakeDJIStationTransport()
        transport.reachableHosts = ["192.168.8.203"]
        let camera = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.203"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .milliseconds(10),
                staleLinkTimeout: .seconds(5)
            ),
            now: { clock.now() }
        )

        await session.connect()
        transport.lastOnFrame?(makeStatus0280Frame(recording: true, elapsedSeconds: 12))
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 12))

        // Advance clock past staleLinkTimeout, while keeping the link alive with gimbal heartbeats.
        clock.advance(milliseconds: 6_000)
        transport.lastOnFrame?(makeGimbalHeartbeatFrame())

        for _ in 0..<30 where session.telemetry.recording != .unknown {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.telemetry.recording == .unknown)
        #expect(session.linkStatus == .connected(host: "192.168.8.203"))
        let stopFrames = transport.lastOpenedHandle?.sentFrames.filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
        } ?? []
        #expect(stopFrames.isEmpty)
        session.disconnect()
    }

    @Test("Connect automatically shifts a power-cycled camera onto configured show Wi-Fi and updates identity")
    @MainActor
    func connectFallsBackToBLECommissionAfterCameraPowerCycle() async {
        let transport = FakeDJIStationTransport()
        transport.requireExpectedIdentity = true
        // Camera powered off and rebooted into its own AP, so it is NOT on Wi-Fi yet.
        transport.reachableHosts = []
        transport.discoveredHosts = []
        let oldIdentity = Data([0x11, 0x22])
        let newIdentity = Data([0x55, 0x66])
        transport.commissionResult = DJICommissionResult(
            verifiedHost: "192.168.10.42",
            stationIdentity: newIdentity
        )
        transport.onCommission = {
            // Once BLE commissioning shifts the camera onto Venue5G, it answers on .42 with newIdentity.
            transport.reachableHosts = ["192.168.10.42"]
            transport.hostIdentities = ["192.168.10.42": newIdentity]
        }

        let bleID = UUID()
        let camera = KitCamera(
            nickname: "Pocket 4P",
            role: "Close-up",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            bleIdentifier: bleID,
            bleAdvertisedName: "OsmoPocket4P",
            stationIdentity: oldIdentity,
            lastKnownHost: "192.168.10.19"
        )
        var updatedCameras: [KitCamera] = []
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            showNetworkCredentials: { (ssid: "Venue5G", password: "router-password") },
            onCameraUpdated: { updatedCameras.append($0) },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await session.connect()
        #expect(transport.commissionCalls.count == 1)
        #expect(transport.commissionCalls.first?.0.id == bleID)
        #expect(transport.commissionCalls.first?.1 == "Venue5G")
        #expect(transport.commissionCalls.first?.2 == "router-password")
        #expect(session.linkStatus == .connected(host: "192.168.10.42"))
        #expect(session.camera.lastKnownHost == "192.168.10.42")
        #expect(session.camera.stationIdentity == newIdentity)
        #expect(updatedCameras.last?.stationIdentity == newIdentity)
        session.disconnect()

        // A mismatched host identity after BLE commissioning must be rejected.
        transport.reachableHosts = []
        transport.onCommission = {
            transport.reachableHosts = ["192.168.10.42"]
            transport.hostIdentities = ["192.168.10.42": Data([0x99, 0x99])]
        }
        await session.connect()
        #expect(session.linkStatus == .disconnected)
        #expect(session.lastError?.contains("different DJI camera") == true)
    }

    @Test("Disconnect cancels an in-flight Bluetooth commissioning task")
    @MainActor
    func disconnectCancelsActiveBLECommissioning() async {
        let transport = FakeDJIStationTransport()
        transport.reachableHosts = []
        transport.discoveredHosts = []

        var commissioningStarted = false
        var commissioningCancelled = false
        transport.commissionHandler = { _, _, _ in
            commissioningStarted = true
            do {
                try await Task.sleep(for: .seconds(10))
                return DJICommissionResult(verifiedHost: "192.168.8.203", stationIdentity: Data([0xAA]))
            } catch is CancellationError {
                commissioningCancelled = true
                throw CancellationError()
            }
        }

        let camera = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            bleIdentifier: UUID(),
            lastKnownHost: "192.168.8.187"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            showNetworkCredentials: { (ssid: "Venue5G", password: "secret") },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let connectTask = Task { await session.connect() }
        for _ in 0..<40 where !commissioningStarted {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(commissioningStarted)

        session.disconnect()
        await connectTask.value
        #expect(commissioningCancelled)
        #expect(session.linkStatus == .disconnected)
    }

    @Test("BLE fallback skips when iPad has no Wi-Fi, propagates Keychain errors, and never double-joins")
    @MainActor
    func bleFallbackGuardsAndSingleCommission() async {
        struct FakeKeychainFailure: Error, LocalizedError {
            var errorDescription: String? { "Keychain locked" }
        }
        final class ToggleSecretStore: SecretStore, @unchecked Sendable {
            var shouldThrow = false
            var value: String?
            func readSecret(account: String) throws -> String? {
                if shouldThrow { throw FakeKeychainFailure() }
                return value
            }
            func writeSecret(_ value: String, account: String) throws { self.value = value }
            func deleteSecret(account: String) throws { self.value = nil }
        }

        let transport = FakeDJIStationTransport()
        let secrets = ToggleSecretStore()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let persistence = JSONFileShowKitStore(fileURL: tempDir.appendingPathComponent("show-kit.json"))
        let store = StageControllerStore(
            transport: transport,
            persistence: persistence,
            secrets: secrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(store.saveShowNetwork(ssid: "Venue5G", password: ""))

        // 1. Initial commissioning returns nil verifiedHost + LAN unreachable -> must NOT trigger a 2nd BLE join.
        transport.reachableHosts = []
        transport.discoveredHosts = []
        let bleID = UUID()
        transport.commissionResult = DJICommissionResult(verifiedHost: nil, stationIdentity: Data([0x33, 0x44]))
        let discovered = DJIDiscoveredCamera(id: bleID, name: "OsmoNano", modelName: "Osmo Nano", modelId: 0x0019)
        let outcome = await store.addCameraByCommissioning(discovered, nickname: "Nano", role: "Overhead")
        #expect(outcome != nil)
        #expect(outcome?.connected == false)
        #expect(transport.commissionCalls.count == 1)

        guard let cameraID = outcome?.camera.id else { return }

        // 2. No local Wi-Fi on iPad -> Connect must NOT attempt BLE commissioning.
        transport.localIP = nil
        await store.connectCamera(cameraID)
        #expect(transport.commissionCalls.count == 1)
        #expect(store.sessions[cameraID]?.lastError == DJIStationError.noLocalStationNetwork.localizedDescription)

        // 3. Keychain read error -> Connect must NOT silently send an empty password.
        transport.localIP = "192.168.10.5"
        secrets.shouldThrow = true
        await store.connectCamera(cameraID)
        #expect(transport.commissionCalls.count == 1)
        #expect(store.sessions[cameraID]?.lastError?.contains("Keychain locked") == true)

        // 4. Open network (Keychain returns nil without error) -> BLE fallback succeeds with empty password.
        secrets.shouldThrow = false
        secrets.value = nil
        transport.commissionResult = DJICommissionResult(verifiedHost: "192.168.10.88", stationIdentity: Data([0x33, 0x44]))
        transport.onCommission = {
            transport.reachableHosts = ["192.168.10.88"]
            transport.hostIdentities = ["192.168.10.88": Data([0x33, 0x44])]
        }
        await store.connectCamera(cameraID)
        #expect(transport.commissionCalls.count == 2)
        #expect(transport.commissionCalls.last?.2 == "")
        #expect(store.sessions[cameraID]?.linkStatus == .connected(host: "192.168.10.88"))
        store.disconnectCamera(cameraID)
    }

    @Test("Capability test hold across disconnect and reconnect never sends Stop to replacement link")
    @MainActor
    func capabilityTestHoldAcrossReconnectNeverStopsReplacementLink() async {
        let transport = FakeDJIStationTransport()
        var openedHandles: [FakeDatalinkHandle] = []
        transport.onOpen = { handle, onFrame in
            openedHandles.append(handle)
            handle.onSend = { seq, frame in
                guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
                let wantRecording = frame.payload == [0x01]
                Task { @MainActor in
                    onFrame(makeRecordReplyFrame(seq: seq, code: 0x00))
                    onFrame(makeStatus0280Frame(recording: wantRecording, elapsedSeconds: wantRecording ? 1 : 0))
                }
            }
        }

        final class ContinuationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Error>?
            var isWaiting: Bool { lock.withLock { continuation != nil } }
            func store(_ cont: CheckedContinuation<Void, Error>) {
                lock.withLock { continuation = cont }
            }
            func resume() {
                let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    defer { continuation = nil }
                    return continuation
                }
                cont?.resume()
            }
        }
        let holdBox = ContinuationBox()
        let session = DJIStationSession(
            camera: KitCamera(
                nickname: "Pocket 4P",
                family: .djiStation,
                modelName: "Osmo Pocket 4 Pro",
                modelId: 0x0022,
                lastKnownHost: "192.168.8.203"
            ),
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, capabilityTestHold: .seconds(3)),
            sleep: { _ in
                try await withCheckedThrowingContinuation { cont in
                    holdBox.store(cont)
                }
            }
        )

        await session.connect()
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))

        let testTask = Task { await session.runCapabilityTest() }
        for _ in 0..<40 where !holdBox.isWaiting {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(holdBox.isWaiting)

        // Disconnect and reconnect on a replacement link that is actively recording.
        session.disconnect()
        await session.connect()
        transport.lastOnFrame?(makeStatus0280Frame(recording: true, elapsedSeconds: 5))

        // Resume the suspended 3 s hold from the old link; it MUST abort and NEVER send Stop.
        holdBox.resume()
        let passed = await testTask.value
        #expect(!passed)
        #expect(!session.camera.isHardwareVerified)
        for handle in openedHandles {
            let stopFrames = handle.sentFrames.filter {
                $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
            }
            #expect(stopFrames.isEmpty)
        }
        session.disconnect()
    }

    @Test("Manual IP edit invalidates hardware evidence and persistence failures roll back cleanly")
    @MainActor
    func manualIPChangeInvalidatesEvidenceAndPersistenceFailureRollsBack() async {
        struct SaveFailure: Error, LocalizedError {
            var errorDescription: String? { "Disk full" }
        }
        final class FailingPersistence: ShowKitPersistence, @unchecked Sendable {
            var stored = ShowKit()
            var failSave = false
            func load() throws -> ShowKit { stored }
            func save(_ kit: ShowKit) throws {
                if failSave { throw SaveFailure() }
                stored = kit
            }
        }

        let transport = FakeDJIStationTransport()
        let persistence = FailingPersistence()
        let verifiedCamera = KitCamera(
            nickname: "Stage Left",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.187",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed],
            lastTestedAt: Date()
        )
        persistence.stored = ShowKit(showNetworkSSID: "Venue5G", cameras: [verifiedCamera])

        let store = StageControllerStore(
            transport: transport,
            persistence: persistence,
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        // Editing nickname/role with host: nil preserves host and hardware evidence.
        #expect(store.updateCamera(verifiedCamera.id, nickname: "Stage Left Renamed", role: "Wide", host: nil))
        #expect(store.kit.cameras.first?.isHardwareVerified == true)

        // Changing manual IP on an identity-free camera MUST clear verified evidence.
        #expect(store.updateCamera(verifiedCamera.id, nickname: "Stage Left Renamed", role: "Wide", host: "192.168.8.199"))
        #expect(store.kit.cameras.first?.lastKnownHost == "192.168.8.199")
        #expect(store.kit.cameras.first?.isHardwareVerified == false)
        #expect(store.kit.cameras.first?.lastTestedAt == nil)

        // Persistence failure on updateCamera rolls back in-memory kit and preserves lastError.
        persistence.failSave = true
        #expect(!store.updateCamera(verifiedCamera.id, nickname: "Should Fail", role: "Close-up", host: nil))
        #expect(store.kit.cameras.first?.nickname == "Stage Left Renamed")
        #expect(store.lastError?.contains("Disk full") == true)

        // Persistence failure on removeCamera rolls back in-memory kit and preserves lastError.
        #expect(!(await store.removeCamera(verifiedCamera.id, restoreAccessPoint: false)))
        #expect(store.kit.cameras.count == 1)
        #expect(store.lastError?.contains("Disk full") == true)
    }

    @Test("SessionLogStore rotates on complete UTF-8 line boundaries with multibyte names")
    func sessionLogRotatesAtUTF8LineBoundaries() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let logURL = dir.appendingPathComponent("session.log")
        let logStore = SessionLogStore(fileURL: logURL, maxBytes: 180, keepBytes: 90)

        for i in 0..<12 {
            logStore.append("cam:🎹 Café №\(i)", "status=ok emoji=🎥 line=\(i)")
        }
        logStore.flush()

        let data = try Data(contentsOf: logURL)
        let text = String(bytes: data, encoding: .utf8)
        #expect(text != nil)
        let lines = (text ?? "").split(separator: "\n")
        #expect(!lines.isEmpty)
        for line in lines {
            // Every retained line starts cleanly with an ISO-8601 year prefix (no truncated fragments).
            #expect(line.first?.isNumber == true)
            #expect(line.contains("[cam:🎹 Café"))
        }
    }

    @Test("Link health recovers from fair to good when receive error count stops climbing")
    @MainActor
    func linkHealthMeasuresDeltaReceiveErrors() async {
        let transport = FakeDJIStationTransport()
        let clock = ManualClock()
        let session = DJIStationSession(
            camera: KitCamera(
                nickname: "Pocket 3",
                family: .djiStation,
                modelName: "Osmo Pocket 3",
                lastKnownHost: "192.168.8.203"
            ),
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .milliseconds(25), staleLinkTimeout: .seconds(60)),
            now: { clock.now() },
            sleep: { _ in
                clock.advance(milliseconds: 1_000)
                try await Task.sleep(for: .milliseconds(15))
            }
        )

        await session.connect()
        transport.lastOpenedHandle?.metrics = DJIDatalinkMetrics(receivedDatagrams: 20, receiveErrors: 1, lastDatagramAge: 0.1)
        for _ in 0..<30 where session.linkMetrics.health != .fair {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.linkMetrics.health == .fair)

        // Next sample has more healthy datagrams and no NEW errors (cumulative remains 1).
        transport.lastOpenedHandle?.metrics = DJIDatalinkMetrics(receivedDatagrams: 60, receiveErrors: 1, lastDatagramAge: 0.1)
        for _ in 0..<30 where session.linkMetrics.health != .good {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.linkMetrics.health == .good)
        session.disconnect()
    }

    @Test("Late 0xDF reply on retransmitted startRecording after 0x00 ACK does not reject recording")
    @MainActor
    func lateRefusalOnRetransmitAfterAckIsIgnored() async {
        let transport = FakeDJIStationTransport()
        var sentSeqs: [UInt16] = []
        transport.onOpen = { handle, onFrame in
            handle.onSend = { seq, frame in
                guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
                sentSeqs.append(seq)
                if sentSeqs.count == 2 {
                    // Simulate live Pocket 4 Pro behavior: seq1 ACKs 0x00, then seq2 replies 0xDF
                    // ("already recording") 10 ms later, followed by 0x02/0x80 recording=true.
                    let firstSeq = sentSeqs[0]
                    let secondSeq = sentSeqs[1]
                    Task { @MainActor in
                        onFrame(makeRecordReplyFrame(seq: firstSeq, code: 0x00))
                        onFrame(makeRecordReplyFrame(seq: secondSeq, code: 0xDF))
                        onFrame(makeStatus0280Frame(recording: true, elapsedSeconds: 1))
                    }
                }
            }
        }

        let session = DJIStationSession(
            camera: KitCamera(
                nickname: "Pocket 4P",
                family: .djiStation,
                modelName: "Osmo Pocket 4 Pro",
                modelId: 0x0022,
                lastKnownHost: "192.168.8.203"
            ),
            transport: transport,
            timing: .init(retransmitDelay: .milliseconds(20), keepaliveInterval: .zero)
        )

        await session.connect()
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))
        let outcome = await session.startRecording()
        #expect(outcome == .confirmed)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 1))
        #expect(session.commandLog.contains(where: { $0.stage == "duplicateReplyIgnored" }))
        session.disconnect()
    }

    @Test("Watchdog keeps pending record link alive during transient unhealthy/stale ticks until confirmation")
    @MainActor
    func pendingRecordConfirmationDefersAutomaticReconnect() async throws {
        let transport = FakeDJIStationTransport()
        let clock = ManualClock()
        var recordSent = false
        transport.onOpen = { handle, _ in
            handle.onSend = { _, frame in
                if frame.cmdSet == 0x02 && frame.cmdId == 0x02 {
                    recordSent = true
                }
            }
        }

        let session = DJIStationSession(
            camera: KitCamera(
                nickname: "Pocket 4P",
                family: .djiStation,
                modelName: "Osmo Pocket 4 Pro",
                modelId: 0x0022,
                lastKnownHost: "192.168.8.203"
            ),
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .milliseconds(15),
                staleLinkTimeout: .seconds(5),
                reconnectDelays: [.milliseconds(10)]
            ),
            now: { clock.now() }
        )

        await session.connect()
        let handle = try #require(transport.lastOpenedHandle)
        transport.lastOnFrame?(makeStatus0280Frame(recording: false))

        let startTask = Task { @MainActor in
            await session.startRecording()
        }
        for _ in 0..<40 where !recordSent {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(recordSent)

        // Simulate transient unhealthy flow + stale heartbeat while Start confirmation is pending.
        let keepalivesBefore = handle.keepaliveCount
        handle.isFlowHealthy = false
        clock.advance(milliseconds: 6_000)
        for _ in 0..<40 where handle.keepaliveCount < keepalivesBefore + 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(handle.keepaliveCount >= keepalivesBefore + 2)
        #expect(!handle.isClosed)
        #expect(session.linkStatus.isConnected)

        // Deliver recording telemetry: pending start confirms on the preserved link.
        handle.isFlowHealthy = true
        transport.lastOnFrame?(makeStatus0280Frame(recording: true, elapsedSeconds: 1))
        let outcome = await startTask.value
        #expect(outcome == .confirmed)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 1))

        // Once no recording confirmation is pending, an unhealthy link still triggers reconnect.
        transport.reachableHosts = []
        handle.isFlowHealthy = false
        for _ in 0..<60 where !handle.isClosed {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(handle.isClosed)
        session.disconnect()
    }
}
