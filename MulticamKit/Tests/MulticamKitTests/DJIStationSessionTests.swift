import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import MulticamKit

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
    var emitFrameBeforeOpenError: Duml.Frame?
    var openErrorsRemaining: [Error] = []
    var openError: Error?
    var lastOpenedHandle: FakeDatalinkHandle?
    var lastOnFrame: (@MainActor (Duml.Frame) -> Void)?
    var onOpen: ((FakeDatalinkHandle, @escaping @MainActor (Duml.Frame) -> Void) -> Void)?
    var restoredAPCalls: [(UUID, String, Int?)] = []
    var restoreAPSucceeds = true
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
        progress("Joining \(ssid)")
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
        #expect(transport.lastOpenedHandle?.sentFrames.isEmpty == true)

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
        #expect(transport.lastOpenedHandle?.sentFrames.isEmpty == true)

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

        // Re-commissioning the same BLE peripheral must upsert, not duplicate.
        let recom = try #require(await store.addCameraByCommissioning(discovered, nickname: "Wide Updated", role: "Wide"))
        #expect(recom.camera.id == saved.camera.id)
        #expect(store.kit.cameras.count == 1)

        // Password never appears in JSON.
        let rawJSON = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(!rawJSON.contains("super-secret-passphrase"))

        // If Restore AP fails, Remove & Restore AP must retain the camera so BLE ID isn't lost.
        transport.restoreAPSucceeds = false
        let failedRemove = await store.removeCamera(saved.camera.id, restoreAccessPoint: true)
        #expect(!failedRemove)
        #expect(store.kit.cameras.count == 1)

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
}
