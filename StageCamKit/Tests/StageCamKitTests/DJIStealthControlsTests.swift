import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Test Doubles

@MainActor
private final class StealthTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var nextSeq: UInt16 = 0xD200
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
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

    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class StealthTestTransport: DJIStationTransport {
    var handlesByHost: [String: StealthTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var customResponder: (@MainActor (String, UInt16, Duml.Frame, @escaping @MainActor (Duml.Frame) -> Void) -> Void)?
    var autoAck = true

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = StealthTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self else { return }
            if let custom = self.customResponder {
                custom(host, seq, frame, onFrame)
                return
            }
            guard self.autoAck, frame.flags == Duml.flagRequest, frame.cmdSet == 0x02 else { return }
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: Duml.flagResponse,
                    cmdSet: frame.cmdSet,
                    cmdId: frame.cmdId,
                    payload: [0x00]
                ))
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

private final class InMemoryKitPersistence: ShowKitPersistence, @unchecked Sendable {
    var kit: ShowKit

    init(kit: ShowKit) {
        self.kit = kit
    }

    func load() throws -> ShowKit { kit }
    func save(_ kit: ShowKit) throws { self.kit = kit }
}

private final class InMemorySecrets: SecretStore, @unchecked Sendable {
    var values: [String: String] = [:]

    func readSecret(account: String) throws -> String? { values[account] }
    func writeSecret(_ value: String, account: String) throws { values[account] = value }
    func deleteSecret(account: String) throws { values.removeValue(forKey: account) }
}

private final class InMemoryTakeSidecars: ShowTakeSidecarPersistence, @unchecked Sendable {
    func save(_ take: ShowTakeSidecar) throws -> URL { URL(fileURLWithPath: "/tmp/\(take.id.uuidString).json") }
    func loadAll() throws -> [ShowTakeSidecar] { [] }
    func exportURLs(for take: ShowTakeSidecar) -> [URL] { [] }
    func delete(_ take: ShowTakeSidecar) throws {}
}

/// Synthetic test-only wire profile for exercising codec, ACK, and safety paths.
/// NOT real DJI hardware PIDs — never used in production builds.
private let testVerifiedStealthProfile = DJIStealthWireProfile(
    tallyLED: [
        .off: .param8E(pid: 0x00F1, value: [0x00]),
        .on: .param8E(pid: 0x00F1, value: [0x01]),
    ],
    beepVolume: [
        .muted: .param8E(pid: 0x00F2, value: [0x00]),
        .low: .param8E(pid: 0x00F2, value: [0x01]),
        .medium: .param8E(pid: 0x00F2, value: [0x02]),
        .high: .param8E(pid: 0x00F2, value: [0x03]),
    ],
    tallyLEDGetPID: 0x00F1,
    beepVolumeGetPID: 0x00F2,
    verificationEvidence: "Synthetic unit-test fixture (never shipped as production bytes)."
)

private func makeRecordingStatusFrame(recording: Bool) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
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

@MainActor
private func makeStealthSession(
    modelName: String,
    modelId: Int,
    host: String = "192.168.8.210",
    transport: StealthTestTransport,
    profileOverride: DJIStealthWireProfile? = nil,
    recording: Bool? = false,
    replyTimeout: Duration = .milliseconds(80)
) async -> (DJIStationSession, StealthTestHandle) {
    let camera = KitCamera(
        nickname: modelName,
        family: .djiStation,
        modelName: modelName,
        modelId: modelId,
        lastKnownHost: host
    )
    let session = DJIStationSession(
        camera: camera,
        transport: transport,
        timing: .init(
            retransmitDelay: .zero,
            keepaliveInterval: .zero,
            controlReplyTimeout: replyTimeout
        ),
        stealthWireProfileOverride: profileOverride
    )
    await session.connect(explicitHost: host, allowBLEFallback: false)
    let handle = transport.handlesByHost[host]!
    if let recording, let onFrame = transport.onFrameByHost[host] {
        onFrame(makeRecordingStatusFrame(recording: recording))
    }
    handle.sentFrames.removeAll()
    return (session, handle)
}

// MARK: - Suite

@Suite("DJI Auditorium Stealth Controls & DUML Safety")
struct DJIStealthControlsTests {

