import Foundation
import OpenCineCore
import OpenCineDJI
import OpenCineMulticam
import Testing
@testable import StageCamKit

// MARK: - Deterministic Mock BLE Transport & Clock

private final class ZoomTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var milliseconds: Int64 = 100_000

    func now() -> MonotonicInstant {
        lock.withLock { MonotonicInstant(.milliseconds(milliseconds)) }
    }

    func advance(milliseconds delta: Int64) {
        lock.withLock { milliseconds += delta }
    }

    func advance(seconds delta: Int64) {
        advance(milliseconds: delta * 1000)
    }
}

@MainActor
private final class MockZoomLinkHandle: ZoomBTA1LinkHandle {
    let peripheralID: UUID
    var negotiatedMTU: Int = 185
    var isClosed = false
    var writtenFrames: [(characteristicUUID: String, data: Data, withResponse: Bool)] = []
    var failWritesWith: (any Error)?
    var onWrite: ((String, Data, Bool) -> Void)?

    init(peripheralID: UUID) {
        self.peripheralID = peripheralID
    }

    func writeCommand(_ data: Data, to characteristicUUID: String, withResponse: Bool) async throws {
        guard !isClosed else { throw ZoomBTA1TransportError.linkClosed }
        if let failWritesWith { throw failWritesWith }
        writtenFrames.append((characteristicUUID, data, withResponse))
        onWrite?(characteristicUUID, data, withResponse)
    }

    func readCharacteristic(_ characteristicUUID: String) async throws -> Data {
        guard !isClosed else { throw ZoomBTA1TransportError.linkClosed }
        return Data()
    }

    func close() {
        isClosed = true
    }

    var writtenCommands: [ZoomBTA1CommandKind] {
        writtenFrames.compactMap { entry in
            try? ZoomBTA1StandardCodec.decodeOutgoingCommand(entry.data).command
        }
    }
}

@MainActor
private final class MockZoomTransport: ZoomBTA1Transport {
    var connectCallCount = 0
    var failNextConnectError: (any Error)?
    var handlesByID: [UUID: MockZoomLinkHandle] = [:]
    var allCreatedHandles: [MockZoomLinkHandle] = []
    var onEventByID: [UUID: @MainActor (ZoomBTA1LinkEvent) -> Void] = [:]
    var onHandleCreated: ((MockZoomLinkHandle, @escaping @MainActor (ZoomBTA1LinkEvent) -> Void) -> Void)?

    func scanRecorders(serviceUUIDs: [String]) -> AsyncStream<ZoomBTA1ScanEvent> {
        AsyncStream { $0.finish() }
    }

    func stopScan() {}

    func connect(
        peripheralID: UUID,
        profile: ZoomBTA1GATTProfile,
        onEvent: @escaping @MainActor (ZoomBTA1LinkEvent) -> Void
    ) async throws -> any ZoomBTA1LinkHandle {
        connectCallCount += 1
        guard profile.isCommandTransmissionPermitted else {
            throw ZoomBTA1TransportError.provisionalProfileBlocked("Provisional profile blocked in transport")
        }
        if let error = failNextConnectError {
            failNextConnectError = nil
            throw error
        }
        let handle = MockZoomLinkHandle(peripheralID: peripheralID)
        handlesByID[peripheralID] = handle
        allCreatedHandles.append(handle)
        onEventByID[peripheralID] = onEvent
        onHandleCreated?(handle, onEvent)
        return handle
    }

    func pushNotification(to peripheralID: UUID, characteristicUUID: String = "0000AA02-0000-1000-8000-00805F9B34FB", data: Data) {
        onEventByID[peripheralID]?(.characteristicNotification(characteristicUUID: characteristicUUID, data: data))
    }

    func pushStatus(to peripheralID: UUID, _ status: ZoomBTA1RecorderStatus) {
        let data = ZoomBTA1StandardCodec.encodeStatusTelemetry(status)
        pushNotification(to: peripheralID, data: data)
    }

    func pushAck(
        to peripheralID: UUID,
        command: ZoomBTA1CommandKind,
        sequence: UInt8,
        status: ZoomBTA1AckStatus,
        detail: String? = nil
    ) {
        let data = ZoomBTA1StandardCodec.encodeCommandAck(
            command: command,
            sequence: sequence,
            status: status,
            detail: detail
        )
        pushNotification(to: peripheralID, data: data)
    }

    func simulateUnexpectedDisconnect(for peripheralID: UUID, reason: String? = "BLE supervision timeout") {
        handlesByID[peripheralID]?.isClosed = true
        onEventByID[peripheralID]?(.disconnected(reason: reason))
    }
}

// MARK: - Minimal DJI Mock for Mixed Wi-Fi + BLE Group Tests

@MainActor
private final class MixedTestDJIHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0xB000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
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

    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class MixedTestDJITransport: DJIStationTransport {
    var reachableHosts: Set<String> = []
    var autoConfirmHosts: Set<String> = []
    var refuseStartHosts: Set<String> = []
    var handlesByHost: [String: MixedTestDJIHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { reachableHosts.contains(host) }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        guard reachableHosts.contains(host) else {
            throw DJIStationError.cameraNotFoundOnNetwork
        }
        let handle = MixedTestDJIHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self, frame.cmdSet == 0x02, frame.cmdId == 0x02 else { return }
            let wantRec = frame.payload == [0x01]
            if wantRec && self.refuseStartHosts.contains(host) {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0xDF]
                    ))
                }
                return
            }
            if self.autoConfirmHosts.contains(host) {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                    ))
                    onFrame(makeDJIStatusFrame(recording: wantRec, elapsed: wantRec ? 1 : 0))
                }
            }
        }
        return handle
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
    func stopBLEScan() {}
    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

private func makeDJIStatusFrame(recording: Bool, elapsed: UInt16 = 0) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[29] = UInt8(elapsed & 0xFF)
    payload[30] = UInt8((elapsed >> 8) & 0xFF)
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 1,
        flags: 0x00,
        cmdSet: 0x02,
        cmdId: 0x80,
        payload: payload
    )
}

// MARK: - Test Fixtures

private let testVerifiedServiceUUID = "0000AA00-0000-1000-8000-00805F9B34FB"
private let testVerifiedWriteUUID = "0000AA01-0000-1000-8000-00805F9B34FB"
private let testVerifiedNotifyUUID = "0000AA02-0000-1000-8000-00805F9B34FB"

