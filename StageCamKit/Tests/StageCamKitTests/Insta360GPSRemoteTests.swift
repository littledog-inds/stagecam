import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Deterministic Test Doubles

@MainActor
private final class MockInsta360PeripheralTransport: Insta360BLEPeripheralTransport {
    var bluetoothState: Insta360BluetoothState = .poweredOn
    private(set) var isAdvertising = false
    var onEvent: (@MainActor (Insta360PeripheralEvent) -> Void)?

    private(set) var startAdvertisingCalls: [String] = []
    private(set) var stopAdvertisingCount = 0
    private(set) var sentNotifications: [(centralID: UUID, data: Data)] = []
    var shouldAcceptNotifications = true
    var onNotificationSent: (@MainActor (UUID, Data) -> Void)?

    func startAdvertising(remoteName: String) {
        startAdvertisingCalls.append(remoteName)
        guard bluetoothState == .poweredOn else {
            isAdvertising = false
            onEvent?(.advertisingFailed(bluetoothState.userFacingReason))
            return
        }
        isAdvertising = true
        onEvent?(.advertisingStarted)
    }

    func stopAdvertising() {
        stopAdvertisingCount += 1
        isAdvertising = false
    }

    @discardableResult
    func sendNotification(_ data: Data, to centralID: UUID) -> Bool {
        guard shouldAcceptNotifications else { return false }
        sentNotifications.append((centralID: centralID, data: data))
        onNotificationSent?(centralID, data)
        return true
    }

    func simulateSubscribe(_ centralID: UUID, identifier: String? = nil) {
        onEvent?(.centralSubscribed(centralID: centralID))
        if let identifier, let pkt = Insta360CE80Protocol.makeCameraIdentifierPacket(identifier) {
            onEvent?(.receivedCameraWrite(centralID: centralID, data: pkt))
        }
    }

    func simulateBluetoothState(_ state: Insta360BluetoothState) {
        bluetoothState = state
        onEvent?(.bluetoothStateChanged(state))
        if state == .poweredOn, !startAdvertisingCalls.isEmpty {
            isAdvertising = true
            onEvent?(.advertisingStarted)
        }
    }

    func simulateUnsubscribe(_ centralID: UUID) {
        onEvent?(.centralUnsubscribed(centralID: centralID))
    }

    func simulateCameraWrite(_ data: Data, from centralID: UUID) {
        onEvent?(.receivedCameraWrite(centralID: centralID, data: data))
    }
}

private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Duration = .seconds(100)

    func now() -> MonotonicInstant {
        lock.withLock { MonotonicInstant(current) }
    }

    func advance(by delta: Duration) {
        lock.withLock { current += delta }
    }
}

@MainActor
private final class MinimalDJIDatalink: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0x2000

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
private final class MinimalDJITransport: DJIStationTransport {
    var reachableHost: String
    var handle: MinimalDJIDatalink?
    var onFrame: (@MainActor (Duml.Frame) -> Void)?

    init(host: String) { self.reachableHost = host }

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { host == reachableHost }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let link = MinimalDJIDatalink(host: host)
        self.handle = link
        self.onFrame = onFrame
        link.onSend = { seq, frame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0x02 else { return }
            let wantRec = frame.payload == [0x01]
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                ))
                var payload = [UInt8](repeating: 0, count: 58)
                payload[0] = wantRec ? 0x81 : 0x01
                payload[29] = wantRec ? 1 : 0
                payload[57] = 0x01
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
                    flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
                ))
            }
        }
        return link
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

private func makeGO3SCamera(
    nickname: String = "GO 3S Piano",
    advertisedName: String? = nil,
    verified: Bool = false
) -> KitCamera {
    let caps: [CameraCapability: CapabilitySupport] = verified
        ? [.pair: .confirmed, .startStopRecording: .confirmed, .recordingState: .confirmed]
        : [:]
    return KitCamera(
        nickname: nickname,
        role: "Overhead",
        family: .insta360GPSRemote,
        modelName: "Insta360 GO 3S",
        bleAdvertisedName: advertisedName,
        capabilities: caps
    )
}

// MARK: - Test Suite

@Suite("Chunk 3 Insta360 GO 3S CE80 GPS Remote", .serialized)
struct Insta360GPSRemoteTests {

    // MARK: 1. Wire Packet Encoding, Decoding & Malformed Frame Resilience