    // MARK: - Encoding & Framing

    @Test("DUML 0x02/0x8E SET encoding produces exact header, little-endian PID, and CRCs")
    func encodeParam8ESetFrameAndWireBytes() {
        let frame = DJIStealthWireCodec.encodeSetFrame(
            .tallyLED(.off),
            profile: testVerifiedStealthProfile,
            seq: 0x1234
        )
        #expect(frame != nil)
        guard let frame else { return }
        #expect(frame.sender == Duml.senderApp)
        #expect(frame.receiver == Duml.rxCamera)
        #expect(frame.seq == 0x1234)
        #expect(frame.flags == Duml.flagRequest)
        #expect(frame.cmdSet == 0x02)
        #expect(frame.cmdId == 0x8E)
        #expect(frame.payload == [0x01, 0x01, 0xF1, 0x00, 0x01, 0x00])

        let wire = DJIStealthWireCodec.encodeWireBytes(frame)
        #expect(wire.count == 13 + frame.payload.count)
        #expect(wire[0] == 0x55)
        #expect(wire[3] == Duml.crc8(Array(wire[0..<3])))
        let expectedCRC16 = Duml.crc16(Array(wire[0..<(wire.count - 2)]))
        let encodedCRC16 = UInt16(wire[wire.count - 2]) | (UInt16(wire[wire.count - 1]) << 8)
        #expect(encodedCRC16 == expectedCRC16)
    }

    @Test("Dedicated 0x02/<cmdId> opcode and 0x02/0x8E GET framing encode and decode cleanly")
    func encodeOpcodeAndGetReply() {
        let opcodeProfile = DJIStealthWireProfile(
            tallyLED: [
                .off: .cameraOpcode(cmdId: 0xB6, payload: [0x00]),
                .on: .cameraOpcode(cmdId: 0xB6, payload: [0x01]),
            ],
            verificationEvidence: "Test fixture"
        )
        let frame = DJIStealthWireCodec.encodeSetFrame(.tallyLED(.on), profile: opcodeProfile, seq: 9)
        #expect(frame?.cmdSet == 0x02)
        #expect(frame?.cmdId == 0xB6)
        #expect(frame?.payload == [0x01])

        let getFrame = DJIStealthWireCodec.encodeGetFrame(pid: 0x02A4, seq: 42)
        #expect(getFrame.cmdSet == 0x02)
        #expect(getFrame.cmdId == 0x8E)
        #expect(getFrame.payload == [0x00, 0x01, 0xA4, 0x02])

        let replyPayload: [UInt8] = [0x00, 0x00, 0x01, 0xA4, 0x02, 0x01, 0x00]
        #expect(DJIStealthWireCodec.decodeGetReply(replyPayload, expectedPID: 0x02A4) == [0x00])
        #expect(DJIStealthWireCodec.decodeGetReply(replyPayload, expectedPID: 0x000F) == nil)
        #expect(DJIStealthWireCodec.decodeGetReply([0x00, 0x00], expectedPID: 0x02A4) == nil)
    }