private func makeTestVerifiedProfile(model: ZoomRecorderModel = .h4Essential) throws -> ZoomBTA1GATTProfile {
    try ZoomBTA1GATTProfile.hardwareVerified(
        model: model,
        evidenceNote: "Unit-test synthetic wire-confirmed profile",
        serviceUUID: testVerifiedServiceUUID,
        commandWriteCharacteristicUUID: testVerifiedWriteUUID,
        telemetryNotifyCharacteristicUUID: testVerifiedNotifyUUID,
        usesWriteWithResponse: true,
        transportOpcodes: ZoomBTA1TransportOpcodes(
            handshake: [0x01, 0x00],
            statusPoll: [0x02, 0x00],
            keepalive: [0x03, 0x00],
            startRecord: [0x10, 0x01],
            stopRecord: [0x10, 0x00]
        )
    )
}

private let testVerifiedCapabilities: [CameraCapability: CapabilitySupport] = [
    .discover: .confirmed,
    .pair: .confirmed,
    .startStopRecording: .confirmed,
    .recordingState: .confirmed,
]

private let testDJIVerifiedCapabilities: [CameraCapability: CapabilitySupport] = [
    .joinShowNetwork: .confirmed,
    .startStopRecording: .confirmed,
    .recordingState: .confirmed,
]

private func makeZoomCamera(
    nickname: String = "Zoom H4e",
    modelName: String = "Zoom H4essential",
    bleID: UUID = UUID(),
    capabilities: [CameraCapability: CapabilitySupport] = [:]
) -> KitCamera {
    KitCamera(
        nickname: nickname,
        role: "Master Audio",
        family: .zoomBTA1,
        modelName: modelName,
        bleIdentifier: bleID,
        bleAdvertisedName: modelName,
        capabilities: capabilities
    )
}

@Sendable
private func instantSleep(_ duration: Duration) async throws {
    try await Task.sleep(for: .milliseconds(1))
}

// MARK: - Test Suite

@Suite("Zoom BTA-1 BLE Driver", .serialized)
struct ZoomBTA1DriverTests {

    @Test("Default H4essential and Q8n-4K profiles are provisional and block all BLE command writes")
    @MainActor
    func provisionalProfileGuardBlocksUncapturedModels() async {
        for model in ZoomRecorderModel.allCases {
            let profile = ZoomBTA1GATTProfile.defaultProfile(for: model)
            #expect(profile.evidence == .provisionalAwaitingCapture)
            #expect(profile.serviceUUID == nil)
            #expect(profile.transportOpcodes == nil)
            #expect(profile.isCommandTransmissionPermitted == false)

            let guardResult = ZoomBTA1CommandGuard.prepareCommand(
                .startRecording,
                sequence: 1,
                profile: profile,
                codec: ZoomBTA1StandardCodec()
            )
            if case .failure(.provisionalProfileBlocked) = guardResult {
                // expected
            } else {
                Issue.record("Expected provisionalProfileBlocked for \(model)")
            }
        }

        // Session with default provisional profile MUST refuse connect, start, stop, and 3 s test with zero transport traffic.
        let transport = MockZoomTransport()
        let cam = makeZoomCamera(nickname: "Q8n Provisional", modelName: "Zoom Q8n-4K")
        let session = ZoomBLEDriver(
            camera: cam,
            transport: transport,
            sleep: instantSleep,
            logStore: nil
        )
        #expect(session.resolvedModel == .q8n4K)
        #expect(session.isProtocolWireConfirmed == false)

        await session.connect()
        #expect(session.linkStatus == .disconnected)
        #expect(transport.connectCallCount == 0)
        #expect(session.lastError?.contains("provisional-awaiting-capture") == true)

        let startOutcome = await session.startRecording()
        if case .notSent = startOutcome {} else { Issue.record("Expected .notSent, got \(startOutcome)") }
        let stopOutcome = await session.stopRecording()
        if case .notSent = stopOutcome {} else { Issue.record("Expected .notSent, got \(stopOutcome)") }
        let testPassed = await session.runCapabilityTest()
        #expect(testPassed == false)
        #expect(transport.allCreatedHandles.isEmpty)
    }

    @Test("Hardware-verified profile rejects identical Start/Stop toggle opcodes, invalid/non-hex UUIDs, and legacy H4n names")
    func profileRejectsToggleOpcodes() {
        #expect(throws: ZoomBTA1ProtocolError.ambiguousToggleOpcodeRejected) {
            _ = try ZoomBTA1GATTProfile.hardwareVerified(
                model: .h4Essential,
                evidenceNote: "Bad toggle",
                serviceUUID: testVerifiedServiceUUID,
                commandWriteCharacteristicUUID: testVerifiedWriteUUID,
                telemetryNotifyCharacteristicUUID: testVerifiedNotifyUUID,
                transportOpcodes: ZoomBTA1TransportOpcodes(
                    startRecord: [0xAA, 0x01],
                    stopRecord: [0xAA, 0x01]
                )
            )
        }