    @Test("CE80 outbound command builders and button sequence wrapping match wire format")
    func outboundCommandPacketsAndSequence() {
        #expect(Insta360CE80Protocol.serviceUUIDString == "CE80")
        #expect(Insta360CE80Protocol.writeCharacteristicUUIDString == "CE81")
        #expect(Insta360CE80Protocol.notifyCharacteristicUUIDString == "CE82")
        #expect(Insta360CE80Protocol.infoCharacteristicUUIDString == "CE83")
        #expect(Insta360CE80Protocol.remoteInfoPacket() == Data([0x01, 0x02]))

        #expect(
            Insta360CE80Protocol.shutterTogglePacket(sequence: 0x00)
                == Data([0xFC, 0xEF, 0xFE, 0x86, 0x00, 0x03, 0x01, 0x02, 0x00])
        )
        #expect(
            Insta360CE80Protocol.shutterTogglePacket(sequence: 0x04)
                == Data([0xFC, 0xEF, 0xFE, 0x86, 0x04, 0x03, 0x01, 0x02, 0x00])
        )
        #expect(
            Insta360CE80Protocol.modeButtonPacket(sequence: 0x02)
                == Data([0xFC, 0xEF, 0xFE, 0x86, 0x02, 0x03, 0x01, 0x01, 0x00])
        )
        #expect(
            Insta360CE80Protocol.screenTogglePacket(sequence: 0x06)
                == Data([0xFC, 0xEF, 0xFE, 0x86, 0x06, 0x03, 0x01, 0x00, 0x00])
        )
        #expect(
            Insta360CE80Protocol.powerOffPacket(sequence: 0x08)
                == Data([0xFC, 0xEF, 0xFE, 0x86, 0x08, 0x03, 0x01, 0x00, 0x03])
        )

        var seq = Insta360ButtonSequence(initialValue: 0xFE)
        seq.didSend()
        #expect(seq.value == 0x00)
        seq.didSend()
        #expect(seq.value == 0x02)
        seq.reset()
        #expect(seq.value == 0x00)
    }

    @Test("CE81 parser decodes timer, idle modes, battery, identifier, heartbeat, and rejects malformed frames")
    func inboundCE81PacketParsingAndMalformedResilience() throws {
        // 1. Confirmed active recording timer (.HH:MM:SS, .MM:SS, REC HH:MM:SS)
        let dotTimer = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:01:23"))
        let dotUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(dotTimer))
        #expect(dotUpdate.isRecording == true)
        #expect(dotUpdate.elapsedSeconds == 83)

        let shortTimer = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".02:05 BAT:78%"))
        let shortUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(shortTimer))
        #expect(shortUpdate.isRecording == true)
        #expect(shortUpdate.elapsedSeconds == 125)
        #expect(shortUpdate.batteryPercent == 78)

        let recPrefixTimer = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "REC 00:00:09"))
        let recUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(recPrefixTimer))
        #expect(recUpdate.isRecording == true)
        #expect(recUpdate.elapsedSeconds == 9)

        // 2. Confirmed idle mode displays (video, photo, timelapse)
        let idleVideo = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30"))
        let idleVideoUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(idleVideo))
        #expect(idleVideoUpdate.isRecording == false)
        #expect(idleVideoUpdate.cameraMode == .video)

        let idlePhoto = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "72MP|MEGA"))
        let idlePhotoUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(idlePhoto))
        #expect(idlePhotoUpdate.isRecording == false)
        #expect(idlePhotoUpdate.cameraMode == .photo)

        let idleTimelapse = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30 TIMELAPSE"))
        let idleTLUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(idleTimelapse))
        #expect(idleTLUpdate.isRecording == false)
        #expect(idleTLUpdate.cameraMode == .timelapse)

        // 3. Remaining runtime (no leading dot) and numeric remaining count MUST stay isRecording == nil
        let remainingRuntime = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "01:45:00"))
        let remUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(remainingRuntime))
        #expect(remUpdate.isRecording == nil)
        #expect(remUpdate.remainingText == "01:45:00")

        let remainingCount = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "00999"))
        let countUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(remainingCount))
        #expect(countUpdate.isRecording == nil)
        #expect(countUpdate.remainingText == "00999")

        // 4. Camera identifier (0x07), battery (0x12), and opaque heartbeat (0x02)
        let idFrame = try #require(Insta360CE80Protocol.makeCameraIdentifierPacket("AB12CD"))
        #expect(Insta360CE80Protocol.parseCameraPacket(idFrame) == .cameraIdentifier("AB12CD"))
        #expect(Insta360CE80Protocol.cameraIdentifierString(from: "GO 3S AB12CD") == "AB12CD")
        #expect(Insta360CE80Protocol.cameraIdentifierString(from: "short") == nil)

        let battFrame = try #require(Insta360CE80Protocol.makeCameraBatteryPacket(percent: 64))
        let battUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(battFrame))
        #expect(battUpdate.isRecording == nil)
        #expect(battUpdate.batteryPercent == 64)

        let hbFrame = try #require(Insta360CE80Protocol.makeCameraHeartbeatPacket())
        #expect(Insta360CE80Protocol.parseCameraPacket(hbFrame) == .heartbeat(messageType: 0x02, flag: 0x00))

        // 5. Malformed frames: empty, truncated, wrong magic, length mismatch, invalid clock, bad bytes
        #expect(Insta360CE80Protocol.parseCameraPacket(Data()) == nil)
        #expect(Insta360CE80Protocol.parseCameraPacket(Data([0xFE, 0xEF, 0xFE])) == nil)
        #expect(Insta360CE80Protocol.parseCameraPacket(Data([0xFC, 0xEF, 0xFE, 0x10, 0x80, 0x05, 1, 2, 3, 4, 0x41])) == nil)
        // Truncated (header claims 10 bytes, only 6 provided)
        #expect(Insta360CE80Protocol.parseCameraPacket(Data([0xFE, 0xEF, 0xFE, 0x10, 0x80, 0x0A, 1, 2, 3, 4, 0x41, 0x42])) == nil)
        // Trailing garbage byte beyond declared length
        var withTrailing = dotTimer
        withTrailing.append(0xFF)
        #expect(Insta360CE80Protocol.parseCameraPacket(withTrailing) == nil)
        // Invalid clock seconds (65)
        let badClock = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:65"))
        #expect(Insta360CE80Protocol.parseStatusUpdate(badClock)?.isRecording == nil)
        // Ambiguous mixed frames with invalid/conflicting recording markers MUST stay unknown (never idle!)
        let malformedMixed1 = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "REC 00:00:65 4K|30"))
        let mixedUpdate1 = try #require(Insta360CE80Protocol.parseStatusUpdate(malformedMixed1))
        #expect(mixedUpdate1.isRecording == nil)
        #expect(mixedUpdate1.hasAmbiguousRecordingEvidence == true)
        let malformedMixed2 = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:65 4K|30"))
        #expect(Insta360CE80Protocol.parseStatusUpdate(malformedMixed2)?.isRecording == nil)
        let malformedMixed3 = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "REC 4K|30"))
        #expect(Insta360CE80Protocol.parseStatusUpdate(malformedMixed3)?.isRecording == nil)
        let malformedMixed4 = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "VIDEO RECORDING"))
        #expect(Insta360CE80Protocol.parseStatusUpdate(malformedMixed4)?.isRecording == nil)
        let malformedMixed5 = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "RECORDING 4K|30"))
        #expect(Insta360CE80Protocol.parseStatusUpdate(malformedMixed5)?.isRecording == nil)
        let unknownExtraWord = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "ERROR 4K|30"))
        #expect(Insta360CE80Protocol.parseStatusUpdate(unknownExtraWord)?.isRecording == nil)
        // Conflicting recording timer text and conflicting mode combinations MUST stay unknown.
        let errorRec = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "ERROR REC 00:00:05"))
        let errorRecUpdate = try #require(Insta360CE80Protocol.parseStatusUpdate(errorRec))
        #expect(errorRecUpdate.isRecording == nil)
        #expect(errorRecUpdate.hasAmbiguousRecordingEvidence == true)
        let notRec = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "NOT REC 00:00:05"))
        #expect(Insta360CE80Protocol.parseStatusUpdate(notRec)?.isRecording == nil)
        let photoTimelapse = try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "PHOTO TIMELAPSE"))
        #expect(Insta360CE80Protocol.parseStatusUpdate(photoTimelapse)?.isRecording == nil)
        // Control byte in display text rejected
        let badControlText = Data([0xFE, 0xEF, 0xFE, 0x10, 0x80, 0x06, 0x01, 0x00, 0x00, 0x00, 0x07, 0x41])
        #expect(Insta360CE80Protocol.parseCameraPacket(badControlText) == nil)
        // Battery > 100 rejected
        let badBattery = Data([0xFE, 0xEF, 0xFE, 0x12, 0x00, 0x01, 105])
        #expect(Insta360CE80Protocol.parseCameraPacket(badBattery) == nil)
    }

    // MARK: 2. Unknown-State Safety (Zero Blind Toggles!)

    @Test("Unknown-state safety refuses Start and Stop with zero toggle packets sent")
    @MainActor
    func unknownStateRefusesStartAndStopWithoutSendingToggle() async throws {
        let transport = MockInsta360PeripheralTransport()
        let central = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: true),
            transport: transport,
            timing: .init(heartbeatInterval: .zero)
        )

        await session.connect()
        transport.simulateSubscribe(central)

        // Connected, but NO CE81 status packet yet -> recording MUST remain `.unknown`.
        #expect(session.linkStatus.isConnected)
        #expect(session.telemetry.recording == .unknown)

        // Start MUST refuse without sending any BLE notification.
        let startUnknown = await session.startRecording()
        if case .notSent = startUnknown {} else {
            Issue.record("Expected .notSent when starting in .unknown state, got \(startUnknown)")
        }
        #expect(transport.sentNotifications.isEmpty)

        // Stop MUST refuse without sending any BLE notification.
        let stopUnknown = await session.stopRecording()
        if case .notSent = stopUnknown {} else {
            Issue.record("Expected .notSent when stopping in .unknown state, got \(stopUnknown)")
        }
        #expect(transport.sentNotifications.isEmpty)

        // Remaining runtime & heartbeat packets MUST NOT promote state out of `.unknown`.
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraHeartbeatPacket()), from: central)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "01:30:00")), from: central)
        #expect(session.telemetry.recording == .unknown)
        if case .notSent = await session.startRecording() {} else {
            Issue.record("Remaining runtime must not make camera eligible for Start")
        }
        #expect(transport.sentNotifications.isEmpty)

        // Once confirmed stopped, Stop MUST refuse with zero toggle packets.
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: central)
        #expect(session.telemetry.recording == .stopped)
        if case .notSent = await session.stopRecording() {} else {
            Issue.record("Expected .notSent when stopping an already stopped camera")
        }
        #expect(transport.sentNotifications.isEmpty)

        // Once confirmed recording, Start MUST refuse with zero toggle packets.
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:03")), from: central)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 3))
        if case .notSent = await session.startRecording() {} else {
            Issue.record("Expected .notSent when starting an already recording camera")
        }
        #expect(transport.sentNotifications.isEmpty)

        session.disconnect()
    }

    @Test("Timed-out toggle transitions to .unknown, engages cooldown, and backpressure preserves sequence")
    @MainActor
    func timeoutTransitionsToUnknownAndBackpressureDoesNotAdvanceSequence() async throws {
        let transport = MockInsta360PeripheralTransport()
        let clock = ManualClock()
        let central = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: true),
            transport: transport,
            timing: .init(
                commandConfirmationTimeout: .milliseconds(50),
                heartbeatInterval: .zero,
                postUncertainToggleCooldown: .seconds(2),
                pollInterval: .milliseconds(10)
            ),
            now: { clock.now() },
            sleep: { delta in
                clock.advance(by: delta)
                await Task.yield()
            }
        )

        await session.connect()
        transport.simulateSubscribe(central)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: central)
        #expect(session.telemetry.recording == .stopped)

        // Backpressure returns .notSent and does NOT consume sequence 0x00.
        transport.shouldAcceptNotifications = false
        let busyOutcome = await session.startRecording()
        if case .notSent = busyOutcome {} else {
            Issue.record("Expected .notSent on backpressure, got \(busyOutcome)")
        }
        #expect(transport.sentNotifications.isEmpty)

        // Re-enable delivery: first accepted packet still uses sequence 0x00, then times out with no reply.
        transport.shouldAcceptNotifications = true
        let timedOut = await session.startRecording()
        #expect(timedOut == .timedOut)
        #expect(transport.sentNotifications.count == 1)
        #expect(transport.sentNotifications[0].data == Insta360CE80Protocol.shutterTogglePacket(sequence: 0x00))
        // After an unconfirmed toggle, state MUST become `.unknown`!
        #expect(session.telemetry.recording == .unknown)

        // Even if an idle packet lands immediately inside cooldown, rapid retry is blocked until cooldown elapses.
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: central)
        let cooldownBlocked = await session.startRecording()
        if case .notSent = cooldownBlocked {} else {
            Issue.record("Expected cooldown to block rapid retry, got \(cooldownBlocked)")
        }
        #expect(transport.sentNotifications.count == 1)

        session.disconnect()
    }

    // MARK: 3. Confirmed Timer Telemetry Transitions

    @Test("Confirmed telemetry transitions: .unknown -> .stopped -> .recording(elapsedSeconds) -> .stopped")
    @MainActor
    func confirmedTimerTelemetryTransitions() async throws {
        let transport = MockInsta360PeripheralTransport()
        let central = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: true),
            transport: transport,
            timing: .init(
                commandConfirmationTimeout: .seconds(5),
                heartbeatInterval: .zero,
                pollInterval: .milliseconds(5)
            )
        )

        await session.connect()
        transport.simulateSubscribe(central)
        #expect(session.telemetry.recording == .unknown)

        // Idle mode packet confirms `.stopped` and mode `.video`.
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: central)
        #expect(session.telemetry.recording == .stopped)
        #expect(session.cameraMode == .video)

        // Auto-respond to Start toggle with one trailing idle packet, then a confirmed recording timer.
        var toggleCount = 0
        transport.onNotificationSent = { [weak transport] peer, _ in
            toggleCount += 1
            let currentToggle = toggleCount
            Task { @MainActor in
                if currentToggle == 1 {
                    // Trailing idle packet buffered before camera processed Start: must NOT fail Start.
                    if let trailingIdle = Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30") {
                        transport?.simulateCameraWrite(trailingIdle, from: peer)
                    }
                    await Task.yield()
                    if let timer1 = Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:01") {
                        transport?.simulateCameraWrite(timer1, from: peer)
                    }
                } else if currentToggle == 2 {
                    // Trailing timer packet buffered before camera processed Stop: must NOT abort Stop.
                    if let trailingRec = Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:06") {
                        transport?.simulateCameraWrite(trailingRec, from: peer)
                    }
                    await Task.yield()
                    if let stopped = Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30") {
                        transport?.simulateCameraWrite(stopped, from: peer)
                    }
                }
            }
        }

        let startOutcome = await session.startRecording()
        #expect(startOutcome == .confirmed)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 1))
        let takeEpoch = session.recordingEpoch
        #expect(takeEpoch == 1)

        // Subsequent timer updates advance elapsed monotonically without bumping recordingEpoch.
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:05")), from: central)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 5))
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:04")), from: central)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 5))
        #expect(session.recordingEpoch == takeEpoch)

        // Stop toggle confirms `.stopped` and advances button sequence from 0x00 -> 0x02.
        let stopOutcome = await session.stopRecording()
        #expect(stopOutcome == .confirmed)
        #expect(session.telemetry.recording == .stopped)
        #expect(transport.sentNotifications.count == 2)
        #expect(transport.sentNotifications[0].data == Insta360CE80Protocol.shutterTogglePacket(sequence: 0x00))
        #expect(transport.sentNotifications[1].data == Insta360CE80Protocol.shutterTogglePacket(sequence: 0x02))

        session.disconnect()
    }

    // MARK: 4. Disconnect-Never-Stops & Telemetry Staleness

    @Test("Disconnect, unsubscribe, and telemetry staleness transition to .unknown and NEVER send stop")
    @MainActor
    func disconnectAndStalenessNeverSendStop() async throws {
        let transport = MockInsta360PeripheralTransport()
        let clock = ManualClock()
        let central = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: true),
            transport: transport,
            timing: .init(
                telemetryStaleTimeout: .seconds(6),
                heartbeatInterval: .zero
            ),
            now: { clock.now() }
        )

        await session.connect()
        transport.simulateSubscribe(central)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:10")), from: central)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 10))

        // 1. Opaque 0x02 heartbeats MUST NOT keep recording status fresh indefinitely.
        clock.advance(by: .seconds(4))
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraHeartbeatPacket()), from: central)
        session.evaluateStaleness()
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 10))

        clock.advance(by: .seconds(3)) // 7 s since last 0x10 recording status
        session.evaluateStaleness()
        #expect(session.telemetry.recording == .unknown)
        #expect(transport.sentNotifications.isEmpty)

        // 2. Unexpected BLE unsubscribe while recording -> `.unknown` and ZERO stop commands sent!
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:20")), from: central)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 20))
        transport.simulateUnsubscribe(central)
        #expect(session.telemetry.recording == .unknown)
        #expect(!session.linkStatus.isConnected)
        #expect(transport.sentNotifications.isEmpty)

        // 3. Explicit local `disconnect()` while recording -> `.unknown` and ZERO stop commands sent!
        transport.simulateSubscribe(central)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:30")), from: central)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 30))
        session.disconnect()
        #expect(session.telemetry.recording == .unknown)
        #expect(session.linkStatus == .disconnected)
        #expect(transport.sentNotifications.isEmpty)
    }

    @Test("Expected camera identifier gates connection, telemetry, and control until CE81 0x07 matches")
    @MainActor
    func expectedCameraIdentifierGatesControlAndRejectsStrayPeer() async throws {
        let transport = MockInsta360PeripheralTransport()
        let wrongCentral = UUID()
        let rightCentral = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(advertisedName: "GO 3S AB12CD", verified: true),
            transport: transport,
            timing: .init(heartbeatInterval: .zero)
        )

        await session.connect()
        // Subscribe without 0x07 identifier: MUST NOT become connected or accept idle status!
        transport.simulateSubscribe(wrongCentral)
        #expect(!session.linkStatus.isConnected)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: wrongCentral)
        #expect(session.telemetry.recording == .unknown)
        if case .notSent = await session.startRecording() {} else {
            Issue.record("Unverified peer must never accept Start")
        }
        #expect(transport.sentNotifications.isEmpty)

        // Mismatched 0x07 identifier permanently rejects wrongCentral.
        let wrongIDPacket = try #require(Insta360CE80Protocol.makeCameraIdentifierPacket("ZZ9999"))
        transport.simulateCameraWrite(wrongIDPacket, from: wrongCentral)
        #expect(!session.linkStatus.isConnected)
        #expect(session.telemetry.recording == .unknown)
        #expect(session.lastError?.contains("ZZ9999") == true)

        // Matching 0x07 identifier for rightCentral binds control cleanly.
        transport.simulateSubscribe(rightCentral)
        #expect(!session.linkStatus.isConnected)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraIdentifierPacket("AB12CD")), from: rightCentral)
        #expect(session.linkStatus.isConnected)
        #expect(session.discoveredCameraIdentifier == "AB12CD")

        // Unsubscribe clears discoveredCameraIdentifier.
        transport.simulateUnsubscribe(rightCentral)
        #expect(session.discoveredCameraIdentifier == nil)
        #expect(!session.linkStatus.isConnected)
        #expect(transport.sentNotifications.isEmpty)

        session.disconnect()
    }

    // MARK: 5. Generation-Bound 3-Second Capability Test

    @Test("3-second capability test requires confirmed .stopped, marks verified on pass, and aborts without late Stop on mid-hold disconnect")
    @MainActor
    func capabilityTestGatingPassingAndMidHoldDisconnectSafety() async throws {
        let transport = MockInsta360PeripheralTransport()
        let central = UUID()
        var updatedCameras: [KitCamera] = []
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: false),
            transport: transport,
            onCameraUpdated: { updatedCameras.append($0) },
            timing: .init(
                commandConfirmationTimeout: .seconds(5),
                heartbeatInterval: .zero,
                capabilityTestHold: .milliseconds(20),
                pollInterval: .milliseconds(5)
            ),
            sleep: { _ in await Task.yield() }
        )

        // Refuses when disconnected.
        #expect(await session.runCapabilityTest() == false)
        #expect(transport.sentNotifications.isEmpty)

        await session.connect()
        transport.simulateSubscribe(central)

        // Refuses when recording state is `.unknown`.
        #expect(await session.runCapabilityTest() == false)
        #expect(transport.sentNotifications.isEmpty)

        // Confirm stopped, wire camera auto-replies -> passing 3 s test marks hardware verified!
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30 BAT:91%")), from: central)
        var isCamRecording = false
        transport.onNotificationSent = { [weak transport] peer, _ in
            isCamRecording.toggle()
            let nextText = isCamRecording ? ".00:00:01" : "4K|30"
            Task { @MainActor in
                if let pkt = Insta360CE80Protocol.makeCameraDisplayPacket(text: nextText) {
                    transport?.simulateCameraWrite(pkt, from: peer)
                }
            }
        }

        let passed = await session.runCapabilityTest()
        #expect(passed == true)
        #expect(session.camera.isHardwareVerified)
        #expect(session.camera.support(for: .pair) == .confirmed)
        #expect(session.camera.support(for: .startStopRecording) == .confirmed)
        #expect(session.camera.support(for: .recordingState) == .confirmed)
        #expect(session.camera.support(for: .battery) == .confirmed)
        #expect(session.camera.lastTestedAt != nil)
        #expect(updatedCameras.last?.isHardwareVerified == true)
        #expect(transport.sentNotifications.count == 2)

        // Now test mid-hold disconnect + reconnect on a new generation -> MUST NOT send a late Stop!
        let dropTransport = MockInsta360PeripheralTransport()
        let peer1 = UUID()
        let peer2 = UUID()
        let dropSession = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: false),
            transport: dropTransport,
            timing: .init(
                commandConfirmationTimeout: .seconds(5),
                heartbeatInterval: .zero,
                capabilityTestHold: .milliseconds(30),
                pollInterval: .milliseconds(5)
            ),
            sleep: { delta in
                // Trigger disconnect + reconnect ONLY during the capabilityTestHold sleep.
                if delta == .milliseconds(30) {
                    await MainActor.run {
                        dropTransport.simulateUnsubscribe(peer1)
                        dropTransport.simulateSubscribe(peer2)
                        if let rec = Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:02") {
                            dropTransport.simulateCameraWrite(rec, from: peer2)
                        }
                    }
                } else {
                    await Task.yield()
                }
            }
        )

        await dropSession.connect()
        dropTransport.simulateSubscribe(peer1)
        dropTransport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: peer1)
        dropTransport.onNotificationSent = { [weak dropTransport] peer, _ in
            Task { @MainActor in
                if let pkt = Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:01") {
                    dropTransport?.simulateCameraWrite(pkt, from: peer)
                }
            }
        }

        let dropResult = await dropSession.runCapabilityTest()
        #expect(dropResult == false)
        // Exactly ONE notification (the initial Start); ZERO late Stop packets sent on the new link!
        #expect(dropTransport.sentNotifications.count == 1)

        session.disconnect()
        dropSession.disconnect()
    }

    // MARK: 6. Opt-In GPS Payload Encoding & Strict Default-Off Gate

    @Test("GPS packets are never sent unless explicitly enabled, and encode valid NMEA GPRMC frames when enabled")
    @MainActor
    func optInGPSPacketEncodingAndGate() async throws {
        let transport = MockInsta360PeripheralTransport()
        let central = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: true),
            transport: transport,
            timing: .init(heartbeatInterval: .zero)
        )

        // Default MUST be off.
        #expect(session.isGPSInjectionEnabled == false)

        await session.connect()
        transport.simulateSubscribe(central)

        let timestamp = Date(timeIntervalSince1970: 1_766_361_600) // 2025-12-22 00:00:00 UTC
        let sample = try #require(LocationSample(
            timestampUTC: timestamp,
            latitude: 37.33182,
            longitude: -122.03118,
            altitudeMeters: 15.0,
            horizontalAccuracyMeters: 5.0,
            speedMetersPerSecond: 10.0,
            courseDegrees: 90.5
        ))

        // Strictly blocked while opt-in is false -> zero packets sent.
        #expect(session.sendGPSFix(sample) == false)
        #expect(transport.sentNotifications.isEmpty)

        // Explicitly opt in -> valid CE82 0x83 NMEA $GPRMC packet transmitted.
        session.isGPSInjectionEnabled = true
        #expect(session.sendGPSFix(sample) == true)
        #expect(transport.sentNotifications.count == 1)

        let packet = transport.sentNotifications[0].data
        #expect(Insta360CE80Protocol.isGPSPayloadPacket(packet))
        #expect(!Insta360CE80Protocol.isGPSPayloadPacket(Insta360CE80Protocol.shutterTogglePacket()))
        let decodedSentence = try #require(Insta360CE80Protocol.decodeGPSLocationSentence(from: packet))
        #expect(decodedSentence.hasPrefix("$GPRMC,000000.00,A,3719.9092,N,12201.8708,W,19.44,90.5,221225,,,A*"))
        #expect(decodedSentence.hasSuffix("\r\n"))

        // Opting back out immediately halts transmission.
        session.isGPSInjectionEnabled = false
        #expect(session.sendGPSFix(sample) == false)
        #expect(transport.sentNotifications.count == 1)

        // Boundary degree carry: 32.9999999 MUST format as 3300.0000 (NEVER 3260.0000).
        let boundarySample = try #require(LocationSample(
            timestampUTC: timestamp,
            latitude: 32.9999999,
            longitude: -117.9999999
        ))
        let boundaryPacket = try #require(Insta360CE80Protocol.gpsLocationPacket(sample: boundarySample))
        let boundaryNMEA = try #require(Insta360CE80Protocol.decodeGPSLocationSentence(from: boundaryPacket))
        #expect(boundaryNMEA.contains(",3300.0000,N,11800.0000,W,"))

        session.disconnect()
    }

    // MARK: 7. Multi-Vendor Group Start All & Confirmed Stop All

    @Test("Insta360 GO 3S participates safely alongside DJI in GroupRecordCoordinator Start All and confirmed Stop All")
    @MainActor
    func multiVendorGroupStartAllAndConfirmedStopAll() async throws {
        let djiTransport = MinimalDJITransport(host: "192.168.8.10")
        let djiCam = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.10",
            capabilities: [
                .joinShowNetwork: .confirmed,
                .startStopRecording: .confirmed,
                .recordingState: .confirmed,
            ]
        )
        let djiSession = DJIStationSession(
            camera: djiCam,
            transport: djiTransport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let instaTransport = MockInsta360PeripheralTransport()
        let instaCentral = UUID()
        let instaSession = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: true),
            transport: instaTransport,
            timing: .init(
                commandConfirmationTimeout: .seconds(5),
                heartbeatInterval: .zero,
                pollInterval: .milliseconds(5)
            )
        )

        await djiSession.connect()
        await instaSession.connect()
        instaTransport.simulateSubscribe(instaCentral)

        // Seed DJI as confirmed stopped, leave Insta360 as `.unknown`.
        var djiIdlePayload = [UInt8](repeating: 0, count: 58)
        djiIdlePayload[0] = 0x01
        djiIdlePayload[57] = 0x01
        djiTransport.onFrame?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
            flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: djiIdlePayload
        ))

        let allSessions: [any GroupRecordableSession] = [djiSession, instaSession]

        // 1. Start All while GO 3S is `.unknown`: DJI starts; GO 3S is excluded with ZERO toggles sent!
        let firstStart = await GroupRecordCoordinator.startAll(sessions: allSessions)
        #expect(firstStart.confirmedCameraIDs == [djiCam.id])
        #expect(firstStart.exclusions.map(\.id) == [instaSession.cameraID])
        #expect(instaTransport.sentNotifications.isEmpty)

        // 2. Now GO 3S reports idle (`4K|30`) -> Start All starts ONLY GO 3S and skips already-rolling DJI!
        instaTransport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: instaCentral)
        var instaIsRec = false
        instaTransport.onNotificationSent = { [weak instaTransport] peer, _ in
            instaIsRec.toggle()
            let text = instaIsRec ? ".00:00:01" : "4K|30"
            Task { @MainActor in
                if let pkt = Insta360CE80Protocol.makeCameraDisplayPacket(text: text) {
                    instaTransport?.simulateCameraWrite(pkt, from: peer)
                }
            }
        }

        let secondStart = await GroupRecordCoordinator.startAll(sessions: allSessions)
        #expect(secondStart.confirmedCameraIDs == [instaSession.cameraID])
        #expect(secondStart.alreadySatisfiedCameraIDs == [djiCam.id])
        #expect(instaSession.telemetry.recording == .recording(elapsedSeconds: 1))

        // 3. Confirmed Stop All succeeds even when elapsed timer ticks while dialog is open!
        let stopPlan = try #require(GroupRecordCoordinator.prepareStopAll(sessions: allSessions))
        #expect(Set(stopPlan.targetCameraIDs) == Set([djiCam.id, instaSession.cameraID]))

        // Routine elapsed timer updates (.00:00:02 -> .00:00:03) MUST NOT invalidate Stop All!
        instaTransport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:02")), from: instaCentral)
        instaTransport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:03")), from: instaCentral)
        #expect(instaSession.telemetry.recording == .recording(elapsedSeconds: 3))

        let stopResult = try #require(await GroupRecordCoordinator.confirmStopAll(stopPlan, sessions: allSessions))
        #expect(Set(stopResult.confirmedCameraIDs) == Set([djiCam.id, instaSession.cameraID]))
        #expect(djiSession.telemetry.recording == .stopped)
        #expect(instaSession.telemetry.recording == .stopped)

        djiSession.disconnect()
        instaSession.disconnect()
    }

    // MARK: 8. Codex Adversarial Review Regression Guards

    @Test("Freshness is enforced directly at command dispatch and group snapshot without waiting for monitor ticks")
    @MainActor
    func freshnessEnforcedDirectlyAtCommandDispatchAndGroupSnapshot() async throws {
        let transport = MockInsta360PeripheralTransport()
        let clock = ManualClock()
        let central = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: true),
            transport: transport,
            timing: .init(telemetryStaleTimeout: .seconds(6), heartbeatInterval: .zero),
            now: { clock.now() }
        )

        await session.connect()
        transport.simulateSubscribe(central)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: central)
        #expect(session.telemetry.recording == .stopped)

        // Advance past stale timeout WITHOUT calling evaluateStaleness() first.
        clock.advance(by: .seconds(7))

        // Group snapshot MUST report unknown and exclude camera without sending a toggle.
        let groupResult = await GroupRecordCoordinator.startAll(sessions: [session], now: clock.now())
        #expect(groupResult.confirmedCameraIDs.isEmpty)
        #expect(groupResult.exclusions.map(\.id) == [session.cameraID])
        #expect(transport.sentNotifications.isEmpty)

        // Direct startRecording() MUST also enforce freshness and refuse without sending a toggle.
        if case .notSent = await session.startRecording() {} else {
            Issue.record("Expected stale telemetry to refuse startRecording()")
        }
        #expect(session.telemetry.recording == .unknown)
        #expect(transport.sentNotifications.isEmpty)

        // Same for stale `.recording` -> direct stopRecording() MUST refuse!
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:12")), from: central)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 12))
        clock.advance(by: .seconds(7))
        if case .notSent = await session.stopRecording() {} else {
            Issue.record("Expected stale telemetry to refuse stopRecording()")
        }
        #expect(session.telemetry.recording == .unknown)
        #expect(transport.sentNotifications.isEmpty)

        session.disconnect()
    }

    @Test("Replacement session uses distinct multicamSessionID and rejects stale Stop All plan")
    @MainActor
    func replacementSessionRejectsStaleStopAllPlan() async throws {
        let camera = makeGO3SCamera(verified: true)
        let transport1 = MockInsta360PeripheralTransport()
        let peer1 = UUID()
        let session1 = Insta360GPSRemoteSession(
            camera: camera,
            transport: transport1,
            timing: .init(heartbeatInterval: .zero)
        )
        await session1.connect()
        transport1.simulateSubscribe(peer1)
        transport1.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:05")), from: peer1)

        let stalePlan = try #require(GroupRecordCoordinator.prepareStopAll(sessions: [session1]))
        session1.disconnect()

        // Recreate a replacement session for the exact same KitCamera in the exact same state.
        let transport2 = MockInsta360PeripheralTransport()
        let peer2 = UUID()
        let session2 = Insta360GPSRemoteSession(
            camera: camera,
            transport: transport2,
            timing: .init(heartbeatInterval: .zero)
        )
        #expect(session1.multicamSessionID != session2.multicamSessionID)

        await session2.connect()
        transport2.simulateSubscribe(peer2)
        transport2.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:05")), from: peer2)

        let rejected = await GroupRecordCoordinator.confirmStopAll(stalePlan, sessions: [session2])
        #expect(rejected == nil)
        #expect(transport2.sentNotifications.isEmpty)

        session2.disconnect()
    }

    @Test("Capability test aborts without sending Stop if operator starts a new take during 3 s hold without disconnecting")
    @MainActor
    func capabilityTestAbortsOnNewTakeDuringHoldWithoutDisconnect() async throws {
        let transport = MockInsta360PeripheralTransport()
        let peer = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: false),
            transport: transport,
            timing: .init(
                commandConfirmationTimeout: .seconds(5),
                heartbeatInterval: .zero,
                capabilityTestHold: .milliseconds(30),
                pollInterval: .milliseconds(5)
            ),
            sleep: { delta in
                if delta == .milliseconds(30) {
                    // Simulate manual stop + new take started on body during hold, NO disconnect.
                    await MainActor.run {
                        if let idle = Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30") {
                            transport.simulateCameraWrite(idle, from: peer)
                        }
                        if let newTake = Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:01") {
                            transport.simulateCameraWrite(newTake, from: peer)
                        }
                    }
                } else {
                    await Task.yield()
                }
            }
        )

        await session.connect()
        transport.simulateSubscribe(peer)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: peer)
        transport.onNotificationSent = { [weak transport] p, _ in
            Task { @MainActor in
                if let rec = Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:01") {
                    transport?.simulateCameraWrite(rec, from: p)
                }
            }
        }

        let passed = await session.runCapabilityTest()
        #expect(passed == false)
        // Only the initial Start was sent; ZERO Stop sent to the replacement take!
        #expect(transport.sentNotifications.count == 1)

        session.disconnect()
    }

    @Test("Opposite status immediately following toggle confirmation is processed and never dropped")
    @MainActor
    func stateChangeImmediatelyFollowingToggleConfirmationIsNotDropped() async throws {
        let transport = MockInsta360PeripheralTransport()
        let peer = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: true),
            transport: transport,
            timing: .init(
                commandConfirmationTimeout: .seconds(5),
                heartbeatInterval: .zero,
                pollInterval: .milliseconds(20)
            )
        )

        await session.connect()
        transport.simulateSubscribe(peer)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: peer)

        // Synchronously emit recording timer (confirms Start) immediately followed by idle BEFORE
        // the polling loop wakes up on its next tick.
        transport.onNotificationSent = { [weak transport] p, _ in
            if let rec = Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:01") {
                transport?.simulateCameraWrite(rec, from: p)
            }
            if let idle = Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30") {
                transport?.simulateCameraWrite(idle, from: p)
            }
        }

        let outcome = await session.startRecording()
        #expect(outcome == .confirmed)
        // Must accurately reflect the immediate `.stopped` transition, NOT stale `.recording`!
        #expect(session.telemetry.recording == .stopped)
        // Subsequent stopRecording() MUST refuse without blind-toggling a new take!
        if case .notSent = await session.stopRecording() {} else {
            Issue.record("Expected stopRecording to refuse after immediate idle transition")
        }
        #expect(transport.sentNotifications.count == 1)

        session.disconnect()
    }

    @Test("Photo mode excludes camera from Start Recording, Capability Test, and Group Start All")
    @MainActor
    func photoModeBlocksRecordingCommands() async throws {
        let transport = MockInsta360PeripheralTransport()
        let peer = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: true),
            transport: transport,
            timing: .init(heartbeatInterval: .zero)
        )

        await session.connect()
        transport.simulateSubscribe(peer)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "72MP|MEGA")), from: peer)

        #expect(session.cameraMode == .photo)
        #expect(session.telemetry.recording == .stopped)

        if case .notSent = await session.startRecording() {} else {
            Issue.record("Expected startRecording to refuse in Photo mode")
        }
        #expect(await session.runCapabilityTest() == false)

        let groupStart = await GroupRecordCoordinator.startAll(sessions: [session])
        #expect(groupStart.confirmedCameraIDs.isEmpty)
        #expect(groupStart.exclusions.map(\.id) == [session.cameraID])
        #expect(transport.sentNotifications.isEmpty)

        session.disconnect()
    }

    @Test("Telemetry staleness monitor starts automatically after Bluetooth radio recovers from poweredOff")
    @MainActor
    func telemetryMonitorStartsAfterBluetoothRecovery() async throws {
        let transport = MockInsta360PeripheralTransport()
        transport.bluetoothState = .poweredOff
        let clock = ManualClock()
        let peer = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: true),
            transport: transport,
            timing: .init(
                telemetryStaleTimeout: .seconds(6),
                heartbeatInterval: .milliseconds(10)
            ),
            now: { clock.now() },
            sleep: { _ in
                clock.advance(by: .seconds(4))
                try await Task.sleep(for: .milliseconds(5))
            }
        )

        // Connect while Bluetooth is powered off -> advertising fails synchronously.
        await session.connect()
        #expect(session.linkStatus == .disconnected)
        #expect(session.lastError != nil)

        // Bluetooth recovers -> transport advertises -> camera subscribes and starts recording.
        transport.simulateBluetoothState(.poweredOn)
        transport.simulateSubscribe(peer)
        #expect(session.linkStatus.isConnected)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:02")), from: peer)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 2))

        // Wait briefly for the recovered monitor loop to tick past 6 s and expire to `.unknown`.
        for _ in 0..<20 where session.telemetry.recording != .unknown {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.telemetry.recording == .unknown)
        #expect(transport.sentNotifications.isEmpty)

        session.disconnect()
    }

    @Test("Round 2 guards: verified camera binding, timer reset & stale gap invalidate Stop All, ambiguous clears idle, cycleMode invalidates mode")
    @MainActor
    func round2SafetyGuards() async throws {
        // 1. Hardware verification binds to the physical camera that passed; a different peer is rejected!
        let bindTransport = MockInsta360PeripheralTransport()
        let camAPeer = UUID()
        let camBPeer = UUID()
        let bindSession = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: false),
            transport: bindTransport,
            timing: .init(
                commandConfirmationTimeout: .seconds(5),
                heartbeatInterval: .zero,
                capabilityTestHold: .milliseconds(10),
                pollInterval: .milliseconds(5)
            ),
            sleep: { _ in try? await Task.sleep(for: .milliseconds(2)) }
        )
        await bindSession.connect()
        bindTransport.simulateSubscribe(camAPeer)
        bindTransport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: camAPeer)
        var recToggle = false
        bindTransport.onNotificationSent = { [weak bindTransport] peer, _ in
            recToggle.toggle()
            let txt = recToggle ? ".00:00:01" : "4K|30"
            Task { @MainActor in
                if let pkt = Insta360CE80Protocol.makeCameraDisplayPacket(text: txt) {
                    bindTransport?.simulateCameraWrite(pkt, from: peer)
                }
            }
        }
        #expect(await bindSession.runCapabilityTest() == true)
        #expect(bindSession.camera.bleIdentifier == camAPeer)

        // Cam A leaves, Cam B subscribes -> Cam B MUST be rejected and NEVER inherit verification!
        bindTransport.simulateUnsubscribe(camAPeer)
        bindTransport.simulateSubscribe(camBPeer)
        #expect(!bindSession.linkStatus.isConnected)
        bindSession.disconnect()

        // 2. Timer reset (120 s -> 1 s) and stale telemetry gap both invalidate a pending Stop All plan!
        let clock = ManualClock()
        let takeTransport = MockInsta360PeripheralTransport()
        let peer = UUID()
        let takeSession = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: true),
            transport: takeTransport,
            timing: .init(telemetryStaleTimeout: .seconds(6), heartbeatInterval: .zero),
            now: { clock.now() }
        )
        await takeSession.connect()
        takeTransport.simulateSubscribe(peer)
        takeTransport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:02:00")), from: peer)
        let planBeforeReset = try #require(GroupRecordCoordinator.prepareStopAll(sessions: [takeSession], now: clock.now()))

        // Significant backwards jump (120 s -> 1 s) = replacement take -> invalidates Stop All!
        takeTransport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:01")), from: peer)
        #expect(takeSession.telemetry.recording == .recording(elapsedSeconds: 1))
        #expect(await GroupRecordCoordinator.confirmStopAll(planBeforeReset, sessions: [takeSession], now: clock.now()) == nil)

        // Stale gap (> 6 s) before a new timer arrives MUST also invalidate Stop All!
        let planBeforeGap = try #require(GroupRecordCoordinator.prepareStopAll(sessions: [takeSession], now: clock.now()))
        clock.advance(by: .seconds(7))
        takeTransport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:08")), from: peer)
        #expect(await GroupRecordCoordinator.confirmStopAll(planBeforeGap, sessions: [takeSession], now: clock.now()) == nil)

        // 3. Ambiguous display clears stale `.stopped` to `.unknown` immediately; `cycleMode()` also invalidates mode!
        takeTransport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: peer)
        #expect(takeSession.telemetry.recording == .stopped)
        takeTransport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "REC 00:00:65 4K|30")), from: peer)
        #expect(takeSession.telemetry.recording == .unknown)

        takeTransport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: peer)
        #expect(takeSession.telemetry.recording == .stopped)
        let modeOutcome = await takeSession.cycleMode()
        #expect(modeOutcome == .acceptedUnconfirmed)
        #expect(takeSession.cameraMode == .unknown)
        #expect(takeSession.telemetry.recording == .unknown)
        // Start immediately after cycleMode() MUST refuse until fresh mode arrives!
        if case .notSent = await takeSession.startRecording() {} else {
            Issue.record("Expected startRecording to refuse after cycleMode until fresh mode arrives")
        }

        // 4. Repeated `connect()` tears down prior advertising before restarting.
        let stopCountBefore = takeTransport.stopAdvertisingCount
        await takeSession.connect()
        #expect(takeTransport.stopAdvertisingCount == stopCountBefore + 1)

        takeSession.disconnect()

        // 5. Synchronous timer -> idle -> replacement timer before polling resumes aborts capability test!
        let raceTransport = MockInsta360PeripheralTransport()
        let racePeer = UUID()
        let raceSession = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: false),
            transport: raceTransport,
            timing: .init(
                commandConfirmationTimeout: .seconds(5),
                heartbeatInterval: .zero,
                capabilityTestHold: .milliseconds(10),
                pollInterval: .milliseconds(20)
            )
        )
        await raceSession.connect()
        raceTransport.simulateSubscribe(racePeer)
        raceTransport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: racePeer)
        raceTransport.onNotificationSent = { [weak raceTransport] p, _ in
            // First timer confirms Start (epoch 1), then immediate idle + new take (epoch 2) before poll wakes!
            if let t1 = Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:01") {
                raceTransport?.simulateCameraWrite(t1, from: p)
            }
            if let idle = Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30") {
                raceTransport?.simulateCameraWrite(idle, from: p)
            }
            if let t2 = Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:01") {
                raceTransport?.simulateCameraWrite(t2, from: p)
            }
        }
        let raceResult = await raceSession.runCapabilityTest()
        #expect(raceResult == false)
        #expect(raceTransport.sentNotifications.count == 1)
        raceSession.disconnect()
    }

    @Test("Round 3 guards: pre-cancelled task sends zero toggles, late confirmation past deadline rejected, 1->0 reset invalidates Stop All, cooldown survives reconnect, timer clears stale photo mode")
    @MainActor
    func round3SafetyGuards() async throws {
        let clock = ManualClock()
        let transport = MockInsta360PeripheralTransport()
        let peer = UUID()
        let session = Insta360GPSRemoteSession(
            camera: makeGO3SCamera(verified: true),
            transport: transport,
            timing: .init(
                commandConfirmationTimeout: .milliseconds(50),
                telemetryStaleTimeout: .seconds(6),
                heartbeatInterval: .zero,
                postUncertainToggleCooldown: .seconds(2),
                pollInterval: .milliseconds(20)
            ),
            now: { clock.now() },
            sleep: { delta in
                clock.advance(by: delta)
                await Task.yield()
            }
        )

        await session.connect()
        transport.simulateSubscribe(peer)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: peer)

        // 1. Pre-cancelled task MUST return .notSent without transmitting a shutter toggle!
        let cancelledTask = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await session.startRecording()
        }
        let cancelledOutcome = await cancelledTask.value
        if case .notSent = cancelledOutcome {} else {
            Issue.record("Expected .notSent for pre-cancelled startRecording, got \(cancelledOutcome)")
        }
        #expect(transport.sentNotifications.isEmpty)

        // 2. Confirmation arriving AFTER deadline MUST NOT confirm the timed-out toggle!
        transport.onNotificationSent = { [weak transport] p, _ in
            clock.advance(by: .milliseconds(60)) // past 50ms confirmation deadline
            if let lateRec = Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:01") {
                transport?.simulateCameraWrite(lateRec, from: p)
            }
        }
        let lateOutcome = await session.startRecording()
        #expect(lateOutcome == .timedOut)
        #expect(transport.sentNotifications.count == 1)

        // 3. Cooldown MUST survive local disconnect() + connect() until its 2 s deadline elapses!
        transport.onNotificationSent = nil
        session.disconnect()
        await session.connect()
        transport.simulateSubscribe(peer)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "4K|30")), from: peer)
        if case .notSent = await session.startRecording() {} else {
            Issue.record("Expected uncertain-toggle cooldown to survive reconnect")
        }
        #expect(transport.sentNotifications.count == 1)
        clock.advance(by: .seconds(3))

        // 4. Timer arriving after photo display clears stale `.photo` mode so Stop All succeeds!
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: "72MP|MEGA")), from: peer)
        #expect(session.cameraMode == .photo)
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:01")), from: peer)
        #expect(session.cameraMode != .photo)
        let stopPlan = try #require(GroupRecordCoordinator.prepareStopAll(sessions: [session], now: clock.now()))

        // 5. Early timer reset `.00:00:01` -> `.00:00:00` invalidates Stop All take token!
        transport.simulateCameraWrite(try #require(Insta360CE80Protocol.makeCameraDisplayPacket(text: ".00:00:00")), from: peer)
        #expect(await GroupRecordCoordinator.confirmStopAll(stopPlan, sessions: [session], now: clock.now()) == nil)

        session.disconnect()
    }
}
