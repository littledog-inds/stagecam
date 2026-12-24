import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Test Doubles

@MainActor
private final class VoiceControlTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var nextSeq: UInt16 = 0xE100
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
private final class VoiceControlTestTransport: DJIStationTransport {
    var handlesByHost: [String: VoiceControlTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var customResponder: (@MainActor (String, UInt16, Duml.Frame, @escaping @MainActor (Duml.Frame) -> Void) -> Void)?

    /// Simulated Action 6 Voice Control state when `customResponder` is `nil`.
    var voiceControlValueByHost: [String: UInt8] = [:]

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = VoiceControlTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self else { return }
            if let custom = self.customResponder {
                custom(host, seq, frame, onFrame)
                return
            }
            guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x02, frame.cmdId == 0x8E else {
                return
            }
            if frame.payload == [0x01, 0x01, 0x0A, 0x00, 0x01, 0x00] {
                self.voiceControlValueByHost[host] = 0x00
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera,
                        receiver: Duml.senderApp,
                        seq: seq,
                        flags: Duml.flagResponse,
                        cmdSet: 0x02,
                        cmdId: 0x8E,
                        payload: [0x00]
                    ))
                }
            } else if frame.payload == [0x00, 0x01, 0x0A, 0x00] {
                let value = self.voiceControlValueByHost[host] ?? 0x01
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera,
                        receiver: Duml.senderApp,
                        seq: seq,
                        flags: Duml.flagResponse,
                        cmdSet: 0x02,
                        cmdId: 0x8E,
                        payload: [0x00, 0x00, 0x01, 0x0A, 0x00, 0x01, value]
                    ))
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

private final class VCInMemoryKitPersistence: ShowKitPersistence, @unchecked Sendable {
    var kit: ShowKit
    init(kit: ShowKit) { self.kit = kit }
    func load() throws -> ShowKit { kit }
    func save(_ kit: ShowKit) throws { self.kit = kit }
}

private final class VCInMemorySecrets: SecretStore, @unchecked Sendable {
    var values: [String: String] = [:]
    func readSecret(account: String) throws -> String? { values[account] }
    func writeSecret(_ value: String, account: String) throws { values[account] = value }
    func deleteSecret(account: String) throws { values.removeValue(forKey: account) }
}

private final class VCInMemoryTakeSidecars: ShowTakeSidecarPersistence, @unchecked Sendable {
    func save(_ take: ShowTakeSidecar) throws -> URL { URL(fileURLWithPath: "/tmp/\(take.id.uuidString).json") }
    func loadAll() throws -> [ShowTakeSidecar] { [] }
    func exportURLs(for take: ShowTakeSidecar) -> [URL] { [] }
    func delete(_ take: ShowTakeSidecar) throws {}
}

private func makeVCRecordingStatusFrame(recording: Bool) -> Duml.Frame {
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
private func makeVoiceControlSession(
    nickname: String = "Action 6",
    modelName: String = "Osmo Action 6",
    modelId: Int? = 0x0018,
    host: String = "192.168.8.230",
    transport: VoiceControlTestTransport,
    recording: Bool? = false,
    replyTimeout: Duration = .milliseconds(80)
) async -> (DJIStationSession, VoiceControlTestHandle) {
    let camera = KitCamera(
        nickname: nickname,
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
        )
    )
    await session.connect(explicitHost: host, allowBLEFallback: false)
    let handle = transport.handlesByHost[host]!
    if let recording, let onFrame = transport.onFrameByHost[host] {
        onFrame(makeVCRecordingStatusFrame(recording: recording))
    }
    handle.sentFrames.removeAll()
    return (session, handle)
}

// MARK: - Suite

@Suite("Action 6 Voice Control Pre-Show Safety (0x02/0x8E PID 0x000A)")
struct DJIVoiceControlSafetyTests {

    // MARK: - Exact Hex Vectors & Wire Framing