        #expect(throws: ZoomBTA1ProtocolError.invalidProfile("Wire-confirmed Zoom BTA-1 profile requires valid Bluetooth 16/32/128-bit service, write, and notify UUIDs.")) {
            _ = try ZoomBTA1GATTProfile.hardwareVerified(
                model: .q8n4K,
                evidenceNote: "Missing UUID",
                serviceUUID: "   ",
                commandWriteCharacteristicUUID: testVerifiedWriteUUID,
                telemetryNotifyCharacteristicUUID: testVerifiedNotifyUUID,
                transportOpcodes: ZoomBTA1TransportOpcodes(
                    startRecord: [0x10, 0x01],
                    stopRecord: [0x10, 0x00]
                )
            )
        }

        // Non-hex UUID MUST be rejected before it could ever reach CBUUID(string:).
        #expect(ZoomBTA1GATTProfile.isValidBluetoothUUID("0000ZB02-0000-1000-8000-00805F9B34FB") == false)
        #expect(ZoomBTA1GATTProfile.isValidBluetoothUUID("180F") == true)
        #expect(ZoomBTA1GATTProfile.isValidBluetoothUUID(testVerifiedServiceUUID) == true)
        #expect(throws: ZoomBTA1ProtocolError.invalidProfile("Wire-confirmed Zoom BTA-1 profile requires valid Bluetooth 16/32/128-bit service, write, and notify UUIDs.")) {
            _ = try ZoomBTA1GATTProfile.hardwareVerified(
                model: .h4Essential,
                evidenceNote: "Non-hex UUID",
                serviceUUID: "0000ZB00-0000-1000-8000-00805F9B34FB",
                commandWriteCharacteristicUUID: testVerifiedWriteUUID,
                telemetryNotifyCharacteristicUUID: testVerifiedNotifyUUID,
                transportOpcodes: ZoomBTA1TransportOpcodes(
                    startRecord: [0x10, 0x01],
                    stopRecord: [0x10, 0x00]
                )
            )
        }

        // Legacy Zoom H4n / H4n Pro lack a BTA-1 port and must resolve to .unknown, not .h4Essential.
        #expect(ZoomRecorderModel.resolve(advertisedName: "Zoom H4n Pro") == .unknown)
        #expect(ZoomRecorderModel.resolve(advertisedName: "H4n") == .unknown)
        #expect(ZoomRecorderModel.resolve(advertisedName: "Zoom H4essential") == .h4Essential)
        #expect(ZoomRecorderModel.resolve(advertisedName: "Q8n-4K") == .q8n4K)
    }

    @Test("Standard codec decodes full telemetry, preserves unknown fields, and rejects bad checksums")
    func codecRoundTripAndIntegrity() throws {
        let codec = ZoomBTA1StandardCodec()
        let input = ZoomBTA1RecorderStatus(
            recording: .recording(elapsedSeconds: 412),
            batteryPercent: 78,
            isCharging: false,
            isExternalPower: false,
            batteryMilliVolts: 2920,
            mediaState: .ready,
            storageFreeMB: 28_400,
            storageTotalMB: 30_500,
            recordRemainingSeconds: 18_600,
            firmware: "1.20",
            audioLevels: AudioChannelLevel(leftDBFS: -12.5, rightDBFS: nil)
        )
        let encoded = ZoomBTA1StandardCodec.encodeStatusTelemetry(input, sequence: 7)
        let decoded = try codec.decodeNotification(encoded)
        #expect(decoded == .status(input))

        // Unknown fields stay nil / .unknown (never coerced to 0 or .stopped).
        let unknownStatus = ZoomBTA1RecorderStatus(recording: .unknown, mediaState: .unknown)
        let encodedUnknown = ZoomBTA1StandardCodec.encodeStatusTelemetry(unknownStatus)
        let decodedUnknown = try codec.decodeNotification(encodedUnknown)
        if case .status(let parsed) = decodedUnknown {
            #expect(parsed.recording == .unknown)
            #expect(parsed.batteryPercent == nil)
            #expect(parsed.storageFreeMB == nil)
            #expect(parsed.recordRemainingSeconds == nil)
        } else {
            Issue.record("Expected status event")
        }

        // Flip one payload bit -> CRC-8 must reject with invalidChecksum.
        var corrupted = [UInt8](encoded)
        corrupted[8] ^= 0x01
        #expect(throws: ZoomBTA1ProtocolError.invalidChecksum) {
            _ = try codec.decodeNotification(Data(corrupted))
        }

        // Non-ZB magic bytes return .unrecognized without throwing.
        let alien = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03, 0x04])
        #expect(try codec.decodeNotification(alien) == .unrecognized(alien))
    }

    @Test("Telemetry parsing updates battery, media, timer, audio meters, and preserves unknown state on malformed frames")
    @MainActor
    func telemetryParsingAndMalformedFrameSafety() async throws {
        let clock = ZoomTestClock()
        let transport = MockZoomTransport()
        let bleID = UUID()
        let profile = try makeTestVerifiedProfile(model: .h4Essential)
        let session = ZoomBTA1Session(
            camera: makeZoomCamera(bleID: bleID),
            transport: transport,
            profile: profile,
            timing: .init(keepaliveInterval: .zero),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )

        await session.connect()
        #expect(session.linkStatus.isConnected)
        // Fresh connect MUST start with `.unknown` recording state.
        #expect(session.telemetry.recording == .unknown)

        // Malformed BLE frame MUST NOT coerce `.unknown` to `.stopped`.
        transport.pushNotification(to: bleID, data: Data([0x5A, 0x42, 0x01, 0x82, 0x00, 0x00, 0x02, 0x01, 0x00, 0x00]))
        #expect(session.telemetry.recording == .unknown)

        // Push confirmed recording telemetry with battery, SD media, firmware, and audio levels.
        transport.pushStatus(to: bleID, ZoomBTA1RecorderStatus(
            recording: .recording(elapsedSeconds: 42),
            batteryPercent: 85,
            isCharging: false,
            batteryMilliVolts: 3010,
            mediaState: .ready,
            storageFreeMB: 12_000,
            storageTotalMB: 32_000,
            recordRemainingSeconds: 7_200,
            firmware: "1.10",
            audioLevels: AudioChannelLevel(leftDBFS: -14.0, rightDBFS: -18.5)
        ))

        #expect(session.telemetry.recording == .recording(elapsedSeconds: 42))
        #expect(session.recordingEpoch == 1)
        #expect(session.telemetry.batteryPercent == 85)
        #expect(session.telemetry.batteryMilliVolts == 3010)
        #expect(session.mediaState == .ready)
        #expect(session.telemetry.storageFreeMB == 12_000)
        #expect(session.telemetry.storageTotalMB == 32_000)
        #expect(session.telemetry.recordRemainingSeconds == 7_200)
        #expect(session.telemetry.firmware == "1.10")
        #expect(session.audioLevels == AudioChannelLevel(leftDBFS: -14.0, rightDBFS: -18.5))

        // Out-of-phase elapsed jitter (42 -> 41) stays monotonic and NEVER bumps recordingEpoch.
        transport.pushStatus(to: bleID, ZoomBTA1RecorderStatus(recording: .recording(elapsedSeconds: 41)))
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 42))
        #expect(session.recordingEpoch == 1)

        // Battery drain over 120 s (85% -> 81%) computes observed ETA cleanly.
        clock.advance(seconds: 120)
        transport.pushStatus(to: bleID, ZoomBTA1RecorderStatus(batteryPercent: 81, isCharging: false))
        #expect(session.telemetry.batteryPercent == 81)
        #expect(session.telemetry.batteryEstimatedMinutesRemaining != nil)

        session.disconnect()
    }

    @Test("Unknown state stays isolated and blocks Start/Stop; explicit Start and Stop send distinct opcodes only")
    @MainActor
    func unknownStateIsolationAndExplicitStartStop() async throws {
        let clock = ZoomTestClock()
        let transport = MockZoomTransport()
        let bleID = UUID()
        let profile = try makeTestVerifiedProfile(model: .q8n4K)

        transport.onHandleCreated = { handle, onEvent in
            handle.onWrite = { _, data, _ in
                guard let decoded = try? ZoomBTA1StandardCodec.decodeOutgoingCommand(data) else { return }
                switch decoded.command {
                case .startRecording:
                    Task { @MainActor in
                        onEvent(.characteristicNotification(
                            characteristicUUID: testVerifiedNotifyUUID,
                            data: ZoomBTA1StandardCodec.encodeCommandAck(command: .startRecording, sequence: decoded.sequence, status: .accepted)
                        ))
                        onEvent(.characteristicNotification(
                            characteristicUUID: testVerifiedNotifyUUID,
                            data: ZoomBTA1StandardCodec.encodeStatusTelemetry(ZoomBTA1RecorderStatus(recording: .recording(elapsedSeconds: 1)))
                        ))
                    }
                case .stopRecording:
                    Task { @MainActor in
                        onEvent(.characteristicNotification(
                            characteristicUUID: testVerifiedNotifyUUID,
                            data: ZoomBTA1StandardCodec.encodeCommandAck(command: .stopRecording, sequence: decoded.sequence, status: .accepted)
                        ))
                        onEvent(.characteristicNotification(
                            characteristicUUID: testVerifiedNotifyUUID,
                            data: ZoomBTA1StandardCodec.encodeStatusTelemetry(ZoomBTA1RecorderStatus(recording: .stopped))
                        ))
                    }
                default:
                    break
                }
            }
        }

        let session = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "Q8n Wide", modelName: "Zoom Q8n-4K", bleID: bleID),
            transport: transport,
            profile: profile,
            timing: .init(keepaliveInterval: .zero),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )

        await session.connect()
        // Wait deterministically for the async connect handshake/statusPoll task to finish before clearing baseline log.
        let handle = try #require(transport.handlesByID[bleID])
        for _ in 0..<400 where !handle.writtenCommands.contains(.statusPoll) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(handle.writtenCommands.contains(.statusPoll))
        handle.writtenFrames.removeAll()

        // While `.unknown`, BOTH startRecording and stopRecording MUST refuse with ZERO BLE writes.
        if case .refused = await session.startRecording() {} else { Issue.record("Start in unknown must be refused") }
        if case .refused = await session.stopRecording() {} else { Issue.record("Stop in unknown must be refused") }
        #expect(handle.writtenFrames.isEmpty)

        // Confirm `.stopped`, then explicit Stop is a no-op (zero writes), explicit Start sends ONLY Start.
        transport.pushStatus(to: bleID, ZoomBTA1RecorderStatus(recording: .stopped))
        #expect(await session.stopRecording() == .confirmed)
        #expect(handle.writtenFrames.isEmpty)

        #expect(await session.startRecording() == .confirmed)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 1))
        #expect(handle.writtenCommands == [.startRecording])
        let startWire = try ZoomBTA1StandardCodec.decodeOutgoingCommand(handle.writtenFrames[0].data)
        #expect(startWire.opcodeBytes == [0x10, 0x01])

        // Already recording -> Start is idempotent (zero additional writes).
        #expect(await session.startRecording() == .confirmed)
        #expect(handle.writtenCommands == [.startRecording])

        // Explicit Stop sends ONLY Stop bytes (distinct from Start).
        #expect(await session.stopRecording() == .confirmed)
        #expect(session.telemetry.recording == .stopped)
        #expect(handle.writtenCommands == [.startRecording, .stopRecording])
        let stopWire = try ZoomBTA1StandardCodec.decodeOutgoingCommand(handle.writtenFrames[1].data)
        #expect(stopWire.opcodeBytes == [0x10, 0x00])
        #expect(startWire.opcodeBytes != stopWire.opcodeBytes)

        session.disconnect()
    }

    @Test("Disconnect and unexpected BLE drop NEVER send Stop Recording, and reconnect restores rolling state")
    @MainActor
    func disconnectAndLinkDropNeverStopRecording() async throws {
        let clock = ZoomTestClock()
        let transport = MockZoomTransport()
        let bleID = UUID()
        let profile = try makeTestVerifiedProfile(model: .h4Essential)
        let session = ZoomBTA1Session(
            camera: makeZoomCamera(bleID: bleID),
            transport: transport,
            profile: profile,
            timing: .init(
                keepaliveInterval: .zero,
                reconnectDelays: [.milliseconds(1), .milliseconds(1)]
            ),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )

        await session.connect()
        transport.pushStatus(to: bleID, ZoomBTA1RecorderStatus(recording: .recording(elapsedSeconds: 30)))
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 30))

        let firstHandle = try #require(transport.handlesByID[bleID])
        // Simulate unexpected BLE drop while recording -> MUST NOT send Stop, immediately leaves `.connected`, resets to `.unknown`, auto-reconnects.
        transport.simulateUnexpectedDisconnect(for: bleID)
        #expect(session.linkStatus == .reconnecting(attempt: 1, maxAttempts: 2))
        #expect(session.telemetry.recording == .unknown)
        #expect(firstHandle.writtenCommands.contains(.stopRecording) == false)

        // Allow bounded reconnect task to complete.
        for _ in 0..<50 where !session.linkStatus.isConnected {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(session.linkStatus.isConnected)
        #expect(transport.connectCallCount == 2)
        // Still `.unknown` after reconnect until recorder confirms it is still rolling!
        #expect(session.telemetry.recording == .unknown)

        // Recorder pushes live status confirming it never stopped rolling.
        transport.pushStatus(to: bleID, ZoomBTA1RecorderStatus(recording: .recording(elapsedSeconds: 45)))
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 45))

        // Explicit operator disconnect() while recording MUST also send ZERO Stop commands!
        session.disconnect()
        #expect(session.linkStatus == .disconnected)
        #expect(session.telemetry.recording == .unknown)
        for handle in transport.allCreatedHandles {
            #expect(handle.writtenCommands.contains(.stopRecording) == false)
        }
    }

    @Test("Independent 3-second hardware verification gate confirms capabilities and guards against mid-hold BLE drop")
    @MainActor
    func capabilityVerificationGateAndMidHoldSafety() async throws {
        let clock = ZoomTestClock()
        let transport = MockZoomTransport()
        let bleID = UUID()
        let profile = try makeTestVerifiedProfile(model: .h4Essential)

        transport.onHandleCreated = { handle, onEvent in
            handle.onWrite = { _, data, _ in
                guard let decoded = try? ZoomBTA1StandardCodec.decodeOutgoingCommand(data) else { return }
                if decoded.command == .startRecording || decoded.command == .stopRecording {
                    let isStart = decoded.command == .startRecording
                    Task { @MainActor in
                        onEvent(.characteristicNotification(
                            characteristicUUID: testVerifiedNotifyUUID,
                            data: ZoomBTA1StandardCodec.encodeCommandAck(command: decoded.command, sequence: decoded.sequence, status: .accepted)
                        ))
                        onEvent(.characteristicNotification(
                            characteristicUUID: testVerifiedNotifyUUID,
                            data: ZoomBTA1StandardCodec.encodeStatusTelemetry(ZoomBTA1RecorderStatus(
                                recording: isStart ? .recording(elapsedSeconds: 1) : .stopped,
                                batteryPercent: 92,
                                mediaState: .ready,
                                storageFreeMB: 16_000,
                                recordRemainingSeconds: 9_000,
                                firmware: "1.20"
                            ))
                        ))
                    }
                }
            }
        }

        var updatedCamera: KitCamera?
        let session = ZoomBTA1Session(
            camera: makeZoomCamera(bleID: bleID, capabilities: [:]),
            transport: transport,
            profile: profile,
            onCameraUpdated: { updatedCamera = $0 },
            timing: .init(keepaliveInterval: .zero, capabilityTestHold: .milliseconds(5)),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )

        #expect(session.camera.isHardwareVerified == false)
        await session.connect()
        transport.pushStatus(to: bleID, ZoomBTA1RecorderStatus(recording: .stopped, batteryPercent: 92, mediaState: .ready, storageFreeMB: 16_000, firmware: "1.20"))

        let verified = await session.runCapabilityTest()
        #expect(verified == true)
        #expect(session.camera.isHardwareVerified == true)
        #expect(session.camera.support(for: .startStopRecording) == .confirmed)
        #expect(session.camera.support(for: .recordingState) == .confirmed)
        #expect(session.camera.support(for: .battery) == .confirmed)
        #expect(session.camera.support(for: .storage) == .confirmed)
        #expect(session.camera.firmwareWhenTested == "1.20")
        #expect(updatedCamera?.isHardwareVerified == true)

        // Mid-hold drop test: a second unverified session drops during the 3 s hold -> MUST NOT send Stop on reconnect!
        let dropID = UUID()
        let dropTransport = MockZoomTransport()
        dropTransport.onHandleCreated = { handle, onEvent in
            handle.onWrite = { _, data, _ in
                guard let decoded = try? ZoomBTA1StandardCodec.decodeOutgoingCommand(data),
                      decoded.command == .startRecording
                else { return }
                Task { @MainActor in
                    onEvent(.characteristicNotification(
                        characteristicUUID: testVerifiedNotifyUUID,
                        data: ZoomBTA1StandardCodec.encodeCommandAck(command: .startRecording, sequence: decoded.sequence, status: .accepted)
                    ))
                    onEvent(.characteristicNotification(
                        characteristicUUID: testVerifiedNotifyUUID,
                        data: ZoomBTA1StandardCodec.encodeStatusTelemetry(ZoomBTA1RecorderStatus(recording: .recording(elapsedSeconds: 1)))
                    ))
                }
            }
        }
        let dropHold = Duration.milliseconds(50)
        let dropSession = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "Drop H4e", bleID: dropID, capabilities: [:]),
            transport: dropTransport,
            profile: profile,
            timing: .init(wireTimeout: .zero, keepaliveInterval: .zero, reconnectDelays: [], capabilityTestHold: dropHold),
            now: { clock.now() },
            sleep: { duration in
                if duration == dropHold {
                    await MainActor.run {
                        dropTransport.simulateUnexpectedDisconnect(for: dropID)
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(1))
                }
            },
            logStore: nil
        )
        await dropSession.connect()
        dropTransport.pushStatus(to: dropID, ZoomBTA1RecorderStatus(recording: .stopped))
        let dropVerified = await dropSession.runCapabilityTest()
        #expect(dropVerified == false)
        #expect(dropSession.camera.isHardwareVerified == false)
        for h in dropTransport.allCreatedHandles {
            #expect(h.writtenCommands.contains(.stopRecording) == false)
        }

        session.disconnect()
        dropSession.disconnect()
    }

    @Test("Heterogeneous DJI Wi-Fi + Zoom BTA-1 BLE group control enforces 3 s gate, unknown isolation, partial-failure isolation, and take-bound Stop All")
    @MainActor
    func heterogeneousGroupControlAlongsideDJI() async throws {
        let clock = ZoomTestClock()
        let djiTransport = MixedTestDJITransport()
        djiTransport.reachableHosts = ["192.168.8.10", "192.168.8.11"]
        djiTransport.autoConfirmHosts = ["192.168.8.10"]
        djiTransport.refuseStartHosts = ["192.168.8.11"]

        let djiGoodCam = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.10",
            capabilities: testDJIVerifiedCapabilities
        )
        let djiFailCam = KitCamera(
            nickname: "Pocket 3 Fail",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.11",
            capabilities: testDJIVerifiedCapabilities
        )
        let djiGood = DJIStationSession(
            camera: djiGoodCam,
            transport: djiTransport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )
        let djiFail = DJIStationSession(
            camera: djiFailCam,
            transport: djiTransport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )

        let zoomTransport = MockZoomTransport()
        let zoomGoodID = UUID()
        let zoomUnverifiedID = UUID()
        let zoomUnknownID = UUID()
        let zoomRefuseID = UUID()
        let profile = try makeTestVerifiedProfile(model: .h4Essential)

        zoomTransport.onHandleCreated = { handle, onEvent in
            handle.onWrite = { _, data, _ in
                guard let decoded = try? ZoomBTA1StandardCodec.decodeOutgoingCommand(data) else { return }
                if handle.peripheralID == zoomRefuseID && decoded.command == .startRecording {
                    Task { @MainActor in
                        onEvent(.characteristicNotification(
                            characteristicUUID: testVerifiedNotifyUUID,
                            data: ZoomBTA1StandardCodec.encodeCommandAck(
                                command: .startRecording,
                                sequence: decoded.sequence,
                                status: .noMedia,
                                detail: "No SD card"
                            )
                        ))
                    }
                    return
                }
                if decoded.command == .startRecording || decoded.command == .stopRecording {
                    let isStart = decoded.command == .startRecording
                    Task { @MainActor in
                        onEvent(.characteristicNotification(
                            characteristicUUID: testVerifiedNotifyUUID,
                            data: ZoomBTA1StandardCodec.encodeCommandAck(command: decoded.command, sequence: decoded.sequence, status: .accepted)
                        ))
                        onEvent(.characteristicNotification(
                            characteristicUUID: testVerifiedNotifyUUID,
                            data: ZoomBTA1StandardCodec.encodeStatusTelemetry(ZoomBTA1RecorderStatus(
                                recording: isStart ? .recording(elapsedSeconds: 1) : .stopped,
                                mediaState: .ready
                            ))
                        ))
                    }
                }
            }
        }

        let zoomGood = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "Zoom H4e Master", bleID: zoomGoodID, capabilities: testVerifiedCapabilities),
            transport: zoomTransport,
            profile: profile,
            timing: .init(keepaliveInterval: .zero),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )
        let zoomUnverified = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "Zoom Unverified", bleID: zoomUnverifiedID, capabilities: [:]),
            transport: zoomTransport,
            profile: profile,
            timing: .init(keepaliveInterval: .zero),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )
        let zoomUnknown = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "Zoom Unknown", bleID: zoomUnknownID, capabilities: testVerifiedCapabilities),
            transport: zoomTransport,
            profile: profile,
            timing: .init(keepaliveInterval: .zero),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )
        let zoomRefuse = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "Zoom No-SD", bleID: zoomRefuseID, capabilities: testVerifiedCapabilities),
            transport: zoomTransport,
            profile: profile,
            timing: .init(keepaliveInterval: .zero),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )
        // Even if capabilities were somehow forced `.confirmed`, a provisional profile MUST remain excluded.
        let zoomProvisionalForced = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "Zoom Provisional", modelName: "Zoom Q8n-4K", bleID: UUID(), capabilities: testVerifiedCapabilities),
            transport: zoomTransport,
            timing: .init(keepaliveInterval: .zero),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )

        // Connect DJI Wi-Fi sessions and Zoom BLE sessions concurrently.
        await djiGood.connect()
        await djiFail.connect()
        await zoomGood.connect()
        await zoomUnverified.connect()
        await zoomUnknown.connect()
        await zoomRefuse.connect()

        djiTransport.onFrameByHost["192.168.8.10"]?(makeDJIStatusFrame(recording: false))
        djiTransport.onFrameByHost["192.168.8.11"]?(makeDJIStatusFrame(recording: false))
        zoomTransport.pushStatus(to: zoomGoodID, ZoomBTA1RecorderStatus(recording: .stopped, mediaState: .ready))
        zoomTransport.pushStatus(to: zoomUnverifiedID, ZoomBTA1RecorderStatus(recording: .stopped, mediaState: .ready))
        // zoomUnknown receives NO status frame -> stays `.unknown`.
        zoomTransport.pushStatus(to: zoomRefuseID, ZoomBTA1RecorderStatus(recording: .stopped, mediaState: .ready))

        // Wait deterministically for every connected Zoom session's async handshake/statusPoll task to settle before clearing logs.
        let connectedHandles = zoomTransport.allCreatedHandles
        for _ in 0..<400 where !connectedHandles.allSatisfy({ $0.writtenCommands.contains(.statusPoll) }) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(connectedHandles.allSatisfy { $0.writtenCommands.contains(.statusPoll) })
        for handle in connectedHandles {
            handle.writtenFrames.removeAll()
        }

        let sessions: [any GroupRecordableSession] = [
            djiGood, djiFail, zoomGood, zoomUnverified, zoomUnknown, zoomRefuse, zoomProvisionalForced,
        ]

        let startResult = await GroupRecordCoordinator.startAll(sessions: sessions, now: clock.now())
        #expect(Set(startResult.confirmedCameraIDs) == Set([djiGood.cameraID, zoomGood.cameraID]))
        #expect(Set(startResult.failedCameraIDs) == Set([djiFail.cameraID, zoomRefuse.cameraID]))
        #expect(Set(startResult.exclusions.map(\.id)) == Set([zoomUnverified.cameraID, zoomUnknown.cameraID, zoomProvisionalForced.cameraID]))

        // Partial failures on djiFail and zoomRefuse MUST NEVER stop rolling djiGood or zoomGood!
        #expect(djiGood.telemetry.recording.isConfirmedRecording)
        #expect(zoomGood.telemetry.recording.isConfirmedRecording)
        let djiGoodStopFrames = djiTransport.handlesByHost["192.168.8.10"]?.sentFrames.filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
        } ?? []
        #expect(djiGoodStopFrames.isEmpty)
        #expect(zoomTransport.handlesByID[zoomGoodID]?.writtenCommands.contains(.stopRecording) == false)

        // Excluded Zoom units MUST have received ZERO Start or Stop frames.
        #expect(zoomTransport.handlesByID[zoomUnverifiedID]?.writtenCommands.isEmpty == true)
        #expect(zoomTransport.handlesByID[zoomUnknownID]?.writtenCommands.isEmpty == true)

        // Prepare Stop All across rolling DJI + Zoom; simulate Zoom take change -> stale plan MUST send nothing!
        let stalePlan = try #require(GroupRecordCoordinator.prepareStopAll(sessions: [djiGood, zoomGood], now: clock.now()))
        #expect(Set(stalePlan.targetCameraIDs) == Set([djiGood.cameraID, zoomGood.cameraID]))

        // Zoom stops and starts a NEW take while Stop All dialog is open -> recordingEpoch advances.
        zoomTransport.pushStatus(to: zoomGoodID, ZoomBTA1RecorderStatus(recording: .stopped, mediaState: .ready))
        zoomTransport.pushStatus(to: zoomGoodID, ZoomBTA1RecorderStatus(recording: .recording(elapsedSeconds: 1), mediaState: .ready))
        let rejectedStop = await GroupRecordCoordinator.confirmStopAll(stalePlan, sessions: [djiGood, zoomGood], now: clock.now())
        #expect(rejectedStop == nil)
        #expect(zoomTransport.handlesByID[zoomGoodID]?.writtenCommands.contains(.stopRecording) == false)

        // Fresh Stop All plan confirms both DJI Wi-Fi and Zoom BLE cleanly.
        let freshPlan = try #require(GroupRecordCoordinator.prepareStopAll(sessions: [djiGood, zoomGood], now: clock.now()))
        let stopResult = try #require(await GroupRecordCoordinator.confirmStopAll(freshPlan, sessions: [djiGood, zoomGood], now: clock.now()))
        #expect(Set(stopResult.confirmedCameraIDs) == Set([djiGood.cameraID, zoomGood.cameraID]))
        #expect(djiGood.telemetry.recording.isConfirmedStopped)
        #expect(zoomGood.telemetry.recording.isConfirmedStopped)

        djiGood.disconnect()
        djiFail.disconnect()
        zoomGood.disconnect()
        zoomUnverified.disconnect()
        zoomUnknown.disconnect()
        zoomRefuse.disconnect()
    }

    @Test("Stale recording telemetry expires to unknown without sending Stop, and ACK-only/timeout/drop outcomes never fabricate state")
    @MainActor
    func staleTelemetryAndUncertainCommandOutcomes() async throws {
        let clock = ZoomTestClock()
        let transport = MockZoomTransport()
        let bleID = UUID()
        let profile = try makeTestVerifiedProfile(model: .h4Essential)

        // 1) Stale recording telemetry expires to `.unknown` (never `.stopped`, zero Stop commands).
        let staleSession = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "Stale H4e", bleID: bleID),
            transport: transport,
            profile: profile,
            timing: .init(
                keepaliveInterval: .milliseconds(5),
                staleTelemetryTimeout: .seconds(10)
            ),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )
        await staleSession.connect()
        transport.pushStatus(to: bleID, ZoomBTA1RecorderStatus(recording: .recording(elapsedSeconds: 12)))
        #expect(staleSession.telemetry.recording == .recording(elapsedSeconds: 12))

        // Standard SIG battery and firmware events update telemetry cleanly.
        transport.onEventByID[bleID]?(.standardBatteryPercent(67))
        transport.onEventByID[bleID]?(.standardFirmwareRevision("1.30"))
        #expect(staleSession.telemetry.batteryPercent == 67)
        #expect(staleSession.telemetry.firmware == "1.30")

        clock.advance(seconds: 15)
        for _ in 0..<40 where staleSession.telemetry.recording != .unknown {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(staleSession.telemetry.recording == .unknown)
        #expect(transport.handlesByID[bleID]?.writtenCommands.contains(.stopRecording) == false)
        staleSession.disconnect()

        // 2) ACK accepted without telemetry confirmation -> .acceptedUnconfirmed, state stays `.stopped`.
        let ackOnlyID = UUID()
        let ackTransport = MockZoomTransport()
        ackTransport.onHandleCreated = { handle, onEvent in
            handle.onWrite = { _, data, _ in
                guard let decoded = try? ZoomBTA1StandardCodec.decodeOutgoingCommand(data),
                      decoded.command == .startRecording
                else { return }
                Task { @MainActor in
                    onEvent(.characteristicNotification(
                        characteristicUUID: testVerifiedNotifyUUID,
                        data: ZoomBTA1StandardCodec.encodeCommandAck(command: .startRecording, sequence: decoded.sequence, status: .accepted)
                    ))
                }
            }
        }
        let ackClock = ZoomTestClock()
        let ackSession = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "AckOnly H4e", bleID: ackOnlyID),
            transport: ackTransport,
            profile: profile,
            timing: .init(readbackTimeout: .milliseconds(50), keepaliveInterval: .zero),
            now: { ackClock.now() },
            sleep: { _ in
                ackClock.advance(milliseconds: 20)
                try await Task.sleep(for: .milliseconds(1))
            },
            logStore: nil
        )
        await ackSession.connect()
        ackTransport.pushStatus(to: ackOnlyID, ZoomBTA1RecorderStatus(recording: .stopped))
        let ackOutcome = await ackSession.startRecording()
        #expect(ackOutcome == .acceptedUnconfirmed)
        #expect(ackSession.telemetry.recording == .stopped)
        ackSession.disconnect()

        // 3) No ACK and no telemetry -> .timedOut; state never fabricated.
        let timeoutID = UUID()
        let timeoutTransport = MockZoomTransport()
        let timeoutClock = ZoomTestClock()
        let timeoutSession = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "Timeout H4e", bleID: timeoutID),
            transport: timeoutTransport,
            profile: profile,
            timing: .init(readbackTimeout: .milliseconds(40), keepaliveInterval: .zero),
            now: { timeoutClock.now() },
            sleep: { _ in
                timeoutClock.advance(milliseconds: 25)
                try await Task.sleep(for: .milliseconds(1))
            },
            logStore: nil
        )
        await timeoutSession.connect()
        timeoutTransport.pushStatus(to: timeoutID, ZoomBTA1RecorderStatus(recording: .stopped))
        let timeoutOutcome = await timeoutSession.startRecording()
        #expect(timeoutOutcome == .timedOut)
        #expect(timeoutSession.telemetry.recording == .stopped)
        timeoutSession.disconnect()
    }

    @Test("Adversarial regressions: synchronous ACK/NACK before write returns, recorder error isolation, rolling media-full Stop All, premature hold stop, stale error clear, and wireTimeout")
    @MainActor
    func adversarialRegressionGuards() async throws {
        let profile = try makeTestVerifiedProfile(model: .h4Essential)

        // 1) Synchronous NACK arriving inside writeCommand BEFORE writeCommand returns MUST NOT be dropped.
        let syncID = UUID()
        let syncTransport = MockZoomTransport()
        syncTransport.onHandleCreated = { handle, onEvent in
            handle.onWrite = { _, data, _ in
                guard let decoded = try? ZoomBTA1StandardCodec.decodeOutgoingCommand(data),
                      decoded.command == .startRecording
                else { return }
                // Delivered synchronously inside writeCommand (whitespace-only detail collapses to nil -> uses status description).
                onEvent(.characteristicNotification(
                    characteristicUUID: testVerifiedNotifyUUID,
                    data: ZoomBTA1StandardCodec.encodeCommandAck(
                        command: .startRecording,
                        sequence: decoded.sequence,
                        status: .writeProtected,
                        detail: "   "
                    )
                ))
            }
        }
        let syncSession = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "SyncNACK H4e", bleID: syncID),
            transport: syncTransport,
            profile: profile,
            timing: .init(readbackTimeout: .seconds(2), keepaliveInterval: .zero),
            sleep: instantSleep,
            logStore: nil
        )
        await syncSession.connect()
        syncTransport.pushStatus(to: syncID, ZoomBTA1RecorderStatus(recording: .stopped, mediaState: .ready))
        let syncOutcome = await syncSession.startRecording()
        #expect(syncOutcome == .refused("SD card write-protected"))
        syncSession.disconnect()

        // 2) Recorder error excludes errored Zoom without bricking Stop All for rolling DJI;
        //    AND mediaState == .full while actively rolling STILL allows Stop All to stop the rolling Zoom!
        let clock = ZoomTestClock()
        let djiTransport = MixedTestDJITransport()
        djiTransport.reachableHosts = ["192.168.8.20"]
        djiTransport.autoConfirmHosts = ["192.168.8.20"]
        let djiRolling = DJIStationSession(
            camera: KitCamera(
                nickname: "Pocket 4P",
                family: .djiStation,
                modelName: "Osmo Pocket 4 Pro",
                lastKnownHost: "192.168.8.20",
                capabilities: testDJIVerifiedCapabilities
            ),
            transport: djiTransport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )
        let zoomErrorID = UUID()
        let zoomFullRollingID = UUID()
        let groupZoomTransport = MockZoomTransport()
        groupZoomTransport.onHandleCreated = { handle, onEvent in
            handle.onWrite = { _, data, _ in
                guard let decoded = try? ZoomBTA1StandardCodec.decodeOutgoingCommand(data),
                      decoded.command == .stopRecording
                else { return }
                Task { @MainActor in
                    onEvent(.characteristicNotification(
                        characteristicUUID: testVerifiedNotifyUUID,
                        data: ZoomBTA1StandardCodec.encodeCommandAck(command: .stopRecording, sequence: decoded.sequence, status: .accepted)
                    ))
                    onEvent(.characteristicNotification(
                        characteristicUUID: testVerifiedNotifyUUID,
                        data: ZoomBTA1StandardCodec.encodeStatusTelemetry(ZoomBTA1RecorderStatus(recording: .stopped, mediaState: .full))
                    ))
                }
            }
        }
        let zoomErrored = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "Zoom Errored", bleID: zoomErrorID, capabilities: testVerifiedCapabilities),
            transport: groupZoomTransport,
            profile: profile,
            timing: .init(keepaliveInterval: .milliseconds(5), staleTelemetryTimeout: .seconds(10)),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )
        let zoomFullRolling = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "Zoom Full Rolling", bleID: zoomFullRollingID, capabilities: testVerifiedCapabilities),
            transport: groupZoomTransport,
            profile: profile,
            timing: .init(keepaliveInterval: .zero),
            now: { clock.now() },
            sleep: instantSleep,
            logStore: nil
        )

        await djiRolling.connect()
        await zoomErrored.connect()
        await zoomFullRolling.connect()
        djiTransport.onFrameByHost["192.168.8.20"]?(makeDJIStatusFrame(recording: true, elapsed: 20))
        groupZoomTransport.pushStatus(to: zoomErrorID, ZoomBTA1RecorderStatus(hasRecordingError: true))
        groupZoomTransport.pushStatus(to: zoomFullRollingID, ZoomBTA1RecorderStatus(recording: .recording(elapsedSeconds: 20), mediaState: .full))

        let stopPlan = try #require(GroupRecordCoordinator.prepareStopAll(sessions: [djiRolling, zoomErrored, zoomFullRolling], now: clock.now()))
        #expect(Set(stopPlan.targetCameraIDs) == Set([djiRolling.cameraID, zoomFullRolling.cameraID]))
        #expect(stopPlan.exclusions.map(\.id) == [zoomErrored.cameraID])

        let stopResult = try #require(await GroupRecordCoordinator.confirmStopAll(stopPlan, sessions: [djiRolling, zoomErrored, zoomFullRolling], now: clock.now()))
        #expect(Set(stopResult.confirmedCameraIDs) == Set([djiRolling.cameraID, zoomFullRolling.cameraID]))
        #expect(djiRolling.telemetry.recording.isConfirmedStopped)
        #expect(zoomFullRolling.telemetry.recording.isConfirmedStopped)

        // Stale timeout clears hasRecorderError cleanly on zoomErrored.
        clock.advance(seconds: 15)
        for _ in 0..<40 where zoomErrored.multicamSnapshot(at: clock.now()).recording.isKnown {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(zoomErrored.multicamSnapshot(at: clock.now()).recording.isKnown == false)

        djiRolling.disconnect()
        zoomErrored.disconnect()
        zoomFullRolling.disconnect()

        // 3) Premature self-stop during 3-second capability hold MUST fail verification without marking verified.
        let earlyID = UUID()
        let earlyTransport = MockZoomTransport()
        earlyTransport.onHandleCreated = { handle, onEvent in
            handle.onWrite = { _, data, _ in
                guard let decoded = try? ZoomBTA1StandardCodec.decodeOutgoingCommand(data),
                      decoded.command == .startRecording
                else { return }
                Task { @MainActor in
                    onEvent(.characteristicNotification(
                        characteristicUUID: testVerifiedNotifyUUID,
                        data: ZoomBTA1StandardCodec.encodeCommandAck(command: .startRecording, sequence: decoded.sequence, status: .accepted)
                    ))
                    onEvent(.characteristicNotification(
                        characteristicUUID: testVerifiedNotifyUUID,
                        data: ZoomBTA1StandardCodec.encodeStatusTelemetry(ZoomBTA1RecorderStatus(recording: .recording(elapsedSeconds: 1)))
                    ))
                }
            }
        }
        let earlyHold = Duration.milliseconds(50)
        let earlySession = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "EarlyStop H4e", bleID: earlyID, capabilities: [:]),
            transport: earlyTransport,
            profile: profile,
            timing: .init(wireTimeout: .zero, keepaliveInterval: .zero, capabilityTestHold: earlyHold),
            sleep: { duration in
                if duration == earlyHold {
                    await MainActor.run {
                        earlyTransport.pushStatus(to: earlyID, ZoomBTA1RecorderStatus(recording: .stopped))
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(1))
                }
            },
            logStore: nil
        )
        await earlySession.connect()
        earlyTransport.pushStatus(to: earlyID, ZoomBTA1RecorderStatus(recording: .stopped))
        let earlyPassed = await earlySession.runCapabilityTest()
        #expect(earlyPassed == false)
        #expect(earlySession.camera.isHardwareVerified == false)
        #expect(earlySession.camera.support(for: .startStopRecording) == .notWorking)
        #expect(earlyTransport.handlesByID[earlyID]?.writtenCommands.contains(.stopRecording) == false)
        earlySession.disconnect()

        // 4) Stalled ATT Write Response triggers timing.wireTimeout -> .timedOut and clears isCommandInFlight.
        let stalledID = UUID()
        let stalledTransport = StalledWriteZoomTransport()
        let stalledSession = ZoomBTA1Session(
            camera: makeZoomCamera(nickname: "Stalled H4e", bleID: stalledID),
            transport: stalledTransport,
            profile: profile,
            timing: .init(readbackTimeout: .seconds(5), wireTimeout: .milliseconds(15), keepaliveInterval: .zero),
            sleep: { duration in
                try await Task.sleep(for: duration)
            },
            logStore: nil
        )
        await stalledSession.connect()
        stalledTransport.pushStatus(ZoomBTA1RecorderStatus(recording: .stopped))
        let stalledOutcome = await stalledSession.startRecording()
        #expect(stalledOutcome == .timedOut)
        #expect(stalledSession.isCommandInFlight == false)
        #expect(stalledSession.telemetry.recording == .stopped)
        stalledSession.disconnect()
    }
}