    @Test("Unverified profile and malformed command payloads never produce wire frames")
    func unverifiedAndMalformedRefuseEncoding() {
        #expect(DJIStealthWireCodec.encodeSetFrame(.tallyLED(.off), profile: .unverified) == nil)
        #expect(DJIStealthWireCodec.encodeSetFrame(.beepVolume(.muted), profile: .unverified) == nil)

        let emptyValue = DJIStealthWireCommand.param8E(pid: 0x00F1, value: [])
        #expect(!emptyValue.isValid)
        #expect(emptyValue.makeSetFrame() == nil)

        let oversizedValue = DJIStealthWireCommand.param8E(pid: 0x00F1, value: [UInt8](repeating: 1, count: 256))
        #expect(!oversizedValue.isValid)
        #expect(oversizedValue.makeSetFrame() == nil)

        let badProfile = DJIStealthWireProfile(
            tallyLED: [.off: emptyValue, .on: emptyValue],
            verificationEvidence: "Malformed test fixture"
        )
        #expect(!badProfile.supportsTallyLED)
        #expect(DJIStealthWireCodec.encodeSetFrame(.tallyLED(.off), profile: badProfile) == nil)

        // Forbidden camera opcodes (record start/stop 0x02, shutter 0x01, playback 0x0C, mode 0xE1, raw 0x8E) are rejected.
        for forbidden: UInt8 in [0x01, 0x02, 0x0C, 0x8E, 0xE1] {
            let cmd = DJIStealthWireCommand.cameraOpcode(cmdId: forbidden, payload: [0x01])
            #expect(!cmd.isValid, "Opcode 0x\(String(forbidden, radix: 16)) must be forbidden in .cameraOpcode")
            #expect(cmd.makeSetFrame() == nil)
        }
        let dangerousProfile = DJIStealthWireProfile(
            tallyLED: [.off: .cameraOpcode(cmdId: 0x02, payload: [0x01])],
            beepVolume: [.muted: .cameraOpcode(cmdId: 0x8E, payload: [0x01, 0x01, 0xF2, 0x00, 0x01, 0x00])],
            verificationEvidence: "Forbidden opcode test fixture"
        )
        #expect(!dangerousProfile.supportsAuditoriumStealthPreset)
        #expect(DJIStealthWireCodec.encodeSetFrame(.tallyLED(.off), profile: dangerousProfile) == nil)
        #expect(DJIStealthWireCodec.encodeSetFrame(.beepVolume(.muted), profile: dangerousProfile) == nil)

        // One-way preset profile (off + muted only) agrees consistently on confirmation after ACKs.
        let oneWayProfile = DJIStealthWireProfile(
            tallyLED: [.off: .param8E(pid: 0x00F1, value: [0x00])],
            beepVolume: [.muted: .param8E(pid: 0x00F2, value: [0x00])],
            verificationEvidence: "One-way preset test fixture"
        )
        let oneWayCap = DJIStealthCapability.make(
            for: CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro"),
            verifiedProfileOverride: oneWayProfile
        )
        #expect(oneWayCap.supportsAuditoriumStealth)
        #expect(DJIStealthState(tallyLED: .off, beepVolume: .muted).isAuditoriumStealthConfirmed(for: oneWayCap))
    }

    // MARK: - Strict ACK Decoding

    @Test("ACK decoder distinguishes positive 0x00, 0xE0 unsupported, rejections, malformed, and unmatched frames")
    func ackDecoderStrictValidation() {
        let cmd = DJIStealthWireCommand.param8E(pid: 0x00F1, value: [0x00])

        let okFrame = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 100,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
        )
        #expect(DJIStealthWireCodec.decodeAckReply(okFrame, expectedCommand: cmd, expectedSeq: 100) == .accepted)