    @Test("GET and SET PID 0x000A encode exact wire-confirmed DUML hex vectors and CRCs")
    func exactHexVectorsAndCRCs() {
        let getFrame = DJIVoiceControlWireCodec.encodeGetFrame(seq: 0x1024)
        #expect(getFrame.sender == Duml.senderApp)
        #expect(getFrame.receiver == Duml.rxCamera)
        #expect(getFrame.seq == 0x1024)
        #expect(getFrame.flags == Duml.flagRequest)
        #expect(getFrame.cmdSet == 0x02)
        #expect(getFrame.cmdId == 0x8E)
        #expect(getFrame.payload == [0x00, 0x01, 0x0A, 0x00])

        let getWire = DJIVoiceControlWireCodec.encodeWireBytes(getFrame)
        #expect(getWire.count == 17)
        #expect(getWire[0] == 0x55)
        #expect(getWire[3] == Duml.crc8(Array(getWire[0..<3])))
        let expectedGetCRC16 = Duml.crc16(Array(getWire[0..<(getWire.count - 2)]))
        let encodedGetCRC16 = UInt16(getWire[getWire.count - 2]) | (UInt16(getWire[getWire.count - 1]) << 8)
        #expect(encodedGetCRC16 == expectedGetCRC16)

        let setFrame = DJIVoiceControlWireCodec.encodeDisableFrame(seq: 0x1025)
        #expect(setFrame.sender == Duml.senderApp)
        #expect(setFrame.receiver == Duml.rxCamera)
        #expect(setFrame.seq == 0x1025)
        #expect(setFrame.flags == Duml.flagRequest)
        #expect(setFrame.cmdSet == 0x02)
        #expect(setFrame.cmdId == 0x8E)
        #expect(setFrame.payload == [0x01, 0x01, 0x0A, 0x00, 0x01, 0x00])

        let setWire = DJIVoiceControlWireCodec.encodeWireBytes(setFrame)
        #expect(setWire.count == 19)
        #expect(setWire[0] == 0x55)
        #expect(setWire[3] == Duml.crc8(Array(setWire[0..<3])))
        let expectedSetCRC16 = Duml.crc16(Array(setWire[0..<(setWire.count - 2)]))
        let encodedSetCRC16 = UInt16(setWire[setWire.count - 2]) | (UInt16(setWire[setWire.count - 1]) << 8)
        #expect(encodedSetCRC16 == expectedSetCRC16)
    }