@MainActor
private final class StalledWriteHandle: ZoomBTA1LinkHandle {
    let peripheralID: UUID
    var negotiatedMTU: Int = 185
    var isClosed = false

    init(peripheralID: UUID) { self.peripheralID = peripheralID }

    func writeCommand(_ data: Data, to characteristicUUID: String, withResponse: Bool) async throws {
        // Simulate an ATT Write Response that never returns until cancelled.
        try await Task.sleep(for: .seconds(60))
    }

    func readCharacteristic(_ characteristicUUID: String) async throws -> Data { Data() }
    func close() { isClosed = true }
}

@MainActor
private final class StalledWriteZoomTransport: ZoomBTA1Transport {
    private var onEvent: (@MainActor (ZoomBTA1LinkEvent) -> Void)?

    func scanRecorders(serviceUUIDs: [String]) -> AsyncStream<ZoomBTA1ScanEvent> {
        AsyncStream { $0.finish() }
    }
    func stopScan() {}
    func connect(
        peripheralID: UUID,
        profile: ZoomBTA1GATTProfile,
        onEvent: @escaping @MainActor (ZoomBTA1LinkEvent) -> Void
    ) async throws -> any ZoomBTA1LinkHandle {
        self.onEvent = onEvent
        return StalledWriteHandle(peripheralID: peripheralID)
    }

    func pushStatus(_ status: ZoomBTA1RecorderStatus) {
        let data = ZoomBTA1StandardCodec.encodeStatusTelemetry(status)
        onEvent?(.characteristicNotification(characteristicUUID: testVerifiedNotifyUUID, data: data))
    }
}