        let unsupportedFrame = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 100,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0xE0]
        )
        #expect(DJIStealthWireCodec.decodeAckReply(unsupportedFrame, expectedCommand: cmd, expectedSeq: 100) == .unsupportedByFirmware)

        let wrongStateFrame = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 100,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0xD9]
        )
        if case .rejected(let code, _) = DJIStealthWireCodec.decodeAckReply(wrongStateFrame, expectedCommand: cmd, expectedSeq: 100) {
            #expect(code == 0xD9)
        } else {
            Issue.record("Expected .rejected(0xD9)")
        }

        let emptyPayloadFrame = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 100,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: []
        )
        if case .malformed = DJIStealthWireCodec.decodeAckReply(emptyPayloadFrame, expectedCommand: cmd, expectedSeq: 100) {
            // expected
        } else {
            Issue.record("Expected .malformed for empty payload")
        }

        // Keyed 0x02/0x8E SET replies must be a lone status byte; multi-byte GET-shaped or trailing payloads are malformed.
        let multiBytePayloadFrame = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 100,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00, 0xFF]
        )
        if case .malformed = DJIStealthWireCodec.decodeAckReply(multiBytePayloadFrame, expectedCommand: cmd, expectedSeq: 100) {
            // expected
        } else {
            Issue.record("Expected .malformed for multi-byte 0x02/0x8E SET ACK")
        }

        let getShapedReplyFrame = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 100,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00, 0x00, 0x01, 0xF1, 0x00, 0x01, 0x00]
        )
        if case .malformed = DJIStealthWireCodec.decodeAckReply(getShapedReplyFrame, expectedCommand: cmd, expectedSeq: 100) {
            // expected
        } else {
            Issue.record("Expected .malformed for GET-shaped payload on SET command")
        }

        let wrongSeqFrame = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 101,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
        )
        #expect(DJIStealthWireCodec.decodeAckReply(wrongSeqFrame, expectedCommand: cmd, expectedSeq: 100) == .unmatched)

        let notifyFrame = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 100,
            flags: Duml.flagNotify, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
        )
        #expect(DJIStealthWireCodec.decodeAckReply(notifyFrame, expectedCommand: cmd, expectedSeq: 100) == .unmatched)
    }

    // MARK: - Capability Gating Per Model

    @Test("Manual instructions list only documented controls for each Osmo body")
    func manualInstructionsByModel() {
        func guidance(_ modelID: Int, brand: CameraBrand = .unknown) -> String {
            let model = CameraModel.resolve(modelId: modelID, name: nil, brand: brand)
            return DJIStealthCapability.make(for: model).onboardGuidance
        }
        let action = guidance(0x0018)
        #expect(action.contains("Cover the LEDs"))
        #expect(action.contains("Sounds"))
        #expect(action.contains("Single Screen Preview on the rear screen"))
        #expect(action.contains("Scrn Off When Rec to 3 s for video"))
        #expect(action.contains("front screen stays dark"))

        let nano = guidance(0x0019)
        #expect(nano.contains("Vision Dock → System Settings → LED"))
        #expect(nano.contains("no Sounds setting"))
        #expect(!nano.contains("→ Sounds"))
        let pocket = guidance(0x0022)
        #expect(pocket.contains("Control Center → Sounds"))
        #expect(pocket.contains("no LED setting"))
        #expect(!pocket.contains("→ LED"))
        #expect(guidance(0x0020).contains("Settings → LEDs"))
        #expect(guidance(0x0020).contains("Sounds"))
        let fallback = guidance(0x0021)
        #expect(fallback.contains("camera manual"))
        #expect(guidance(0x0020, brand: .xtra) == fallback)
        #expect(guidance(0x0019, brand: .xtra) == fallback)
    }

    @Test("Production defaults gate Pocket 4 Pro, Pocket 3, Osmo Nano, and Action 6 as Unverified DUML and send zero packets")
    @MainActor
    func productionCapabilityGatingAcrossModels() async {
        let models: [(String, Int)] = [
            ("Osmo Pocket 4 Pro", 0x0022),
            ("Osmo Pocket 3", 0x0020),
            ("Osmo Nano", 0x0019),
            ("Osmo Action 6", 0x0018),
        ]

        for (index, entry) in models.enumerated() {
            let transport = StealthTestTransport()
            let (session, handle) = await makeStealthSession(
                modelName: entry.0,
                modelId: entry.1,
                host: "192.168.8.\(201 + index)",
                transport: transport,
                profileOverride: nil,
                recording: false
            )
            let cap = session.stealthCapability
            #expect(cap.isSupportedBody)
            #expect(cap.overallStatus == .unverifiedDUML)
            #expect(cap.statusBadgeText == "Unverified DUML")
            #expect(!cap.supportsTallyLED)
            #expect(!cap.supportsBeepVolume)
            #expect(!cap.supportsAuditoriumStealth)

            let ledOutcome = await session.setTallyLED(.off)
            let beepOutcome = await session.setBeepVolume(.muted)
            let batchOutcome = await session.applyAuditoriumStealthMode()

            #expect(ledOutcome.isUnsupported)
            #expect(beepOutcome.isUnsupported)
            if case .unsupported = batchOutcome.status {
                // expected
            } else {
                Issue.record("Expected .unsupported for \(entry.0), got \(batchOutcome.status)")
            }
            #expect(handle.sentFrames.isEmpty, "Unverified model \(entry.0) must never transmit stealth packets")
            #expect(session.stealthState == DJIStealthState())
        }
    }

    @Test("Drone bodies stay Unsupported even when a stealth profile override is supplied")
    func droneRemainsUnsupported() {
        let drone = CameraModel.resolve(modelId: 0x0070, name: "Mavic 3")
        let cap = DJIStealthCapability.make(for: drone, verifiedProfileOverride: testVerifiedStealthProfile)
        #expect(!cap.isSupportedBody)
        #expect(cap.overallStatus == .unsupported)
        #expect(cap.statusBadgeText == "Unsupported")
        #expect(!cap.supportsTallyLED)
        #expect(!cap.supportsBeepVolume)
        #expect(!cap.supportsAuditoriumStealth)
    }

    // MARK: - Session ACK & State Confirmation

    @Test("Session confirms tally LED and beep mute only on positive 0x00 ACK and clears on disconnect")
    @MainActor
    func sessionConfirmsOnPositiveAckAndResetsOnDisconnect() async {
        let transport = StealthTestTransport()
        let (session, handle) = await makeStealthSession(
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            transport: transport,
            profileOverride: testVerifiedStealthProfile,
            recording: false
        )

        #expect(session.stealthState.tallyLED == nil)
        #expect(session.stealthState.beepVolume == nil)

        let ledOutcome = await session.setTallyLED(.off)
        #expect(ledOutcome == .confirmed(.tallyLED(.off)))
        #expect(session.stealthState.tallyLED == .off)
        #expect(handle.sentFrames.count == 1)
        #expect(handle.sentFrames[0].frame.payload == [0x01, 0x01, 0xF1, 0x00, 0x01, 0x00])

        let beepOutcome = await session.setBeepVolume(.muted)
        #expect(beepOutcome == .confirmed(.beepVolume(.muted)))
        #expect(session.stealthState.beepVolume == .muted)
        #expect(session.stealthState.isAuditoriumStealthConfirmed(for: session.stealthCapability))
        #expect(handle.sentFrames.count == 2)
        #expect(handle.sentFrames[1].frame.payload == [0x01, 0x01, 0xF2, 0x00, 0x01, 0x00])

        session.disconnect()
        #expect(session.stealthState == DJIStealthState())
    }

    @Test("Rejected ACK, 0xE0 unsupported ACK, malformed empty ACK, and timeout never confirm stealth state")
    @MainActor
    func failedAcksNeverConfirmState() async {
        @MainActor
        final class ReplyModeBox {
            var mode = "reject"
        }

        let transport = StealthTestTransport()
        let modeBox = ReplyModeBox()
        transport.customResponder = { _, seq, frame, onFrame in
            guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x02 else { return }
            switch modeBox.mode {
            case "reject":
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0xD9]
                    ))
                }
            case "unsupported":
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0xE0]
                    ))
                }
            case "malformed":
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: []
                    ))
                }
            default:
                // timeout: no reply
                break
            }
        }

        let (session, _) = await makeStealthSession(
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            transport: transport,
            profileOverride: testVerifiedStealthProfile,
            recording: false,
            replyTimeout: .milliseconds(50)
        )

        modeBox.mode = "reject"
        if case .refused = await session.setTallyLED(.off) {
            // expected
        } else {
            Issue.record("Expected .refused on 0xD9 ACK")
        }
        #expect(session.stealthState.tallyLED == nil)

        modeBox.mode = "unsupported"
        #expect((await session.setBeepVolume(.muted)).isUnsupported)
        #expect(session.stealthState.beepVolume == nil)

        modeBox.mode = "malformed"
        if case .malformedReply = await session.setTallyLED(.off) {
            // expected
        } else {
            Issue.record("Expected .malformedReply on empty ACK payload")
        }
        #expect(session.stealthState.tallyLED == nil)

        modeBox.mode = "timeout"
        #expect(await session.setBeepVolume(.muted) == .timedOut)
        #expect(session.stealthState.beepVolume == nil)
    }

    // MARK: - Pre-Roll Recording Safety

    @Test("Stealth commands are strictly blocked while recording or in unknown recording state and never emit recordStop")
    @MainActor
    func preRollRecordingSafetyBlocksWrites() async {
        let transport = StealthTestTransport()
        let (recSession, recHandle) = await makeStealthSession(
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            host: "192.168.8.220",
            transport: transport,
            profileOverride: testVerifiedStealthProfile,
            recording: true
        )

        if case .skippedRecording = await recSession.setTallyLED(.off) {
            // expected
        } else {
            Issue.record("Expected .skippedRecording while recording")
        }
        if case .skippedRecording = await recSession.setBeepVolume(.muted) {
            // expected
        } else {
            Issue.record("Expected .skippedRecording for beep mute while recording")
        }
        let recBatch = await recSession.applyAuditoriumStealthMode()
        #expect(recBatch.status == .skippedRecording)
        #expect(recHandle.sentFrames.isEmpty)
        #expect(recSession.telemetry.recording.isConfirmedRecording)

        let (unknownSession, unknownHandle) = await makeStealthSession(
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            host: "192.168.8.221",
            transport: transport,
            profileOverride: testVerifiedStealthProfile,
            recording: nil
        )
        #expect(unknownSession.telemetry.recording == .unknown)
        if case .skippedRecordingStateUnknown = await unknownSession.setTallyLED(.off) {
            // expected
        } else {
            Issue.record("Expected .skippedRecordingStateUnknown when telemetry is unknown")
        }
        let unknownBatch = await unknownSession.applyAuditoriumStealthMode()
        #expect(unknownBatch.status == .skippedRecordingStateUnknown)
        #expect(unknownHandle.sentFrames.isEmpty)
    }

    @Test("One-tap stealth stops before second write if hardware REC starts mid-sequence")
    @MainActor
    func midSequenceRecordingStartAbortsSecondWrite() async {
        let transport = StealthTestTransport()
        transport.customResponder = { _, seq, frame, onFrame in
            guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x02, frame.cmdId == 0x8E else { return }
            Task { @MainActor in
                // Camera confirms LED Off, then operator presses physical REC button on body.
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
                ))
                onFrame(makeRecordingStatusFrame(recording: true))
            }
        }

        let (session, handle) = await makeStealthSession(
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            transport: transport,
            profileOverride: testVerifiedStealthProfile,
            recording: false
        )

        let result = await session.applyAuditoriumStealthMode()
        if case .partial(let applied, let reason) = result.status {
            #expect(applied == [.tallyLED(.off)])
            #expect(reason.contains("Recording started"))
        } else {
            Issue.record("Expected .partial when recording starts mid-sequence, got \(result.status)")
        }
        #expect(handle.sentFrames.count == 1, "Must NOT send beep mute after recording started")
        #expect(session.stealthState.tallyLED == .off)
        #expect(session.stealthState.beepVolume == nil)
    }

    // MARK: - Store-Level One-Tap Auditorium Stealth Mode

    @Test("StageControllerStore.applyAuditoriumStealthMode handles mixed verified, recording, unknown, unverified, and offline cameras honestly")
    @MainActor
    func storeOneTapAuditoriumStealthMixedFleet() async {
        let p4p = KitCamera(
            nickname: "Stage Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.101"
        )
        let p3 = KitCamera(
            nickname: "Piano Close",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.102"
        )
        let nano = KitCamera(
            nickname: "Overhead Nano",
            family: .djiStation,
            modelName: "Osmo Nano",
            modelId: 0x0019,
            lastKnownHost: "192.168.8.103"
        )
        let action6 = KitCamera(
            nickname: "Balcony Action",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: "192.168.8.104"
        )
        let offline = KitCamera(
            nickname: "Backstage",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.105"
        )

        let transport = StealthTestTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryKitPersistence(kit: ShowKit(cameras: [p4p, p3, nano, action6, offline])),
            secrets: InMemorySecrets(),
            takeSidecars: InMemoryTakeSidecars(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, controlReplyTimeout: .milliseconds(80)),
            stealthWireProfileProvider: { cam in
                // Give verified profile to all except Nano (stays unverified production default).
                cam.id == nano.id ? nil : testVerifiedStealthProfile
            }
        )

        await store.sessions[p4p.id]?.connect(explicitHost: p4p.lastKnownHost, allowBLEFallback: false)
        await store.sessions[p3.id]?.connect(explicitHost: p3.lastKnownHost, allowBLEFallback: false)
        await store.sessions[nano.id]?.connect(explicitHost: nano.lastKnownHost, allowBLEFallback: false)
        await store.sessions[action6.id]?.connect(explicitHost: action6.lastKnownHost, allowBLEFallback: false)

        transport.onFrameByHost[p4p.lastKnownHost!]?(makeRecordingStatusFrame(recording: false))
        transport.onFrameByHost[p3.lastKnownHost!]?(makeRecordingStatusFrame(recording: true))
        transport.onFrameByHost[nano.lastKnownHost!]?(makeRecordingStatusFrame(recording: false))
        // action6 intentionally receives no 0x02/0x80 frame -> remains .unknown

        for handle in transport.handlesByHost.values {
            handle.sentFrames.removeAll()
        }

        let summary = await store.applyAuditoriumStealthMode()

        #expect(summary.results.count == 5)
        #expect(summary.results[0].cameraID == p4p.id)
        #expect(summary.results[0].status == .applied(tallyLEDConfirmed: true, beepMutedConfirmed: true))
        #expect(summary.results[1].cameraID == p3.id)
        #expect(summary.results[1].status == .skippedRecording)
        #expect(summary.results[2].cameraID == nano.id)
        if case .unsupported = summary.results[2].status {
            // expected
        } else {
            Issue.record("Expected Nano to report .unsupported, got \(summary.results[2].status)")
        }
        #expect(summary.results[3].cameraID == action6.id)
        #expect(summary.results[3].status == .skippedRecordingStateUnknown)
        #expect(summary.results[4].cameraID == offline.id)
        #expect(summary.results[4].status == .skippedDisconnected)

        #expect(summary.appliedCount == 1)
        #expect(summary.unsupportedCount == 1)
        #expect(summary.skippedRecordingCount == 2)
        #expect(summary.skippedOtherCount == 1)
        #expect(summary.failedCount == 0)
        #expect(!summary.isFullSuccess)
        #expect(store.lastStealthSummary == summary)

        // Verify ONLY the idle verified camera received stealth DUML frames.
        #expect(transport.handlesByHost[p4p.lastKnownHost!]?.sentFrames.count == 2)
        #expect(transport.handlesByHost[p3.lastKnownHost!]?.sentFrames.isEmpty == true)
        #expect(transport.handlesByHost[nano.lastKnownHost!]?.sentFrames.isEmpty == true)
        #expect(transport.handlesByHost[action6.lastKnownHost!]?.sentFrames.isEmpty == true)

        #expect(store.sessions[p4p.id]?.stealthState == DJIStealthState(tallyLED: .off, beepVolume: .muted))
        #expect(store.sessions[p3.id]?.telemetry.recording.isConfirmedRecording == true)

        store.dismissStealthSummary()
        #expect(store.lastStealthSummary == nil)
    }

    @Test("Default production StageControllerStore sends zero stealth packets across all four Osmo models")
    @MainActor
    func storeDefaultProductionSendsZeroPackets() async {
        let cameras = [
            KitCamera(nickname: "P4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, lastKnownHost: "192.168.8.111"),
            KitCamera(nickname: "P3", family: .djiStation, modelName: "Osmo Pocket 3", modelId: 0x0020, lastKnownHost: "192.168.8.112"),
            KitCamera(nickname: "Nano", family: .djiStation, modelName: "Osmo Nano", modelId: 0x0019, lastKnownHost: "192.168.8.113"),
            KitCamera(nickname: "Action6", family: .djiStation, modelName: "Osmo Action 6", modelId: 0x0018, lastKnownHost: "192.168.8.114"),
        ]
        let transport = StealthTestTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryKitPersistence(kit: ShowKit(cameras: cameras)),
            secrets: InMemorySecrets(),
            takeSidecars: InMemoryTakeSidecars(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        for cam in cameras {
            await store.sessions[cam.id]?.connect(explicitHost: cam.lastKnownHost, allowBLEFallback: false)
            transport.onFrameByHost[cam.lastKnownHost!]?(makeRecordingStatusFrame(recording: false))
            transport.handlesByHost[cam.lastKnownHost!]?.sentFrames.removeAll()
        }

        let summary = await store.applyAuditoriumStealthMode()
        #expect(summary.appliedCount == 0)
        #expect(summary.unsupportedCount == 4)
        #expect(!summary.isFullSuccess)
        for cam in cameras {
            #expect(transport.handlesByHost[cam.lastKnownHost!]?.sentFrames.isEmpty == true)
        }
    }

    @Test("Ambiguous write timeout clears previously confirmed stealth field")
    @MainActor
    func ambiguousWriteClearsStaleStealthState() async {
        @MainActor
        final class ResponderToggle {
            var shouldReply = true
        }

        let transport = StealthTestTransport()
        let toggle = ResponderToggle()
        transport.customResponder = { _, seq, frame, onFrame in
            guard toggle.shouldReply, frame.flags == Duml.flagRequest, frame.cmdSet == 0x02 else { return }
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: Duml.flagResponse, cmdSet: frame.cmdSet, cmdId: frame.cmdId, payload: [0x00]
                ))
            }
        }

        let (session, _) = await makeStealthSession(
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            transport: transport,
            profileOverride: testVerifiedStealthProfile,
            recording: false,
            replyTimeout: .milliseconds(50)
        )

        #expect(await session.setTallyLED(.off) == .confirmed(.tallyLED(.off)))
        #expect(await session.setBeepVolume(.muted) == .confirmed(.beepVolume(.muted)))
        #expect(session.stealthState.isAuditoriumStealthConfirmed(for: session.stealthCapability))

        // Drop ACK on a follow-up LED On write: camera may have applied it, so stale `.off` must clear.
        toggle.shouldReply = false
        #expect(await session.setTallyLED(.on) == .timedOut)
        #expect(session.stealthState.tallyLED == nil)
        #expect(session.stealthState.beepVolume == .muted)
        #expect(!session.stealthState.isAuditoriumStealthConfirmed(for: session.stealthCapability))
    }

    @Test("Single-setting profile and partial 0xE0 preset failures surface honestly without claiming full stealth")
    @MainActor
    func singleSettingAndPartialFailuresSurfaceHonestly() async {
        let ledOnlyProfile = DJIStealthWireProfile(
            tallyLED: [
                .off: .param8E(pid: 0x00F1, value: [0x00]),
                .on: .param8E(pid: 0x00F1, value: [0x01]),
            ],
            beepVolume: nil,
            verificationEvidence: "Synthetic LED-only fixture"
        )
        let transport1 = StealthTestTransport()
        let (ledOnlySession, _) = await makeStealthSession(
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            host: "192.168.8.230",
            transport: transport1,
            profileOverride: ledOnlyProfile,
            recording: false
        )

        let ledOnlyResult = await ledOnlySession.applyAuditoriumStealthMode()
        #expect(ledOnlyResult.status == .applied(tallyLEDConfirmed: true, beepMutedConfirmed: false))
        #expect(!ledOnlyResult.status.isFullSuccess)
        #expect(ledOnlyResult.status.isPartial)
        #expect(ledOnlySession.controlError?.contains("unverified") == true)
        #expect(!ledOnlySession.stealthState.isAuditoriumStealthConfirmed(for: ledOnlySession.stealthCapability))

        let summary = AuditoriumStealthSummary(results: [ledOnlyResult])
        #expect(!summary.isFullSuccess)
        #expect(summary.appliedCount == 0)
        #expect(summary.partialCount == 1)
        #expect(summary.detailText?.contains("beeps unverified") == true)

        // When LED returns 0xE0 and Beep Mute succeeds, controlError must retain the partial failure note.
        let transport2 = StealthTestTransport()
        transport2.customResponder = { _, seq, frame, onFrame in
            guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x02, frame.cmdId == 0x8E else { return }
            let pid = frame.payload.count >= 4
                ? (UInt16(frame.payload[2]) | (UInt16(frame.payload[3]) << 8))
                : 0
            let statusByte: UInt8 = (pid == 0x00F1) ? 0xE0 : 0x00
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [statusByte]
                ))
            }
        }
        let (partialSession, _) = await makeStealthSession(
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            host: "192.168.8.231",
            transport: transport2,
            profileOverride: testVerifiedStealthProfile,
            recording: false
        )

        let partialResult = await partialSession.applyAuditoriumStealthMode()
        if case .partial(let applied, let reason) = partialResult.status {
            #expect(applied == [.beepVolume(.muted)])
            #expect(reason.contains("0xE0"))
        } else {
            Issue.record("Expected .partial when LED returns 0xE0 and beep succeeds, got \(partialResult.status)")
        }
        #expect(partialSession.controlError?.contains("0xE0") == true)
        #expect(partialSession.stealthState.tallyLED == nil)
        #expect(partialSession.stealthState.beepVolume == .muted)
    }
}