    @Test("SET ACK decoder accepts strict single-byte 0x00 on 0xC0/0x80 and rejects D9/DF/E0/E3 and malformed payloads")
    func setAckStrictDecoding() {
        for replyFlag in [Duml.flagResponse, Duml.flagAck80] {
            let okFrame = Duml.Frame(
                sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 55,
                flags: replyFlag, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
            )
            #expect(DJIVoiceControlWireCodec.decodeSetAckReply(okFrame, expectedSeq: 55) == .accepted)
        }

        let unsupportedFrame = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 55,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0xE0]
        )
        #expect(DJIVoiceControlWireCodec.decodeSetAckReply(unsupportedFrame, expectedSeq: 55) == .unsupportedByFirmware)

        for code: UInt8 in [0xD9, 0xDF, 0xE3] {
            let rejectFrame = Duml.Frame(
                sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 55,
                flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [code]
            )
            if case .rejected(let decodedCode, _) = DJIVoiceControlWireCodec.decodeSetAckReply(rejectFrame, expectedSeq: 55) {
                #expect(decodedCode == code)
            } else {
                Issue.record("Expected .rejected(0x\(String(code, radix: 16)))")
            }
        }

        let malformedPayloads: [[UInt8]] = [
            [],
            [0x00, 0x00],
            [0x00, 0xFF],
            [0x00, 0x00, 0x01, 0x0A, 0x00, 0x01, 0x00],
        ]
        for badPayload in malformedPayloads {
            let badFrame = Duml.Frame(
                sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 55,
                flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: badPayload
            )
            if case .malformed = DJIVoiceControlWireCodec.decodeSetAckReply(badFrame, expectedSeq: 55) {
                // expected
            } else {
                Issue.record("Expected .malformed for payload \(badPayload)")
            }
        }

        let wrongSeq = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 56,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
        )
        #expect(DJIVoiceControlWireCodec.decodeSetAckReply(wrongSeq, expectedSeq: 55) == .unmatched)

        let notifyFlags = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 55,
            flags: Duml.flagNotify, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
        )
        #expect(DJIVoiceControlWireCodec.decodeSetAckReply(notifyFlags, expectedSeq: 55) == .unmatched)

        let wrongSender = Duml.Frame(
            sender: Duml.rxWifi, receiver: Duml.senderApp, seq: 55,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
        )
        #expect(DJIVoiceControlWireCodec.decodeSetAckReply(wrongSender, expectedSeq: 55) == .unmatched)

        let wrongReceiver = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.rxWifi, seq: 55,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
        )
        #expect(DJIVoiceControlWireCodec.decodeSetAckReply(wrongReceiver, expectedSeq: 55) == .unmatched)
    }

    @Test("GET reply decoder validates 00 00 01 0A 00 01 <00|01>, error codes, and malformed replies")
    func getReplyStrictDecoding() {
        for replyFlag in [Duml.flagResponse, Duml.flagAck80] {
            let offFrame = Duml.Frame(
                sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 77,
                flags: replyFlag, cmdSet: 0x02, cmdId: 0x8E,
                payload: [0x00, 0x00, 0x01, 0x0A, 0x00, 0x01, 0x00]
            )
            #expect(DJIVoiceControlWireCodec.decodeGetReply(offFrame, expectedSeq: 77) == .state(.off))

            let onFrame = Duml.Frame(
                sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 77,
                flags: replyFlag, cmdSet: 0x02, cmdId: 0x8E,
                payload: [0x00, 0x00, 0x01, 0x0A, 0x00, 0x01, 0x01]
            )
            #expect(DJIVoiceControlWireCodec.decodeGetReply(onFrame, expectedSeq: 77) == .state(.on))
        }

        #expect(DJIVoiceControlWireCodec.decodeGetPayload([0xE0]) == .unsupportedByFirmware)
        for code: UInt8 in [0xD9, 0xDF, 0xE3] {
            if case .rejected(let decoded, _) = DJIVoiceControlWireCodec.decodeGetPayload([code]) {
                #expect(decoded == code)
            } else {
                Issue.record("Expected .rejected(0x\(String(code, radix: 16)))")
            }
        }

        let malformedPayloads: [[UInt8]] = [
            [],
            [0x00],
            [0x00, 0x00, 0x01, 0x0A, 0x00, 0x01],
            [0x00, 0x00, 0x01, 0x0A, 0x00, 0x01, 0x00, 0x00],
            [0x00, 0x00, 0x01, 0x09, 0x00, 0x01, 0x00],
            [0x00, 0x00, 0x01, 0x0A, 0x00, 0x01, 0x02],
            [0x00, 0x00, 0x01, 0x0A, 0x00, 0x02, 0x00],
        ]
        for bad in malformedPayloads {
            if case .malformed = DJIVoiceControlWireCodec.decodeGetPayload(bad) {
                // expected
            } else {
                Issue.record("Expected .malformed for GET payload \(bad)")
            }
        }

        let wrongSenderGet = Duml.Frame(
            sender: Duml.rxWifi, receiver: Duml.senderApp, seq: 77,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E,
            payload: [0x00, 0x00, 0x01, 0x0A, 0x00, 0x01, 0x00]
        )
        #expect(DJIVoiceControlWireCodec.decodeGetReply(wrongSenderGet, expectedSeq: 77) == .unmatched)

        let wrongReceiverGet = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.rxWifi, seq: 77,
            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E,
            payload: [0x00, 0x00, 0x01, 0x0A, 0x00, 0x01, 0x00]
        )
        #expect(DJIVoiceControlWireCodec.decodeGetReply(wrongReceiverGet, expectedSeq: 77) == .unmatched)
    }

    // MARK: - Model Gating (Strictly Action 6 0x0018 Only)

    @Test("Model gating allows only Osmo Action 6 (0x0018) and refuses all other models with zero wire traffic")
    @MainActor
    func modelGatingStrictlyAction6Only() async {
        let nonAction6Models: [(String, Int?)] = [
            ("Osmo Pocket 4 Pro", 0x0022),
            ("Osmo Pocket 3", 0x0020),
            ("Osmo Nano", 0x0019),
            ("Osmo Action 5 Pro", 0x0015),
            ("Osmo 360", 0x0017),
            ("Mavic 3", 0x0070),
            ("Osmo Action 6", nil),    // Unverified manual-IP entry with missing modelId must be refused
            ("Osmo Action 6", 0x0015), // Spoofed name with Action 5 Pro modelId
            ("Osmo Action 6", 0x0016), // Spoofed name with unknown non-0x0018 modelId
        ]

        for (index, entry) in nonAction6Models.enumerated() {
            let transport = VoiceControlTestTransport()
            let (session, handle) = await makeVoiceControlSession(
                nickname: "Cam \(index)",
                modelName: entry.0,
                modelId: entry.1,
                host: "192.168.8.\(201 + index)",
                transport: transport,
                recording: false
            )
            #expect(!session.voiceControlCapability.isSupported)
            let disableOutcome = await session.disableVoiceControl()
            let queryOutcome = await session.queryVoiceControlState()
            #expect(disableOutcome.isUnsupported)
            #expect(queryOutcome.isUnsupported)
            #expect(handle.sentFrames.isEmpty)
            #expect(session.voiceControlState == nil)
        }

        let xtraAction6 = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6", brand: .xtra)
        #expect(!DJIVoiceControlCapability.make(for: xtraAction6, modelId: 0x0018).isSupported)
    }

    // MARK: - Positive ACK + GET Readback Verification

    @Test("Action 6 disable sends SET then GET, confirms Off only after 0x00 ACK + 00 readback, and resets on disconnect")
    @MainActor
    func positiveAckAndVerifiedReadback() async {
        let transport = VoiceControlTestTransport()
        transport.voiceControlValueByHost["192.168.8.230"] = 0x01
        let (session, handle) = await makeVoiceControlSession(
            host: "192.168.8.230",
            transport: transport,
            recording: false
        )

        #expect(session.voiceControlCapability.isSupported)
        #expect(session.voiceControlState == nil)

        let initialQuery = await session.queryVoiceControlState()
        #expect(initialQuery == .readState(.on))
        #expect(session.voiceControlState == .on)
        #expect(handle.sentFrames.count == 1)
        #expect(handle.sentFrames[0].frame.payload == [0x00, 0x01, 0x0A, 0x00])

        handle.sentFrames.removeAll()

        let disableOutcome = await session.disableVoiceControl()
        #expect(disableOutcome == .confirmedOff)
        #expect(disableOutcome.isConfirmedOff)
        #expect(session.voiceControlState == .off)
        #expect(session.controlError == nil)
        #expect(handle.sentFrames.count == 2)
        #expect(handle.sentFrames[0].frame.cmdSet == 0x02)
        #expect(handle.sentFrames[0].frame.cmdId == 0x8E)
        #expect(handle.sentFrames[0].frame.payload == [0x01, 0x01, 0x0A, 0x00, 0x01, 0x00])
        #expect(handle.sentFrames[1].frame.cmdSet == 0x02)
        #expect(handle.sentFrames[1].frame.cmdId == 0x8E)
        #expect(handle.sentFrames[1].frame.payload == [0x00, 0x01, 0x0A, 0x00])

        session.disconnect()
        #expect(session.voiceControlState == nil)
    }

    @Test("Fresh GET or SET refusal clears previously verified Off state so checklist never reports stale Safe")
    @MainActor
    func freshRefusalClearsStaleVerifiedOff() async {
        @MainActor
        final class ModeBox {
            var refuseAll = false
        }

        let transport = VoiceControlTestTransport()
        let box = ModeBox()
        transport.customResponder = { _, seq, frame, onFrame in
            guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x02, frame.cmdId == 0x8E else { return }
            if box.refuseAll {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0xD9]
                    ))
                }
                return
            }
            if frame.payload == [0x01, 0x01, 0x0A, 0x00, 0x01, 0x00] {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
                    ))
                }
            } else if frame.payload == [0x00, 0x01, 0x0A, 0x00] {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E,
                        payload: [0x00, 0x00, 0x01, 0x0A, 0x00, 0x01, 0x00]
                    ))
                }
            }
        }

        let (session, _) = await makeVoiceControlSession(
            transport: transport,
            recording: false
        )

        #expect(await session.disableVoiceControl() == .confirmedOff)
        #expect(session.voiceControlState == .off)

        box.refuseAll = true
        if case .refused(let code, _) = await session.queryVoiceControlState() {
            #expect(code == 0xD9)
        } else {
            Issue.record("Expected .refused(0xD9) on fresh GET")
        }
        #expect(session.voiceControlState == nil)

        box.refuseAll = false
        #expect(await session.disableVoiceControl() == .confirmedOff)
        #expect(session.voiceControlState == .off)

        box.refuseAll = true
        if case .refused(let code, _) = await session.disableVoiceControl() {
            #expect(code == 0xD9)
        } else {
            Issue.record("Expected .refused(0xD9) on fresh SET")
        }
        #expect(session.voiceControlState == nil)
    }

    @Test("Mismatched GET readback (01) after positive 0x00 SET ACK refuses to confirm Off and reports On")
    @MainActor
    func mismatchedReadbackReportsOn() async {
        let transport = VoiceControlTestTransport()
        transport.customResponder = { _, seq, frame, onFrame in
            guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x02, frame.cmdId == 0x8E else { return }
            if frame.payload == [0x01, 0x01, 0x0A, 0x00, 0x01, 0x00] {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
                    ))
                }
            } else if frame.payload == [0x00, 0x01, 0x0A, 0x00] {
                // Camera still reports Voice Control ON (`01`) on readback.
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E,
                        payload: [0x00, 0x00, 0x01, 0x0A, 0x00, 0x01, 0x01]
                    ))
                }
            }
        }

        let (session, handle) = await makeVoiceControlSession(
            transport: transport,
            recording: false
        )

        let outcome = await session.disableVoiceControl()
        #expect(outcome == .readbackMismatch(reported: .on))
        #expect(!outcome.isConfirmedOff)
        #expect(session.voiceControlState == .on)
        #expect(session.controlError != nil)
        #expect(handle.sentFrames.count == 2)
    }

    // MARK: - Error Replies (D9 / DF / E0 / E3 / Malformed / Readback Failure)

    @Test("SET error replies (D9, DF, E0, E3, malformed) abort before GET readback and never confirm Off")
    @MainActor
    func setErrorRepliesAbortBeforeGet() async {
        let cases: [(payload: [UInt8], expectedTag: String)] = [
            ([0xD9], "refused-D9"),
            ([0xDF], "refused-DF"),
            ([0xE0], "unsupported"),
            ([0xE3], "refused-E3"),
            ([], "malformed"),
            ([0x00, 0x01], "malformed"),
            ([0x00, 0x00, 0x01, 0x0A, 0x00, 0x01, 0x00], "malformed"),
        ]

        for (index, entry) in cases.enumerated() {
            let transport = VoiceControlTestTransport()
            let replyPayload = entry.payload
            transport.customResponder = { _, seq, frame, onFrame in
                guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x02, frame.cmdId == 0x8E else { return }
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: replyPayload
                    ))
                }
            }

            let (session, handle) = await makeVoiceControlSession(
                host: "192.168.8.\(210 + index)",
                transport: transport,
                recording: false
            )

            let outcome = await session.disableVoiceControl()
            #expect(!outcome.isConfirmedOff)
            #expect(session.voiceControlState == nil)
            #expect(handle.sentFrames.count == 1, "Must not send GET readback when SET failed (\(entry.expectedTag))")

            switch entry.expectedTag {
            case "refused-D9":
                if case .refused(let code, _) = outcome {
                    #expect(code == 0xD9)
                } else {
                    Issue.record("Expected .refused(0xD9), got \(outcome)")
                }
            case "refused-DF":
                if case .refused(let code, _) = outcome {
                    #expect(code == 0xDF)
                } else {
                    Issue.record("Expected .refused(0xDF), got \(outcome)")
                }
            case "refused-E3":
                if case .refused(let code, _) = outcome {
                    #expect(code == 0xE3)
                } else {
                    Issue.record("Expected .refused(0xE3), got \(outcome)")
                }
            case "unsupported":
                #expect(outcome.isUnsupported)
            case "malformed":
                if case .malformedReply = outcome {
                    // expected
                } else {
                    Issue.record("Expected .malformedReply, got \(outcome)")
                }
            default:
                Issue.record("Unexpected tag \(entry.expectedTag)")
            }
        }
    }

    @Test("GET readback failure or timeout after positive 0x00 SET ACK returns readbackFailed and never confirms Off")
    @MainActor
    func readbackFailureNeverConfirmsOff() async {
        @MainActor
        final class ReadbackModeBox {
            var mode = "timeout"
        }

        let transport = VoiceControlTestTransport()
        let box = ReadbackModeBox()
        transport.customResponder = { _, seq, frame, onFrame in
            guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x02, frame.cmdId == 0x8E else { return }
            if frame.payload == [0x01, 0x01, 0x0A, 0x00, 0x01, 0x00] {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
                    ))
                }
            } else if frame.payload == [0x00, 0x01, 0x0A, 0x00] {
                switch box.mode {
                case "timeout":
                    break
                case "reject":
                    Task { @MainActor in
                        onFrame(Duml.Frame(
                            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0xD9]
                        ))
                    }
                case "malformed":
                    Task { @MainActor in
                        onFrame(Duml.Frame(
                            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                            flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
                        ))
                    }
                default:
                    break
                }
            }
        }

        let (session, _) = await makeVoiceControlSession(
            transport: transport,
            recording: false,
            replyTimeout: .milliseconds(50)
        )

        for mode in ["timeout", "reject", "malformed"] {
            box.mode = mode
            let outcome = await session.disableVoiceControl()
            if case .readbackFailed = outcome {
                // expected
            } else {
                Issue.record("Expected .readbackFailed for readback mode '\(mode)', got \(outcome)")
            }
            #expect(session.voiceControlState == nil)
        }
    }

    // MARK: - Pre-Roll Safety Gating & Command Lock

    @Test("Recording, unknown state, offline, and unhealthy datalink are strictly refused with zero wire traffic")
    @MainActor
    func preRollSafetyBlocksRecordingUnknownAndOffline() async {
        let transport = VoiceControlTestTransport()

        let (recSession, recHandle) = await makeVoiceControlSession(
            host: "192.168.8.240",
            transport: transport,
            recording: true
        )
        if case .skippedRecording = await recSession.disableVoiceControl() {
            // expected
        } else {
            Issue.record("Expected .skippedRecording while recording")
        }
        if case .skippedRecording = await recSession.queryVoiceControlState() {
            // expected
        } else {
            Issue.record("Expected .skippedRecording for GET while recording")
        }
        #expect(recHandle.sentFrames.isEmpty)
        #expect(recSession.telemetry.recording.isConfirmedRecording)

        let (unknownSession, unknownHandle) = await makeVoiceControlSession(
            host: "192.168.8.241",
            transport: transport,
            recording: nil
        )
        #expect(unknownSession.telemetry.recording == .unknown)
        if case .skippedRecordingStateUnknown = await unknownSession.disableVoiceControl() {
            // expected
        } else {
            Issue.record("Expected .skippedRecordingStateUnknown when telemetry is unknown")
        }
        if case .skippedRecordingStateUnknown = await unknownSession.queryVoiceControlState() {
            // expected
        } else {
            Issue.record("Expected .skippedRecordingStateUnknown for GET when telemetry is unknown")
        }
        #expect(unknownHandle.sentFrames.isEmpty)

        let (unhealthySession, unhealthyHandle) = await makeVoiceControlSession(
            host: "192.168.8.242",
            transport: transport,
            recording: false
        )
        unhealthyHandle.isFlowHealthy = false
        if case .skippedDisconnected = await unhealthySession.disableVoiceControl() {
            // expected
        } else {
            Issue.record("Expected .skippedDisconnected when datalink flow is unhealthy")
        }
        #expect(unhealthyHandle.sentFrames.isEmpty)

        unhealthySession.disconnect()
        if case .skippedDisconnected = await unhealthySession.disableVoiceControl() {
            // expected
        } else {
            Issue.record("Expected .skippedDisconnected when camera is offline")
        }
    }

    @Test("Session command lock stays held across SET + GET readback and blocks concurrent callers")
    @MainActor
    func commandLockHeldAcrossSetAndGetReadback() async {
        @MainActor
        final class StepGate {
            var pendingReply: (() -> Void)?
        }

        let transport = VoiceControlTestTransport()
        let gate = StepGate()
        transport.customResponder = { _, seq, frame, onFrame in
            guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x02, frame.cmdId == 0x8E else { return }
            if frame.payload == [0x01, 0x01, 0x0A, 0x00, 0x01, 0x00] {
                gate.pendingReply = {
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
                    ))
                }
            } else if frame.payload == [0x00, 0x01, 0x0A, 0x00] {
                gate.pendingReply = {
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E,
                        payload: [0x00, 0x00, 0x01, 0x0A, 0x00, 0x01, 0x00]
                    ))
                }
            }
        }

        let (session, handle) = await makeVoiceControlSession(
            transport: transport,
            recording: false,
            replyTimeout: .seconds(2)
        )

        @MainActor
        func waitForSentFrames(count expected: Int, timeout: Duration = .seconds(1)) async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while handle.sentFrames.count < expected {
                if clock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return true
        }

        let disableTask = Task { @MainActor in
            await session.disableVoiceControl()
        }

        // Wait until SET frame is transmitted (bounded so a regression cannot hang CI).
        let setSent = await waitForSentFrames(count: 1)
        #expect(setSent)
        guard setSent else {
            disableTask.cancel()
            return
        }
        #expect(session.isCommandInFlight)
        #expect(session.isControlCommandInFlight)

        // Concurrent caller during SET must be rejected as busy.
        let busyDuringSet = await session.disableVoiceControl()
        if case .skippedBusy = busyDuringSet {
            // expected
        } else {
            Issue.record("Expected .skippedBusy during SET, got \(busyDuringSet)")
        }
        #expect(handle.sentFrames.count == 1)

        // Release SET ACK -> GET frame should be sent while lock remains held.
        let releaseSet = gate.pendingReply
        gate.pendingReply = nil
        releaseSet?()

        let getSent = await waitForSentFrames(count: 2)
        #expect(getSent)
        guard getSent else {
            disableTask.cancel()
            return
        }
        #expect(session.isCommandInFlight)
        #expect(session.isControlCommandInFlight)

        // Concurrent caller during GET readback must still be rejected as busy.
        let busyDuringGet = await session.queryVoiceControlState()
        if case .skippedBusy = busyDuringGet {
            // expected
        } else {
            Issue.record("Expected .skippedBusy during GET readback, got \(busyDuringGet)")
        }
        #expect(handle.sentFrames.count == 2)

        // Release GET readback -> completes cleanly and releases lock.
        let releaseGet = gate.pendingReply
        gate.pendingReply = nil
        releaseGet?()

        let finalOutcome = await disableTask.value
        #expect(finalOutcome == .confirmedOff)
        #expect(session.voiceControlState == .off)
        #expect(!session.isCommandInFlight)
        #expect(!session.isControlCommandInFlight)
    }

    @Test("Recording start between SET ACK and GET readback aborts before transmitting GET")
    @MainActor
    func midSequenceRecordingStartAbortsGetReadback() async {
        let transport = VoiceControlTestTransport()
        transport.customResponder = { _, seq, frame, onFrame in
            guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x02, frame.cmdId == 0x8E else { return }
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: Duml.flagResponse, cmdSet: 0x02, cmdId: 0x8E, payload: [0x00]
                ))
                // Physical REC pressed immediately after SET ACK.
                onFrame(makeVCRecordingStatusFrame(recording: true))
            }
        }

        let (session, handle) = await makeVoiceControlSession(
            transport: transport,
            recording: false
        )

        let outcome = await session.disableVoiceControl()
        if case .readbackFailed(let reason) = outcome {
            let mentionsRecording = reason.contains("Recording started")
            #expect(mentionsRecording)
        } else {
            Issue.record("Expected .readbackFailed when recording starts mid-sequence, got \(outcome)")
        }
        #expect(handle.sentFrames.count == 1, "Must NOT transmit GET frame after recording starts")
        #expect(session.voiceControlState == nil)
        #expect(session.telemetry.recording.isConfirmedRecording)
    }

    // MARK: - Pre-Show Checklist & Store Integration

    @Test("PreShowChecklistEvaluator surfaces Action 6 Voice Control status separately and hides row when no Action 6 is in kit")
    func preShowChecklistSurfacesAction6VoiceControl() {
        let pocketID = UUID()
        let action6ID = UUID()

        let pocketOnly = PreShowCameraSnapshot(
            cameraID: pocketID,
            nickname: "Center Pocket",
            modelName: "Osmo Pocket 4 Pro",
            isConnected: true,
            isHardwareVerified: true,
            batteryPercent: 90,
            isCharging: false,
            batteryAlertLevel: .normal,
            recordRemainingSeconds: 5400,
            storageFreeMB: 50_000,
            frameRate: 30.0
        )

        let pocketAudit = FrameRateAudit.evaluate(
            samples: [FrameRateCameraSample(cameraID: pocketID, nickname: "Center Pocket", fps: 30.0, isConnected: true)],
            globalOverrideEnabled: false
        )
        let pocketOnlyReport = PreShowChecklistEvaluator.evaluate(
            PreShowChecklistInput(
                showWiFiSSID: "SHOW-5G",
                localStationIP: "192.168.8.175",
                cameras: [pocketOnly],
                frameRateAudit: pocketAudit,
                confirmedManualChecks: Set(PreShowManualCheck.allCases)
            )
        )
        let hasVoiceItemWithoutAction6 = pocketOnlyReport.automatedItems.contains { $0.id == "action6-voice-control" }
        #expect(!hasVoiceItemWithoutAction6)
        #expect(pocketOnlyReport.overallStatus == .ready)

        func makeReport(voiceState: DJIVoiceControlState?) -> PreShowChecklistReport {
            let action6 = PreShowCameraSnapshot(
                cameraID: action6ID,
                nickname: "Stage Left A6",
                modelName: "Osmo Action 6",
                isConnected: true,
                isHardwareVerified: true,
                batteryPercent: 85,
                isCharging: false,
                batteryAlertLevel: .normal,
                recordRemainingSeconds: 5400,
                storageFreeMB: 50_000,
                frameRate: 30.0,
                supportsVoiceControlKillSwitch: true,
                voiceControlState: voiceState
            )
            let audit = FrameRateAudit.evaluate(
                samples: [
                    FrameRateCameraSample(cameraID: pocketID, nickname: "Center Pocket", fps: 30.0, isConnected: true),
                    FrameRateCameraSample(cameraID: action6ID, nickname: "Stage Left A6", fps: 30.0, isConnected: true),
                ],
                globalOverrideEnabled: false
            )
            return PreShowChecklistEvaluator.evaluate(
                PreShowChecklistInput(
                    showWiFiSSID: "SHOW-5G",
                    localStationIP: "192.168.8.175",
                    cameras: [pocketOnly, action6],
                    frameRateAudit: audit,
                    confirmedManualChecks: Set(PreShowManualCheck.allCases)
                )
            )
        }

        let unverifiedReport = makeReport(voiceState: nil)
        let unverifiedItem = unverifiedReport.automatedItems.first { $0.id == "action6-voice-control" }
        #expect(unverifiedItem?.status == .warning)
        #expect(unverifiedReport.overallStatus == .warning)

        let onReport = makeReport(voiceState: .on)
        let onItem = onReport.automatedItems.first { $0.id == "action6-voice-control" }
        #expect(onItem?.status == .notReady)
        #expect(onReport.overallStatus == .notReady)
        let a6Readiness = onReport.cameraStatuses.first { $0.cameraID == action6ID }
        let flagsVoiceRisk = a6Readiness?.issues.contains { $0.contains("Voice Control ON") } ?? false
        #expect(flagsVoiceRisk)

        let offReport = makeReport(voiceState: .off)
        let offItem = offReport.automatedItems.first { $0.id == "action6-voice-control" }
        #expect(offItem?.status == .ready)
        #expect(offReport.overallStatus == .ready)
        #expect(offReport.unreadyCameras.isEmpty)
    }

    @Test("StageControllerStore.disableAction6VoiceControl targets only stopped Action 6 bodies and never touches other models")
    @MainActor
    func storeBatchDisableTargetsOnlyStoppedAction6() async {
        let a6Idle = KitCamera(
            nickname: "Balcony A6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: "192.168.8.151"
        )
        let a6Rec = KitCamera(
            nickname: "Stage A6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: "192.168.8.152"
        )
        let a6Unknown = KitCamera(
            nickname: "Wing A6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: "192.168.8.153"
        )
        let a6Offline = KitCamera(
            nickname: "Spare A6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: "192.168.8.154"
        )
        let pocket4Pro = KitCamera(
            nickname: "Center P4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.155"
        )

        let transport = VoiceControlTestTransport()
        transport.voiceControlValueByHost["192.168.8.151"] = 0x01

        let store = StageControllerStore(
            transport: transport,
            persistence: VCInMemoryKitPersistence(kit: ShowKit(cameras: [a6Idle, a6Rec, a6Unknown, a6Offline, pocket4Pro])),
            secrets: VCInMemorySecrets(),
            takeSidecars: VCInMemoryTakeSidecars(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, controlReplyTimeout: .milliseconds(80))
        )

        await store.sessions[a6Idle.id]?.connect(explicitHost: a6Idle.lastKnownHost, allowBLEFallback: false)
        await store.sessions[a6Rec.id]?.connect(explicitHost: a6Rec.lastKnownHost, allowBLEFallback: false)
        await store.sessions[a6Unknown.id]?.connect(explicitHost: a6Unknown.lastKnownHost, allowBLEFallback: false)
        await store.sessions[pocket4Pro.id]?.connect(explicitHost: pocket4Pro.lastKnownHost, allowBLEFallback: false)

        transport.onFrameByHost[a6Idle.lastKnownHost!]?(makeVCRecordingStatusFrame(recording: false))
        transport.onFrameByHost[a6Rec.lastKnownHost!]?(makeVCRecordingStatusFrame(recording: true))
        transport.onFrameByHost[pocket4Pro.lastKnownHost!]?(makeVCRecordingStatusFrame(recording: false))
        // a6Unknown receives no 0x02/0x80 frame -> remains .unknown

        for handle in transport.handlesByHost.values {
            handle.sentFrames.removeAll()
        }

        let summary = await store.disableAction6VoiceControl()
        #expect(summary.results.count == 4)
        #expect(summary.results[0].cameraID == a6Idle.id)
        #expect(summary.results[0].status == .confirmedOff)
        #expect(summary.results[1].cameraID == a6Rec.id)
        #expect(summary.results[1].status == .skippedRecording)
        #expect(summary.results[2].cameraID == a6Unknown.id)
        #expect(summary.results[2].status == .skippedRecordingStateUnknown)
        #expect(summary.results[3].cameraID == a6Offline.id)
        #expect(summary.results[3].status == .skippedDisconnected)

        #expect(summary.confirmedOffCount == 1)
        #expect(summary.skippedRecordingCount == 2)
        #expect(summary.skippedOtherCount == 1)
        #expect(summary.failedCount == 0)
        #expect(!summary.isFullSuccess)
        #expect(store.lastVoiceControlSummary == summary)

        #expect(transport.handlesByHost[a6Idle.lastKnownHost!]?.sentFrames.count == 2)
        #expect(transport.handlesByHost[a6Rec.lastKnownHost!]?.sentFrames.isEmpty == true)
        #expect(transport.handlesByHost[a6Unknown.lastKnownHost!]?.sentFrames.isEmpty == true)
        #expect(transport.handlesByHost[pocket4Pro.lastKnownHost!]?.sentFrames.isEmpty == true)
        #expect(store.sessions[a6Idle.id]?.voiceControlState == .off)

        store.dismissVoiceControlSummary()
        #expect(store.lastVoiceControlSummary == nil)
    }

    @Test("StageControllerStore.disableAction6VoiceControl logs summary to injected activityLog rather than SessionLogStore.shared")
    @MainActor
    func storeBatchDisableLogsToInjectedActivityLog() async {
        let a6Idle = KitCamera(
            nickname: "InjectedLog A6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: "192.168.8.156"
        )
        let transport = VoiceControlTestTransport()
        transport.voiceControlValueByHost["192.168.8.156"] = 0x01

        let tempLogURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-control-log-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: tempLogURL) }
        let injectedLog = SessionLogStore(fileURL: tempLogURL)
        let expectedSummary = DJIVoiceControlBatchSummary(results: [
            DJIVoiceControlCameraResult(
                cameraID: a6Idle.id,
                nickname: a6Idle.nickname,
                modelName: a6Idle.modelName,
                status: .confirmedOff
            )
        ]).summaryText
        let sharedCountBefore = SessionLogStore.shared.entries.filter {
            $0.rawCategory == "voiceControlSafety" && $0.message == expectedSummary
        }.count

        let store = StageControllerStore(
            transport: transport,
            persistence: VCInMemoryKitPersistence(kit: ShowKit(cameras: [a6Idle])),
            secrets: VCInMemorySecrets(),
            takeSidecars: VCInMemoryTakeSidecars(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, controlReplyTimeout: .milliseconds(80)),
            activityLog: injectedLog
        )

        await store.sessions[a6Idle.id]?.connect(explicitHost: a6Idle.lastKnownHost, allowBLEFallback: false)
        transport.onFrameByHost[a6Idle.lastKnownHost!]?(makeVCRecordingStatusFrame(recording: false))

        let summary = await store.disableAction6VoiceControl()
        #expect(summary.confirmedOffCount == 1)
        #expect(summary.summaryText == expectedSummary)

        let loggedToInjected = injectedLog.entries.contains { entry in
            entry.rawCategory == "voiceControlSafety" && entry.message == summary.summaryText
        }
        let sharedCountAfter = SessionLogStore.shared.entries.filter {
            $0.rawCategory == "voiceControlSafety" && $0.message == summary.summaryText
        }.count
        #expect(loggedToInjected)
        #expect(sharedCountAfter == sharedCountBefore)
    }
}
